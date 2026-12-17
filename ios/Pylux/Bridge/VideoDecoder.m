// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// VideoToolbox-based H.264/HEVC decoder

#import "VideoDecoder.h"
#import <VideoToolbox/VideoToolbox.h>

// 6304: NIS liegt in Swift (NISBridge.swift) und wird ueber C-Funktionen
// angesprochen. So haengt der ObjC-Teil nicht vom generierten Swift-Header ab.
extern void *px_nis_create(void *device, int inW, int inH, int outW, int outH,
                           float sharpness, int hdr);
extern void px_nis_encode(void *handle, void *cb, void *inTex, void *outTex);
extern void px_nis_destroy(void *handle);
#import <AVFoundation/AVFoundation.h>
#include <os/proc.h> // 6360 watchdog
#import <CoreMedia/CoreMedia.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <Vision/Vision.h> // 6328
#import <CoreVideo/CVMetalTextureCache.h> // 6328
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <os/log.h>
#include <math.h>
#include <stdatomic.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>
#if __has_include("mc_interface.h")
#import "mc_interface.h"
#define PX_HAVE_MAGICSR 1
#endif
#if __has_include(<libplacebo/log.h>)
#include <libplacebo/config.h>
#include <libplacebo/log.h>
#include <libplacebo/vulkan.h>
#include <libplacebo/renderer.h>
#include <libplacebo/colorspace.h>
#include <libplacebo/filters.h>
#include <libplacebo/cache.h>
#include <libplacebo/shaders/custom.h>
#include <libplacebo/shaders/colorspace.h>
#include <libplacebo/shaders/sampling.h>
#include <libplacebo/tone_mapping.h>
#define PX_HAVE_LIBPLACEBO 1
#include "PXFsrShaders.h"
#endif
#if __has_include(<vulkan/vulkan.h>)
#include <QuartzCore/QuartzCore.h>
#define VK_USE_PLATFORM_METAL_EXT 1
#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>
#define PX_HAVE_MOLTENVK 1
#endif

static os_log_t g_vdec_log;
static dispatch_queue_t gPXFSRQueue;

// 6223: Diagnose fuer den FSR/MagicSR-Ausgabepfad (dort laeuft libplacebo nicht).
static BOOL g_pWantShot;
// 6261: tatsaechlicher Zustand des temporalen Pfads (nicht nur die Pref).
static int g_pTemporalActive = 0;
static int g_pTemporalRc = 0;

// 6244: Live-Kanal fuer ALLE Ausgabepfade. Vorher wurde params.txt nur im
// FSR/MagicSR-Durchlauf gelesen - deshalb liess sich der Ausgabemodus von dort
// aus nicht mehr umschalten (remote.json wird nur im libplacebo-Pfad gelesen).
// Jetzt haengt die Verarbeitung am Display-Tick, der in jedem Modus laeuft.
static void PXApplyLiveParams(void) {
    // 6245: zeitbasiert statt frame-basiert, damit der Aufruf aus einem Timer
    // genauso funktioniert wie aus dem Renderdurchlauf.
    static CFAbsoluteTime lastCall = 0;
    CFAbsoluteTime nowCall = CFAbsoluteTimeGetCurrent();
    if (nowCall - lastCall < 0.4) return;
    lastCall = nowCall;
    NSString *pdoc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *pp = pdoc.length ? [pdoc stringByAppendingPathComponent:@"params.txt"] : nil;
    NSString *txt = pp ? [NSString stringWithContentsOfFile:pp encoding:NSUTF8StringEncoding error:nil] : nil;
    if (!txt.length) return;
    for (NSString *ln in [txt componentsSeparatedByString:@"\n"]) {
        NSRange eq = [ln rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[ln substringToIndex:eq.location]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *v = [[ln substringFromIndex:eq.location + 1]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSUserDefaults *ud2 = [NSUserDefaults standardUserDefaults];
        if ([k isEqualToString:@"clean"] || [k isEqualToString:@"cleanStrength"] ||
            [k isEqualToString:@"px.cleanStrength"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.cleanStrength"];
        } else if ([k isEqualToString:@"nis"] || [k isEqualToString:@"px.nis"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.nis"];
        } else if ([k isEqualToString:@"nisSharp"] || [k isEqualToString:@"px.nisSharp"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.nisSharp"];
        } else if ([k isEqualToString:@"easu"] || [k isEqualToString:@"px.easu"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.easu"];
        } else if ([k isEqualToString:@"smaa"] || [k isEqualToString:@"px.smaa"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.smaa"];
        } else if ([k isEqualToString:@"casStrength"] || [k isEqualToString:@"px.casStrength"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.casStrength"];
        } else if ([k isEqualToString:@"freeze"] || [k isEqualToString:@"px.freeze"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.freeze"];
        } else if ([k isEqualToString:@"smaaPost"] || [k isEqualToString:@"px.smaaPost"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.smaaPost"];
        } else if ([k isEqualToString:@"smaaPre"] || [k isEqualToString:@"px.smaaPre"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.smaaPre"];
        } else if ([k isEqualToString:@"casLuma"] || [k isEqualToString:@"px.casLuma"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.casLuma"];
        } else if ([k isEqualToString:@"clar"] || [k isEqualToString:@"px.clar"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.clar"];
        } else if ([k isEqualToString:@"refine"] || [k isEqualToString:@"px.refine"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.refine"];
        } else if ([k isEqualToString:@"adaptiveSharp"] || [k isEqualToString:@"px.adaptiveSharp"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.adaptiveSharp"];
        } else if ([k isEqualToString:@"deblock"] || [k isEqualToString:@"px.deblock"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.deblock"];
        } else if ([k isEqualToString:@"chromaBilateral"] || [k isEqualToString:@"px.chromaBilateral"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.chromaBilateral"];
        } else if ([k isEqualToString:@"smaaQuality"] || [k isEqualToString:@"px.smaaQuality"]) {
            int q = [v intValue];
            if (q < 0) q = 0;
            if (q > 3) q = 3;
            [ud2 setInteger:q forKey:@"px.smaaQuality"];
        } else if ([k isEqualToString:@"temporalDenoise"] || [k isEqualToString:@"tdenoise"] ||
                   [k isEqualToString:@"px.temporalDenoise"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.8f) f = 0.8f;
            [ud2 setFloat:f forKey:@"px.temporalDenoise"];
        } else if ([k isEqualToString:@"magicDenoise"] || [k isEqualToString:@"px.magicDenoise"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 2.0f) f = 2.0f;
            [ud2 setFloat:f forKey:@"px.magicDenoise"];
        } else if ([k isEqualToString:@"fsr1Sharpness"] || [k isEqualToString:@"px.fsr1Sharpness"]) {
            float f = [v floatValue];
            if (f < -0.6f) f = -0.6f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.fsr1Sharpness"];
        } else if ([k isEqualToString:@"magicLanczos"] || [k isEqualToString:@"px.magicLanczos"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.magicLanczos"];
        } else if ([k isEqualToString:@"dnOut"] || [k isEqualToString:@"px.magicDenoiseOut"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 2.0f) f = 2.0f;
            [ud2 setFloat:f forKey:@"px.magicDenoiseOut"];
        } else if ([k isEqualToString:@"bitrate"] || [k isEqualToString:@"bitrateValue"] ||
                   [k isEqualToString:@"px.bitrateValue"]) {
            int br = [v intValue];
            if (br < 2000) br = 2000;
            if (br > 1000000) br = 1000000; // 6322
            [ud2 setInteger:br forKey:@"px.bitrateValue"];
            [ud2 setInteger:2 forKey:@"px.bitrateMode"];
        } else if ([k isEqualToString:@"postSharp"] || [k isEqualToString:@"px.magicPostSharp"]) {
            float f = [v floatValue];
            if (f < -0.6f) f = -0.6f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.magicPostSharp"];
        } else if ([k isEqualToString:@"magicSharpen"] || [k isEqualToString:@"px.magicSharpenLevel"]) {
            int m = [v intValue];
            if (m < 0) m = 0;
            if (m > 5) m = 5;
            [ud2 setInteger:m forKey:@"px.magicSharpenLevel"];
        } else if ([k isEqualToString:@"magicMSAA"] || [k isEqualToString:@"px.magicMSAA"]) {
            [ud2 setInteger:([v intValue] != 0 ? 1 : 0) forKey:@"px.magicMSAA"];
        } else if ([k isEqualToString:@"temporal"] || [k isEqualToString:@"px.magicTemporal"]) {
            [ud2 setInteger:([v intValue] != 0 ? 1 : 0) forKey:@"px.magicTemporal"];
        } else if ([k isEqualToString:@"edgeAA"] || [k isEqualToString:@"px.edgeAA"]) {
            [ud2 setInteger:([v intValue] != 0 ? 1 : 0) forKey:@"px.edgeAA"];
        } else if ([k isEqualToString:@"aaStrength"] || [k isEqualToString:@"px.aaStrength"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.aaStrength"];
        } else if ([k isEqualToString:@"dnLo"] || [k isEqualToString:@"px.magicDnLo"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.2f) f = 0.2f;
            [ud2 setFloat:f forKey:@"px.magicDnLo"];
        } else if ([k isEqualToString:@"dnHi"] || [k isEqualToString:@"px.magicDnHi"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.3f) f = 0.3f;
            [ud2 setFloat:f forKey:@"px.magicDnHi"];
        } else if ([k isEqualToString:@"superRes"]) {
            int m = [v intValue];
            if (m < 0) m = 0;
            if (m > 4) m = 4;
            [ud2 setInteger:m forKey:@"px.superRes"];
        } else if ([k isEqualToString:@"placebo"]) {
            [ud2 setInteger:([v intValue] > 0 ? 1 : 0) forKey:@"px.placebo"];
        } else if ([k isEqualToString:@"stickFilter"]) {
            [ud2 setInteger:([v intValue] != 0 ? 1 : 0) forKey:@"px.stickFilter"];
        } else if ([k isEqualToString:@"dzL"] || [k isEqualToString:@"stickDeadzoneL"]) {
            float f = [v floatValue];
            if (f < 0.05f) f = 0.05f;
            if (f > 0.40f) f = 0.40f;
            [ud2 setFloat:f forKey:@"px.stickDeadzoneL"];
        } else if ([k isEqualToString:@"dzR"] || [k isEqualToString:@"stickDeadzoneR"]) {
            float f = [v floatValue];
            if (f < 0.05f) f = 0.05f;
            if (f > 0.40f) f = 0.40f;
            [ud2 setFloat:f forKey:@"px.stickDeadzoneR"];
        } else if ([k isEqualToString:@"dzRY"] || [k isEqualToString:@"stickDeadzoneRY"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.40f) f = 0.40f;
            [ud2 setFloat:f forKey:@"px.stickDeadzoneRY"];
        } else if ([k isEqualToString:@"stickRecal"]) {
            [ud2 setInteger:([v intValue] != 0 ? 1 : 0) forKey:@"px.stickRecal"];
        } else if ([k isEqualToString:@"stickMode"] || [k isEqualToString:@"px.stickFilterMode"]) {
            int m = [v intValue];
            if (m < 0) m = 0;
            if (m > 2) m = 2;
            [ud2 setInteger:m forKey:@"px.stickFilterMode"];
        } else if ([k isEqualToString:@"stickConfirm"] || [k isEqualToString:@"px.stickConfirm"]) {
            int m = [v intValue];
            if (m < 2) m = 2;
            if (m > 10) m = 10;
            [ud2 setInteger:m forKey:@"px.stickConfirm"];
        } else if ([k isEqualToString:@"invertRY"] || [k isEqualToString:@"px.invertRY"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.invertRY"];
        } else if ([k isEqualToString:@"hdrAuto"] || [k isEqualToString:@"px.hdrAuto"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.hdrAuto"];
        } else if ([k hasPrefix:@"audioEQ"] || [k hasPrefix:@"px.audioEQ"]) {
            NSString *num = [k hasPrefix:@"px.audioEQ"] ? [k substringFromIndex:10] : [k substringFromIndex:7];
            int idx = [num intValue];
            float f = [v floatValue];
            if (idx >= 0 && idx < 10 && f >= -12.0f && f <= 12.0f) {
                [ud2 setFloat:f forKey:[NSString stringWithFormat:@"px.audioEQ%d", idx]];
            }
        } else if ([k isEqualToString:@"audioBass"] || [k isEqualToString:@"px.audioBass"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 12.0f) f = 12.0f;
            [ud2 setFloat:f forKey:@"px.audioBass"];
        } else if ([k isEqualToString:@"audioRoom"] || [k isEqualToString:@"px.audioRoom"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.audioRoom"];
        } else if ([k isEqualToString:@"audioWidth"] || [k isEqualToString:@"px.audioWidth"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.audioWidth"];
        } else if ([k isEqualToString:@"audioBassComp"] || [k isEqualToString:@"px.audioBassComp"]) {
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.audioBassComp"];
        } else if ([k isEqualToString:@"audio3D"] || [k isEqualToString:@"px.audio3D"]) {
            [ud2 setBool:([v intValue] != 0) forKey:@"px.audio3D"];
        } else if ([k isEqualToString:@"hdrLinGain"] || [k isEqualToString:@"px.hdrLinGain"]) { // 6331: fehlte im Live-Kanal
            float f = [v floatValue];
            if (f < 0.02f) f = 0.02f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.hdrLinGain"];
        } else if ([k isEqualToString:@"shadowLift"] || [k isEqualToString:@"px.shadowLift"]) { // 6331
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.10f) f = 0.10f; // 6332: PQ-Domaene, max 0.10
            [ud2 setFloat:f forKey:@"px.shadowLift"];
        } else if ([k isEqualToString:@"paperWhite"] || [k isEqualToString:@"px.paperWhite"]) { // 6333, 6334 bipolar
            float f = [v floatValue];
            if (f < -1.0f) f = -1.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.paperWhite"];
        } else if ([k isEqualToString:@"detailAmt"] || [k isEqualToString:@"px.detailAmt"]) { // 6337
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.detailAmt"];
        } else if ([k isEqualToString:@"detailFloor"] || [k isEqualToString:@"px.detailFloor"]) { // 6337
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.05f) f = 0.05f;
            [ud2 setFloat:f forKey:@"px.detailFloor"];
        } else if ([k isEqualToString:@"saturation"] || [k isEqualToString:@"px.saturation"]) { // 6344
            float f = [v floatValue];
            if (f < 0.65f) f = 0.65f;
            if (f > 1.10f) f = 1.10f;
            [ud2 setFloat:f forKey:@"px.saturation"];
        } else if ([k isEqualToString:@"tonemap"] || [k isEqualToString:@"px.tonemap"]) { // 6346
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.tonemap"];
        } else if ([k isEqualToString:@"dehaze"] || [k isEqualToString:@"px.dehaze"]) { // 6345
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.dehaze"];
        } else if ([k isEqualToString:@"localContrast"] || [k isEqualToString:@"px.localContrast"]) { // 6353
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.localContrast"];
        } else if ([k isEqualToString:@"autoGain"] || [k isEqualToString:@"px.autoGain"]) { // 6354
            [ud2 setBool:([v intValue] != 0) forKey:@"px.autoGain"];
        } else if ([k isEqualToString:@"directRGB"] || [k isEqualToString:@"px.directRGB"]) { // 6356
            [ud2 setBool:([v intValue] != 0) forKey:@"px.directRGB"];
        } else if ([k isEqualToString:@"tempScaler"] || [k isEqualToString:@"px.tempScaler"]) { // 6357
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempScaler"];
        } else if ([k isEqualToString:@"tempJitter"] || [k isEqualToString:@"px.tempJitter"]) { // 6361
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempJitter"];
        } else if ([k isEqualToString:@"mvSign"] || [k isEqualToString:@"px.mvSign"]) { // 6364
            float f = [v floatValue];
            if (f < -1.0f) f = -1.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.mvSign"];
        } else if ([k isEqualToString:@"jitSign"] || [k isEqualToString:@"px.jitSign"]) { // 6364
            float f = [v floatValue];
            if (f < -1.0f) f = -1.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.jitSign"];
        } else if ([k isEqualToString:@"denseFlow"] || [k isEqualToString:@"px.denseFlow"]) { // 6367
            [ud2 setBool:([v intValue] != 0) forKey:@"px.denseFlow"];
        } else if ([k isEqualToString:@"tempAutoExp"] || [k isEqualToString:@"px.tempAutoExp"]) { // 6369
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempAutoExp"];
        } else if ([k isEqualToString:@"tempKernels"] || [k isEqualToString:@"px.tempKernels"]) { // 6369
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempKernels"];
        } else if ([k isEqualToString:@"tempDepthMode"] || [k isEqualToString:@"px.tempDepthMode"]) { // 6369
            [ud2 setInteger:[v integerValue] forKey:@"px.tempDepthMode"];
        } else if ([k isEqualToString:@"tempResetMode"] || [k isEqualToString:@"px.tempResetMode"]) { // 6369
            [ud2 setInteger:[v integerValue] forKey:@"px.tempResetMode"];
        } else if ([k isEqualToString:@"tempRecreate"] || [k isEqualToString:@"px.tempRecreate"]) { // 6369
            [ud2 setInteger:[v integerValue] forKey:@"px.tempRecreate"];
        } else if ([k isEqualToString:@"tempKernelMask"] || [k isEqualToString:@"px.tempKernelMask"]) { // 6373
            [ud2 setInteger:[v integerValue] forKey:@"px.tempKernelMask"];
        } else if ([k isEqualToString:@"tempMVAlpha"] || [k isEqualToString:@"px.tempMVAlpha"]) { // 6376
            float f = [v floatValue];
            if (f < 0.05f) f = 0.05f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.tempMVAlpha"];
        } else if ([k isEqualToString:@"tempJitterLin"] || [k isEqualToString:@"px.tempJitterLin"]) { // 6378
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempJitterLin"];
        } else if ([k isEqualToString:@"tempMVDead"] || [k isEqualToString:@"px.tempMVDead"]) { // 6379
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 3.0f) f = 3.0f;
            [ud2 setFloat:f forKey:@"px.tempMVDead"];
        } else if ([k isEqualToString:@"tempJitterScale"] || [k isEqualToString:@"px.tempJitterScale"]) { // 6379
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.tempJitterScale"];
        } else if ([k isEqualToString:@"tempJitterPeriod"] || [k isEqualToString:@"px.tempJitterPeriod"]) { // 6379
            [ud2 setInteger:[v integerValue] forKey:@"px.tempJitterPeriod"];
        } else if ([k isEqualToString:@"tempDepthMix"] || [k isEqualToString:@"px.tempDepthMix"]) { // 6379
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.tempDepthMix"];
        } else if ([k isEqualToString:@"tempReactive"] || [k isEqualToString:@"px.tempReactive"]) { // 6380
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempReactive"];
        } else if ([k isEqualToString:@"tempReactiveAmt"] || [k isEqualToString:@"px.tempReactiveAmt"]) { // 6380
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 10.0f) f = 10.0f; // 6382
            [ud2 setFloat:f forKey:@"px.tempReactiveAmt"];
        } else if ([k isEqualToString:@"tempReactiveUI"] || [k isEqualToString:@"px.tempReactiveUI"]) { // 6380
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.tempReactiveUI"];
        } else if ([k isEqualToString:@"tempMaskEMA"] || [k isEqualToString:@"px.tempMaskEMA"]) { // 6383
            float f = [v floatValue];
            if (f < 0.05f) f = 0.05f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.tempMaskEMA"];
        } else if ([k isEqualToString:@"tempMVErrMax"] || [k isEqualToString:@"px.tempMVErrMax"]) { // 6384
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 6.0f) f = 6.0f;
            [ud2 setFloat:f forKey:@"px.tempMVErrMax"];
        } else if ([k isEqualToString:@"tempSpatAmt"] || [k isEqualToString:@"px.tempSpatAmt"]) { // 6397
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.tempSpatAmt"];
        } else if ([k isEqualToString:@"tempPiperAmt"] || [k isEqualToString:@"px.tempPiperAmt"]) { // 6398
            float f = [v floatValue];
            if (f < 0.0f) f = 0.0f;
            if (f > 1.5f) f = 1.5f;
            [ud2 setFloat:f forKey:@"px.tempPiperAmt"];
        } else if ([k isEqualToString:@"tempPiperWarp"] || [k isEqualToString:@"px.tempPiperWarp"]) { // 6401
            float f = [v floatValue];
            if (f < -2.0f) f = -2.0f;
            if (f > 2.0f) f = 2.0f;
            [ud2 setFloat:f forKey:@"px.tempPiperWarp"];
        } else if ([k isEqualToString:@"tempVisionFlow"] || [k isEqualToString:@"px.tempVisionFlow"]) { // 6396
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempVisionFlow"];
        } else if ([k isEqualToString:@"tempVisionAcc"] || [k isEqualToString:@"px.tempVisionAcc"]) { // 6396
            [ud2 setInteger:[v integerValue] forKey:@"px.tempVisionAcc"];
        } else if ([k isEqualToString:@"tempVisionEvery"] || [k isEqualToString:@"px.tempVisionEvery"]) { // 6399
            int ev = [v intValue];
            if (ev < 1) ev = 1;
            if (ev > 6) ev = 6;
            [ud2 setInteger:ev forKey:@"px.tempVisionEvery"];
        } else if ([k isEqualToString:@"tempVisionSign"] || [k isEqualToString:@"px.tempVisionSign"]) { // 6396
            float f = [v floatValue];
            if (f < -1.0f) f = -1.0f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.tempVisionSign"];
        } else if ([k isEqualToString:@"tempVisionScale"] || [k isEqualToString:@"px.tempVisionScale"]) { // 6396
            [ud2 setFloat:[v floatValue] forKey:@"px.tempVisionScale"];
        } else if ([k isEqualToString:@"tempGrid"] || [k isEqualToString:@"px.tempGrid"]) { // 6388
            { int gv = [v integerValue]; [ud2 setInteger:(gv >= 120 ? 128 : (gv >= 88 ? 96 : 48)) forKey:@"px.tempGrid"]; } // 6389
        } else if ([k isEqualToString:@"debugColors"] || [k isEqualToString:@"px.debugColors"]) { // 6385
            [ud2 setBool:([v intValue] != 0) forKey:@"px.debugColors"];
        } else if ([k isEqualToString:@"tempOut1080"] || [k isEqualToString:@"px.tempOut1080"]) { // 6370
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tempOut1080"];
        } else if ([k isEqualToString:@"flowAA"] || [k isEqualToString:@"px.flowAA"]) { // 6331
            [ud2 setBool:([v intValue] != 0) forKey:@"px.flowAA"];
        } else if ([k isEqualToString:@"flowScale"] || [k isEqualToString:@"px.flowScale"]) { // 6331
            float f = [v floatValue];
            if (f < 0.1f) f = 0.1f;
            if (f > 1.0f) f = 1.0f;
            [ud2 setFloat:f forKey:@"px.flowScale"];
        } else if ([k isEqualToString:@"tileFlow"] || [k isEqualToString:@"px.tileFlow"]) { // 6335
            [ud2 setBool:([v intValue] != 0) forKey:@"px.tileFlow"];
        } else if ([k isEqualToString:@"frameInterp"] || [k isEqualToString:@"px.frameInterp"]) { // 6338
            [ud2 setBool:([v intValue] != 0) forKey:@"px.frameInterp"];
        } else if ([k isEqualToString:@"dupSkip"] || [k isEqualToString:@"px.dupSkip"]) { // 6408
            [ud2 setBool:([v intValue] != 0) forKey:@"px.dupSkip"];
        } else if ([k isEqualToString:@"dupThresh"] || [k isEqualToString:@"px.dupThresh"]) { // 6408
            [ud2 setFloat:[v floatValue] forKey:@"px.dupThresh"];
        } else if ([k isEqualToString:@"dupFrac"] || [k isEqualToString:@"px.dupFrac"]) { // 6408
            [ud2 setFloat:[v floatValue] forKey:@"px.dupFrac"];
        } else if ([k isEqualToString:@"pacer"] || [k isEqualToString:@"px.pacer"]) { // 6409
            [ud2 setBool:([v intValue] != 0) forKey:@"px.pacer"];
        } else if ([k isEqualToString:@"gmEst"] || [k isEqualToString:@"px.gmEst"]) { // 6410: Estimator live A/B-schaltbar (Default an)
            [ud2 setBool:([v intValue] != 0) forKey:@"px.gmEst"];
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:pp error:nil];
}

// 6245: Live-Kanal-Timer. In Modi ohne Placebo-Tick und ohne FSR-Durchlauf
// (z.B. Keine Skalierung) wurde params.txt nie gelesen - der Modus liess sich
// dann nicht mehr zurueckschalten. Der Timer laeuft unabhaengig vom Renderpfad.
static void PXStartLiveParamTimer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        if (!t) return;
        dispatch_source_set_timer(t,
            dispatch_time(DISPATCH_TIME_NOW, 500ull * NSEC_PER_MSEC),
            500ull * NSEC_PER_MSEC, 100ull * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(t, ^{ PXApplyLiveParams(); });
        dispatch_resume(t);
    });
}

static void PXMagicDiag(CVPixelBufferRef pb, int w, int h, int mode) {
    static int frames = 0;
    static CFAbsoluteTime last = 0;
    // 6228: Datei-Ausloeser. In diesem Pfad wird remote.json nicht gelesen;
    // eine Marker-Datei ist der einzige Weg, ein Bild auf Zuruf zu bekommen.
    if (!g_pWantShot) {
        static CFAbsoluteTime sShotCheckT = 0; CFAbsoluteTime nowSC = CFAbsoluteTimeGetCurrent(); // 6412: Datei-Stat nur 2x/s statt pro Frame
        if (nowSC - sShotCheckT >= 0.5) {
            sShotCheckT = nowSC;
            NSString *docs0 = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            if (docs0.length) {
                NSString *flag = [docs0 stringByAppendingPathComponent:@"shotflag"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:flag]) {
                    [[NSFileManager defaultManager] removeItemAtPath:flag error:nil];
                    g_pWantShot = YES;
                }
            }
        }
    }
    PXApplyLiveParams();
    frames++;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (last <= 0) { last = now; return; }
    double dt = now - last;
    if (dt >= 1.0) {
        NSDictionary *d = @{ @"t": @([[NSDate date] timeIntervalSince1970]),
                             @"fps": @(frames / dt),
                             @"w": @(w), @"h": @(h), @"superRes": @(mode),
                             @"rcas": @([[NSUserDefaults standardUserDefaults]
                                         floatForKey:@"px.fsr1Sharpness"]),
                             @"dn": @([[NSUserDefaults standardUserDefaults]
                                       objectForKey:@"px.magicDenoise"]
                                      ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDenoise"]
                                      : 1.0),
                             // 6241: Entkoernung auf der Zielgroesse + Schwellen
                             @"dno": @([[NSUserDefaults standardUserDefaults]
                                        objectForKey:@"px.magicDenoiseOut"]
                                       ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDenoiseOut"]
                                       : 0.0),
                             @"dnlo": @([[NSUserDefaults standardUserDefaults]
                                         objectForKey:@"px.magicDnLo"]
                                        ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDnLo"]
                                        : 0.002),
                             @"dnhi": @([[NSUserDefaults standardUserDefaults]
                                         objectForKey:@"px.magicDnHi"]
                                        ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDnHi"]
                                        : 0.010),
                             @"post": @([[NSUserDefaults standardUserDefaults]
                                        objectForKey:@"px.magicPostSharp"]
                                       ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicPostSharp"]
                                       : 0.0),
                             @"sp": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.magicSharpenLevel"]),
                             @"msaa": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.magicMSAA"]),
                             @"temporal": @(g_pTemporalActive),
                             @"trc": @(g_pTemporalRc),
                             @"aa": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.edgeAA"]),
                             @"aaS": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.aaStrength"]
                                      ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.aaStrength"]
                                      : 0.0) };
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        if (docs.length && json)
            [json writeToFile:[docs stringByAppendingPathComponent:@"magic.json"] atomically:YES];
        frames = 0; last = now;
    }
    // 6234: Der Bilddump passiert jetzt im Renderer direkt auf der GPU-Textur
    // (PXFSRRenderer.render), nicht mehr hier auf dem CVPixelBuffer.
}

static void PXFSRInitQueue(void);

@interface PyluxVideoDecoder ()
@property (nonatomic, assign) VTDecompressionSessionRef session;
@property (nonatomic, assign) CMVideoFormatDescriptionRef formatDesc;
@property (nonatomic, assign) uint64_t presentationTimeStamp;
@property (nonatomic, strong) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, assign) uint64_t framesDecoded;
@property (nonatomic, assign) BOOL loggedFirstFrame;
@end

// MARK: - PXPlay image post-processing (sharpness / texture / denoise)

static CIContext *gPXFilterContext;
static dispatch_once_t gPXFilterOnce;

static CIContext *PXFilterContext(void) {
    dispatch_once(&gPXFilterOnce, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        gPXFilterContext = device ? [CIContext contextWithMTLDevice:device] : [CIContext context];
    });
    return gPXFilterContext;
}

/// Applies the three PXPlay sliders to a decoded frame. Returns a new CVPixelBuffer
/// (caller releases) or NULL when all sliders are at zero / the format is unsupported.
static CVPixelBufferRef PXCreateFilteredBuffer(CVPixelBufferRef src) {
    if (!src) return NULL;
    // Upscaling renders on its own async queue; running the synchronous Core
    // Image filters on top of it would block the decoder thread and add latency.
    if ([[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"] > 0) return NULL;

    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    BOOL isTenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);

    // HDR attachments must be present even when no filter is active.
    if (isTenBit) {
        CVBufferSetAttachment(src, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_2020,
                              kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(src, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                              kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(src, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_2020,
                              kCVAttachmentMode_ShouldPropagate);
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    double sharpness = [defaults doubleForKey:@"px.sharpness"];
    double texture = [defaults doubleForKey:@"px.texture"];
    double denoise = [defaults doubleForKey:@"px.denoise"];
    if (sharpness < 0.01 && texture < 0.01 && denoise < 0.01) return NULL;

    BOOL supported = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                      fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                      fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                      fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                      fmt == kCVPixelFormatType_32BGRA);
    if (!supported) return NULL;

    CGColorSpaceRef colorSpace = NULL;
    CFTypeRef attachment = CVBufferGetAttachment(src, kCVImageBufferCGColorSpaceKey, NULL);
    if (attachment) colorSpace = (CGColorSpaceRef)CFRetain(attachment);
    if (!colorSpace) {
        colorSpace = isTenBit ? CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ)
                              : CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }

    CIImage *image = [CIImage imageWithCVPixelBuffer:src
                                            options:@{ (id)kCIImageColorSpace: (__bridge id)colorSpace }];
    if (!image) {
        CGColorSpaceRelease(colorSpace);
        return NULL;
    }

    if (denoise >= 0.01) {
        CIFilter *filter = [CIFilter filterWithName:@"CINoiseReduction"];
        [filter setValue:@(denoise * 0.035) forKey:@"inputNoiseLevel"];
        [filter setValue:@(0.4) forKey:@"inputSharpness"];
        [filter setValue:image forKey:kCIInputImageKey];
        if (filter.outputImage) image = filter.outputImage;
    }

    if (texture >= 0.01) {
        CIFilter *unsharp = [CIFilter filterWithName:@"CIUnsharpMask"];
        [unsharp setValue:@(2.5) forKey:@"inputRadius"];
        [unsharp setValue:@(texture * 1.6) forKey:@"inputIntensity"];
        [unsharp setValue:image forKey:kCIInputImageKey];
        if (unsharp.outputImage) image = unsharp.outputImage;

    }

    if (sharpness >= 0.01) {
        CIFilter *unsharp = [CIFilter filterWithName:@"CIUnsharpMask"];
        [unsharp setValue:@(1.0) forKey:@"inputRadius"];
        [unsharp setValue:@(sharpness * 1.3) forKey:@"inputIntensity"];
        [unsharp setValue:image forKey:kCIInputImageKey];
        if (unsharp.outputImage) image = unsharp.outputImage;
    }

    CGRect outExtent = CGRectIntegral(image.extent);
    size_t width = (size_t)MAX(1.0, outExtent.size.width);
    size_t height = (size_t)MAX(1.0, outExtent.size.height);
    NSDictionary *attributes = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt)
    };
    CVPixelBufferRef destination = NULL;
    CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, fmt,
                                          (__bridge CFDictionaryRef)attributes, &destination);
    if (result != kCVReturnSuccess || !destination) {
        CGColorSpaceRelease(colorSpace);
        return NULL;
    }

    if (isTenBit) {
        CVBufferSetAttachment(destination, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_2020,
                              kCVAttachmentMode_ShouldPropagate);
    }

    [PXFilterContext() render:image
              toCVPixelBuffer:destination
                       bounds:CGRectMake(0, 0, width, height)
                   colorSpace:colorSpace];
    CVBufferPropagateAttachments(src, destination);
    CGColorSpaceRelease(colorSpace);
    return destination;
}

// 6098: live monitor. Writes a small JPEG of the decoded frame to
// Documents/live.jpg about once per second, so the PC can pull it over Wi-Fi
// (pymobiledevice3 apps pull --mobdev2-host ... Documents/live.jpg) and follow
// the picture without a cable.
static void PXWriteLiveSnapshot(CVPixelBufferRef src) {
    static CFAbsoluteTime sLast = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLast < 1.2) return;
    sLast = now;
    if (!src) return;
    CVPixelBufferRef holdSrc = (CVPixelBufferRef)CFRetain(src);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ // 6409: nicht synchron auf dem VT-Thread
        CIImage *img = [CIImage imageWithCVPixelBuffer:holdSrc];
        if (!img) { CFRelease(holdSrc); return; }
        CGFloat sw = img.extent.size.width, sh = img.extent.size.height;
        if (sw < 2 || sh < 2) { CFRelease(holdSrc); return; }
        CGFloat tw = 480.0, th = 480.0 * sh / sw;
        CIImage *small = [img imageByApplyingTransform:CGAffineTransformMakeScale(tw / sw, th / sh)];
        CIContext *ctx = [CIContext contextWithOptions:nil];
        CGImageRef cg = [ctx createCGImage:small fromRect:CGRectMake(0, 0, tw, th)];
        if (!cg) { CFRelease(holdSrc); return; }
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs.length) {
            NSString *path = [docs stringByAppendingPathComponent:@"live.jpg"];
            NSURL *url = [NSURL fileURLWithPath:path];
            CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                                         CFSTR("public.jpeg"), 1, NULL);
            if (dest) {
                CGImageDestinationAddImage(dest, cg, NULL);
                CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
        }
        CGImageRelease(cg);
        CFRelease(holdSrc);
    });
}

#pragma mark - AMD FidelityFX FSR 1.0 (EASU + RCAS) in Metal
// Port of AMD FidelityFX Super Resolution 1.0 (ffx_fsr1.h, MIT license,
// Copyright (c) 2021 Advanced Micro Devices, Inc.). PXPlay uses the same
// FSR 1.0 EASU/RCAS algorithm through libplacebo.
// The whole pass runs on the GPU; if anything fails we return NULL and the
// caller displays the untouched decoded frame (never a black screen).

static NSString *PXFSRShaderSource(void) {
    return
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "\n"
     "kernel void px_yuv_to_rgba(texture2d<float, access::sample> texY [[texture(0)]],\n"
     "                           texture2d<float, access::sample> texC [[texture(1)]],\n"
     "                           texture2d<float, access::write> outTex [[texture(2)]],\n"
     "                           constant uint2 &size [[buffer(0)]],\n"
     "                           constant int &tenBit [[buffer(1)]],\n"
     "                           constant int &use2020 [[buffer(2)]],\n"
     "                           constant int &chromaMode [[buffer(3)]],\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(size);\n"
     "    float y = texY.sample(s, uv).r;\n"
     "    float2 c;\n"
     "    if (chromaMode != 0) {\n"
     "        // 6288: luma-gefuehrtes Chroma (joint bilateral). Verhindert\n"
     "        // Farbsaume an Kanten, ohne flaechige Farbverlaeufe zu kippen.\n"
     "        float2 cpx = 1.0 / float2(texC.get_width(), texC.get_height());\n"
     "        float2 acc = float2(0.0);\n"
     "        float wacc = 0.0;\n"
     "        for (int j = -1; j <= 1; j += 2) {\n"
     "            for (int i = -1; i <= 1; i += 2) {\n"
     "                float2 off = float2((float)i * 0.25 * cpx.x, (float)j * 0.25 * cpx.y);\n"
     "                float2 cc = texC.sample(s, uv + off).rg;\n"
     "                float yy = texY.sample(s, uv + off).r;\n"
     "                float d = yy - y;\n"
     "                float w = exp(-(d * d) / 0.0015);\n"
     "                acc += cc * w;\n"
     "                wacc += w;\n"
     "            }\n"
     "        }\n"
     "        c = acc / max(wacc, 1e-4);\n"
     "    } else {\n"
     "        c = texC.sample(s, uv).rg;\n"
     "    }\n"
     "    float yy, cb, cr;\n"
     "    if (tenBit != 0) {\n"
     "        yy = (y * 1023.0 - 64.0) / 876.0;\n"
     "        cb = (c.x * 1023.0 - 512.0) / 896.0;\n"
     "        cr = (c.y * 1023.0 - 512.0) / 896.0;\n"
     "    } else {\n"
     "        yy = (y * 255.0 - 16.0) / 219.0;\n"
     "        cb = (c.x * 255.0 - 128.0) / 224.0;\n"
     "        cr = (c.y * 255.0 - 128.0) / 224.0;\n"
     "    }\n"
     "    float3 rgb;\n"
     "    if (use2020 != 0) {\n"
     "        rgb.r = yy + 1.4746 * cr;\n"
     "        rgb.g = yy - 0.1646 * cb - 0.5714 * cr;\n"
     "        rgb.b = yy + 1.8814 * cb;\n"
     "    } else {\n"
     "        rgb.r = yy + 1.5748 * cr;\n"
     "        rgb.g = yy - 0.1873 * cb - 0.4681 * cr;\n"
     "        rgb.b = yy + 1.8556 * cb;\n"
     "    }\n"
     "    outTex.write(float4(rgb, 1.0), gid); // 6321: kein vorzeitiges Clamp; Unorm-Texturen klemmen beim Schreiben selbst\n"
     "}\n"
     "\n"
     "// 6324: Temporal Anti-Shimmer (Opt-in, px.temporalAA). Bewegungsadaptiver\n"
     "// History-Blend: statische Pixel akkumulieren, bewegte nehmen 1:1 das Aktuelle.\n"
     "kernel void px_temporal_accum(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                              texture2d<float, access::sample> hist [[texture(1)]],\n"
     "                              texture2d<float, access::write> dst [[texture(2)]],\n"
     "                              constant float &strength [[buffer(0)]],\n"
     "                              constant uint2 &size [[buffer(1)]],\n"
     "                              uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float4 c = cur.read(gid);\n"
     "    float4 h = hist.read(gid);\n"
     "    float diff = max(max(abs(c.r - h.r), abs(c.g - h.g)), abs(c.b - h.b));\n"
     "    float rej = clamp(diff * 14.0, 0.0, 1.0); // 6333: schaerfere Ablehnung = weniger Geist\n"
     "    float alpha = mix(1.0 - 0.45 * strength, 1.0, rej); // 6333\n"
     "    dst.write(mix(h, c, alpha), gid);\n"
     "}\n"
     "\n"
     "// 6328: Temporal-Akkumulation mit Flow-Reprojektion (Opt-in px.flowAA).\n"
     "kernel void px_temporal_accum_flow(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                                   texture2d<float, access::sample> hist [[texture(1)]],\n"
     "                                   texture2d<float, access::sample> flw [[texture(2)]],\n"
     "                                   texture2d<float, access::write> dst [[texture(3)]],\n"
     "                                   constant float &strength [[buffer(0)]],\n"
     "                                   constant uint2 &size [[buffer(1)]],\n"
     "                                   constant uint2 &flowSize [[buffer(2)]],\n"
     "                                   uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float4 c = cur.read(gid);\n"
     "    float2 fuv = (float2(gid) + 0.5) / float2(size);\n"
     "    float2 fl = flw.sample(s, fuv).rg;\n"
     "    float2 disp = fl * (float2(size) / float2(flowSize));\n"
     "    float2 huv = (float2(gid) - disp + 0.5) / float2(size);\n"
     "    float4 h = hist.sample(s, huv);\n"
     "    float diff = max(max(abs(c.r - h.r), abs(c.g - h.g)), abs(c.b - h.b));\n"
     "    float rej = clamp(diff * 14.0, 0.0, 1.0); // 6333: schaerfere Ablehnung = weniger Geist\n"
     "    float alpha = mix(1.0 - 0.45 * strength, 1.0, rej); // 6333\n"
     "    dst.write(mix(h, c, alpha), gid);\n"
     "}\n"
     "\n"
     "// 6326: PQ <-> linear (1000 cd/m2 = 1.0). EOTF/OETF nach BT.2100.\n"
     "float px_pq_eotf(float e) {\n"
     "    float ep = pow(clamp(e, 0.0, 1.0), 1.0 / 78.84375);\n"
     "    float num = max(ep - 0.8359375, 0.0);\n"
     "    float den = 18.8515625 - 18.6875 * ep;\n"
     "    return 10.0 * pow(num / den, 1.0 / 0.1593017578125);\n"
     "}\n"
     "float px_pq_oetf(float l) {\n"
     "    float lm = pow(clamp(l, 0.0, 10.0), 0.1593017578125);\n"
     "    return pow((0.8359375 + 18.8515625 * lm) / (1.0 + 18.6875 * lm), 78.84375);\n"
     "}\n"
     "\n"
"kernel void px_yuv_to_rgba_lin(texture2d<float, access::sample> texY [[texture(0)]],\n"
     "                           texture2d<float, access::sample> texC [[texture(1)]],\n"
     "                           texture2d<float, access::write> outTex [[texture(2)]],\n"
     "                           constant uint2 &size [[buffer(0)]],\n"
     "                           constant int &tenBit [[buffer(1)]],\n"
     "                           constant int &use2020 [[buffer(2)]],\n"
     "                           constant int &chromaMode [[buffer(3)]],\n"
          "                           constant float &gain [[buffer(4)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(size);\n"
     "    float y = texY.sample(s, uv).r;\n"
     "    float2 c;\n"
     "    if (chromaMode != 0) {\n"
     "        // 6288: luma-gefuehrtes Chroma (joint bilateral). Verhindert\n"
     "        // Farbsaume an Kanten, ohne flaechige Farbverlaeufe zu kippen.\n"
     "        float2 cpx = 1.0 / float2(texC.get_width(), texC.get_height());\n"
     "        float2 acc = float2(0.0);\n"
     "        float wacc = 0.0;\n"
     "        for (int j = -1; j <= 1; j += 2) {\n"
     "            for (int i = -1; i <= 1; i += 2) {\n"
     "                float2 off = float2((float)i * 0.25 * cpx.x, (float)j * 0.25 * cpx.y);\n"
     "                float2 cc = texC.sample(s, uv + off).rg;\n"
     "                float yy = texY.sample(s, uv + off).r;\n"
     "                float d = yy - y;\n"
     "                float w = exp(-(d * d) / 0.0015);\n"
     "                acc += cc * w;\n"
     "                wacc += w;\n"
     "            }\n"
     "        }\n"
     "        c = acc / max(wacc, 1e-4);\n"
     "    } else {\n"
     "        c = texC.sample(s, uv).rg;\n"
     "    }\n"
     "    float yy, cb, cr;\n"
     "    if (tenBit != 0) {\n"
     "        yy = (y * 1023.0 - 64.0) / 876.0;\n"
     "        cb = (c.x * 1023.0 - 512.0) / 896.0;\n"
     "        cr = (c.y * 1023.0 - 512.0) / 896.0;\n"
     "    } else {\n"
     "        yy = (y * 255.0 - 16.0) / 219.0;\n"
     "        cb = (c.x * 255.0 - 128.0) / 224.0;\n"
     "        cr = (c.y * 255.0 - 128.0) / 224.0;\n"
     "    }\n"
     "    float3 rgb;\n"
     "    if (use2020 != 0) {\n"
     "        rgb.r = yy + 1.4746 * cr;\n"
     "        rgb.g = yy - 0.1646 * cb - 0.5714 * cr;\n"
     "        rgb.b = yy + 1.8814 * cb;\n"
     "    } else {\n"
     "        rgb.r = yy + 1.5748 * cr;\n"
     "        rgb.g = yy - 0.1873 * cb - 0.4681 * cr;\n"
     "        rgb.b = yy + 1.8556 * cb;\n"
     "    }\n"
     "    rgb = float3(px_pq_eotf(rgb.r), px_pq_eotf(rgb.g), px_pq_eotf(rgb.b));\n"
     "    rgb *= gain; // 6327: Exposure des Linear-Pfads (Live-Regler)\n"
     "    outTex.write(float4(rgb, 1.0), gid); // 6326: linear (PQ-EOTF, 1000 cd/m2 = 1.0)\n"
     "}\n"
"kernel void px_store_p010_lin(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dstY [[texture(1)]],\n"
     "                          texture2d<float, access::write> dstC [[texture(2)]],\n"
     "                          constant uint2 &size [[buffer(0)]],\n"
     "                          constant float &shadowLift [[buffer(1)]], // 6331\n"
     "                          constant float &paperWhite [[buffer(2)]], // 6333\n"
     "                          constant float &saturation [[buffer(3)]], // 6344\n"
     "                          constant float &tonemap [[buffer(4)]], // 6346\n"
     "                          constant float &autoFactor [[buffer(5)]], // 6354\n"
     "                          uint2 ip [[thread_position_in_grid]]) {\n"
     "    if (ip.x >= size.x || ip.y >= size.y) return;\n"
     "    float3 rgb = src.read(ip).rgb;\n"
     "    float tmMx = max(rgb.r, max(rgb.g, rgb.b)) * 1000.0; // 6350: cd/m2 post-gain\n"
     "    float tmF = 1.0 / (1.0 + tonemap * 1.1 * sqrt(max(tmMx * 0.01, 0.0))); // 6350: linear Reinhard, hue-erhaltend\n"
     "    rgb *= tmF * autoFactor; // 6350/6354\n"
     "    rgb = float3(px_pq_oetf(rgb.r), px_pq_oetf(rgb.g), px_pq_oetf(rgb.b)); // 6326: linear -> PQ\n"
     "    float lum0 = dot(rgb, float3(0.2627, 0.6780, 0.0593)); // 6332: Lift in PQ-Domaene\n"
     "    rgb += float3(shadowLift * (1.0 - smoothstep(0.0, 0.30, lum0))); // 6332: nur Tiefen\n"
     "    float pwBell = smoothstep(0.15, 0.45, lum0) * (1.0 - smoothstep(0.65, 0.90, lum0)); // 6333\n"
     "    rgb *= (1.0 - 0.25 * paperWhite * pwBell); // 6333: nur Mitten\n"
     "    float lumS = dot(rgb, float3(0.2126, 0.7152, 0.0722)); // 6344\n"
     "    rgb = mix(float3(lumS), rgb, saturation); // 6344\n"
     "    rgb = mix(rgb, float3(lumS), tonemap * 0.45 * smoothstep(0.38, 0.78, lumS)); // 6352: Hoehen entsaettigen\n"
     "    float y = 0.2627 * rgb.r + 0.6780 * rgb.g + 0.0593 * rgb.b;\n"
     // 6319: kein Dither-Rauschen mehr im 10-Bit-Store.
     "    float y10 = clamp(64.0 + 876.0 * y, 64.0, 940.0);\n"
     "    dstY.write(float4(y10 / 1023.0, 0.0, 0.0, 1.0), ip);\n"
     "    if ((ip.x & 1u) == 0u && (ip.y & 1u) == 0u) {\n"
     "        int2 mx = int2(size) - 1;\n"
     "        int2 p = int2(ip);\n"
     "        float3 a = src.read(uint2(p)).rgb;\n"
     "        float3 c = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "        float3 d = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "        float3 e = src.read(uint2(clamp(p + int2(1, 1), int2(0), mx))).rgb;\n"
     "        float3 avg = (a + c + d + e) * 0.25;\n"
     "    float tmMxA = max(avg.r, max(avg.g, avg.b)) * 1000.0; // 6350\n"
     "    float tmFA = 1.0 / (1.0 + tonemap * 1.1 * sqrt(max(tmMxA * 0.01, 0.0))); // 6350\n"
     "    avg *= tmFA * autoFactor; // 6350/6354\n"
     "    avg = float3(px_pq_oetf(avg.r), px_pq_oetf(avg.g), px_pq_oetf(avg.b)); // 6326\n"
     "        float lumA = dot(avg, float3(0.2627, 0.6780, 0.0593)); // 6332\n"
     "        avg += float3(shadowLift * (1.0 - smoothstep(0.0, 0.30, lumA))); // 6332\n"
     "        float pwBellA = smoothstep(0.15, 0.45, lumA) * (1.0 - smoothstep(0.65, 0.90, lumA)); // 6333\n"
     "        avg *= (1.0 - 0.25 * paperWhite * pwBellA); // 6333\n"
     "        float lumSA = dot(avg, float3(0.2126, 0.7152, 0.0722)); // 6344\n"
     "        avg = mix(float3(lumSA), avg, saturation); // 6344\n"
     "        avg = mix(avg, float3(lumSA), tonemap * 0.45 * smoothstep(0.38, 0.78, lumSA)); // 6352\n"
     "        float yy = 0.2627 * avg.r + 0.6780 * avg.g + 0.0593 * avg.b;\n"
     "        float cb = (avg.b - yy) / 1.8814;\n"
     "        float cr = (avg.r - yy) / 1.4746;\n"
     "        float c10b = clamp(512.0 + 896.0 * cb, 64.0, 960.0);\n"
     "        float c10r = clamp(512.0 + 896.0 * cr, 64.0, 960.0);\n"
     "        dstC.write(float4(c10b / 1023.0, c10r / 1023.0, 0.0, 1.0), uint2(ip.x / 2u, ip.y / 2u));\n"
     "    }\n"
     "}\n"
     "// 6329: Global-Motion-warpte History-Akkumulation (Opt-in px.flowAA).\n"
     "kernel void px_temporal_accum_gm(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                                   texture2d<float, access::sample> hist [[texture(1)]],\n"
     "                                   texture2d<float, access::write> dst [[texture(2)]],\n"
     "                                   constant float &strength [[buffer(0)]],\n"
     "                                   constant uint2 &size [[buffer(1)]],\n"
     "                                   constant int2 &shift [[buffer(2)]],\n"
     "                                   uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float4 c = cur.read(gid);\n"
     "    constexpr sampler sp6336(coord::normalized, filter::linear, address::clamp_to_edge); // 6336\n"
     "    float2 huv = (float2(gid) - float2(shift) + 0.5) / float2(size);\n"
     "    float4 h = hist.sample(sp6336, huv);\n"
     "    float3 mn3 = c.rgb; float3 mx3 = c.rgb;\n"
     "    for (int dy2 = -1; dy2 <= 1; dy2++) {\n"
     "        for (int dx2 = -1; dx2 <= 1; dx2++) {\n"
     "            float3 vv = cur.read((uint2)clamp(int2(gid) + int2(dx2, dy2), int2(0), int2(int(size.x) - 1, int(size.y) - 1))).rgb;\n"
     "            mn3 = min(mn3, vv); mx3 = max(mx3, vv);\n"
     "        }\n"
     "    }\n"
     "    float3 rng3 = mx3 - mn3;\n"
     "    h = float4(clamp(h.rgb, mn3 - rng3 * 0.25 - 0.005, mx3 + rng3 * 0.25 + 0.005), h.a); // 6336\n"
     "    float diff = max(max(abs(c.r - h.r), abs(c.g - h.g)), abs(c.b - h.b));\n"
     "    float lumC = dot(c.rgb, float3(0.2126, 0.7152, 0.0722)); // 6339\n"
     "    float rej = clamp(diff * 14.0, 0.0, 1.0);\n"
     "    float nightMask = 1.0 - smoothstep(0.003, 0.020, lumC); // 6339\n"
     "    rej = max(rej, clamp(diff * 60.0, 0.0, 1.0) * nightMask); // 6339\n"
     "    float alpha = mix(1.0 - 0.45 * strength, 1.0, rej); // 6333\n"
     "    dst.write(mix(h, c, alpha), gid);\n"
     "}\n"
     "\n"
     "// 6335: Kachel-Warp (bilinear zwischen Kachel-Zentren), Ablehnung wie 6333.\n"
     "kernel void px_temporal_accum_tile(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                                   texture2d<float, access::sample> hist [[texture(1)]],\n"
     "                                   texture2d<float, access::write> dst [[texture(2)]],\n"
     "                                   constant float &strength [[buffer(0)]],\n"
     "                                   constant uint2 &size [[buffer(1)]],\n"
     "                                   constant float2 *tiles [[buffer(2)]], // 8x5, Ausgabepixel\n"
     "                                   uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float4 c = cur.read(gid);\n"
     "    float2 guv = (float2(gid) + 0.5) / float2(size);\n"
     "    float2 tp = float2(guv.x * 8.0 - 0.5, guv.y * 5.0 - 0.5);\n"
     "    int2 t0 = int2(clamp(floor(tp), float2(0.0), float2(6.0, 3.0)));\n"
     "    float2 fr = clamp(tp - float2(t0), 0.0, 1.0);\n"
     "    float2 s00 = tiles[t0.y * 8 + t0.x];\n"
     "    float2 s10 = tiles[t0.y * 8 + min(t0.x + 1, 7)];\n"
     "    float2 s01 = tiles[min(t0.y + 1, 4) * 8 + t0.x];\n"
     "    float2 s11 = tiles[min(t0.y + 1, 4) * 8 + min(t0.x + 1, 7)];\n"
     "    float2 sh = mix(mix(s00, s10, fr.x), mix(s01, s11, fr.x), fr.y);\n"
     "    constexpr sampler sp6336(coord::normalized, filter::linear, address::clamp_to_edge); // 6336\n"
     "    float2 huv = (float2(gid) - sh + 0.5) / float2(size);\n"
     "    float4 h = hist.sample(sp6336, huv);\n"
     "    float3 mn3 = c.rgb; float3 mx3 = c.rgb;\n"
     "    for (int dy2 = -1; dy2 <= 1; dy2++) {\n"
     "        for (int dx2 = -1; dx2 <= 1; dx2++) {\n"
     "            float3 vv = cur.read((uint2)clamp(int2(gid) + int2(dx2, dy2), int2(0), int2(int(size.x) - 1, int(size.y) - 1))).rgb;\n"
     "            mn3 = min(mn3, vv); mx3 = max(mx3, vv);\n"
     "        }\n"
     "    }\n"
     "    float3 rng3 = mx3 - mn3;\n"
     "    h = float4(clamp(h.rgb, mn3 - rng3 * 0.25 - 0.005, mx3 + rng3 * 0.25 + 0.005), h.a); // 6336\n"
     "    float diff = max(max(abs(c.r - h.r), abs(c.g - h.g)), abs(c.b - h.b));\n"
     "    float lumC = dot(c.rgb, float3(0.2126, 0.7152, 0.0722)); // 6339\n"
     "    float rej = clamp(diff * 14.0, 0.0, 1.0);\n"
     "    float nightMask = 1.0 - smoothstep(0.003, 0.020, lumC); // 6339\n"
     "    rej = max(rej, clamp(diff * 60.0, 0.0, 1.0) * nightMask); // 6339\n"
     "    float alpha = mix(1.0 - 0.45 * strength, 1.0, rej);\n"
     "    dst.write(mix(h, c, alpha), gid);\n"
     "}\n"
     "\n"
     "// 6338: Zwischenbild bei t=0.5 aus Kachel-Vektoren (prev +0.5 / cur -0.5).\n"
     "kernel void px_interp_tile(texture2d<float, access::sample> prv [[texture(0)]],\n"
     "                           texture2d<float, access::sample> cur [[texture(1)]],\n"
     "                           texture2d<float, access::write> dst [[texture(2)]],\n"
     "                           constant uint2 &size [[buffer(0)]],\n"
     "                           constant float2 *tiles [[buffer(1)]], // 8x5, Ausgabepixel, prev->cur\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 guv = (float2(gid) + 0.5) / float2(size);\n"
     "    float2 tp = float2(guv.x * 8.0 - 0.5, guv.y * 5.0 - 0.5);\n"
     "    int2 t0 = int2(clamp(floor(tp), float2(0.0), float2(6.0, 3.0)));\n"
     "    float2 fr = clamp(tp - float2(t0), 0.0, 1.0);\n"
     "    float2 s00 = tiles[t0.y * 8 + t0.x];\n"
     "    float2 s10 = tiles[t0.y * 8 + min(t0.x + 1, 7)];\n"
     "    float2 s01 = tiles[min(t0.y + 1, 4) * 8 + t0.x];\n"
     "    float2 s11 = tiles[min(t0.y + 1, 4) * 8 + min(t0.x + 1, 7)];\n"
     "    float2 sh = mix(mix(s00, s10, fr.x), mix(s01, s11, fr.x), fr.y);\n"
     "    float2 f2 = float2(gid);\n"
     "    float3 a = prv.sample(s, (f2 - 0.5 * sh + 0.5) / float2(size)).rgb;\n"
     "    float3 b = cur.sample(s, (f2 + 0.5 * sh + 0.5) / float2(size)).rgb;\n"
     "    float diff = max(max(abs(a.r - b.r), abs(a.g - b.g)), abs(a.b - b.b));\n"
     "    float3 col = mix(a, b, 0.5);\n"
     "    col = diff > 0.30 ? b : col; // 6338: Fast-Motion-Fallback (Bridgeplay-Muster)\n"
     "    dst.write(float4(col, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6345: Dark-Channel (Viertelaufloesung) fuer Dehaze.\n"
     "kernel void px_dark_channel(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                             texture2d<float, access::write> dst [[texture(1)]],\n"
     "                             constant uint2 &dsize [[buffer(0)]],\n"
     "                             uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= dsize.x || gid.y >= dsize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(dsize);\n"
     "    float m = 1e30;\n"
     "    for (int dy = -1; dy <= 1; dy++) {\n"
     "        for (int dx = -1; dx <= 1; dx++) {\n"
     "            float3 v = src.sample(s, uv + float2((float)dx, (float)dy) / float2(dsize)).rgb;\n"
     "            m = min(m, min(v.r, min(v.g, v.b)));\n"
     "        }\n"
     "    }\n"
     "    dst.write(float4(m, 0.0, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6345: Atmosphaeren-Stichprobe (64x36 Gitter -> Shared-Buffer fuer CPU-Perzentil).\n"
     "kernel void px_atm_est(texture2d<float, access::read> src [[texture(0)]],\n"
     "                        device float4 *out [[buffer(0)]],\n"
     "                        constant uint2 &ssize [[buffer(1)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= 64 || gid.y >= 36) return;\n"
     "    uint2 p = uint2((gid.x + 0.5) * (float2(ssize) / float2(64.0, 36.0)));\n"
     "    p = min(p, ssize - 1);\n"
     "    out[gid.y * 64 + gid.x] = float4(src.read(p).rgb, 1.0);\n"
     "}\n"
     "\n"
     "// 6345: Dehaze-Rekonstruktion J=(I-A)/t+A, t aus Dunkelkanal, Himmel-Schutz.\n"
     "kernel void px_dehaze(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                      texture2d<float, access::sample> dark [[texture(1)]],\n"
     "                      texture2d<float, access::write> dst [[texture(2)]],\n"
     "                      texture2d<float, access::sample> prevSm [[texture(3)]],\n"
     "                      texture2d<float, access::write> outSm [[texture(4)]],\n"
     "                      constant uint2 &size [[buffer(0)]],\n"
     "                      constant float &strength [[buffer(1)]],\n"
     "                      constant float4 &atm [[buffer(2)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(size);\n"
     "    float3 I = cur.sample(s, uv).rgb;\n"
     "    float Draw = dark.sample(s, uv).r;\n"
     "    float Dprev = prevSm.sample(s, uv).r;\n"
     "    float D = mix(Dprev, Draw, 0.5); // 6349: zeitlich geglaettet\n"
     "    if ((gid.x & 3u) == 0 && (gid.y & 3u) == 0) { uint2 dg = gid.xy >> 2u; if (dg.x < outSm.get_width() && dg.y < outSm.get_height()) outSm.write(float4(D, 0.0, 0.0, 1.0), dg); } // 6349\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float Al = max(dot(atm.rgb, w3), 0.01);\n"
     "    float t = clamp(1.0 - 0.95 * (D / Al), 0.25, 1.0);\n"
     "    float3 J = (I - atm.rgb) / t + atm.rgb;\n"
     "    float lumI = dot(I, w3);\n"
     "    float skyProt = 1.0 - 0.7 * smoothstep(Al * 0.85, Al * 1.15, lumI);\n"
     "    float3 col = mix(I, J, strength * skyProt);\n"
     "    dst.write(float4(col, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6353: Lokaler Kontrast (mesoskalig, halo-begrenzt) fuer Textur-Koerper.\n"
     "kernel void px_localcontrast(texture2d<float, access::read> src [[texture(0)]],\n"
     "                             texture2d<float, access::write> dst [[texture(1)]],\n"
     "                             constant uint2 &size [[buffer(0)]],\n"
     "                             constant float &strength [[buffer(1)]],\n"
     "                             uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid); int2 mxp = int2(size) - 1;\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float3 c = src.read(gid).rgb;\n"
     "    float lc = dot(c, w3);\n"
     "    float acc = lc; float wsum = 1.0;\n"
     "    const int offs[4] = {6, 18, -6, -18}; // 6366: groesserer Radius\n"
     "    for (int i = 0; i < 4; i++) {\n"
     "        acc += dot(src.read((uint2)clamp(p + int2(offs[i], 0), int2(0), mxp)).rgb, w3); wsum += 1.0;\n"
     "        acc += dot(src.read((uint2)clamp(p + int2(0, offs[i]), int2(0), mxp)).rgb, w3); wsum += 1.0;\n"
     "    }\n"
     "    float blur = acc / wsum;\n"
     "    float det = lc - blur;\n"
     "    float adet = abs(det);\n"
     "    float gate = smoothstep(0.002, 0.020, adet) * (1.0 - smoothstep(0.20, 0.55, adet)); // 6366\n"
     "    float d = clamp(det * strength * gate, -0.15, 0.15); // 6366\n"
     "    dst.write(float4(clamp(c + float3(d), 0.0, 8.0), 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6356: RGB-Direkt-Store (linear -> Reinhard -> PQ -> Drawable, kein 4:2:0).\n"
     "kernel void px_direct_rgb10(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                            texture2d<float, access::write> dst [[texture(1)]],\n"
     "                            constant uint2 &dsize [[buffer(0)]],\n"
     "                            constant uint2 &vsize [[buffer(1)]],\n"
     "                            constant float4 &rect [[buffer(2)]],\n"
     "                            constant float &shadowLift [[buffer(3)]],\n"
     "                            constant float &paperWhite [[buffer(4)]],\n"
     "                            constant float &saturation [[buffer(5)]],\n"
     "                            constant float &tonemap [[buffer(6)]],\n"
     "                            constant float &autoFactor [[buffer(7)]],\n"
     "                            uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= dsize.x || gid.y >= dsize.y) return;\n"
     "    float2 vp = (float2(gid) - rect.xy) / max(rect.zw, float2(1.0));\n"
     "    if (vp.x < 0.0 || vp.y < 0.0 || vp.x > 1.0 || vp.y > 1.0) { dst.write(float4(0.0, 0.0, 0.0, 1.0), gid); return; }\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float3 rgb = src.sample(s, vp).rgb;\n"
     "    float tmMx = max(rgb.r, max(rgb.g, rgb.b)) * 1000.0;\n"
     "    float tmF = 1.0 / (1.0 + tonemap * 1.1 * sqrt(max(tmMx * 0.01, 0.0)));\n"
     "    rgb *= tmF * autoFactor;\n"
     "    rgb = float3(px_pq_oetf(rgb.r), px_pq_oetf(rgb.g), px_pq_oetf(rgb.b));\n"
     "    float lum0 = dot(rgb, float3(0.2627, 0.6780, 0.0593));\n"
     "    rgb += float3(shadowLift * (1.0 - smoothstep(0.0, 0.30, lum0)));\n"
     "    float pwBell = smoothstep(0.15, 0.45, lum0) * (1.0 - smoothstep(0.65, 0.90, lum0));\n"
     "    rgb *= (1.0 - 0.25 * paperWhite * pwBell);\n"
     "    float lumS = dot(rgb, float3(0.2126, 0.7152, 0.0722));\n"
     "    rgb = mix(float3(lumS), rgb, saturation);\n"
     "    rgb = mix(rgb, float3(lumS), tonemap * 0.45 * smoothstep(0.38, 0.78, lumS));\n"
     "    dst.write(float4(clamp(rgb, 0.0, 1.0), 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6357: Kachel->MV-Textur (RG, Ausgabepixel-Displacement) fuer Temporal-Scaler.\n"
     "kernel void px_mv_tile(texture2d<float, access::write> dst [[texture(0)]],\n"
     "                       constant uint2 &size [[buffer(0)]],\n"
     "                       constant float2 *tiles [[buffer(1)]], // 8x5, Ausgabepixel (Vorframe)\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float2 guv = (float2(gid) + 0.5) / float2(size);\n"
     "    float2 tp = float2(guv.x * 8.0 - 0.5, guv.y * 5.0 - 0.5);\n"
     "    int2 t0 = int2(clamp(floor(tp), float2(0.0), float2(6.0, 3.0)));\n"
     "    float2 fr = clamp(tp - float2(t0), 0.0, 1.0);\n"
     "    float2 s00 = tiles[t0.y * 8 + t0.x];\n"
     "    float2 s10 = tiles[t0.y * 8 + min(t0.x + 1, 7)];\n"
     "    float2 s01 = tiles[min(t0.y + 1, 4) * 8 + t0.x];\n"
     "    float2 s11 = tiles[min(t0.y + 1, 4) * 8 + min(t0.x + 1, 7)];\n"
     "    float2 sh = mix(mix(s00, s10, fr.x), mix(s01, s11, fr.x), fr.y);\n"
     "    dst.write(float4(sh.x, sh.y, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6396: Vision-Flow -> MV-Textur (Skalierung/Vorzeichen als Uniform).\n"
     "kernel void px_vision_convert(texture2d<float, access::sample> flow [[texture(0)]],\n"
     "                              texture2d<float, access::write> dst [[texture(1)]],\n"
     "                              constant uint2 &isize [[buffer(0)]],\n"
     "                              constant float &mvscale [[buffer(1)]],\n"
     "                              uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 f = flow.sample(s, uv).rg;\n"
     "    dst.write(float4(f.x * mvscale, f.y * mvscale, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6358: Dichte MV-Schaetzung (Blocksuche am Luma, grob->fein).\n"
     "kernel void px_mv_est(texture2d<float, access::sample> prev [[texture(0)]],\n"
     "                      texture2d<float, access::sample> cur [[texture(1)]],\n"
     "                      texture2d<float, access::write> dst [[texture(2)]],\n"
     "                      texture2d<float, access::sample> prevGrid [[texture(3)]],\n"
     "                      constant uint2 &isize [[buffer(0)]],\n"
     "                      constant uint2 &gsize [[buffer(1)]],\n"
     "                      constant float &usePrev [[buffer(2)]],\n"
     "                      constant float &deadzone [[buffer(3)]],\n"
     "                      constant float &errMax [[buffer(4)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= gsize.x || gid.y >= gsize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 tilePx = float2(isize) / float2(gsize);\n"
     "    float2 center = (float2(gid) + 0.5) * tilePx;\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float2 iszF = float2(isize);\n"
     "    float lc[9];\n"
     "    for (int ty = 0; ty < 3; ty++) {\n"
     "        for (int tx = 0; tx < 3; tx++) {\n"
     "            float2 off = float2(float(tx - 1) * 8.0, float(ty - 1) * 8.0);\n"
     "            lc[ty * 3 + tx] = dot(cur.sample(s, (center + off) / iszF).rgb, w3);\n"
     "        }\n"
     "    }\n"
     "    float2 pred = usePrev > 0.5 ? prevGrid.sample(s, (float2(gid) + 0.5) / float2(gsize)).rg : float2(0.0);\n"
     "    float2 best = pred;\n"
     "    float bestErr = 0.0;\n"
     "    { float e0 = 0.0;\n"
     "      for (int ty = 0; ty < 3; ty++) {\n"
     "          for (int tx = 0; tx < 3; tx++) {\n"
     "              float2 off = float2(float(tx - 1) * 8.0, float(ty - 1) * 8.0);\n"
     "              float lp = dot(prev.sample(s, (center + off - pred) / iszF).rgb, w3);\n"
     "              e0 += abs(lc[ty * 3 + tx] - lp);\n"
     "          }\n"
     "      }\n"
     "      bestErr = e0;\n"
     "    } // 6395 Center-zuerst\n"
     "    for (int dy = -16; dy <= 16; dy += 4) { // 6389: +-16\n"
     "        for (int dx = -16; dx <= 16; dx += 4) { // 6389\n"
     "            float2 disp = pred + float2(float(dx), float(dy));\n"
     "            float err = 0.0;\n"
     "            for (int ty = 0; ty < 3; ty++) {\n"
     "                for (int tx = 0; tx < 3; tx++) {\n"
     "                    float2 off = float2(float(tx - 1) * 8.0, float(ty - 1) * 8.0);\n"
     "                    float lp = dot(prev.sample(s, (center + off - disp) / iszF).rgb, w3);\n"
     "                    err += abs(lc[ty * 3 + tx] - lp);\n"
     "                }\n"
     "            }\n"
     "            if (err < bestErr) { bestErr = err; best = disp; }\n"
     "        }\n"
     "    }\n"
     "    {\n"
     "        float2 c0 = best;\n"
     "        for (int dy = -3; dy <= 3; dy++) {\n"
     "            for (int dx = -3; dx <= 3; dx++) {\n"
     "                float2 disp = c0 + float2(float(dx), float(dy));\n"
     "                float err = 0.0;\n"
     "                for (int ty = 0; ty < 3; ty++) {\n"
     "                    for (int tx = 0; tx < 3; tx++) {\n"
     "                        float2 off = float2(float(tx - 1) * 8.0, float(ty - 1) * 8.0);\n"
     "                        float lp = dot(prev.sample(s, (center + off - disp) / iszF).rgb, w3);\n"
     "                        err += abs(lc[ty * 3 + tx] - lp);\n"
     "                    }\n"
     "                }\n"
     "                if (err < bestErr) { bestErr = err; best = disp; }\n"
     "            }\n"
     "        }\n"
     "    }\n"
     "    {\n"
     "        float eC = bestErr;\n"
     "        float errs[4] = { 0.0, 0.0, 0.0, 0.0 };\n"
     "        float2 dirs[4] = { float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0) };\n"
     "        for (int k = 0; k < 4; k++) {\n"
     "            float2 disp = best + dirs[k];\n"
     "            float err = 0.0;\n"
     "            for (int ty = 0; ty < 3; ty++) {\n"
     "                for (int tx = 0; tx < 3; tx++) {\n"
     "                    float2 off = float2(float(tx - 1) * 8.0, float(ty - 1) * 8.0);\n"
     "                    float lp = dot(prev.sample(s, (center + off - disp) / iszF).rgb, w3);\n"
     "                    err += abs(lc[ty * 3 + tx] - lp);\n"
     "                }\n"
     "            }\n"
     "            errs[k] = err;\n"
     "        }\n"
     "        float denX = max(errs[0] - 2.0 * eC + errs[1], 1e-4);\n"
     "        float denY = max(errs[2] - 2.0 * eC + errs[3], 1e-4);\n"
     "        float oxs = clamp(0.5 * (errs[1] - errs[0]) / denX, -1.0, 1.0);\n"
     "        float oys = clamp(0.5 * (errs[3] - errs[2]) / denY, -1.0, 1.0);\n"
     "        best += float2(oxs, oys);\n"
     "    }\n"
     "    if (bestErr > errMax && dot(best, best) < 36.0) { best = float2(0.0); } // 6384\n"
     "    if (dot(best, best) < deadzone * deadzone) { best = float2(0.0); }\n"
     "    dst.write(float4(best.x, best.y, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6376: Zeitliche MV-Glaettung am Grid (gegen Wobbeln durch rauschende MVs).\n"
     "kernel void px_mv_blend(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                        texture2d<float, access::sample> prev [[texture(1)]],\n"
     "                        texture2d<float, access::write> dst [[texture(2)]],\n"
     "                        constant uint2 &gsize [[buffer(0)]],\n"
     "                        constant float &alpha [[buffer(1)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= gsize.x || gid.y >= gsize.y) return;\n"
     "    constexpr sampler sm(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(gsize);\n"
     "    float2 c = cur.sample(sm, uv).rg;\n"
     "    float2 p = prev.sample(sm, uv).rg;\n"
     "    dst.write(float4(mix(p, c, alpha), 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6371: Expand + Parallaxen-Tiefe in einem Pass.\n"
     "kernel void px_mv_expand_depth(texture2d<float, access::sample> grid [[texture(0)]],\n"
     "                               texture2d<float, access::write> mvOut [[texture(1)]],\n"
     "                               texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                               constant uint2 &isize [[buffer(0)]],\n"
     "                               constant float2 &gmv [[buffer(1)]],\n"
     "                               constant float &mvsign [[buffer(2)]],\n"
     "                               constant float &depthMix [[buffer(3)]],\n"
     "                               uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 v = grid.sample(s, uv).rg;\n"
     "    float2 mv = v * mvsign;\n"
     "    mvOut.write(float4(mv.x, mv.y, 0.0, 1.0), gid);\n"
     "    float rel = length(mv - gmv);\n"
     "    float d = mix(1.0, clamp(0.8 / (rel * 2.0 + 0.8), 0.0, 1.0), depthMix);\n"
     "    depthOut.write(float4(d, 0.0, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6358: MV-Raster -> volle Aufloesung (bilinear).\n"
     "kernel void px_mv_expand(texture2d<float, access::sample> grid [[texture(0)]],\n"
     "                         texture2d<float, access::write> dst [[texture(1)]],\n"
     "                         constant uint2 &isize [[buffer(0)]],\n"
     "                         constant float &mvsign [[buffer(1)]], // 6364\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 v = grid.sample(s, uv).rg;\n"
     "    dst.write(float4(v.x * mvsign, v.y * mvsign, 0.0, 1.0), gid); // 6364\n"
     "}\n"
     "\n"
     "// 6385: Debug-Overlay (Problemkarte): R=Diff, G=UI/Statisch-Detail, B=schnell.\n"
     "kernel void px_debug_overlay(texture2d<float, access::sample> img [[texture(0)]],\n"
     "                             texture2d<float, access::sample> dbg [[texture(1)]],\n"
     "                             texture2d<float, access::write> dst [[texture(2)]],\n"
     "                             constant uint2 &isize [[buffer(0)]],\n"
     "                             uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float3 c = img.sample(s, uv).rgb;\n"
     "    float4 d = dbg.sample(s, uv);\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float lc = dot(c, w3);\n"
     "    float2 px1 = float2(1.0) / float2(isize);\n"
     "    float2 px8 = float2(8.0) / float2(isize);\n"
     "    float det = 0.0;\n"
     "    det = max(det, abs(lc - dot(img.sample(s, uv + float2(px1.x, 0.0)).rgb, w3)));\n"
     "    det = max(det, abs(lc - dot(img.sample(s, uv - float2(px1.x, 0.0)).rgb, w3)));\n"
     "    det = max(det, abs(lc - dot(img.sample(s, uv + float2(0.0, px1.y)).rgb, w3)));\n"
     "    det = max(det, abs(lc - dot(img.sample(s, uv - float2(0.0, px1.y)).rgb, w3)));\n"
     "    float detN = det / (lc + 0.05);\n"
     "    float avg8 = (dot(img.sample(s, uv + float2(px8.x, 0.0)).rgb, w3) + dot(img.sample(s, uv - float2(px8.x, 0.0)).rgb, w3) + dot(img.sample(s, uv + float2(0.0, px8.y)).rgb, w3) + dot(img.sample(s, uv - float2(0.0, px8.y)).rgb, w3)) * 0.25;\n"
     "    float patch = abs(lc - avg8) / (lc + avg8 + 0.05);\n"
     "    float redSupp = 1.0 - smoothstep(0.2, 0.5, d.r) * 0.85;\n"
     "    float sDetail = clamp(1.0 - detN * 6.0, 0.0, 1.0) * smoothstep(0.02, 0.10, lc) * (1.0 - smoothstep(0.5, 0.9, lc)) * redSupp;\n"
     "    float sBlotch = clamp((patch - 0.08) * 6.0, 0.0, 1.0) * clamp(1.0 - detN * 8.0, 0.0, 1.0) * redSupp;\n"
     "    float sBlur = clamp((patch - 0.06) * 5.0, 0.0, 1.0) * clamp(1.0 - detN * 5.0, 0.0, 1.0) * redSupp;\n"
     "    float sEdge = clamp(detN * 4.0 - 0.35, 0.0, 1.0) * clamp(d.r * 1.5, 0.0, 1.0);\n"
     "    float sNoise = clamp(detN * 3.0 - 0.15, 0.0, 1.0) * (1.0 - d.b) * redSupp;\n"
     "    float sDark = clamp(1.0 - lc * 10.0, 0.0, 1.0) * clamp(detN * 5.0, 0.0, 1.0);\n"
     "    float best = d.r;\n"
     "    float3 col = float3(1.0, 0.1, 0.1);\n"
     "    if (d.g > best) { best = d.g; col = float3(0.1, 1.0, 0.25); }\n"
     "    if (d.b > best) { best = d.b; col = float3(0.2, 0.45, 1.0); }\n"
     "    if (sDetail > best) { best = sDetail; col = float3(1.0, 0.85, 0.1); }\n"
     "    if (sBlotch > best) { best = sBlotch; col = float3(1.0, 0.2, 1.0); }\n"
     "    if (sBlur > best) { best = sBlur; col = float3(1.0, 0.55, 0.1); }\n"
     "    if (sEdge > best) { best = sEdge; col = float3(1.0, 1.0, 1.0); }\n"
     "    if (sNoise > best) { best = sNoise; col = float3(0.55, 0.32, 0.1); }\n"
     "    if (sDark > best) { best = sDark; col = float3(0.15, 0.2, 0.75); }\n"
     "    // 6394: Cyan nicht angezeigt (unterdrueckte alle anderen Kategorien)\n"
     "    float a = (best < 0.25) ? 0.0 : clamp(best * 1.4, 0.0, 0.7);\n"
     "    dst.write(float4(mix(c, col, a), 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6381: Masken-Weichzeichner (3x3 Box, weiche Uebergaenge).\n"
     "kernel void px_mask_blur(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                         texture2d<float, access::write> dst [[texture(1)]],\n"
     "                         constant uint2 &isize [[buffer(0)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 px = float2(1.0) / float2(isize);\n"
     "    float acc = 0.0;\n"
     "    for (int oy = -1; oy <= 1; oy++) {\n"
     "        for (int ox = -1; ox <= 1; ox++) {\n"
     "            acc += src.sample(s, uv + float2(float(ox), float(oy)) * px).r;\n"
     "        }\n"
     "    }\n"
     "    dst.write(float4(acc / 9.0, 0.0, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6380: Reactive Mask (Reprojektions-Differenz + Statisch-Detail).\n"
     "kernel void px_reactive_mask(texture2d<float, access::sample> cur [[texture(0)]],\n"
     "                             texture2d<float, access::sample> prev [[texture(1)]],\n"
     "                             texture2d<float, access::sample> mv [[texture(2)]],\n"
     "                             texture2d<float, access::sample> prevMask [[texture(3)]],\n"
     "                             texture2d<float, access::write> dst [[texture(4)]],\n"
     "                             texture2d<float, access::write> debugDst [[texture(5)]],\n"
     "                             constant uint2 &isize [[buffer(0)]],\n"
     "                             constant float &diffGain [[buffer(1)]],\n"
     "                             constant float &uiGain [[buffer(2)]],\n"
     "                             constant float &ema [[buffer(3)]],\n"
     "                             uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float2 m = mv.sample(s, uv).rg;\n"
     "    float lc = dot(cur.sample(s, uv).rgb, w3);\n"
     "    float lp = dot(prev.sample(s, uv + m / float2(isize)).rgb, w3);\n"
     "    float relDiff = abs(lc - lp) / (lc + lp + 0.05);\n"
     "    float diffMask = clamp((relDiff - 0.18) * diffGain * 2.2, 0.0, 1.0); // 6387\n"
     "    float2 px = float2(1.0) / float2(isize);\n"
     "    float d1 = abs(lc - dot(cur.sample(s, uv + float2(px.x, 0.0)).rgb, w3));\n"
     "    float d2 = abs(lc - dot(cur.sample(s, uv - float2(px.x, 0.0)).rgb, w3));\n"
     "    float d3 = abs(lc - dot(cur.sample(s, uv + float2(0.0, px.y)).rgb, w3));\n"
     "    float d4 = abs(lc - dot(cur.sample(s, uv - float2(0.0, px.y)).rgb, w3));\n"
     "    float det = max(max(d1, d2), max(d3, d4)) / (lc + 0.05);\n"
     "    float uiMask = (length(m) < 1.5) ? clamp((det - 0.015) * 10.0, 0.0, 1.0) * uiGain : 0.0;\n"
     "    float pm = prevMask.sample(s, uv).r;\n"
     "    float mask = clamp(mix(pm, max(diffMask, uiMask), ema), 0.0, 0.9);\n"
     "    dst.write(float4(mask, 0.0, 0.0, 1.0), gid);\n"
     "    float fastM = clamp((length(m) - 16.0) / 24.0, 0.0, 1.0); // 6397\n"
     "    float flick = clamp(abs(mask - pm) * 3.0, 0.0, 1.0);\n"
     "    debugDst.write(float4(diffMask, uiMask, fastM, flick), gid);\n"
     "}\n"
     "\n"
     "// 6378: Jitter-Kopie bilinear (echte Subpixel-Verschiebung).\n"
     "kernel void px_jitter_copy_lin(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                           texture2d<float, access::write> dst [[texture(1)]],\n"
     "                           constant uint2 &isize [[buffer(0)]],\n"
     "                           constant float2 &jit [[buffer(1)]],\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) - jit + 0.5) / float2(isize);\n"
     "    dst.write(float4(src.sample(s, uv).rgb, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6358: Jitter-Kopie (Farbtextur um Halton-Offset resampled).\n"
     "kernel void px_jitter_copy(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                           texture2d<float, access::write> dst [[texture(1)]],\n"
     "                           constant uint2 &isize [[buffer(0)]],\n"
     "                           constant float2 &jit [[buffer(1)]],\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::nearest, address::clamp_to_edge); // 6366: kein Bilinear-Blur\n"
     "    float2 uv = (float2(gid) - jit + 0.5) / float2(isize);\n"
     "    dst.write(float4(src.sample(s, uv).rgb, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6358: Parallaxen-Tiefe aus MV-Feld (nah = grosse Relativbewegung).\n"
     "kernel void px_depth_para(texture2d<float, access::sample> mv [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant uint2 &isize [[buffer(0)]],\n"
     "                          constant float2 &gmv [[buffer(1)]],\n"
     "                          uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 v = mv.sample(s, uv).rg;\n"
     "    float rel = length(v - gmv);\n"
     "    float d = mix(1.0, clamp(0.8 / (rel * 2.0 + 0.8), 0.0, 1.0), 0.5); // 6361: halb-konstant\n"
     "    dst.write(float4(d, 0.0, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6361: MV-Glattung (luma-gefuehrt, Grid->Grid2).\n"
     "kernel void px_mv_smooth(texture2d<float, access::sample> gridIn [[texture(0)]],\n"
     "                         texture2d<float, access::sample> cur [[texture(1)]],\n"
     "                         texture2d<float, access::write> gridOut [[texture(2)]],\n"
     "                         constant uint2 &gsize [[buffer(0)]],\n"
     "                         constant uint2 &isize [[buffer(1)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= gsize.x || gid.y >= gsize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float2 guv = (float2(gid) + 0.5) / float2(gsize);\n"
     "    float lumC = dot(cur.sample(s, guv).rgb, w3);\n"
     "    float2 acc = gridIn.sample(s, guv).rg * 2.0;\n"
     "    float wsum = 2.0;\n"
     "    const int2 noff[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };\n"
     "    for (int i = 0; i < 4; i++) {\n"
     "        float2 nuv = guv + float2(noff[i]) / float2(gsize);\n"
     "        float lumN = dot(cur.sample(s, nuv).rgb, w3);\n"
     "        float dl = lumN - lumC;\n"
     "        float w = exp(-(dl * dl) / 0.002);\n"
     "        acc += gridIn.sample(s, nuv).rg * w;\n"
     "        wsum += w;\n"
     "    }\n"
     "    gridOut.write(float4(acc / wsum, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6367: Lucas-Kanade-Verfeinerung der MVs (3x3-Fenster, 2 Iterationen).\n"
     "kernel void px_mv_refine(texture2d<float, access::sample> prev [[texture(0)]],\n"
     "                         texture2d<float, access::sample> cur [[texture(1)]],\n"
     "                         texture2d<float, access::read> mvIn [[texture(2)]],\n"
     "                         texture2d<float, access::write> mvOut [[texture(3)]],\n"
     "                         constant uint2 &isize [[buffer(0)]],\n"
     "                         constant float &mvsign [[buffer(1)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= isize.x || gid.y >= isize.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float3 w3 = float3(0.2126, 0.7152, 0.0722);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(isize);\n"
     "    float2 d = mvIn.read(gid).rg * mvsign;\n"
     "    for (int it = 0; it < 2; it++) { // 6388: 2 Iterationen\n"
     "        float A00 = 0.0, A01 = 0.0, A11 = 0.0, bx = 0.0, by = 0.0;\n"
     "        for (int oy = -1; oy <= 1; oy++) {\n"
     "            for (int ox = -1; ox <= 1; ox++) {\n"
     "                float2 off = float2((float)ox, (float)oy);\n"
     "                float2 uvw = uv + (off - d) / float2(isize);\n"
     "                float gx = (dot(prev.sample(s, uvw + float2(1.0 / float(isize.x), 0.0)).rgb, w3) - dot(prev.sample(s, uvw - float2(1.0 / float(isize.x), 0.0)).rgb, w3)) * 0.5;\n"
     "                float gy = (dot(prev.sample(s, uvw + float2(0.0, 1.0 / float(isize.y))).rgb, w3) - dot(prev.sample(s, uvw - float2(0.0, 1.0 / float(isize.y))).rgb, w3)) * 0.5;\n"
     "                float It = dot(prev.sample(s, uvw).rgb, w3) - dot(cur.sample(s, uv + off / float2(isize)).rgb, w3);\n"
     "                A00 += gx * gx; A01 += gx * gy; A11 += gy * gy; bx += gx * It; by += gy * It;\n"
     "            }\n"
     "        }\n"
     "        float det = A00 * A11 - A01 * A01;\n"
     "        if (det < 1e-7) break;\n"
     "        float2 delta = float2(-(A11 * bx - A01 * by) / det, -(-A01 * bx + A00 * by) / det);\n"
     "        d += clamp(delta, float2(-3.0), float2(3.0)); // 6388\n"
     "    }\n"
     "    mvOut.write(float4(d.x * mvsign, d.y * mvsign, 0.0, 1.0), gid);\n"
     "}\n"
     "\n"
     "kernel void px_copy_hdr16(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant uint2 &size [[buffer(0)]],\n"
     "                          uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5f) / float2(size);\n"
     "    dst.write(float4(src.sample(s, uv).rgb, 1.0f), gid);\n"
     "}\n"
     "\n"
          "// 6401: Detail-Transfer mit Warp-Offset fuer veraltete Piper-Details.\n"
     "kernel void px_detail_transfer_warp(texture2d<float, access::sample> hdr [[texture(0)]],\n"
     "                                    texture2d<float, access::sample> ai [[texture(1)]],\n"
     "                                    texture2d<float, access::write> dst [[texture(2)]],\n"
     "                                    constant uint2 &size [[buffer(0)]],\n"
     "                                    constant float &strength [[buffer(1)]],\n"
     "                                    constant float &floorAmt [[buffer(2)]],\n"
     "                                    constant float2 &warp [[buffer(3)]],\n"
     "                                    uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5f) / float2(size);\n"
     "    float2 pt = 1.0f / float2((float)ai.get_width(), (float)ai.get_height());\n"
     "    float3 h = hdr.sample(s, uv).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float2 auv = uv + warp;\n"
     "    float al = dot(ai.sample(s, auv).rgb, w3);\n"
     "    float blur = 0.0f;\n"
     "    blur += dot(ai.sample(s, auv + float2(-pt.x, 0.0f)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, auv + float2( pt.x, 0.0f)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, auv + float2(0.0f, -pt.y)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, auv + float2(0.0f,  pt.y)).rgb, w3);\n"
     "    blur *= 0.25f;\n"
     "    float detail = (al - blur) * strength;\n"
     "    float mag = fabs(detail);\n"
     "    float kept = sign(detail) * fmax(mag - floorAmt, 0.0f);\n"
     "    dst.write(float4(clamp(h + kept, 0.0f, 8.0f), 1.0f), gid);\n"
     "}\n"
     "\n"
     "// 6297: Luma-Detail-Transfer. HDR bleibt HDR; nur die AI-Hochfrequenz\n"
     "// (Kanten/Textur) wird addiert. Keine Helligkeits-/Farbverschiebung.\n"
     "kernel void px_detail_transfer(texture2d<float, access::sample> hdr [[texture(0)]],\n"
     "                               texture2d<float, access::sample> ai [[texture(1)]],\n"
     "                               texture2d<float, access::write> dst [[texture(2)]],\n"
     "                               constant uint2 &size [[buffer(0)]],\n"
     "                               constant float &strength [[buffer(1)]],\n"
     "                               constant float &floorAmt [[buffer(2)]],\n"
     "                               uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5f) / float2(size);\n"
     "    // 6312: Hochpass mit der AI-Textur-Aufloesung (1x- und 2x-Modus).\n"
     "    float2 pt = 1.0f / float2((float)ai.get_width(), (float)ai.get_height());\n"
     "    float3 h = hdr.sample(s, uv).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float al = dot(ai.sample(s, uv).rgb, w3);\n"
     "    float blur = 0.0f;\n"
     "    blur += dot(ai.sample(s, uv + float2(-pt.x, 0.0f)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, uv + float2( pt.x, 0.0f)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, uv + float2(0.0f, -pt.y)).rgb, w3);\n"
     "    blur += dot(ai.sample(s, uv + float2(0.0f,  pt.y)).rgb, w3);\n"
     "    blur *= 0.25f;\n"
     "    float detail = (al - blur) * strength;\n"
     "    // 6315: Rauschschwelle. Detail unterhalb der Schwelle ist Modell-\n"
     "    // Rauschen (8-Bit); echtes Struktur-Detail bleibt erhalten.\n"
     "    float mag = fabs(detail);\n"
     "    float kept = sign(detail) * fmax(mag - floorAmt, 0.0f);\n"
     "    dst.write(float4(clamp(h + kept, 0.0f, 8.0f), 1.0f), gid); // 6337: HDR-safe statt 1.0-Clamp\n"
     "}\n"
     "\n"
     "inline void px_easu_set(thread float2 &dir, thread float &len, float2 pp,\n"
     "                        bool biS, bool biT, bool biU, bool biV,\n"
     "                        float lA, float lB, float lC, float lD, float lE) {\n"
     "    float w = 0.0;\n"
     "    if (biS) w = (1.0 - pp.x) * (1.0 - pp.y);\n"
     "    if (biT) w = pp.x * (1.0 - pp.y);\n"
     "    if (biU) w = (1.0 - pp.x) * pp.y;\n"
     "    if (biV) w = pp.x * pp.y;\n"
     "    float dc = lD - lC;\n"
     "    float cb = lC - lB;\n"
     "    float lenX = max(fabs(dc), fabs(cb));\n"
     "    lenX = (lenX > 0.0) ? 1.0 / lenX : 0.0;\n"
     "    float dirX = lD - lB;\n"
     "    dir.x += dirX * w;\n"
     "    lenX = saturate(fabs(dirX) * lenX);\n"
     "    lenX *= lenX;\n"
     "    len += lenX * w;\n"
     "    float ec = lE - lC;\n"
     "    float ca = lC - lA;\n"
     "    float lenY = max(fabs(ec), fabs(ca));\n"
     "    lenY = (lenY > 0.0) ? 1.0 / lenY : 0.0;\n"
     "    float dirY = lE - lA;\n"
     "    dir.y += dirY * w;\n"
     "    lenY = saturate(fabs(dirY) * lenY);\n"
     "    lenY *= lenY;\n"
     "    len += lenY * w;\n"
     "}\n"
     "\n"
     "inline void px_easu_tap(thread float3 &aC, thread float &aW,\n"
     "                        float2 off, float2 dir, float2 len, float lob, float clp, float3 c) {\n"
     "    float2 v;\n"
     "    v.x = off.x * dir.x + off.y * dir.y;\n"
     "    v.y = off.x * (-dir.y) + off.y * dir.x;\n"
     "    v *= len;\n"
     "    float d2 = v.x * v.x + v.y * v.y;\n"
     "    d2 = min(d2, clp);\n"
     "    float wB = (2.0 / 5.0) * d2 - 1.0;\n"
     "    float wA = lob * d2 - 1.0;\n"
     "    wB *= wB;\n"
     "    wA *= wA;\n"
     "    wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);\n"
     "    float w = wB * wA;\n"
     "    aC += c * w;\n"
     "    aW += w;\n"
     "}\n"
     "\n"
     "kernel void px_easu(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                    texture2d<float, access::write> dst [[texture(1)]],\n"
     "                    constant float4 &c0 [[buffer(0)]],\n"
     "                    constant float4 &c1 [[buffer(1)]],\n"
     "                    constant float4 &c2 [[buffer(2)]],\n"
     "                    constant float4 &c3 [[buffer(3)]],\n"
     "                    constant uint2 &outSize [[buffer(4)]],\n"
     "                    uint2 ip [[thread_position_in_grid]]) {\n"
     "    if (ip.x >= outSize.x || ip.y >= outSize.y) return;\n"
     "    float2 pp = float2(ip) * c0.xy + c0.zw;\n"
     "    float2 fp = floor(pp);\n"
     "    pp -= fp;\n"
     "    float2 p0 = fp * c1.xy + c1.zw;\n"
     "    float2 p1 = p0 + c2.xy;\n"
     "    float2 p2 = p0 + c2.zw;\n"
     "    float2 p3 = p0 + c3.xy;\n"
     "    constexpr sampler gs(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float4 bczzR = src.gather(gs, p0, int2(0, 0), component::x);\n"
     "    float4 bczzG = src.gather(gs, p0, int2(0, 0), component::y);\n"
     "    float4 bczzB = src.gather(gs, p0, int2(0, 0), component::z);\n"
     "    float4 ijfeR = src.gather(gs, p1, int2(0, 0), component::x);\n"
     "    float4 ijfeG = src.gather(gs, p1, int2(0, 0), component::y);\n"
     "    float4 ijfeB = src.gather(gs, p1, int2(0, 0), component::z);\n"
     "    float4 klhgR = src.gather(gs, p2, int2(0, 0), component::x);\n"
     "    float4 klhgG = src.gather(gs, p2, int2(0, 0), component::y);\n"
     "    float4 klhgB = src.gather(gs, p2, int2(0, 0), component::z);\n"
     "    float4 zzonR = src.gather(gs, p3, int2(0, 0), component::x);\n"
     "    float4 zzonG = src.gather(gs, p3, int2(0, 0), component::y);\n"
     "    float4 zzonB = src.gather(gs, p3, int2(0, 0), component::z);\n"
     "    float4 bczzL = bczzB * 0.5 + (bczzR * 0.5 + bczzG);\n"
     "    float4 ijfeL = ijfeB * 0.5 + (ijfeR * 0.5 + ijfeG);\n"
     "    float4 klhgL = klhgB * 0.5 + (klhgR * 0.5 + klhgG);\n"
     "    float4 zzonL = zzonB * 0.5 + (zzonR * 0.5 + zzonG);\n"
     "    float bL = bczzL.x, cL = bczzL.y;\n"
     "    float iL = ijfeL.x, jL = ijfeL.y, fL = ijfeL.z, eL = ijfeL.w;\n"
     "    float kL = klhgL.x, lL = klhgL.y, hL = klhgL.z, gL = klhgL.w;\n"
     "    float oL = zzonL.z, nL = zzonL.w;\n"
     "    float2 dir = float2(0.0);\n"
     "    float len = 0.0;\n"
     "    px_easu_set(dir, len, pp, true,  false, false, false, bL, eL, fL, gL, jL);\n"
     "    px_easu_set(dir, len, pp, false, true,  false, false, cL, fL, gL, hL, kL);\n"
     "    px_easu_set(dir, len, pp, false, false, true,  false, fL, iL, jL, kL, nL);\n"
     "    px_easu_set(dir, len, pp, false, false, false, true,  gL, jL, kL, lL, oL);\n"
     "    float2 dir2 = dir * dir;\n"
     "    float dirR = dir2.x + dir2.y;\n"
     "    bool zro = dirR < (1.0 / 32768.0);\n"
     "    dirR = rsqrt(max(dirR, 1e-20));\n"
     "    dirR = zro ? 1.0 : dirR;\n"
     "    dir.x = zro ? 1.0 : dir.x;\n"
     "    dir *= dirR;\n"
     "    len *= 0.5;\n"
     "    len *= len;\n"
     "    float stretch = (dir.x * dir.x + dir.y * dir.y) / max(fabs(dir.x), fabs(dir.y));\n"
     "    float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);\n"
     "    float lob = 0.5 + ((0.25 - 0.04) - 0.5) * len;\n"
     "    float clp = 1.0 / lob;\n"
     "    float3 min4 = min(min(float3(ijfeR.z, ijfeG.z, ijfeB.z), float3(klhgR.w, klhgG.w, klhgB.w)), float3(ijfeR.y, ijfeG.y, ijfeB.y));\n"
     "    min4 = min(min4, float3(klhgR.x, klhgG.x, klhgB.x));\n"
     "    float3 max4 = max(max(float3(ijfeR.z, ijfeG.z, ijfeB.z), float3(klhgR.w, klhgG.w, klhgB.w)), float3(ijfeR.y, ijfeG.y, ijfeB.y));\n"
     "    max4 = max(max4, float3(klhgR.x, klhgG.x, klhgB.x));\n"
     "    float3 aC = float3(0.0);\n"
     "    float aW = 0.0;\n"
     "    px_easu_tap(aC, aW, float2( 0.0, -1.0) - pp, dir, len2, lob, clp, float3(bczzR.x, bczzG.x, bczzB.x));\n"
     "    px_easu_tap(aC, aW, float2( 1.0, -1.0) - pp, dir, len2, lob, clp, float3(bczzR.y, bczzG.y, bczzB.y));\n"
     "    px_easu_tap(aC, aW, float2(-1.0,  1.0) - pp, dir, len2, lob, clp, float3(ijfeR.x, ijfeG.x, ijfeB.x));\n"
     "    px_easu_tap(aC, aW, float2( 0.0,  1.0) - pp, dir, len2, lob, clp, float3(ijfeR.y, ijfeG.y, ijfeB.y));\n"
     "    px_easu_tap(aC, aW, float2( 0.0,  0.0) - pp, dir, len2, lob, clp, float3(ijfeR.z, ijfeG.z, ijfeB.z));\n"
     "    px_easu_tap(aC, aW, float2(-1.0,  0.0) - pp, dir, len2, lob, clp, float3(ijfeR.w, ijfeG.w, ijfeB.w));\n"
     "    px_easu_tap(aC, aW, float2( 1.0,  1.0) - pp, dir, len2, lob, clp, float3(klhgR.x, klhgG.x, klhgB.x));\n"
     "    px_easu_tap(aC, aW, float2( 2.0,  1.0) - pp, dir, len2, lob, clp, float3(klhgR.y, klhgG.y, klhgB.y));\n"
     "    px_easu_tap(aC, aW, float2( 2.0,  0.0) - pp, dir, len2, lob, clp, float3(klhgR.z, klhgG.z, klhgB.z));\n"
     "    px_easu_tap(aC, aW, float2( 1.0,  0.0) - pp, dir, len2, lob, clp, float3(klhgR.w, klhgG.w, klhgB.w));\n"
     "    px_easu_tap(aC, aW, float2( 1.0,  2.0) - pp, dir, len2, lob, clp, float3(zzonR.z, zzonG.z, zzonB.z));\n"
     "    px_easu_tap(aC, aW, float2( 0.0,  2.0) - pp, dir, len2, lob, clp, float3(zzonR.w, zzonG.w, zzonB.w));\n"
     "    float3 pix = min(max4, max(min4, aC * (1.0 / aW)));\n"
     "    dst.write(float4(saturate(pix), 1.0), ip);\n"
     "}\n"
     "\n"
     "kernel void px_rcas(texture2d<float, access::read> src [[texture(0)]],\n"
     "                    texture2d<float, access::write> dst [[texture(1)]],\n"
     "                    constant float &sharp [[buffer(0)]],\n"
     "                    constant uint2 &size [[buffer(1)]],\n"
     "                    uint2 ip [[thread_position_in_grid]]) {\n"
     "    if (ip.x >= size.x || ip.y >= size.y) return;\n"
     "    int2 p = int2(ip);\n"
     "    int2 mx = int2(size) - 1;\n"
     "    float3 b = src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb;\n"
     "    float3 d = src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb;\n"
     "    float3 e = src.read(uint2(p)).rgb;\n"
     "    float3 f = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "    float3 h = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "    float bL = b.b * 0.5 + (b.r * 0.5 + b.g);\n"
     "    float dL = d.b * 0.5 + (d.r * 0.5 + d.g);\n"
     "    float eL = e.b * 0.5 + (e.r * 0.5 + e.g);\n"
     "    float fL = f.b * 0.5 + (f.r * 0.5 + f.g);\n"
     "    float hL = h.b * 0.5 + (h.r * 0.5 + h.g);\n"
     "    float mn4R = min(min(b.r, d.r), min(f.r, h.r));\n"
     "    float mn4G = min(min(b.g, d.g), min(f.g, h.g));\n"
     "    float mn4B = min(min(b.b, d.b), min(f.b, h.b));\n"
     "    float mx4R = max(max(b.r, d.r), max(f.r, h.r));\n"
     "    float mx4G = max(max(b.g, d.g), max(f.g, h.g));\n"
     "    float mx4B = max(max(b.b, d.b), max(f.b, h.b));\n"
     "    float hitMinR = min(mn4R, e.r) / max(4.0 * mx4R, 1e-6);\n"
     "    float hitMinG = min(mn4G, e.g) / max(4.0 * mx4G, 1e-6);\n"
     "    float hitMinB = min(mn4B, e.b) / max(4.0 * mx4B, 1e-6);\n"
     "    float dMaxR = min(4.0 * mn4R - 4.0, -1e-6);\n"
     "    float dMaxG = min(4.0 * mn4G - 4.0, -1e-6);\n"
     "    float dMaxB = min(4.0 * mn4B - 4.0, -1e-6);\n"
     "    float hitMaxR = (1.0 - max(mx4R, e.r)) / dMaxR;\n"
     "    float hitMaxG = (1.0 - max(mx4G, e.g)) / dMaxG;\n"
     "    float hitMaxB = (1.0 - max(mx4B, e.b)) / dMaxB;\n"
     "    float lobeR = max(-hitMinR, hitMaxR);\n"
     "    float lobeG = max(-hitMinG, hitMaxG);\n"
     "    float lobeB = max(-hitMinB, hitMaxB);\n"
     "    float lobe = max(-0.1875, min(max(max(lobeR, lobeG), lobeB), 0.0)) * sharp;\n"
     "    float rcpL = 1.0 / (4.0 * lobe + 1.0);\n"
     "    float3 res = (lobe * b + lobe * d + lobe * h + lobe * f + e) * rcpL;\n"
     "    dst.write(float4(saturate(res), 1.0), ip);\n"
     "}\n"
     "\n"
     "inline float px_hash(uint2 p) {\n"
     "    return fract(sin(dot(float2(p), float2(12.9898, 78.233))) * 43758.5453);\n"
     "}\n"
     "\n"
     "kernel void px_store_bgra(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant uint2 &size [[buffer(0)]],\n"
     "                          uint2 ip [[thread_position_in_grid]]) {\n"
     "    if (ip.x >= size.x || ip.y >= size.y) return;\n"
     "    float4 c = src.read(ip);\n"
     // 6319: kein synthetisches Korn mehr im Store.
     "    dst.write(float4(saturate(c.rgb), 1.0), ip);\n"
     "}\n"
     "\n"
     "kernel void px_store_p010(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dstY [[texture(1)]],\n"
     "                          texture2d<float, access::write> dstC [[texture(2)]],\n"
     "                          constant uint2 &size [[buffer(0)]],\n"
     "                          uint2 ip [[thread_position_in_grid]]) {\n"
     "    if (ip.x >= size.x || ip.y >= size.y) return;\n"
     "    float3 rgb = src.read(ip).rgb;\n"
     "    float y = 0.2627 * rgb.r + 0.6780 * rgb.g + 0.0593 * rgb.b;\n"
     // 6319: kein Dither-Rauschen mehr im 10-Bit-Store.
     "    float y10 = clamp(64.0 + 876.0 * y, 64.0, 940.0);\n"
     "    dstY.write(float4(y10 / 1023.0, 0.0, 0.0, 1.0), ip);\n"
     "    if ((ip.x & 1u) == 0u && (ip.y & 1u) == 0u) {\n"
     "        int2 mx = int2(size) - 1;\n"
     "        int2 p = int2(ip);\n"
     "        float3 a = src.read(uint2(p)).rgb;\n"
     "        float3 c = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "        float3 d = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "        float3 e = src.read(uint2(clamp(p + int2(1, 1), int2(0), mx))).rgb;\n"
     "        float3 avg = (a + c + d + e) * 0.25;\n"
     "        float yy = 0.2627 * avg.r + 0.6780 * avg.g + 0.0593 * avg.b;\n"
     "        float cb = (avg.b - yy) / 1.8814;\n"
     "        float cr = (avg.r - yy) / 1.4746;\n"
     "        float c10b = clamp(512.0 + 896.0 * cb, 64.0, 960.0);\n"
     "        float c10r = clamp(512.0 + 896.0 * cr, 64.0, 960.0);\n"
     "        dstC.write(float4(c10b / 1023.0, c10r / 1023.0, 0.0, 1.0), uint2(ip.x / 2u, ip.y / 2u));\n"
     "    }\n"
     "}\n"
     "\n"
     "kernel void px_denoise(texture2d<float, access::sample> src [[texture(0)]],\n"
     "                       texture2d<float, access::write> dst [[texture(1)]],\n"
     "                       constant uint2 &size [[buffer(0)]],\n"
     "                       constant float &amt [[buffer(1)]],\n"
     "                       constant float &dlo [[buffer(2)]],\n"
     "                       constant float &dhi [[buffer(3)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(size);\n"
     "    float2 pt = 1.0 / float2(size);\n"
     "    float3 c = src.sample(s, uv).rgb;\n"
     "    float3 t = src.sample(s, uv + float2( 0.5,  0.5) * pt).rgb\n"
     "             + src.sample(s, uv + float2(-0.5,  0.5) * pt).rgb\n"
     "             + src.sample(s, uv + float2( 0.5, -0.5) * pt).rgb\n"
     "             + src.sample(s, uv + float2(-0.5, -0.5) * pt).rgb;\n"
     "    float3 filt = t * 0.25;\n"
     "    float l = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
     "    float fl = dot(filt, float3(0.2126, 0.7152, 0.0722));\n"
     "    float flatness = 1.0 - smoothstep(dlo, dhi, abs(l - fl));\n"
     "    float outl = mix(l, fl, amt * flatness);\n"
     "    dst.write(float4(clamp(c + (outl - l), 0.0, 1.0), 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6276: bilateraler Reiniger gegen Moskito-Rauschen/Blockkanten.\n"
     "// Kanten bleiben stehen, weil nur Nachbarn mit aehnlicher Luma mischen.\n"
     "kernel void px_clean(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant uint2 &size [[buffer(0)]],\n"
     "                      constant float &strength [[buffer(1)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid);\n"
     "    int2 mx = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float lc = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
     "    float3 sum = float3(0.0);\n"
     "    float wsum = 0.0;\n"
     "    for (int dy = -1; dy <= 1; dy++) {\n"
     "        for (int dx = -1; dx <= 1; dx++) {\n"
     "            int2 q = clamp(p + int2(dx, dy), int2(0), mx);\n"
     "            float3 s = src.read(uint2(q)).rgb;\n"
     "            float ls = dot(s, float3(0.2126, 0.7152, 0.0722));\n"
     "            float d = ls - lc;\n"
     "            float w = exp(-(d * d) / 0.0018f);\n"
     "            sum += s * w;\n"
     "            wsum += w;\n"
     "        }\n"
     "    }\n"
     "    float3 o = mix(c, sum / max(wsum, 1e-4f), strength);\n"
     "    dst.write(float4(o, 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6291: AMD Contrast Adaptive Sharpening (CAS) auf 1080p. Billig,\n"
     "// kantenadaptiv, keine globalen Halos.\n"
     "kernel void px_cas(texture2d<float, access::read> src [[texture(0)]],\n"
     "                   texture2d<float, access::write> dst [[texture(1)]],\n"
     "                   constant uint2 &size [[buffer(0)]],\n"
     "                   constant float &sharp [[buffer(1)]],\n"
     "                   constant int &lumaOnly [[buffer(2)]],\n"
     "                   uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid); int2 mx = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float3 n = src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb;\n"
     "    float3 e = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "    float3 s = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "    float3 w = src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float3 outc;\n"
     "    if (lumaOnly != 0) {\n"
     "        // 6309: nur Luma schaerfen -> keine Farbsaeume an 4:2:0-Kanten.\n"
     "        float lc = dot(c, w3), ln = dot(n, w3), le = dot(e, w3);\n"
     "        float ls = dot(s, w3), lw = dot(w, w3);\n"
     "        float mn = min(min(min(ln, le), min(ls, lw)), lc);\n"
     "        float mxv = max(max(max(ln, le), max(ls, lw)), lc);\n"
     "        float amp = sqrt(saturate(min(mn, 1.0f - mxv) / max(mxv, 1e-4f)));\n"
     "        float gate = smoothstep(0.02f, 0.18f, lc) * (1.0f - smoothstep(0.72f, 0.98f, lc));\n"
     "        float wgt = -amp * (sharp * gate * 0.25f);\n"
     "        float lout = (lc + (ln + le + ls + lw) * wgt) / (1.0f + 4.0f * wgt);\n"
     "        outc = c + float3(lout - lc);\n"
     "    } else {\n"
     "        // Bewaehrter Pfad: pro Kanal (Stand 6291-6308).\n"
     "        float3 mn = min(min(min(n, e), min(s, w)), c);\n"
     "        float3 mxv = max(max(max(n, e), max(s, w)), c);\n"
     "        float3 amp = sqrt(saturate(min(mn, 1.0f - mxv) / max(mxv, 1e-4f)));\n"
     "        float lum = dot(c, w3);\n"
     "        float gate = smoothstep(0.02f, 0.18f, lum) * (1.0f - smoothstep(0.72f, 0.98f, lum));\n"
     "        float3 wgt = -amp * (sharp * gate * 0.25f);\n"
     "        outc = (c + (n + e + s + w) * wgt) / (1.0f + 4.0f * wgt);\n"
     "    }\n"
     "    dst.write(float4(clamp(outc, 0.0f, 1.0f), 1.0f), gid);\n"
     "}\n"
     "\n"
     "// 6314: Klarheit (Lokalkontrast, 5x5). Nur Luma, Amplitude begrenzt;\n"
     "// gibt dem Bild Tiefe, ohne Kanten zu uebersch?rfen oder Farbe zu kippen.\n"
     "kernel void px_clarity_metal(texture2d<float, access::read> src [[texture(0)]],\n"
     "                       texture2d<float, access::write> dst [[texture(1)]],\n"
     "                       constant uint2 &size [[buffer(0)]],\n"
     "                       constant float &amount [[buffer(1)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid); int2 mx = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float lc = dot(c, w3);\n"
     "    float sum = 0.0f;\n"
     "    for (int dy = -2; dy <= 2; dy++) {\n"
     "        for (int dx = -2; dx <= 2; dx++) {\n"
     "            float3 t = src.read(uint2(clamp(p + int2(dx, dy), int2(0), mx))).rgb;\n"
     "            sum += dot(t, w3);\n"
     "        }\n"
     "    }\n"
     "    float avg = sum * (1.0f / 25.0f);\n"
     "    // Schatten und Spitzlichter nicht anheben (Rauschen/Klipping).\n"
     "    float g = smoothstep(0.04f, 0.14f, lc) * (1.0f - smoothstep(0.82f, 0.97f, lc));\n"
     "    float delta = clamp((lc - avg) * amount * g, -0.12f, 0.12f);\n"
     "    dst.write(float4(clamp(c + float3(delta), 0.0f, 1.0f), 1.0f), gid);\n"
     "}\n"
     "\n"
"// 6290: kantenadaptives Sharpening. Flache Flaechen und Rauschen\n"
     "// bleiben unangetastet; nur echte Konturen werden nachgeschaerft.\n"
     "kernel void px_adaptive(texture2d<float, access::read> src [[texture(0)]],\n"
     "                        texture2d<float, access::write> dst [[texture(1)]],\n"
     "                        constant uint2 &size [[buffer(0)]],\n"
     "                        constant float &strength [[buffer(1)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid); int2 mx = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float3 u = src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb;\n"
     "    float3 d = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "    float3 l = src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb;\n"
     "    float3 r = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float lc = dot(c, w3);\n"
     "    float grad = fabs(dot(l, w3) - dot(r, w3)) + fabs(dot(u, w3) - dot(d, w3));\n"
     "    float gate = smoothstep(0.020f, 0.120f, grad);\n"
     "    float3 blur = (c * 4.0f + u + d + l + r) / 8.0f;\n"
     "    float3 outc = c + (c - blur) * (strength * gate);\n"
     "    dst.write(float4(clamp(outc, 0.0f, 1.0f), 1.0f), gid);\n"
     "}\n"
     "\n"
     "// 6289: leichter Deblocker an 8x8-Codec-Kanten. Nur wenn der Sprung\n"
     "// klein ist (Blockkante), echte Motivkanten bleiben unangetastet.\n"
     "kernel void px_deblock(texture2d<float, access::read> src [[texture(0)]],\n"
     "                       texture2d<float, access::write> dst [[texture(1)]],\n"
     "                       constant uint2 &size [[buffer(0)]],\n"
     "                       constant float &strength [[buffer(1)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float3 c = src.read(gid).rgb;\n"
     "    float lc = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
     "    float3 sum = c;\n"
     "    float n = 1.0;\n"
     "    int2 p = int2(gid);\n"
     "    int2 mx = int2(size) - 1;\n"
     "    if ((p.x % 8) == 0) {\n"
     "        float3 s = src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb;\n"
     "        if (fabs(dot(s, float3(0.2126, 0.7152, 0.0722)) - lc) < 0.06f) { sum += s; n += 1.0; }\n"
     "    }\n"
     "    if ((p.x % 8) == 7) {\n"
     "        float3 s = src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;\n"
     "        if (fabs(dot(s, float3(0.2126, 0.7152, 0.0722)) - lc) < 0.06f) { sum += s; n += 1.0; }\n"
     "    }\n"
     "    if ((p.y % 8) == 0) {\n"
     "        float3 s = src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb;\n"
     "        if (fabs(dot(s, float3(0.2126, 0.7152, 0.0722)) - lc) < 0.06f) { sum += s; n += 1.0; }\n"
     "    }\n"
     "    if ((p.y % 8) == 7) {\n"
     "        float3 s = src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;\n"
     "        if (fabs(dot(s, float3(0.2126, 0.7152, 0.0722)) - lc) < 0.06f) { sum += s; n += 1.0; }\n"
     "    }\n"
     "    dst.write(float4(mix(c, sum / n, strength), 1.0), gid);\n"
     "}\n"
     "\n"
     "// 6281: bewegungsadaptives temporales Denoise. Bei ruhigen Pixeln wird\n"
     "// mit dem vorherigen Frame gemittelt (Rauschen sinkt), bei Bewegung nicht.\n"
     "kernel void px_tdenoise(texture2d<float, access::read> cur [[texture(0)]],\n"
     "                        texture2d<float, access::read> hist [[texture(1)]],\n"
     "                        texture2d<float, access::write> dst [[texture(2)]],\n"
     "                        constant uint2 &size [[buffer(0)]],\n"
     "                        constant float &strength [[buffer(1)]],\n"
     "                        constant int &valid [[buffer(2)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float3 c = cur.read(gid).rgb;\n"
     "    if (valid == 0) { dst.write(float4(c, 1.0), gid); return; }\n"
     "    float3 h = hist.read(gid).rgb;\n"
     "    float lc = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
     "    float lh = dot(h, float3(0.2126, 0.7152, 0.0722));\n"
     "    float d = lc - lh;\n"
     "    float w = strength * exp(-(d * d) / 0.0015f);\n"
     "    float3 o = mix(c, h, w);\n"
     "    dst.write(float4(o, 1.0), gid);\n"
     "}\n"
     "\n"
     "kernel void px_refine(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant uint2 &size [[buffer(0)]],\n"
     "                      constant float &amount [[buffer(1)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid); int2 mxp = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float3 u = src.read(uint2(clamp(p + int2(0, -1), int2(0), mxp))).rgb;\n"
     "    float3 d = src.read(uint2(clamp(p + int2(0, 1), int2(0), mxp))).rgb;\n"
     "    float3 l = src.read(uint2(clamp(p + int2(-1, 0), int2(0), mxp))).rgb;\n"
     "    float3 r = src.read(uint2(clamp(p + int2(1, 0), int2(0), mxp))).rgb;\n"
     "    float3 w3 = float3(0.2126f, 0.7152f, 0.0722f);\n"
     "    float lc = dot(c, w3);\n"
     "    float lu = dot(u, w3), ld = dot(d, w3), ll = dot(l, w3), lr = dot(r, w3);\n"
     "    float mn = min(min(min(lc, lu), min(ld, ll)), lr);\n"
     "    float mx = max(max(max(lc, lu), max(ld, ll)), lr);\n"
     "    float range = mx - mn;\n"
     "    float hp = lc - 0.25f * (lu + ld + ll + lr);\n"
     "    float gate = smoothstep(0.0015f, 0.020f, range);\n"
     "    float lim = 0.35f * range + 0.0008f;\n"
     "    float delta = clamp(hp * (amount * gate), -lim, lim);\n"
     "    float lg = smoothstep(0.06f, 0.20f, lc) * (1.0f - smoothstep(0.80f, 0.96f, lc));\n"
     "    float3 outc = c + float3(delta * lg);\n"
     "    dst.write(float4(clamp(outc, 0.0f, 1.0f), 1.0f), gid);\n"
     "}\n"
     "\n"
     "kernel void px_edgeaa(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant uint2 &size [[buffer(0)]],\n"
     "                      constant float &strength [[buffer(1)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    int2 p = int2(gid);\n"
     "    int2 mx = int2(size) - 1;\n"
     "    float3 c = src.read(uint2(p)).rgb;\n"
     "    float lL = dot(src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb, float3(0.2126, 0.7152, 0.0722));\n"
     "    float lR = dot(src.read(uint2(clamp(p + int2( 1, 0), int2(0), mx))).rgb, float3(0.2126, 0.7152, 0.0722));\n"
     "    float lU = dot(src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb, float3(0.2126, 0.7152, 0.0722));\n"
     "    float lD = dot(src.read(uint2(clamp(p + int2(0,  1), int2(0), mx))).rgb, float3(0.2126, 0.7152, 0.0722));\n"
     "    float gx = fabs(lR - lL);\n"
     "    float gy = fabs(lD - lU);\n"
     "    float edge = max(gx, gy);\n"
     "    if (edge < 0.020 || edge > 0.22) { dst.write(float4(c, 1.0), gid); return; }\n"
     "    float3 avg;\n"
     "    if (gx > gy) {\n"
     "        avg = (src.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb + c +\n"
     "               src.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb) / 3.0;\n"
     "    } else {\n"
     "        avg = (src.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb + c +\n"
     "               src.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb) / 3.0;\n"
     "    }\n"
     "    float w = strength * smoothstep(0.020, 0.06, edge) * (1.0 - smoothstep(0.14, 0.22, edge));\n"
     "    dst.write(float4(mix(c, avg, w), 1.0), gid);\n"
     "}\n";
}

// 6283: SMAA 1x als separate Metal-Library. Ein Compile-Fehler kann den
// Hauptpfad nicht mehr zerstoeren; bei Fehler bleibt _smaaReady = NO.
static NSString *PXSMAAShaderSource(void) {
    return
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"constant float3 kLuma = float3(0.2126f, 0.7152f, 0.0722f);\n"
    @"\n"
    @"kernel void px_smaa_edges(texture2d<float, access::sample> color [[texture(0)]],\n"
    @"                          texture2d<float, access::write> edges [[texture(1)]],\n"
    @"                          constant uint2 &size [[buffer(0)]],\n"
    @"                          constant float &threshold [[buffer(1)]],\n"
    @"                          uint2 gid [[thread_position_in_grid]]) {\n"
    @"    if (gid.x >= size.x || gid.y >= size.y) return;\n"
    @"    constexpr sampler smp(coord::normalized, filter::linear, address::clamp_to_edge);\n"
    @"    float2 uv = (float2(gid) + 0.5f) / float2(size);\n"
    @"    float2 pt = 1.0f / float2(size);\n"
    @"    float L = dot(color.sample(smp, uv).rgb, kLuma);\n"
    @"    float Ll = dot(color.sample(smp, uv + float2(-pt.x, 0.0f)).rgb, kLuma);\n"
    @"    float Lt = dot(color.sample(smp, uv + float2(0.0f, -pt.y)).rgb, kLuma);\n"
    @"    float Lr = dot(color.sample(smp, uv + float2(pt.x, 0.0f)).rgb, kLuma);\n"
    @"    float Lb = dot(color.sample(smp, uv + float2(0.0f, pt.y)).rgb, kLuma);\n"
    @"    float Lll = dot(color.sample(smp, uv + float2(-2.0f * pt.x, 0.0f)).rgb, kLuma);\n"
    @"    float Ltt = dot(color.sample(smp, uv + float2(0.0f, -2.0f * pt.y)).rgb, kLuma);\n"
    @"    float4 delta;\n"
    @"    delta.x = fabs(L - Ll);\n"
    @"    delta.y = fabs(L - Lt);\n"
    @"    delta.z = fabs(L - Lr);\n"
    @"    delta.w = fabs(L - Lb);\n"
    @"    float2 edges2 = step(float2(threshold), float2(delta.x, delta.y));\n"
    @"    if (edges2.x + edges2.y < 0.5f) { edges.write(float4(0.0f), gid); return; }\n"
    @"    float maxDelta = max(max(delta.x, delta.y), max(delta.z, delta.w));\n"
    @"    float finalDelta = max(maxDelta, max(fabs(Ll - Lll), fabs(Lt - Ltt)));\n"
    @"    edges2 *= step(finalDelta, 2.0f * float2(delta.x, delta.y));\n"
    @"    edges.write(float4(edges2, 0.0f, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"static float smaa_search_len(texture2d<float, access::sample> search, sampler smp, float2 e, float offset) {\n"
    @"    float2 scale = float2(66.0f, 33.0f) * float2(0.5f, -1.0f);\n"
    @"    float2 bias = float2(66.0f, 33.0f) * float2(offset, 1.0f);\n"
    @"    scale += float2(-1.0f, 1.0f);\n"
    @"    bias += float2(0.5f, -0.5f);\n"
    @"    scale *= 1.0f / float2(64.0f, 16.0f);\n"
    @"    bias *= 1.0f / float2(64.0f, 16.0f);\n"
    @"    return search.sample(smp, scale * e + bias).r;\n"
    @"}\n"
    @"\n"
    @"static float smaa_x_left(texture2d<float, access::sample> edges, texture2d<float, access::sample> search, sampler smp, float2 tc, float end, float4 m, int maxSteps) {\n"
    @"    float2 e = float2(0.0f, 1.0f);\n"
    @"    int guard = 0;\n"
    @"    while (tc.x > end && e.g > 0.8281f && e.r < 0.5f && guard < maxSteps) { e = edges.sample(smp, tc).rg; tc = float2(-2.0f * m.x, 0.0f) + tc; guard++; }\n"
    @"    float off = 3.25f - (255.0f / 127.0f) * smaa_search_len(search, smp, e, 0.0f);\n"
    @"    return m.x * off + tc.x;\n"
    @"}\n"
    @"static float smaa_x_right(texture2d<float, access::sample> edges, texture2d<float, access::sample> search, sampler smp, float2 tc, float end, float4 m, int maxSteps) {\n"
    @"    float2 e = float2(0.0f, 1.0f);\n"
    @"    int guard = 0;\n"
    @"    while (tc.x < end && e.g > 0.8281f && e.r < 0.5f && guard < maxSteps) { e = edges.sample(smp, tc).rg; tc = float2(2.0f * m.x, 0.0f) + tc; guard++; }\n"
    @"    float off = 3.25f - (255.0f / 127.0f) * smaa_search_len(search, smp, e, 0.5f);\n"
    @"    return -m.x * off + tc.x;\n"
    @"}\n"
    @"static float smaa_y_up(texture2d<float, access::sample> edges, texture2d<float, access::sample> search, sampler smp, float2 tc, float end, float4 m, int maxSteps) {\n"
    @"    float2 e = float2(1.0f, 0.0f);\n"
    @"    int guard = 0;\n"
    @"    while (tc.y > end && e.r > 0.8281f && e.g < 0.5f && guard < maxSteps) { e = edges.sample(smp, tc).rg; tc = float2(0.0f, -2.0f * m.y) + tc; guard++; }\n"
    @"    float off = 3.25f - (255.0f / 127.0f) * smaa_search_len(search, smp, e.gr, 0.0f);\n"
    @"    return m.y * off + tc.y;\n"
    @"}\n"
    @"static float smaa_y_down(texture2d<float, access::sample> edges, texture2d<float, access::sample> search, sampler smp, float2 tc, float end, float4 m, int maxSteps) {\n"
    @"    float2 e = float2(1.0f, 0.0f);\n"
    @"    int guard = 0;\n"
    @"    while (tc.y < end && e.r > 0.8281f && e.g < 0.5f && guard < maxSteps) { e = edges.sample(smp, tc).rg; tc = float2(0.0f, 2.0f * m.y) + tc; guard++; }\n"
    @"    float off = 3.25f - (255.0f / 127.0f) * smaa_search_len(search, smp, e.gr, 0.5f);\n"
    @"    return -m.y * off + tc.y;\n"
    @"}\n"
    @"static float2 smaa_area(texture2d<float, access::sample> area, sampler smp, float2 dist, float e1, float e2) {\n"
    @"    float2 tc = 16.0f * round(4.0f * float2(e1, e2)) + dist;\n"
    @"    tc = float2(1.0f / 256.0f, 1.0f / 1024.0f) * (tc + 0.5f);\n"
    @"    return area.sample(smp, tc).rg;\n"
    @"}\n"
    @"\n"
    @"kernel void px_smaa_weights(texture2d<float, access::sample> edges [[texture(0)]],\n"
    @"                            texture2d<float, access::sample> area [[texture(1)]],\n"
    @"                            texture2d<float, access::sample> search [[texture(2)]],\n"
    @"                            texture2d<float, access::write> outW [[texture(3)]],\n"
    @"                            constant float4 &m [[buffer(0)]],\n"
    @"                            constant int &maxSteps [[buffer(1)]],\n"
    @"                            uint2 gid [[thread_position_in_grid]]) {\n"
    @"    if (gid.x >= uint(m.z) || gid.y >= uint(m.w)) return;\n"
    @"    constexpr sampler smp(coord::normalized, filter::linear, address::clamp_to_edge);\n"
    @"    float2 uv = (float2(gid) + 0.5f) / float2(m.z, m.w);\n"
    @"    float4 off0 = float4(uv.x - 0.25f * m.x, uv.y - 0.125f * m.y, uv.x + 1.25f * m.x, uv.y - 0.125f * m.y);\n"
    @"    float4 off1 = float4(uv.x - 0.125f * m.x, uv.y - 0.25f * m.y, uv.x - 0.125f * m.x, uv.y + 1.25f * m.y);\n"
    @"    float4 off2 = float4(off0.x - 16.0f * m.x, off0.z + 16.0f * m.x, off1.y - 16.0f * m.y, off1.w + 16.0f * m.y);\n"
    @"    float4 weights = float4(0.0f);\n"
    @"    float2 e = edges.sample(smp, uv).rg;\n"
    @"    if (e.g > 0.0f) {\n"
    @"        float xl = smaa_x_left(edges, search, smp, off0.xy, off2.x, m, maxSteps);\n"
    @"        float xr = smaa_x_right(edges, search, smp, off0.zw, off2.y, m, maxSteps);\n"
    @"        float2 d = abs(round(float2(m.z, m.w) * float2(xl, xr) - uv * float2(m.z, m.w)));\n"
    @"        float e1 = edges.sample(smp, float2(xl, off1.y)).r;\n"
    @"        float e2 = edges.sample(smp, float2(xr, off1.y), level(0), int2(1, 0)).r;\n"
    @"        weights.rg = smaa_area(area, smp, sqrt(d), e1, e2);\n"
    @"    }\n"
    @"    if (e.r > 0.0f) {\n"
    @"        float yu = smaa_y_up(edges, search, smp, off1.xy, off2.z, m, maxSteps);\n"
    @"        float yd = smaa_y_down(edges, search, smp, off1.zw, off2.w, m, maxSteps);\n"
    @"        float2 d = abs(round(float2(m.z, m.w) * float2(yu, yd) - uv * float2(m.z, m.w)));\n"
    @"        float e1 = edges.sample(smp, float2(off0.x, yu)).g;\n"
    @"        float e2 = edges.sample(smp, float2(off0.x, yd), level(0), int2(0, 1)).g;\n"
    @"        weights.ba = smaa_area(area, smp, sqrt(d), e1, e2);\n"
    @"    }\n"
    @"    outW.write(weights, gid);\n"
    @"}\n"
    @"\n"
    @"kernel void px_smaa_final(texture2d<float, access::sample> color [[texture(0)]],\n"
    @"                          texture2d<float, access::sample> weights [[texture(1)]],\n"
    @"                          texture2d<float, access::write> dst [[texture(2)]],\n"
    @"                          constant float4 &m [[buffer(0)]],\n"
    @"                          uint2 gid [[thread_position_in_grid]]) {\n"
    @"    if (gid.x >= uint(m.z) || gid.y >= uint(m.w)) return;\n"
    @"    constexpr sampler smp(coord::normalized, filter::linear, address::clamp_to_edge);\n"
    @"    float2 uv = (float2(gid) + 0.5f) / float2(m.z, m.w);\n"
    @"    float4 a;\n"
    @"    a.x = weights.sample(smp, uv + float2(m.x, 0.0f)).a;\n"
    @"    a.y = weights.sample(smp, uv + float2(0.0f, -m.y)).g;\n"
    @"    float2 cc = weights.sample(smp, uv).xz;\n"
    @"    a.w = cc.x; a.z = cc.y;\n"
    @"    if (dot(a, float4(1.0f)) < 1e-5f) { dst.write(color.sample(smp, uv), gid); return; }\n"
    @"    float4 bo = float4(0.0f, a.y, 0.0f, a.w);\n"
    @"    float2 bw = float2(a.y, a.w);\n"
    @"    if (max(a.x, a.z) > max(a.y, a.w)) { bo = float4(a.x, 0.0f, a.z, 0.0f); bw = float2(a.x, a.z); }\n"
    @"    bw /= dot(bw, float2(1.0f));\n"
    @"    float4 bc = bo * float4(m.x, m.y, -m.x, -m.y) + uv.xyxy;\n"
    @"    float3 outc = bw.x * color.sample(smp, bc.xy).rgb + bw.y * color.sample(smp, bc.zw).rgb;\n"
    @"    dst.write(float4(outc, 1.0f), gid);\n"
    @"}\n";
}

static id<MTLTexture> PXLoadSmaaTexture(id<MTLDevice> dev, NSString *name) {
    UIImage *img = [UIImage imageNamed:name];
    if (!img || !img.CGImage) return nil;
    size_t w = CGImageGetWidth(img.CGImage);
    size_t h = CGImageGetHeight(img.CGImage);
    if (!w || !h) return nil;
    uint8_t *data = calloc(w * h * 4, 1);
    if (!data) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(data, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(data); return nil; }
    CGContextTranslateCTM(ctx, 0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img.CGImage);
    CGContextRelease(ctx);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (tex) [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:data bytesPerRow:w * 4];
    free(data);
    return tex;
}

@interface PXFSRRenderer : NSObject
+ (instancetype)shared;
- (CVPixelBufferRef)render:(CVPixelBufferRef)src
                     width:(int)outW
                    height:(int)outH
                 sharpness:(float)sharp
             CF_RETURNS_RETAINED;
@end

@implementation PXFSRRenderer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLCommandQueue> _aiQueue;
    id<MTLTexture> _texAiUpA;
    id<MTLTexture> _texAiUpB;
    _Atomic int _aiBusy;
    _Atomic int _aiHave;
    _Atomic int _aiReadIdx;
    _Atomic int _aiWriteIdx;
    BOOL _aiFailed;
    int _aiFrame;
    id<MTLComputePipelineState> _yuvPipe;
    id<MTLComputePipelineState> _bgraPipe;
    id<MTLComputePipelineState> _p010Pipe;
    id<MTLComputePipelineState> _rcasPipe;
    id<MTLComputePipelineState> _pqInvPipe;
    id<MTLComputePipelineState> _tonemapPipe;
    id<MTLComputePipelineState> _copyHdrPipe;
    id<MTLComputePipelineState> _detailPipe;
    CVPixelBufferRef _frozen;
    void *_nisHandle;
    int _nisCfgInW, _nisCfgInH, _nisCfgOutW, _nisCfgOutH;
    float _nisCfgSharp;
    int _nisCfgHdr;
    id<MTLTexture> _texNisIn;
    id<MTLTexture> _texNisOut;
    int _nisInW, _nisInH, _nisOutW, _nisOutH;
    id<MTLComputePipelineState> _easuPipe;
    id<MTLComputePipelineState> _dnPipe;
    id<MTLComputePipelineState> _cleanPipe;
    id<MTLComputePipelineState> _casPipe;
    id<MTLComputePipelineState> _refinePipe;
    id<MTLComputePipelineState> _clarityPipe;
    id<MTLTexture> _texClarity;
    int _clarW, _clarH;
    id<MTLTexture> _texRefine;
    int _refineW, _refineH;
    id<MTLComputePipelineState> _adaptPipe;
    id<MTLComputePipelineState> _deblockPipe;
    id<MTLComputePipelineState> _tdenPipe;
    id<MTLComputePipelineState> _aaPipe;
    id<MTLFXSpatialScaler> _scaler;
    CVMetalTextureCacheRef _texCache;
    id<MTLTexture> _texYUV;
    id<MTLTexture> _texEasu;
    id<MTLTexture> _texRcas;
    id<MTLTexture> _texFinal;
    id<MTLTexture> _texPqOut;
    int _pqW, _pqH;
    id<MTLTexture> _texAiSdr;
    id<MTLTexture> _texAiUp;
    int _aiSdrW, _aiSdrH, _aiUpW, _aiUpH;
    id<MTLTexture> _texDn;
    id<MTLTexture> _texDn2;
    id<MTLTexture> _texClean;
    id<MTLTexture> _texCas;
    id<MTLTexture> _texAdapt;
    int _adaptW, _adaptH;
    id<MTLTexture> _texDeblock;
    id<MTLTexture> _texHistA;
    id<MTLTexture> _texHistB;
    int _histW, _histH;
    BOOL _histValid;
    // 6324: Temporal Anti-Shimmer (Opt-in) - History-Pingpong auf store-Groesse
    id<MTLTexture> _texTmpHist[2];
    int _tmpHistW, _tmpHistH, _tmpHistIdx;
    MTLPixelFormat _tmpHistFmt;
    BOOL _tmpReady;
    id<MTLComputePipelineState> _tmpPipe;
    id<MTLComputePipelineState> _flowPipe; // 6328 (ungenutzt, Vision verworfen)
    id<MTLComputePipelineState> _gmPipe; // 6329
    id<MTLComputePipelineState> _tilePipe; // 6335
    id<MTLComputePipelineState> _interpPipe; // 6338
    id<MTLComputePipelineState> _darkPipe, _atmPipe, _dehazePipe; // 6345
    id<MTLComputePipelineState> _lcPipe; // 6353
    id<MTLComputePipelineState> _directPipe; // 6356
    id<MTLFXTemporalScaler> _tScaler; id<MTLTexture> _texMV, _texDepthDummy; float _prevTileShifts[40][2]; int _tFrame; BOOL _tResetPending; id<MTLComputePipelineState> _mvPipe; // 6357
    id<MTLTexture> _texMVGrid, _texMVGrid2, _texJit, _texDepthFull, _texPrevIn; id<MTLTexture> _texMVGridPrev, _texMVGrid3; id<MTLTexture> _texReactiveMask; id<MTLTexture> _texReactiveMask2; id<MTLTexture> _texReactiveMaskPrev; id<MTLTexture> _texDebugMask; id<MTLTexture> _texDbgOut; MTLPixelFormat _reactiveFmt; BOOL _prevInValid; float _prevGmX, _prevGmY, _prevGmErr; id<MTLComputePipelineState> _mvEstPipe, _mvExpandPipe, _jitCopyPipe, _depthParaPipe, _mvSmoothPipe; // 6358/6361
    id<MTLTexture> _texMVRef; id<MTLComputePipelineState> _mvRefinePipe; // 6367
    id<MTLTexture> _texTempOut; BOOL _tOut1080; // 6370
    id<MTLTexture> _texSpatOut; // 6397
    CVPixelBufferRef _piperInBuf; float _piperAccX; float _piperAccY; // 6401
    double _piperLastSubmitT; // 6406
    BOOL _piperSubmitPending; // 6410: Submit erst nach Commit (kein Lesen vor GPU-Copy-Ende)
    id<MTLComputePipelineState> _mvExpDepthPipe; // 6371
    id<MTLComputePipelineState> _mvBlendPipe; // 6376
    id<MTLComputePipelineState> _jitCopyLinPipe; // 6378
    id<MTLComputePipelineState> _mvMaskPipe; // 6380
    id<MTLComputePipelineState> _maskBlurPipe; // 6381
    id<MTLComputePipelineState> _dbgOverlayPipe; // 6385
    id<MTLComputePipelineState> _detailWarpPipe; // 6401
    id<MTLComputePipelineState> _visionConvPipe; id _visionBridge; CVPixelBufferRef _visionFlowBuf; uint64_t _visionFlowDiv; // 6396fix
    BOOL _visionFresh, _visionConverted; uint64_t _visionSeenGen; // 6410: Conv/Depth nur bei frischem Flow; sonst Texturen wiederverwenden (pixelidentisch)
    BOOL _tInitDone, _tFailed; int _tResetCd; // 6360
    id<MTLTexture> _texDetail; int _detW, _detH; MTLPixelFormat _detFmt; // 6337
    id<MTLTexture> _texLC; int _lcW, _lcH; MTLPixelFormat _lcFmt; // 6353
    id<MTLTexture> _texDark, _texDehaze; int _darkW, _darkH; id<MTLBuffer> _atmBuf; float _atmEst[4]; long long _dehazeTick; // 6345
    float _autoFactor; long long _autoTick; // 6354
    id<MTLTexture> _texDarkSm[2]; int _darkSmIdx; // 6349
    id<MTLTexture> _texPrevFinal, _texInterpMid; BOOL _prevFinalOK; CVPixelBufferRef _outMidPool[3]; int _midRot; int _midW, _midH; BOOL _midTen; // 6338, 6342: Rotation
    CVPixelBufferRef _prevSrcPB; // 6328: Vorframe fuer Vision-Flow
    CVMetalTextureCacheRef _flowTexCache; // 6328
    CIContext *_flowCtx; // 6328: Skalierung der Flow-Eingaben
    CVMetalTextureRef _flowTexHold; // 6328: haelt Flow-Textur bis zum naechsten Frame
    CVPixelBufferRef _flowPbA, _flowPbB; // 6330: gepoolte Skalierungs-Puffer
    int _flowPbW, _flowPbH; // 6330
    double _flowMsEma; // 6328
    id<MTLComputePipelineState> _yuvLinPipe; // 6326
    id<MTLComputePipelineState> _p010LinPipe; // 6326
    BOOL _useLinYuv; // 6326: linearer Farbpfad aktiv (Format+Scaler+Pipes ok)
    // 6241: Entkoernung auf der fertigen Zielgroesse (nach der Skalierung)
    id<MTLTexture> _texDnOut;
    id<MTLTexture> _texDnOut2;
    id<MTLTexture> _texAA;
    int _aaW, _aaH;
    int _dnOutW, _dnOutH;
    id<MTLTexture> _texMagView;
    int _magViewW;
    int _magViewH;
    // 6251: Nachschaerfung auf der Anzeige-Zielgroesse (nach dem Downscale).
    id<MTLTexture> _texPost;
    int _postW;
    int _postH;
    // 6261: Platzhalter-Ressourcen fuer den temporalen Pfad (Phase 2a).
    id<MTLTexture> _mvTex;
    id<MTLTexture> _depthTex;
    int _tempW;
    int _tempH;
    MTLPixelFormat _intermediateFormat;
    BOOL _srcTenBit;
    int _texW, _texH, _outW, _outH;
    CVPixelBufferPoolRef _pool;
    int _poolW, _poolH;
    OSType _poolFmt;
    BOOL _ready;
    BOOL _loggedError;
    BOOL _smaaReady;
    id<MTLComputePipelineState> _smaaEdgePipe;
    id<MTLComputePipelineState> _smaaWeightPipe;
    id<MTLComputePipelineState> _smaaFinalPipe;
    id<MTLTexture> _texSmaaEdges;
    id<MTLTexture> _texSmaaWeights;
    id<MTLTexture> _texSmaaOut;
    id<MTLTexture> _texSmaaArea;
    id<MTLTexture> _texSmaaSearch;
    int _smaaW, _smaaH;
    id<MTLTexture> _texSmaaPreEdges;
    id<MTLTexture> _texSmaaPreWeights;
    id<MTLTexture> _texSmaaPreOut;
    int _smaaPreW, _smaaPreH;
#ifdef PX_HAVE_MAGICSR
    void *_magicHandle;
    int _magicSrcW, _magicSrcH, _magicOutW, _magicOutH;
    int _magicMode;
    unsigned _magicSharpen;
    unsigned _magicMSAA;
    BOOL _magicTemporal;
    unsigned _magicTemporalFrames;
#endif
}

+ (instancetype)shared {
    static PXFSRRenderer *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[PXFSRRenderer alloc] init]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _device = MTLCreateSystemDefaultDevice();
    if (!_device) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[FSR] No Metal device");
        return self;
    }
    _queue = [_device newCommandQueue];
    _aiQueue = [_device newCommandQueue];
    atomic_init(&_aiBusy, 0);
    atomic_init(&_aiHave, 0);
    atomic_init(&_aiReadIdx, 0);
    atomic_init(&_aiWriteIdx, 0);
    NSError *err = nil;
    id<MTLLibrary> lib = [_device newLibraryWithSource:PXFSRShaderSource() options:nil error:&err];
    if (!lib) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[FSR] Shader compile failed: %{public}@", err.localizedDescription);
        return self;
    }
    _yuvPipe = [self pipeline:lib name:@"px_yuv_to_rgba"];
    _bgraPipe = [self pipeline:lib name:@"px_store_bgra"];
    _p010Pipe = [self pipeline:lib name:@"px_store_p010"];
    _rcasPipe = [self pipeline:lib name:@"px_rcas"];
    _copyHdrPipe = [self pipeline:lib name:@"px_copy_hdr16"];
    _tmpPipe = [self pipeline:lib name:@"px_temporal_accum"]; // 6324 (nur mit px.temporalAA genutzt)
    _flowPipe = [self pipeline:lib name:@"px_temporal_accum_flow"]; // 6328
    _gmPipe = [self pipeline:lib name:@"px_temporal_accum_gm"]; // 6329
    _tilePipe = [self pipeline:lib name:@"px_temporal_accum_tile"]; // 6335
    _interpPipe = [self pipeline:lib name:@"px_interp_tile"]; // 6338
    _darkPipe = [self pipeline:lib name:@"px_dark_channel"]; // 6345
    _atmPipe = [self pipeline:lib name:@"px_atm_est"]; // 6345
    _dehazePipe = [self pipeline:lib name:@"px_dehaze"]; // 6345
    _lcPipe = [self pipeline:lib name:@"px_localcontrast"]; // 6353
    _directPipe = [self pipeline:lib name:@"px_direct_rgb10"]; // 6356
    _mvPipe = [self pipeline:lib name:@"px_mv_tile"]; // 6357
    _mvEstPipe = [self pipeline:lib name:@"px_mv_est"]; // 6358
    _mvExpandPipe = [self pipeline:lib name:@"px_mv_expand"]; // 6358
    _jitCopyPipe = [self pipeline:lib name:@"px_jitter_copy"]; // 6358
    _jitCopyLinPipe = [self pipeline:lib name:@"px_jitter_copy_lin"]; // 6378
    _mvMaskPipe = [self pipeline:lib name:@"px_reactive_mask"]; // 6380
    _maskBlurPipe = [self pipeline:lib name:@"px_mask_blur"]; // 6381
    _dbgOverlayPipe = [self pipeline:lib name:@"px_debug_overlay"]; // 6385
    _visionConvPipe = [self pipeline:lib name:@"px_vision_convert"]; // 6396
    _depthParaPipe = [self pipeline:lib name:@"px_depth_para"]; // 6358
    _mvSmoothPipe = [self pipeline:lib name:@"px_mv_smooth"]; // 6361
    _mvRefinePipe = [self pipeline:lib name:@"px_mv_refine"]; // 6367
    _mvExpDepthPipe = [self pipeline:lib name:@"px_mv_expand_depth"]; // 6371
    _mvBlendPipe = [self pipeline:lib name:@"px_mv_blend"]; // 6376
    _yuvLinPipe = [self pipeline:lib name:@"px_yuv_to_rgba_lin"]; // 6326
    _p010LinPipe = [self pipeline:lib name:@"px_store_p010_lin"]; // 6326
    _detailPipe = [self pipeline:lib name:@"px_detail_transfer"];
    _detailWarpPipe = [self pipeline:lib name:@"px_detail_transfer_warp"]; // 6401
    _easuPipe = [self pipeline:lib name:@"px_easu"];
    _dnPipe = [self pipeline:lib name:@"px_denoise"];
    _cleanPipe = [self pipeline:lib name:@"px_clean"];
    _casPipe = [self pipeline:lib name:@"px_cas"];
    _refinePipe = [self pipeline:lib name:@"px_refine"];
    _clarityPipe = [self pipeline:lib name:@"px_clarity_metal"];
    _adaptPipe = [self pipeline:lib name:@"px_adaptive"];
    _deblockPipe = [self pipeline:lib name:@"px_deblock"];
    _tdenPipe = [self pipeline:lib name:@"px_tdenoise"];
    _aaPipe = [self pipeline:lib name:@"px_edgeaa"];
    if (!_yuvPipe || !_bgraPipe || !_p010Pipe || !_rcasPipe || !_dnPipe) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Upscale] Pipeline creation failed");
        return self;
    }
    // SMAA in eigener Library: Fehler hier deaktivieren nur SMAA.
    _smaaReady = NO;
    NSError *smaaErr = nil;
    id<MTLLibrary> smaaLib = [_device newLibraryWithSource:PXSMAAShaderSource() options:nil error:&smaaErr];
    if (smaaLib) {
        _smaaEdgePipe = [self pipeline:smaaLib name:@"px_smaa_edges"];
        _smaaWeightPipe = [self pipeline:smaaLib name:@"px_smaa_weights"];
        _smaaFinalPipe = [self pipeline:smaaLib name:@"px_smaa_final"];
        _texSmaaArea = PXLoadSmaaTexture(_device, @"smaa-area");
        _texSmaaSearch = PXLoadSmaaTexture(_device, @"smaa-search");
        _smaaReady = (_smaaEdgePipe && _smaaWeightPipe && _smaaFinalPipe &&
                      _texSmaaArea && _texSmaaSearch);
        os_log(g_vdec_log, "[Upscale] SMAA ready=%d area=%dx%d search=%dx%d",
               _smaaReady, (int)_texSmaaArea.width, (int)_texSmaaArea.height,
               (int)_texSmaaSearch.width, (int)_texSmaaSearch.height);
    } else {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Upscale] SMAA compile failed: %{public}@",
                         smaaErr.localizedDescription);
    }
    CVReturn cvr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_texCache);
    if (cvr != kCVReturnSuccess) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[FSR] Texture cache failed %d", (int)cvr);
        return self;
    }
    _ready = YES;
    os_log(g_vdec_log, "[Upscale] MetalFX spatial scaler ready on %{public}@", _device.name);
    return self;
}

- (id<MTLComputePipelineState>)pipeline:(id<MTLLibrary>)lib name:(NSString *)name {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) return nil;
    NSError *err = nil;
    id<MTLComputePipelineState> p = [_device newComputePipelineStateWithFunction:fn error:&err];
    if (!p) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[FSR] %{public}@ pipeline: %{public}@", name, err.localizedDescription);
    }
    return p;
}

- (void)dealloc {
    if (_texCache) CVMetalTextureCacheFlush(_texCache, 0);
    if (_pool) CVPixelBufferPoolRelease(_pool);
#ifdef PX_HAVE_MAGICSR
    if (_magicHandle) {
        mc_nscaler_disable(_magicHandle);
        _magicHandle = NULL;
    }
#endif
}

- (void)resetTextures {
    _texYUV = nil;
    _texDn = nil;
    _texDn2 = nil;
    _texClean = nil;
    _texCas = nil;
    _texDeblock = nil;
    _texHistA = nil;
    _texHistB = nil;
    _histValid = NO;
    _texTmpHist[0] = nil; _texTmpHist[1] = nil; _tmpHistW = 0; _tmpHistH = 0; _tmpHistIdx = 0; _tmpReady = NO; // 6324
    if (_prevSrcPB) { CFRelease(_prevSrcPB); _prevSrcPB = NULL; } if (_flowTexCache) { CFRelease(_flowTexCache); _flowTexCache = NULL; } if (_flowTexHold) { CFRelease(_flowTexHold); _flowTexHold = NULL; } // 6328
    if (_flowPbA) { CFRelease(_flowPbA); _flowPbA = NULL; } if (_flowPbB) { CFRelease(_flowPbB); _flowPbB = NULL; } _flowPbW = 0; _flowPbH = 0; // 6330
    _useLinYuv = NO; // 6326
    _texRcas = nil;
    _texFinal = nil;
    _texPqOut = nil;
    if (_frozen) { CVPixelBufferRelease(_frozen); _frozen = NULL; }
    _texClarity = nil;
    _texSmaaPreEdges = nil;
    _texSmaaPreWeights = nil;
    _texSmaaPreOut = nil;
    _texRefine = nil;
    _texNisIn = nil;
    _texNisOut = nil;
    if (_nisHandle) { px_nis_destroy(_nisHandle); _nisHandle = NULL; }
    _texAiSdr = nil;
    _texAiUp = nil;
    _texAiUpA = nil;
    _texAiUpB = nil;
    atomic_store(&_aiHave, 0);
    atomic_store(&_aiBusy, 0);
    _texMagView = nil;
    _magViewW = _magViewH = 0;
    _texPost = nil;
    _postW = _postH = 0;
    _texAA = nil;
    _aaW = _aaH = 0;
    _mvTex = nil;
    _depthTex = nil;
    _tempW = _tempH = 0;
    _scaler = nil;
    _texW = _texH = _outW = _outH = 0;
#ifdef PX_HAVE_MAGICSR
    if (_magicHandle) {
        mc_nscaler_disable(_magicHandle);
        _magicHandle = NULL;
    }
    _magicSrcW = _magicSrcH = _magicOutW = _magicOutH = 0;
    _magicMode = 0;
    _magicSharpen = 0;
    _magicMSAA = 0;
    _magicTemporal = NO;
    _magicTemporalFrames = 0;
#endif
}

#ifdef PX_HAVE_MAGICSR
// MagicSR (MagicCode) spatial AI upscaling: the PXPlay custom-shader slot
// cannot express a neural model, so this is the optional experimental
// Metal upscaler. The caller owns the RGBA8 textures; the model file is
// loaded from the app bundle.
- (BOOL)ensureMagicSR:(int)sw srcH:(int)sh outW:(int)ow outH:(int)oh mode:(int)mode temporal:(BOOL)temporal {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    unsigned sharpen = (unsigned)MAX(0, MIN(5, (int)[ud integerForKey:@"px.magicSharpenLevel"]));
    unsigned msaa = [ud integerForKey:@"px.magicMSAA"] != 0 ? 1u : 0u;
    if (_magicHandle && _magicSrcW == sw && _magicSrcH == sh &&
        _magicOutW == ow && _magicOutH == oh && _magicMode == mode &&
        _magicSharpen == sharpen && _magicMSAA == msaa && _magicTemporal == temporal) {
        return YES;
    }
    if (_magicHandle) {
        mc_nscaler_disable(_magicHandle);
        _magicHandle = NULL;
    }
    NSString *model = [[NSBundle mainBundle] pathForResource:@"magic_sr_gpu_params" ofType:@"bin"];
    if (!model) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Upscale] MagicSR model missing from bundle");
        return NO;
    }
    ctrl_param_t ctrl;
    memset(&ctrl, 0, sizeof(ctrl));
    ctrl.input_type = INPUT_TEXTURE_RGB8Unorm;
    strncpy(ctrl.model_path, model.fileSystemRepresentation, sizeof(ctrl.model_path) - 1);
    ctrl.scaler_factor = (float)ow / (float)sw;
    if (temporal) {
        // Forschungsoption: temporaler MagicSR-Pfad. Braucht Motion Vectors +
        // Depth; der erste Prototyp uebergibt Null-Ressourcen und faellt bei
        // Ablehnung automatisch auf den spatialen Pfad zurueck.
        ctrl.alg_mode = (mode == 4) ? SR_BALANCED_MODE_FOR_GRAPHIC : SR_SPEED_MODE_FOR_GRAPHIC;
    } else {
        ctrl.alg_mode = (mode == 4) ? SR_BALANCED_MODE_FOR_IMAGE : SR_SPEED_MODE_FOR_IMAGE;
    }
    ctrl.backend = MAGIC_BACKEND_METAL;
    ctrl.log_level = MAGIC_LOG_ERROR;
    // 6252: vendor-eigene Qualitaetsstufen. spatial_sharpen_level 0..5 ist
    // eine RCAS/LUT-Stufe INNERHALB des Modells (besser als eine Schaerfung
    // nach dem Upscale). enable_msaa schaltet EASU2x + Lanczos3HV davor,
    // also echtes Supersampling fuer Anti-Aliasing.
    ctrl.spatial_sharpen_level = sharpen;
    ctrl.enable_msaa = msaa;
    ctrl.gpu_context.device = (__bridge void *)_device;
    ctrl.width = (unsigned)sw;
    ctrl.height = (unsigned)sh;
    int rc = mc_nscaler_control(&_magicHandle, MC_NSCALER_CMD_SET_PARAM, &ctrl, NULL);
    if ((rc != 0 || !_magicHandle) && (sharpen != 0 || msaa != 0)) {
        // 6253: Kein schwarzes Bild, falls das Modell eine Stufe nicht kennt.
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                         "[Upscale] MagicSR reject sharpen=%u msaa=%u (rc=%d) - Fallback ohne",
                         sharpen, msaa, rc);
        if (_magicHandle) { mc_nscaler_disable(_magicHandle); _magicHandle = NULL; }
        sharpen = 0; msaa = 0;
        ctrl.spatial_sharpen_level = 0;
        ctrl.enable_msaa = 0;
        rc = mc_nscaler_control(&_magicHandle, MC_NSCALER_CMD_SET_PARAM, &ctrl, NULL);
    }
    if (rc != 0 || !_magicHandle) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                         "[Upscale] MagicSR init failed rc=%d (%s)", rc, mc_nscaler_version());
        _magicHandle = NULL;
        return NO;
    }
    _magicSrcW = sw; _magicSrcH = sh;
    _magicOutW = ow; _magicOutH = oh;
    _magicMode = mode;
    _magicSharpen = sharpen;
    _magicMSAA = msaa;
    _magicTemporal = temporal;
    os_log(g_vdec_log, "[Upscale] MagicSR ready %dx%d -> %dx%d (%s, sharpen %u, msaa %u)",
           sw, sh, ow, oh, (mode == 4) ? "balanced" : "speed", sharpen, msaa);
    return YES;
}
#endif

- (void)ensureTexturesSrcW:(int)sw srcH:(int)sh outW:(int)ow outH:(int)oh tenBit:(BOOL)tenBit {
    int superRes = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];
    NSNumber *hdrAutoNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.hdrAuto"];
    BOOL hdrAuto = hdrAutoNum ? [hdrAutoNum boolValue] : YES;
    // Tone-Mapping entfernt: MagicSR laeuft nur auf echten 8-Bit-SDR-Quellen.
    BOOL magic = (superRes == 3 || superRes == 4) && !tenBit;
    if (magic) tenBit = NO; // MagicSR image path is RGBA8/LDR
    // 6321: optionales Float-Zwischenformat (px.floatMid, Standard AUS). Die
    // Sonden-Abfrage laeuft einmalig und merkt sich das Ergebnis in Defaults.
    NSUserDefaults *udF = [NSUserDefaults standardUserDefaults];
    if (tenBit && !magic && [udF boolForKey:@"px.floatMid"]
        && [udF objectForKey:@"px.floatMidOK"] == nil && @available(iOS 16.0, *)) {
        MTLFXSpatialScalerDescriptor *probe = [[MTLFXSpatialScalerDescriptor alloc] init];
        probe.inputWidth = sw; probe.inputHeight = sh;
        probe.outputWidth = ow; probe.outputHeight = oh;
        probe.colorTextureFormat = MTLPixelFormatRGBA16Float;
        probe.outputTextureFormat = MTLPixelFormatRGBA16Float;
        probe.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeLinear;
        id<MTLFXSpatialScaler> probeScaler = [probe newSpatialScalerWithDevice:_device];
        [udF setBool:(probeScaler != nil) forKey:@"px.floatMidOK"];
    }
    BOOL wantFloat = tenBit && !magic && [udF boolForKey:@"px.floatMid"]
                     && [udF boolForKey:@"px.floatMidOK"];
    // 6326: HDR-Linear-Sonde (Scaler muss RGBA16F im HDR-Modus erstellen koennen)
    BOOL hdrLinWanted = tenBit && !magic && [udF boolForKey:@"px.hdrLinear"];
    if (hdrLinWanted && [udF objectForKey:@"px.hdrLinearOK"] == nil && @available(iOS 16.0, *)) {
        MTLFXSpatialScalerDescriptor *probeL = [[MTLFXSpatialScalerDescriptor alloc] init];
        probeL.inputWidth = sw; probeL.inputHeight = sh;
        probeL.outputWidth = ow; probeL.outputHeight = oh;
        probeL.colorTextureFormat = MTLPixelFormatRGBA16Float;
        probeL.outputTextureFormat = MTLPixelFormatRGBA16Float;
        probeL.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;
        id<MTLFXSpatialScaler> probeLin = [probeL newSpatialScalerWithDevice:_device];
        [udF setBool:(probeLin != nil) forKey:@"px.hdrLinearOK"];
    }
    BOOL wantLin = hdrLinWanted && [udF boolForKey:@"px.hdrLinearOK"] && _yuvLinPipe && _p010LinPipe;
    BOOL fmtFallback = [udF boolForKey:@"px.mfxFmtFallback"];
    MTLPixelFormat want = magic ? MTLPixelFormatRGBA8Unorm
                                : ((wantFloat || wantLin) ? MTLPixelFormatRGBA16Float
                                             : (fmtFallback ? MTLPixelFormatBGRA8Unorm
                                                            : (tenBit ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm)));
    if (_srcTenBit != tenBit || _intermediateFormat != want) {
        _srcTenBit = tenBit;
        [self resetTextures];
        // PXPlay uses 10-bit through the MetalFX path; BGR10A2 keeps the HDR
        // precision instead of quantising PQ to 8 bit. MagicSR needs RGBA8.
        _intermediateFormat = want;
    }
    if (_intermediateFormat == 0) {
        _intermediateFormat = want;
    }
    _useLinYuv = wantLin && (_intermediateFormat == MTLPixelFormatRGBA16Float); // 6326
    if (!_texYUV || _texW != sw || _texH != sh) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                                                      width:sw height:sh mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = MTLStorageModePrivate;
        _texYUV = [_device newTextureWithDescriptor:d];
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                                                      width:sw height:sh mipmapped:NO];
        dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        dd.storageMode = MTLStorageModePrivate;
        _texDn = [_device newTextureWithDescriptor:dd];
        _texDn2 = [_device newTextureWithDescriptor:dd];
        _texClean = [_device newTextureWithDescriptor:dd];
        _texCas = [_device newTextureWithDescriptor:dd];
        _texDeblock = [_device newTextureWithDescriptor:dd];
        _texHistA = [_device newTextureWithDescriptor:dd];
        _texHistB = [_device newTextureWithDescriptor:dd];
        _histW = sw; _histH = sh; _histValid = NO;
        _texW = sw; _texH = sh;
        _scaler = nil;
    }
    if (!_texRcas || _outW != ow || _outH != oh || (!magic && !_scaler) || !_texFinal) {
        MTLTextureDescriptor *d2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                                                       width:ow height:oh mipmapped:NO];
        d2.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        d2.storageMode = MTLStorageModePrivate;
        _texRcas = [_device newTextureWithDescriptor:d2];
        MTLTextureDescriptor *d3 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                                                       width:ow height:oh mipmapped:NO];
        d3.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d3.storageMode = MTLStorageModePrivate;
        _texFinal = [_device newTextureWithDescriptor:d3];
        _outW = ow; _outH = oh;
        if (!magic && @available(iOS 16.0, *)) {
            MTLFXSpatialScalerDescriptor *desc = [[MTLFXSpatialScalerDescriptor alloc] init];
            desc.inputWidth = sw;
            desc.inputHeight = sh;
            desc.outputWidth = ow;
            desc.outputHeight = oh;
            desc.colorTextureFormat = _intermediateFormat;
            desc.outputTextureFormat = _intermediateFormat;
            // 6170: perceptual re-gammas the values, which bends PQ/10-bit HDR.
            // Linear leaves the code values untouched; SDR 8-bit keeps perceptual.
            BOOL hdrFmt = (_intermediateFormat == MTLPixelFormatRGBA16Float ||
                           _intermediateFormat == MTLPixelFormatBGR10A2Unorm);
            BOOL linFmt6351 = wantLin && (_intermediateFormat == MTLPixelFormatRGBA16Float); // 6351
            desc.colorProcessingMode = linFmt6351 ? MTLFXSpatialScalerColorProcessingModeLinear
                                             : (hdrFmt ? MTLFXSpatialScalerColorProcessingModeHDR
                                             : MTLFXSpatialScalerColorProcessingModePerceptual); // 6351: Linear-Pfad als Linear deklarieren
            _scaler = [desc newSpatialScalerWithDevice:_device];
            if (!_scaler && hdrFmt) { // 6325: HDR-Modus abgelehnt -> Linear als Fallback
                desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeLinear;
                _scaler = [desc newSpatialScalerWithDevice:_device];
            }
            if (!_scaler && _intermediateFormat == MTLPixelFormatRGBA16Float) {
                // 6321: Float wurde sondiert, scheitert aber mit dieser Groesse -> BGR10A2.
                os_log(g_vdec_log, "[Upscale] RGBA16F MetalFX unsupported, falling back to BGR10A2");
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"px.floatMidOK"];
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"px.hdrLinearOK"]; // 6326
                [self resetTextures];
                [self ensureTexturesSrcW:sw srcH:sh outW:ow outH:oh tenBit:tenBit];
            } else if (!_scaler && _intermediateFormat == MTLPixelFormatBGR10A2Unorm) {
                // Some iPadOS builds reject 10-bit MetalFX; fall back to 8-bit
                // instead of losing the upscaler entirely.
                os_log(g_vdec_log, "[Upscale] BGR10A2 MetalFX unsupported, falling back to BGRA8");
                // 6321: Fallback merken, sonst dreht sich die Rekursion im Kreis.
                [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"px.mfxFmtFallback"];
                _intermediateFormat = MTLPixelFormatBGRA8Unorm;
                [self resetTextures];
                [self ensureTexturesSrcW:sw srcH:sh outW:ow outH:oh tenBit:tenBit];
            }
        }
    }
}

static CVPixelBufferRef g_pMidPB = NULL; static BOOL g_pMidReady = NO; // 6338
static CMTime g_pPrevPts = {0, 1, 0, 0}; static BOOL g_pPrevPtsValid = NO; // 6338
static long long g_pInterpFrames = 0; // 6338fix
static BOOL g_directPresented = NO; // 6356
static __weak CAMetalLayer *g_pLayerRef; // 6359fix
- (CVPixelBufferRef)newOutputBuffer:(int)w h:(int)h tenBit:(BOOL)tenBit CF_RETURNS_RETAINED {
    OSType fmt = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA;
    if (_pool && (_poolW != w || _poolH != h || _poolFmt != fmt)) {
        CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
    }
    if (!_pool) {
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @3
        };
        CVReturn cvr = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &_pool);
        if (cvr != kCVReturnSuccess) return NULL;
        _poolW = w; _poolH = h; _poolFmt = fmt;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &pb) != kCVReturnSuccess) return NULL;
    return pb;
}

// 6311: SMAA vor der Skalierung. Die 1080p-Kanten werden geglaettet, bevor
// MetalFX sie 2x vergroessert - danach gibt es keine 2-px-Treppen mehr.
- (id<MTLTexture>)smaaPrePass:(id<MTLTexture>)src cb:(id<MTLCommandBuffer>)cb w:(int)w h:(int)h {
    if (!_texSmaaPreEdges || _smaaPreW != w || _smaaPreH != h) {
        _texSmaaPreEdges = nil; _texSmaaPreWeights = nil; _texSmaaPreOut = nil;
        MTLTextureDescriptor *ed = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:w height:h mipmapped:NO];
        ed.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        ed.storageMode = MTLStorageModePrivate;
        _texSmaaPreEdges = [_device newTextureWithDescriptor:ed];
        MTLTextureDescriptor *wd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        wd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        wd.storageMode = MTLStorageModePrivate;
        _texSmaaPreWeights = [_device newTextureWithDescriptor:wd];
        MTLTextureDescriptor *od = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:_intermediateFormat width:w height:h mipmapped:NO];
        od.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        od.storageMode = MTLStorageModePrivate;
        _texSmaaPreOut = [_device newTextureWithDescriptor:od];
        _smaaPreW = w; _smaaPreH = h;
    }
    if (!_texSmaaPreEdges || !_texSmaaPreWeights || !_texSmaaPreOut) return src;

    uint32_t sz[2] = { (uint32_t)w, (uint32_t)h };
    int q = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.smaaQuality"];
    if (q < 0) q = 0;
    if (q > 3) q = 3;
    float threshold = (q == 0) ? 0.10f : ((q == 1) ? 0.075f : 0.05f);
    int maxSteps = (q == 0) ? 4 : ((q == 1) ? 8 : ((q == 2) ? 16 : 32));
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setTexture:src atIndex:0];
    [enc setTexture:_texSmaaPreEdges atIndex:1];
    [enc setBytes:&sz length:sizeof(sz) atIndex:0];
    [enc setBytes:&threshold length:sizeof(threshold) atIndex:1];
    [self dispatch:enc pipe:_smaaEdgePipe w:w h:h];
    [enc endEncoding];

    float m[4] __attribute__((aligned(16))) = { 1.0f / (float)w, 1.0f / (float)h,
                   (float)w, (float)h };
    enc = [cb computeCommandEncoder];
    [enc setTexture:_texSmaaPreEdges atIndex:0];
    [enc setTexture:_texSmaaArea atIndex:1];
    [enc setTexture:_texSmaaSearch atIndex:2];
    [enc setTexture:_texSmaaPreWeights atIndex:3];
    [enc setBytes:&m length:sizeof(m) atIndex:0];
    [enc setBytes:&maxSteps length:sizeof(maxSteps) atIndex:1];
    [self dispatch:enc pipe:_smaaWeightPipe w:w h:h];
    [enc endEncoding];

    enc = [cb computeCommandEncoder];
    [enc setTexture:src atIndex:0];
    [enc setTexture:_texSmaaPreWeights atIndex:1];
    [enc setTexture:_texSmaaPreOut atIndex:2];
    [enc setBytes:&m length:sizeof(m) atIndex:0];
    [self dispatch:enc pipe:_smaaFinalPipe w:w h:h];
    [enc endEncoding];
    return _texSmaaPreOut;
}

- (void)dispatch:(id<MTLComputeCommandEncoder>)enc pipe:(id<MTLComputePipelineState>)pipe w:(int)w h:(int)h {
    [enc setComputePipelineState:pipe];
    NSUInteger tw = pipe.threadExecutionWidth;
    NSUInteger th = MAX(1, MIN(pipe.maxTotalThreadsPerThreadgroup / tw, 8));
    [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}


extern void PXVisionSubmit(CVPixelBufferRef src, int32_t acc); // 6396fix8
extern void PXPiperSubmit(CVPixelBufferRef src); // 6398
extern CVPixelBufferRef PXPiperLatest(void);
extern uint64_t PXPiperDivisor(void);
extern int32_t PXPiperOK(void);
extern double PXPiperMs(void);
extern int32_t PXPiperInW(void);
extern int32_t PXPiperInH(void);
extern CVPixelBufferRef PXVisionLatest(void);
extern uint64_t PXVisionDivisor(void);
extern int32_t PXVisionOK(void);
extern uint32_t PXVisionFmt(void);
extern uint64_t PXVisionGen(void); // 6410

- (void)submitVisionFlow:(CVPixelBufferRef)src { // 6396fix8: C-Bridge
    if (!src) return;
    static uint64_t submitN = 0; // 6399
    int every = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempVisionEvery"]; // 6399
    if (every < 1) every = 1;
    if (every > 1 && (++submitN % (uint64_t)every) != 0) return; // 6399 Drossel gegen Mikroruckler
    int acc = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempVisionAcc"];
    PXVisionSubmit(src, acc);
}

static float g_gmX6410, g_gmY6410, g_gmErr6410; // 6410: letzte Estimator-Werte fuer perf.json (Dekl. hier, erster Verwender ist die Methode darunter)
static double g_rendCpuMs, g_rendStage1Ms, g_rendStage2Ms; // 6412: letzte CPU-Encode- und GPU-Stufen-Zeiten (perf.json)
static double g_pSecRenderMs; // 6412: vorgezogen (wird im Renderpfad beschrieben, deklariert war sie erst bei der Perf-Auswertung)
// 6410: globale Bewegung (Vorframe -> cur) billig aus den Luma-Ebenen schaetzen.
// _prevGmX/Y/Err wurden bisher NUR im flowAA-Block gesetzt (3946); ist flowAA aus
// (Live-Stand), blieben sie 0 -> Piper-Gate/Akkumulation/Reset/Predictor tot.
// Gleiche Konvention wie 3946: Shift in Quellpixeln * (sw/outW), Err = mittlerer
// absoluter Luma-Fehler der besten Verschiebung. Nur setzen, wenn tsOn && !flowAA.
- (void)estimateGlobalMotion6410:(CVPixelBufferRef)cur outW:(int)outW outH:(int)outH {
    _prevGmX = 0.0f; _prevGmY = 0.0f; _prevGmErr = 0.0f;
    g_gmX6410 = 0.0f; g_gmY6410 = 0.0f; g_gmErr6410 = 0.0f; // 6410 Telemetrie
    CVPixelBufferRef prev = _prevSrcPB;
    if (!cur || !prev || prev == cur) return;
    if (CVPixelBufferGetPlaneCount(cur) < 1 || CVPixelBufferGetPlaneCount(prev) < 1) return;
    OSType fmtC = CVPixelBufferGetPixelFormatType(cur);
    BOOL is10 = (fmtC == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmtC == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
    BOOL is8 = (fmtC == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmtC == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    if (!is10 && !is8) return;
    int w = (int)CVPixelBufferGetWidthOfPlane(cur, 0), h = (int)CVPixelBufferGetHeightOfPlane(cur, 0);
    int pw = (int)CVPixelBufferGetWidthOfPlane(prev, 0), ph = (int)CVPixelBufferGetHeightOfPlane(prev, 0);
    if (w < 128 || h < 96 || pw != w || ph != h || outW <= 0 || outH <= 0) return;
    if (CVPixelBufferLockBaseAddress(cur, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    if (CVPixelBufferLockBaseAddress(prev, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) { CVPixelBufferUnlockBaseAddress(cur, kCVPixelBufferLock_ReadOnly); return; }
    const uint8_t *baseC = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(cur, 0);
    const uint8_t *baseP = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(prev, 0);
    size_t stC = CVPixelBufferGetBytesPerRowOfPlane(cur, 0), stP = CVPixelBufferGetBytesPerRowOfPlane(prev, 0);
    if (!baseC || !baseP || !stC || !stP) { CVPixelBufferUnlockBaseAddress(prev, kCVPixelBufferLock_ReadOnly); CVPixelBufferUnlockBaseAddress(cur, kCVPixelBufferLock_ReadOnly); return; }
    int tw = w / 4; if (tw > 240) tw = 240;
    int th = h / 4; if (th > 135) th = 135;
    int tx0 = (w - tw) / 2, ty0 = (h - th) / 2;
    int stepX = tw / 20; if (stepX < 4) stepX = 4;
    int stepY = th / 12; if (stepY < 4) stepY = 4;
    long nsamp = 0;
    for (int y = 0; y < th; y += stepY) for (int x = 0; x < tw; x += stepX) nsamp++;
    if (nsamp <= 0) { CVPixelBufferUnlockBaseAddress(prev, kCVPixelBufferLock_ReadOnly); CVPixelBufferUnlockBaseAddress(cur, kCVPixelBufferLock_ReadOnly); return; }
    __block long long bestErr = (1LL << 60); __block int bestDx = 0, bestDy = 0;
    void (^evalSh)(int, int) = ^(int dx, int dy) {
        int cx0 = tx0 + dx, cy0 = ty0 + dy;
        if (cx0 < 0 || cy0 < 0 || cx0 + tw > w || cy0 + th > h) return;
        long long err = 0;
        for (int y = 0; y < th; y += stepY) {
            const uint8_t *rp = baseP + (size_t)(ty0 + y) * stP;
            const uint8_t *rc = baseC + (size_t)(cy0 + y) * stC;
            const uint16_t *rp16 = (const uint16_t *)rp;
            const uint16_t *rc16 = (const uint16_t *)rc;
            for (int x = 0; x < tw; x += stepX) {
                int vp = is10 ? (int)((rp16[tx0 + x] >> 8) & 0xFF) : (int)rp[tx0 + x];
                int vc = is10 ? (int)((rc16[cx0 + x] >> 8) & 0xFF) : (int)rc[cx0 + x];
                int d = vp - vc; err += (d < 0) ? -d : d;
                if (err >= bestErr) break;
            }
            if (err >= bestErr) break;
        }
        if (err < bestErr) { bestErr = err; bestDx = dx; bestDy = dy; }
    };
    for (int dy = -24; dy <= 24; dy += 3) for (int dx = -24; dx <= 24; dx += 3) evalSh(dx, dy);
    for (int dy = bestDy - 2; dy <= bestDy + 2; dy++) for (int dx = bestDx - 2; dx <= bestDx + 2; dx++) evalSh(dx, dy);
    float meanErr = (float)bestErr / (float)nsamp;
    _prevGmErr = meanErr;
    if (meanErr < 24.0f) { _prevGmX = (float)bestDx * ((float)w / (float)outW); _prevGmY = (float)bestDy * ((float)h / (float)outH); }
    g_gmX6410 = _prevGmX; g_gmY6410 = _prevGmY; g_gmErr6410 = _prevGmErr; // 6410 Telemetrie
    CVPixelBufferUnlockBaseAddress(prev, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(cur, kCVPixelBufferLock_ReadOnly);
}

- (CVPixelBufferRef)render:(CVPixelBufferRef)src width:(int)outW height:(int)outH sharpness:(float)sharp {
    if (!_ready || !src || outW <= 0 || outH <= 0) return NULL;
    // 6308: Mess-Freeze. Bei px.freeze=1 wird immer derselbe Quellframe
    // verarbeitet, damit A/B-Vergleiche wirklich dasselbe Bild vergleichen.
    BOOL fz = [[NSUserDefaults standardUserDefaults] boolForKey:@"px.freeze"];
    if (fz) {
        if (!_frozen) _frozen = CVPixelBufferRetain(src);
        src = _frozen;
    } else if (_frozen) {
        CVPixelBufferRelease(_frozen);
        _frozen = NULL;
    }
    if (CVPixelBufferGetPlaneCount(src) < 2) return NULL;
    @autoreleasepool { // 6369: Pool pro Frame (Leck-Hypothese)
    @synchronized (self) {
    CFAbsoluteTime rendT0 = CFAbsoluteTimeGetCurrent(); id<MTLCommandBuffer> rendCb1 = nil; // 6412: Encode-Zeit + Stufen-Split (s.u.)
    _piperSubmitPending = NO; // 6410: Pending gilt nur fuer diesen Aufruf (Submit erfolgt am Commit unten)
        int sw = (int)CVPixelBufferGetWidth(src);
        int sh = (int)CVPixelBufferGetHeight(src);
        if (sw <= 0 || sh <= 0) return NULL;
        int superRes = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];
        OSType fmt = CVPixelBufferGetPixelFormatType(src);
        BOOL tenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
        // 6275: MagicSR kann nur 8-Bit-LDR. Bei HDR-Quellen (PQ/BT.2020) wuerde
        // es die 10-Bit-PQ-Werte quantisieren und die Farben verschieben.
        // Automatisch auf den 10-Bit-MetalFX-Pfad wechseln; abschaltbar.
        NSNumber *hdrAutoNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.hdrAuto"];
        BOOL hdrAuto = hdrAutoNum ? [hdrAutoNum boolValue] : YES;
        BOOL magic = (superRes == 3 || superRes == 4) && !tenBit;
        static BOOL loggedSourceFormat = NO;
        if (!loggedSourceFormat) {
            loggedSourceFormat = YES;
            CFTypeRef prim = CVBufferGetAttachment(src, kCVImageBufferColorPrimariesKey, NULL);
            CFTypeRef tf = CVBufferGetAttachment(src, kCVImageBufferTransferFunctionKey, NULL);
            CFTypeRef mx = CVBufferGetAttachment(src, kCVImageBufferYCbCrMatrixKey, NULL);
            os_log(g_vdec_log, "[Upscale] src %{public}dx%{public}d fmt=%c%c%c%c tenBit=%d prim=%{public}@ tf=%{public}@ mx=%{public}@",
                   sw, sh,
                   (char)((fmt >> 24) & 0xff), (char)((fmt >> 16) & 0xff),
                   (char)((fmt >> 8) & 0xff), (char)(fmt & 0xff),
                   tenBit,
                   prim ? (__bridge NSString *)prim : @"-",
                   tf ? (__bridge NSString *)tf : @"-",
                   mx ? (__bridge NSString *)mx : @"-");
        }

        (void)sharp;
        [self ensureTexturesSrcW:sw srcH:sh outW:outW outH:outH tenBit:tenBit];
        if (!_texYUV || !_texRcas || !_texFinal || (!magic && !_scaler)) return NULL;

        MTLPixelFormat yFmt = tenBit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
        MTLPixelFormat cFmt = tenBit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
        CVMetalTextureRef yRef = NULL, cRef = NULL;
        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, src, NULL,
                                                                yFmt, sw, sh, 0, &yRef);
        CVReturn r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, src, NULL,
                                                                cFmt, (sw + 1) / 2, (sh + 1) / 2, 1, &cRef);
        if (r1 != kCVReturnSuccess || r2 != kCVReturnSuccess || !yRef || !cRef) {
            if (yRef) CFRelease(yRef);
            if (cRef) CFRelease(cRef);
            return NULL;
        }
        id<MTLTexture> yTex = CVMetalTextureGetTexture(yRef);
        id<MTLTexture> cTex = CVMetalTextureGetTexture(cRef);
        if (!yTex || !cTex) {
            CFRelease(yRef); CFRelease(cRef);
            return NULL;
        }

        // 6230: eigene Hochwert-Verkleinerung auf die Bildschirmgroesse.
        BOOL lanczosOn = YES;
        NSNumber *lzNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicLanczos"];
        if (lzNum) lanczosOn = [lzNum boolValue];
        // 10-Bit-Downscale ueber MPS erwies sich als fehlerhaft (Farb-/Pegel-
        // sprung); HDR bleibt bei voller MetalFX-Ausgabe, das Display skaliert.
        if (tenBit && hdrAuto) lanczosOn = NO;
        int storeW = outW, storeH = outH;
        if (lanczosOn) {
            CGSize bs = UIScreen.mainScreen.bounds.size;
            CGFloat sc = UIScreen.mainScreen.scale;
            int scrW = (int)lround(bs.width * sc);
            int scrH = (int)lround(bs.height * sc);
            int vw = scrW;
            int vh = (int)lround((double)scrW * (double)sh / (double)sw);
            if (vh > scrH) { vh = scrH; vw = (int)lround((double)vh * (double)sw / (double)sh); }
            if (vw >= 320 && vh >= 180 && (vw != outW || vh != outH)) {
                storeW = vw;
                storeH = vh;
            }
        }
        CVPixelBufferRef out = [self newOutputBuffer:storeW h:storeH tenBit:tenBit];
        if (!out) {
            CFRelease(yRef); CFRelease(cRef);
            return NULL;
        }
        CVMetalTextureRef oyRef = NULL, ocRef = NULL;
        if (tenBit) {
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, out, NULL,
                                                      MTLPixelFormatR16Unorm, storeW, storeH, 0, &oyRef);
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, out, NULL,
                                                      MTLPixelFormatRG16Unorm, (storeW + 1) / 2, (storeH + 1) / 2, 1, &ocRef);
        } else {
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, out, NULL,
                                                      MTLPixelFormatBGRA8Unorm, storeW, storeH, 0, &oyRef);
        }
        id<MTLTexture> oyTex = oyRef ? CVMetalTextureGetTexture(oyRef) : nil;
        id<MTLTexture> ocTex = ocRef ? CVMetalTextureGetTexture(ocRef) : nil;
        if (!oyTex || (tenBit && !ocTex)) {
            if (oyRef) CFRelease(oyRef);
            if (ocRef) CFRelease(ocRef);
            CFRelease(yRef); CFRelease(cRef);
            CVPixelBufferRelease(out);
            return NULL;
        }

        id<MTLCommandBuffer> cb = [_queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];

        // 1. YCbCr -> RGB
        [enc setTexture:yTex atIndex:0];
        [enc setTexture:cTex atIndex:1];
        [enc setTexture:_texYUV atIndex:2];
        uint32_t srcSize[2] = { (uint32_t)sw, (uint32_t)sh };
        int ten = tenBit ? 1 : 0;
        int use2020 = tenBit ? 1 : 0;
        int chromaMode = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.chromaBilateral"]
                       ? ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.chromaBilateral"] ? 1 : 0) : 1;
        [enc setBytes:&srcSize length:sizeof(srcSize) atIndex:0];
        [enc setBytes:&ten length:sizeof(ten) atIndex:1];
        [enc setBytes:&use2020 length:sizeof(use2020) atIndex:2];
        [enc setBytes:&chromaMode length:sizeof(chromaMode) atIndex:3];
        if (_useLinYuv && _yuvLinPipe) { float gl = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.hdrLinGain"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.hdrLinGain"] : 0.25f; [enc setBytes:&gl length:sizeof(gl) atIndex:4]; } // 6327
        [self dispatch:enc pipe:(_useLinYuv && _yuvLinPipe) ? _yuvLinPipe : _yuvPipe w:sw h:sh]; // 6326

        [enc endEncoding];

        // 6233: optionale Entkoernung (ruhige Flaechen) vor der KI
        id<MTLTexture> srcTex = _texYUV;
        float dnAmt = 1.0f;
        NSNumber *dnNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicDenoise"];
        if (dnNum) dnAmt = [dnNum floatValue];
        // 6241: Schwellen live einstellbar (Wertebereich 0..1, s. Messung)
        float dnLo = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicDnLo"]
                   ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDnLo"] : 0.002f;
        float dnHi = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicDnHi"]
                   ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDnHi"] : 0.010f;
        if (dnAmt < 0.0f) dnAmt = 0.0f;
        if (dnAmt > 2.0f) dnAmt = 2.0f;
        if (dnAmt > 0.005f && _dnPipe && _texDn) {
            uint32_t dnSize[2] = { (uint32_t)sw, (uint32_t)sh };
            float a1 = dnAmt > 1.0f ? 1.0f : dnAmt;
            enc = [cb computeCommandEncoder];
            [enc setTexture:_texYUV atIndex:0];
            [enc setTexture:_texDn atIndex:1];
            [enc setBytes:&dnSize length:sizeof(dnSize) atIndex:0];
            [enc setBytes:&a1 length:sizeof(a1) atIndex:1];
            [enc setBytes:&dnLo length:sizeof(dnLo) atIndex:2];
            [enc setBytes:&dnHi length:sizeof(dnHi) atIndex:3];
            [self dispatch:enc pipe:_dnPipe w:sw h:sh];
            [enc endEncoding];
            srcTex = _texDn;
            if (dnAmt > 1.0f && _texDn2) {
                float a2 = dnAmt - 1.0f;
                if (a2 > 1.0f) a2 = 1.0f;
                enc = [cb computeCommandEncoder];
                [enc setTexture:_texDn atIndex:0];
                [enc setTexture:_texDn2 atIndex:1];
                [enc setBytes:&dnSize length:sizeof(dnSize) atIndex:0];
                [enc setBytes:&a2 length:sizeof(a2) atIndex:1];
                [enc setBytes:&dnLo length:sizeof(dnLo) atIndex:2];
                [enc setBytes:&dnHi length:sizeof(dnHi) atIndex:3];
                [self dispatch:enc pipe:_dnPipe w:sw h:sh];
                [enc endEncoding];
                srcTex = _texDn2;
            }
        }

        // 6276: bilateraler Reiniger (Moskito-Rauschen, Blockkanten). Optional,
        // live ueber px.cleanStrength; laeuft vor jedem Upscaler.
        float cleanAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.cleanStrength"]
                       ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.cleanStrength"] : 0.0f;
        if (cleanAmt < 0.0f) cleanAmt = 0.0f;
        if (cleanAmt > 1.0f) cleanAmt = 1.0f;
        if (cleanAmt > 0.005f && _cleanPipe && _texClean) {
            uint32_t cleanSize[2] = { (uint32_t)sw, (uint32_t)sh };
            enc = [cb computeCommandEncoder];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:_texClean atIndex:1];
            [enc setBytes:&cleanSize length:sizeof(cleanSize) atIndex:0];
            [enc setBytes:&cleanAmt length:sizeof(cleanAmt) atIndex:1];
            [self dispatch:enc pipe:_cleanPipe w:sw h:sh];
            [enc endEncoding];
            srcTex = _texClean;
        }

        // 6291: AMD CAS auf 1080p (kantenadaptiv, billig).
        float casAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.casStrength"]
                     ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.casStrength"] : 0.0f;
        if (casAmt < 0.0f) casAmt = 0.0f;
        if (casAmt > 1.0f) casAmt = 1.0f;
        if (casAmt > 0.005f && _casPipe && _texCas) {
            uint32_t casSize[2] = { (uint32_t)sw, (uint32_t)sh };
            enc = [cb computeCommandEncoder];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:_texCas atIndex:1];
            [enc setBytes:&casSize length:sizeof(casSize) atIndex:0];
            [enc setBytes:&casAmt length:sizeof(casAmt) atIndex:1];
            int casLuma = [[NSUserDefaults standardUserDefaults] boolForKey:@"px.casLuma"] ? 1 : 0;
            [enc setBytes:&casLuma length:sizeof(casLuma) atIndex:2];
            [self dispatch:enc pipe:_casPipe w:sw h:sh];
            [enc endEncoding];
            srcTex = _texCas;
        }

        // 6314: Klarheit auf Quellaufloesung (billig, wirkt nach der Skalierung).
        float clAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.clar"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.clar"] : 0.0f;
        if (clAmt < 0.0f) clAmt = 0.0f;
        if (clAmt > 1.0f) clAmt = 1.0f;
        if (clAmt > 0.005f && _clarityPipe) {
            if (!_texClarity || _clarW != sw || _clarH != sh) {
                _texClarity = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:sw height:sh mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texClarity = [_device newTextureWithDescriptor:td];
                _clarW = sw; _clarH = sh;
            }
            if (_texClarity) {
                uint32_t csz[2] = { (uint32_t)sw, (uint32_t)sh };
                enc = [cb computeCommandEncoder];
                [enc setTexture:srcTex atIndex:0];
                [enc setTexture:_texClarity atIndex:1];
                [enc setBytes:&csz length:sizeof(csz) atIndex:0];
                [enc setBytes:&clAmt length:sizeof(clAmt) atIndex:1];
                [self dispatch:enc pipe:_clarityPipe w:sw h:sh];
                [enc endEncoding];
                srcTex = _texClarity;
            }
        }

        // 6289: Deblocker (nur Codec-Blockkanten, keine Motivkanten).
        float dbAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.deblock"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.deblock"] : 0.0f;
        if (dbAmt < 0.0f) dbAmt = 0.0f;
        if (dbAmt > 1.0f) dbAmt = 1.0f;
        if (dbAmt > 0.005f && _deblockPipe && _texDeblock) {
            uint32_t dbSize[2] = { (uint32_t)sw, (uint32_t)sh };
            enc = [cb computeCommandEncoder];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:_texDeblock atIndex:1];
            [enc setBytes:&dbSize length:sizeof(dbSize) atIndex:0];
            [enc setBytes:&dbAmt length:sizeof(dbAmt) atIndex:1];
            [self dispatch:enc pipe:_deblockPipe w:sw h:sh];
            [enc endEncoding];
            srcTex = _texDeblock;
        }

        // 6281: temporales Denoise. Nur bei ruhigen Pixeln mischen; bei
        // Bewegung bleibt das aktuelle Bild stehen (keine Geister).
        float tdnAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.temporalDenoise"]
                     ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.temporalDenoise"] : 0.0f;
        if (tdnAmt < 0.0f) tdnAmt = 0.0f;
        if (tdnAmt > 0.8f) tdnAmt = 0.8f;
        if (tdnAmt > 0.005f && _tdenPipe && _texHistA && _texHistB) {
            uint32_t tdnSize[2] = { (uint32_t)sw, (uint32_t)sh };
            int valid = _histValid ? 1 : 0;
            id<MTLTexture> outTex = _texHistB;
            enc = [cb computeCommandEncoder];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:_texHistA atIndex:1];
            [enc setTexture:outTex atIndex:2];
            [enc setBytes:&tdnSize length:sizeof(tdnSize) atIndex:0];
            [enc setBytes:&tdnAmt length:sizeof(tdnAmt) atIndex:1];
            [enc setBytes:&valid length:sizeof(valid) atIndex:2];
            [self dispatch:enc pipe:_tdenPipe w:sw h:sh];
            [enc endEncoding];
            srcTex = outTex;
            id<MTLTexture> tmp = _texHistA;
            _texHistA = _texHistB;
            _texHistB = tmp;
            _histValid = YES;
        }

        // 6311: SMAA auf Quellaufloesung, vor MetalFX.
        BOOL smaaCfg = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.smaa"]
                     ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.smaa"] : NO;
        BOOL smaaPreOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.smaaPre"]
                       ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.smaaPre"] : YES;
        if (smaaPreOn && smaaCfg && _smaaReady) {
            srcTex = [self smaaPrePass:srcTex cb:cb w:sw h:sh];
        }
        BOOL smaaPreDone = smaaPreOn;

        id<MTLTexture> preSharpTex = _texRcas;
        if (magic) {
#ifdef PX_HAVE_MAGICSR
            // 2a. MagicSR AI upscale. The YUV pass is committed first (the
            // same serial queue keeps ordering); the model then records into
            // a fresh command buffer, followed by RCAS + store.
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) {
                if (!_loggedError) {
                    _loggedError = YES;
                    os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                     "[Upscale] MagicSR pre-pass error: %{public}@", cb.error.localizedDescription);
                }
                if (oyRef) CFRelease(oyRef);
                if (ocRef) CFRelease(ocRef);
                CFRelease(yRef); CFRelease(cRef);
                CVPixelBufferRelease(out);
                return NULL;
            }
            id<MTLCommandBuffer> cb2 = [_queue commandBuffer];
            NSUserDefaults *magicDefaults = [NSUserDefaults standardUserDefaults];
            BOOL useTemporal = [magicDefaults boolForKey:@"px.magicTemporal"];
            BOOL magicReady = [self ensureMagicSR:sw srcH:sh outW:outW outH:outH mode:superRes temporal:useTemporal];
            if (!magicReady && useTemporal) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[Upscale] Temporal MagicSR init failed - Fallback spatial");
                [magicDefaults setInteger:0 forKey:@"px.magicTemporal"];
                useTemporal = NO;
                magicReady = [self ensureMagicSR:sw srcH:sh outW:outW outH:outH mode:superRes temporal:NO];
            }
            if (!magicReady) {
                if (oyRef) CFRelease(oyRef);
                if (ocRef) CFRelease(ocRef);
                CFRelease(yRef); CFRelease(cRef);
                CVPixelBufferRelease(out);
                return NULL;
            }
            mc_nscaler_input_frame_t inFrame;
            mc_nscaler_output_frame_t outFrame;
            temporal_frame_t tf;
            memset(&inFrame, 0, sizeof(inFrame));
            memset(&outFrame, 0, sizeof(outFrame));
            memset(&tf, 0, sizeof(tf));
            if (useTemporal) {
                // Forschungsoption: erster Prototyp ohne echte Motion Vectors /
                // Depth. Wenn die Library das ablehnt, wird unten automatisch
                // auf den spatialen Pfad zurueckgeschaltet.
                if (!_mvTex || _tempW != sw || _tempH != sh) {
                    MTLTextureDescriptor *md = [MTLTextureDescriptor
                        texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                     width:sw height:sh mipmapped:NO];
                    md.usage = MTLTextureUsageShaderRead;
                    md.storageMode = MTLStorageModeShared;
                    _mvTex = [_device newTextureWithDescriptor:md];
                    MTLTextureDescriptor *dd = [MTLTextureDescriptor
                        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                     width:sw height:sh mipmapped:NO];
                    dd.usage = MTLTextureUsageShaderRead;
                    dd.storageMode = MTLStorageModeShared;
                    _depthTex = [_device newTextureWithDescriptor:dd];
                    _tempW = sw; _tempH = sh;
                    if (_mvTex) {
                        NSMutableData *z = [NSMutableData dataWithLength:(NSUInteger)sw * sh * 4];
                        [_mvTex replaceRegion:MTLRegionMake2D(0, 0, sw, sh) mipmapLevel:0
                                  withBytes:z.bytes bytesPerRow:(NSUInteger)sw * 4];
                    }
                    if (_depthTex) {
                        NSUInteger row = (NSUInteger)sw * 4;
                        NSMutableData *one = [NSMutableData dataWithLength:row * (NSUInteger)sh];
                        float *p = (float *)one.mutableBytes;
                        for (NSUInteger i = 0; i < (NSUInteger)sw * sh; i++) p[i] = 1.0f;
                        [_depthTex replaceRegion:MTLRegionMake2D(0, 0, sw, sh) mipmapLevel:0
                                       withBytes:one.bytes bytesPerRow:row];
                    }
                }
                tf.struct_size = (uint32_t)sizeof(tf);
                tf.frame_time_delta_ms = 16.667f;
                tf.motion_vector_scale_x = 1.0f;
                tf.motion_vector_scale_y = 1.0f;
                tf.reset_history = (_magicTemporalFrames == 0) ? 1 : 0;
                _magicTemporalFrames++;
                if (_mvTex) {
                    tf.motion.handle.pointer = (__bridge void *)_mvTex;
                    tf.motion.format = (uint32_t)MTLPixelFormatRG16Float;
                }
                if (_depthTex) {
                    tf.depth.handle.pointer = (__bridge void *)_depthTex;
                    tf.depth.format = (uint32_t)MTLPixelFormatR32Float;
                }
                inFrame.frame = &tf;
            }
            inFrame.handle.pointer = (__bridge void *)srcTex;
            inFrame.format = (uint32_t)MTLPixelFormatRGBA8Unorm;
            inFrame.width = (unsigned)sw;
            inFrame.height = (unsigned)sh;
            inFrame.command_buffer = (__bridge void *)cb2;
            outFrame.handle.pointer = (__bridge void *)_texRcas;
            outFrame.format = (uint32_t)MTLPixelFormatRGBA8Unorm;
            outFrame.width = (unsigned)outW;
            outFrame.height = (unsigned)outH;
            mc_nscaler_input_frame_t *in2[2] = { &inFrame, NULL };
            int rc = mc_nscaler_enable(&_magicHandle, in2, &outFrame);
            if (rc != 0 && useTemporal) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[Upscale] Temporal MagicSR rejected rc=%d - Fallback spatial", rc);
                g_pTemporalRc = rc;
                if (_magicHandle) { mc_nscaler_disable(_magicHandle); _magicHandle = NULL; }
                if ([self ensureMagicSR:sw srcH:sh outW:outW outH:outH mode:superRes temporal:NO]) {
                    inFrame.frame = NULL;
                    rc = mc_nscaler_enable(&_magicHandle, in2, &outFrame);
                    if (rc == 0) {
                        [magicDefaults setInteger:0 forKey:@"px.magicTemporal"];
                        useTemporal = NO;
                    }
                }
            }
            g_pTemporalActive = (rc == 0 && useTemporal) ? 1 : 0;
            if (rc == 0) g_pTemporalRc = 0;
            if (rc != 0) {
                static BOOL loggedMagicError = NO;
                if (!loggedMagicError) {
                    loggedMagicError = YES;
                    os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                     "[Upscale] MagicSR enable failed rc=%d", rc);
                }
                if (oyRef) CFRelease(oyRef);
                if (ocRef) CFRelease(ocRef);
                CFRelease(yRef); CFRelease(cRef);
                CVPixelBufferRelease(out);
                return NULL;
            }
            cb = cb2;
#else
            if (oyRef) CFRelease(oyRef);
            if (ocRef) CFRelease(ocRef);
            CFRelease(yRef); CFRelease(cRef);
            CVPixelBufferRelease(out);
            return NULL;
#endif
        } else {
            // 6282: FSR1 EASU als kantenadaptiver 10-Bit-Upscaler (HDR).
            // Ersetzt MetalFX, wenn px.easu=1; bei Problemen einfach auf 0.
            BOOL easuOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.easu"]
                        ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.easu"] : YES;
            if (easuOn && _easuPipe && tenBit) {
                float c0[4] = { (float)sw / (float)outW, (float)sh / (float)outH,
                                0.5f * (float)sw / (float)outW - 0.5f,
                                0.5f * (float)sh / (float)outH - 0.5f };
                float c1[4] = { 1.0f / (float)sw, 1.0f / (float)sh,
                                1.0f / (float)sw, -1.0f / (float)sh };
                float c2[4] = { -1.0f / (float)sw, 2.0f / (float)sh,
                                 1.0f / (float)sw, 2.0f / (float)sh };
                float c3[4] = { 0.0f, 4.0f / (float)sh, 0.0f, 0.0f };
                uint32_t ez[2] = { (uint32_t)outW, (uint32_t)outH };
                enc = [cb computeCommandEncoder];
                [enc setTexture:srcTex atIndex:0];
                [enc setTexture:_texRcas atIndex:1];
                [enc setBytes:c0 length:sizeof(c0) atIndex:0];
                [enc setBytes:c1 length:sizeof(c1) atIndex:1];
                [enc setBytes:c2 length:sizeof(c2) atIndex:2];
                [enc setBytes:c3 length:sizeof(c3) atIndex:3];
                [enc setBytes:&ez length:sizeof(ez) atIndex:4];
                [self dispatch:enc pipe:_easuPipe w:outW h:outH];
                [enc endEncoding];
            } else {
                // 2b. NIS (Metal) als edge-adaptiver HDR-Upscaler, sonst MetalFX.
                BOOL nisOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.nis"]
                           ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.nis"] : NO;
                BOOL nisReady = NO;
                if (nisOn && _copyHdrPipe) {
                    if (!_texNisIn || _nisInW != sw || _nisInH != sh) {
                        _texNisIn = nil;
                        MTLTextureDescriptor *td = [MTLTextureDescriptor
                            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                         width:sw height:sh mipmapped:NO];
                        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                        td.storageMode = MTLStorageModePrivate;
                        _texNisIn = [_device newTextureWithDescriptor:td];
                        _nisInW = sw; _nisInH = sh;
                    }
                    if (!_texNisOut || _nisOutW != outW || _nisOutH != outH) {
                        _texNisOut = nil;
                        MTLTextureDescriptor *td = [MTLTextureDescriptor
                            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                         width:outW height:outH mipmapped:NO];
                        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                        td.storageMode = MTLStorageModePrivate;
                        _texNisOut = [_device newTextureWithDescriptor:td];
                        _nisOutW = outW; _nisOutH = outH;
                    }
                    float nsharp = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.nisSharp"]
                                 ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.nisSharp"] : 1.0f;
                    // 6306: NIS-HDR-Modus folgt der Quelle (PQ nur bei 10-Bit-HDR).
                    int nishdr = tenBit ? 2 : 0;
                    if (_nisHandle && (_nisCfgInW != sw || _nisCfgInH != sh ||
                                       _nisCfgOutW != outW || _nisCfgOutH != outH ||
                                       _nisCfgSharp != nsharp || _nisCfgHdr != nishdr)) {
                        px_nis_destroy(_nisHandle);
                        _nisHandle = NULL;
                    }
                    if (!_nisHandle) {
                        _nisHandle = px_nis_create((__bridge void *)_device, sw, sh, outW, outH, nsharp, nishdr);
                        if (_nisHandle) {
                            _nisCfgInW = sw; _nisCfgInH = sh;
                            _nisCfgOutW = outW; _nisCfgOutH = outH;
                            _nisCfgSharp = nsharp;
                            _nisCfgHdr = nishdr;
                        }
                    }
                    if (_nisHandle && _texNisIn && _texNisOut) {
                        uint32_t nsz[2] = { (uint32_t)sw, (uint32_t)sh };
                        enc = [cb computeCommandEncoder];
                        [enc setTexture:srcTex atIndex:0];
                        [enc setTexture:_texNisIn atIndex:1];
                        [enc setBytes:&nsz length:sizeof(nsz) atIndex:0];
                        [self dispatch:enc pipe:_copyHdrPipe w:sw h:sh];
                        [enc endEncoding];
                        px_nis_encode(_nisHandle, (__bridge void *)cb,
                                      (__bridge void *)_texNisIn, (__bridge void *)_texNisOut);
                        preSharpTex = _texNisOut;
                        nisReady = YES;
                    }
                }
                if (!nisReady) {
                    BOOL useTemp = NO; // 6357
                    {
                        NSUserDefaults *udTS = [NSUserDefaults standardUserDefaults];
                        BOOL tsOn = [udTS objectForKey:@"px.tempScaler"] ? [udTS boolForKey:@"px.tempScaler"] : NO;
                        if (!tsOn && (_tScaler || _tFailed)) { _tScaler = nil; _texMV = nil; _texMVGrid = nil; _texJit = nil; _texDepthFull = nil; _texDepthDummy = nil; _texMVGrid2 = nil; _texMVRef = nil; _texTempOut = nil; _texSpatOut = nil; _texMVGridPrev = nil; _texMVGrid3 = nil; _texReactiveMask = nil; _texReactiveMask2 = nil; _texReactiveMaskPrev = nil; _texDebugMask = nil; _texPrevIn = nil; _prevInValid = NO; _tInitDone = NO; _tFailed = NO; _tFrame = 0; _tResetCd = 0; } // 6360: Release bei Aus
                        if (tsOn && (_tFrame % 20) == 0 && os_proc_available_memory() < (size_t)1800 * 1024 * 1024) { _tScaler = nil; _texMV = nil; _texMVGrid = nil; _texJit = nil; _texDepthFull = nil; _texDepthDummy = nil; _texMVGrid2 = nil; _texMVRef = nil; _texTempOut = nil; _texSpatOut = nil; _texMVGridPrev = nil; _texMVGrid3 = nil; _texReactiveMask = nil; _texReactiveMask2 = nil; _texReactiveMaskPrev = nil; _texDebugMask = nil; _texPrevIn = nil; _prevInValid = NO; _tInitDone = NO; _tFailed = NO; _tFrame = 0; _tResetCd = 0; _tFailed = YES; [udTS setBool:NO forKey:@"px.tempScaler"]; tsOn = NO; } // 6360: Watchdog
                        if (_tResetCd > 0) _tResetCd--; // 6360
                        int tRecreate = [udTS integerForKey:@"px.tempRecreate"]; // 6369, 0=aus
                        if (tRecreate > 0 && _tScaler && _tFrame > 0 && (_tFrame % tRecreate) == 0) _tScaler = nil; // 6369
                        if (tsOn && ![udTS boolForKey:@"px.flowAA"] && [udTS objectForKey:@"px.gmEst"] && [udTS boolForKey:@"px.gmEst"]) [self estimateGlobalMotion6410:src outW:outW outH:outH]; // 6411: Default AUS wie 6409 (6410-Default-an veraenderte _prevGmErr/Depth/Warp -> weisse Randlinie + kleineres Bild); nur px.gmEst=1 schaltet fuer A/B an
                        if (tsOn && !_tFailed && _mvPipe && srcTex && _texRcas) {
                            if (!_tScaler && @available(iOS 16.0, *)) {
                                MTLFXTemporalScalerDescriptor *tdesc = [[MTLFXTemporalScalerDescriptor alloc] init];
                                tdesc.inputWidth = sw; tdesc.inputHeight = sh;
                                _tOut1080 = [udTS objectForKey:@"px.tempOut1080"] ? [udTS boolForKey:@"px.tempOut1080"] : YES; // 6370
                                tdesc.outputWidth = _tOut1080 ? sw : outW; tdesc.outputHeight = _tOut1080 ? sh : outH; // 6370
                                tdesc.colorTextureFormat = _intermediateFormat;
                                tdesc.depthTextureFormat = MTLPixelFormatR32Float; // 6358: Parallaxen-Tiefe als R32
                                tdesc.motionTextureFormat = MTLPixelFormatRG16Float;
                                tdesc.outputTextureFormat = _intermediateFormat;
                                tdesc.autoExposureEnabled = [udTS objectForKey:@"px.tempAutoExp"] ? [udTS boolForKey:@"px.tempAutoExp"] : YES; // 6369 (6358 Basis)
                                BOOL reactiveDescOn = [udTS objectForKey:@"px.tempReactive"] ? [udTS boolForKey:@"px.tempReactive"] : NO; // 6380
                                tdesc.reactiveMaskTextureEnabled = reactiveDescOn;
                                if (reactiveDescOn) { MTLPixelFormat rfmt = tdesc.reactiveMaskTextureFormat; if (rfmt == MTLPixelFormatInvalid) rfmt = MTLPixelFormatR8Unorm; _reactiveFmt = rfmt; tdesc.reactiveMaskTextureFormat = rfmt; [udTS setInteger:(NSInteger)rfmt forKey:@"px.reactiveFmt"]; } // 6380
                                if ([MTLFXTemporalScalerDescriptor supportsDevice:_device]) _tScaler = [tdesc newTemporalScalerWithDevice:_device];
                                [udTS setBool:(_tScaler != nil) forKey:@"px.tempScalerOK"];
                                if (!_tScaler) _tFailed = YES; // 6360
                                _tResetPending = YES;
                            }
                            if (_tScaler) {
                                int gridW = ([udTS integerForKey:@"px.tempGrid"] >= 120) ? 128 : (([udTS integerForKey:@"px.tempGrid"] >= 88) ? 96 : 48); int gridH = (gridW == 128) ? 72 : ((gridW == 96) ? 54 : 27); // 6389
                                if (!_tInitDone || !_texMV || _texMV.width != (NSUInteger)sw || _texMV.height != (NSUInteger)sh || _texMVGrid.width != (NSUInteger)gridW || _texMVGrid.height != (NSUInteger)gridH) { // 6360/6388
                                    _texMV = nil;
                                    MTLTextureDescriptor *mvd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:sw height:sh mipmapped:NO];
                                    mvd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    mvd.storageMode = MTLStorageModePrivate;
                                    _texMV = [_device newTextureWithDescriptor:mvd];
                                    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:sw height:sh mipmapped:NO];
                                    dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    dd.storageMode = MTLStorageModePrivate;
                                    _texDepthDummy = [_device newTextureWithDescriptor:dd];
                                    _texDepthFull = [_device newTextureWithDescriptor:dd];
                                    MTLTextureDescriptor *gd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:gridW height:gridH mipmapped:NO]; // 6388
                                    gd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    gd.storageMode = MTLStorageModePrivate;
                                    _texMVGrid = [_device newTextureWithDescriptor:gd];
                                    _texMVGrid2 = [_device newTextureWithDescriptor:gd]; // 6361
                                    _texMVGridPrev = [_device newTextureWithDescriptor:gd]; // 6376
                                    _texMVGrid3 = [_device newTextureWithDescriptor:gd]; // 6376
                                    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(_reactiveFmt != MTLPixelFormatInvalid ? _reactiveFmt : MTLPixelFormatR8Unorm) width:sw height:sh mipmapped:NO]; // 6380
                                    md.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    md.storageMode = MTLStorageModePrivate;
                                    _texReactiveMask = [_device newTextureWithDescriptor:md]; // 6380
                                    _texReactiveMask2 = [_device newTextureWithDescriptor:md]; // 6381
                                    _texReactiveMaskPrev = [_device newTextureWithDescriptor:md]; // 6383
                                    MTLTextureDescriptor *dbgd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:sw height:sh mipmapped:NO]; // 6390
                                    dbgd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    dbgd.storageMode = MTLStorageModePrivate;
                                    _texDebugMask = [_device newTextureWithDescriptor:dbgd]; // 6385
                                    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:sw height:sh mipmapped:NO];
                                    rd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    rd.storageMode = MTLStorageModePrivate;
                                    _texMVRef = [_device newTextureWithDescriptor:rd]; // 6367
                                    MTLTextureDescriptor *jd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat width:sw height:sh mipmapped:NO];
                                    jd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                                    jd.storageMode = MTLStorageModePrivate;
                                    _texJit = [_device newTextureWithDescriptor:jd];
                                    _texPrevIn = [_device newTextureWithDescriptor:jd];
                                    _texTempOut = [_device newTextureWithDescriptor:jd]; // 6370
                                    { MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_intermediateFormat width:outW height:outH mipmapped:NO]; sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; sd.storageMode = MTLStorageModePrivate; _texSpatOut = [_device newTextureWithDescriptor:sd]; } // 6397
                                    _prevInValid = NO;
                                    _visionConverted = NO; _visionFresh = NO; // 6410: neue Texturen -> Conv einmalig nachholen
                                    _tInitDone = YES; // 6360
                                    if (!_texMV || !_texMVGrid || !_texMVGrid2 || !_texJit || !_texDepthFull || !_texPrevIn || !_texMVRef || !_texTempOut || !_texMVGridPrev || !_texMVGrid3) _tFailed = YES; // 6360/6376
                                    _tResetPending = YES;
                                }
                                if (_texMV && _texMVGrid && _texMVGrid2 && _texMVRef && _texJit && _texDepthFull && _texPrevIn && _texTempOut && _texMVGridPrev && _texMVGrid3) { // 6361/6376
                                    _tFrame++;
                                    float jx = 0.0f, jy = 0.0f;
                                    int _jitPeriod = [udTS objectForKey:@"px.tempJitterPeriod"] ? [udTS integerForKey:@"px.tempJitterPeriod"] : 0; // 6379
                                    { float f = 0.5f; int idx = ((_jitPeriod > 0) ? ((_tFrame % _jitPeriod) + 1) : (_tFrame + 1)); float r = 0.0f; while (idx > 0) { r += f * (float)(idx % 2); idx /= 2; f *= 0.5f; } jx = r - 0.5f; }
                                    { float f = 1.0f / 3.0f; int idx = ((_jitPeriod > 0) ? ((_tFrame % _jitPeriod) + 1) : (_tFrame + 1)); float r = 0.0f; while (idx > 0) { r += f * (float)(idx % 3); idx /= 3; f /= 3.0f; } jy = r - 0.5f; }
                                    uint32_t isz[2] = { (uint32_t)sw, (uint32_t)sh };
                                    uint32_t gsz[2] = { (uint32_t)gridW, (uint32_t)gridH }; // 6388
                                    float jitV[2] = { jx, jy }; // 6359fix
                                    float gmvV[2] = { _prevGmX, _prevGmY }; // 6359fix
                                    if (!_prevInValid) {
                                        id<MTLBlitCommandEncoder> blit0 = [cb blitCommandEncoder];
                                        [blit0 copyFromTexture:srcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(sw, sh, 1) toTexture:_texPrevIn destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                                        [blit0 endEncoding];
                                        _prevInValid = YES; _tResetPending = YES;
                                    }
                                    BOOL visionOn = [udTS objectForKey:@"px.tempVisionFlow"] ? [udTS boolForKey:@"px.tempVisionFlow"] : NO; // 6396
                                    if (visionOn) [self submitVisionFlow:src]; // 6396
                                    BOOL denseOn = NO; BOOL jitOn = NO; float jitSignF = 1.0f; float mvSignF2 = -1.0f; BOOL reactiveOn = NO; // 6369fix: Deklarationen ausserhalb kernelsOn
                                    BOOL kernelsOn = [udTS objectForKey:@"px.tempKernels"] ? [udTS boolForKey:@"px.tempKernels"] : YES; // 6369
                                    int tMask = [udTS objectForKey:@"px.tempKernelMask"] ? [udTS integerForKey:@"px.tempKernelMask"] : 31; // 6373
                                    if (kernelsOn) {
                                    BOOL visionMV = NO; // 6396
                                    if (visionOn) { // 6396fix8: Ergebnis aus C-Bridge
                                        CVPixelBufferRef pb = PXVisionLatest();
                                        if (pb) {
                                            CVPixelBufferRef oldB = _visionFlowBuf;
                                            _visionFlowBuf = pb;
                                            CVPixelBufferRetain(_visionFlowBuf);
                                            if (oldB) CVPixelBufferRelease(oldB);
                                            _visionFlowDiv = PXVisionDivisor();
                                        }
                                        { uint64_t vg = PXVisionGen(); if (vg != _visionSeenGen) { _visionSeenGen = vg; _visionFresh = YES; } } // 6410: Gen statt Zeiger (Tracker-Puffer wird wiederverwendet)
                                        OSType vf = (OSType)PXVisionFmt();
                                        if (vf) [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)vf forKey:@"px.visionFmt"];
                                        [[NSUserDefaults standardUserDefaults] setBool:(PXVisionOK() != 0) forKey:@"px.visionOK"];
                                    }
                                    if (visionOn && _visionFlowBuf && _visionConvPipe && (_visionFresh || !_visionConverted)) { // 6410: ohne frischen Flow _texMV/_texDepthFull wiederverwenden statt jeden Frame neu zu konvertieren
                                        CVMetalTextureRef flowRef = NULL;
                                        size_t bppF = CVPixelBufferGetWidth(_visionFlowBuf) ? (CVPixelBufferGetBytesPerRow(_visionFlowBuf) / CVPixelBufferGetWidth(_visionFlowBuf)) : 0; // 6396fix2
                                        MTLPixelFormat mf = (bppF == 8) ? MTLPixelFormatRG32Float : (bppF == 16) ? MTLPixelFormatRGBA32Float : MTLPixelFormatInvalid;
                                        if (mf != MTLPixelFormatInvalid && CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _visionFlowBuf, NULL, mf, CVPixelBufferGetWidth(_visionFlowBuf), CVPixelBufferGetHeight(_visionFlowBuf), 0, &flowRef) == kCVReturnSuccess) {
                                            id<MTLTexture> flowTex = CVMetalTextureGetTexture(flowRef);
                                            float vSign = [udTS objectForKey:@"px.tempVisionSign"] ? [udTS floatForKey:@"px.tempVisionSign"] : -1.0f; // 6396
                                            float vScale = [udTS objectForKey:@"px.tempVisionScale"] ? [udTS floatForKey:@"px.tempVisionScale"] : 1.0f; // 6396
                                            float mvS = vSign * vScale / (float)(_visionFlowDiv > 0 ? _visionFlowDiv : 1); // 6396
                                            enc = [cb computeCommandEncoder];
                                            [enc setTexture:flowTex atIndex:0];
                                            [enc setTexture:_texMV atIndex:1];
                                            [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                            [enc setBytes:&mvS length:sizeof(mvS) atIndex:1];
                                            [self dispatch:enc pipe:_visionConvPipe w:sw h:sh];
                                            [enc endEncoding];
                                            enc = [cb computeCommandEncoder]; // 6396 Tiefe aus Vision-MV
                                            [enc setTexture:_texMV atIndex:0];
                                            [enc setTexture:_texDepthFull atIndex:1];
                                            [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                            [enc setBytes:&gmvV length:sizeof(gmvV) atIndex:1];
                                            [self dispatch:enc pipe:_depthParaPipe w:sw h:sh];
                                            [enc endEncoding];
                                            visionMV = YES;
                                            _visionFresh = NO; _visionConverted = YES; // 6410
                                            CFRelease(flowRef);
                                        }
                                    } else if (visionOn && _visionConverted && _texMV && _texDepthFull) {
                                        visionMV = YES; // 6410: kein frisches Flow-Ergebnis -> _texMV/_texDepthFull vom letzten frischen Lauf (inhaltlich identisch zu erneutem Conv desselben Puffers)
                                    }
                                    if (!visionMV) {
                                    if (tMask & 1) { // 6373 est
                                    enc = [cb computeCommandEncoder];
                                    [enc setTexture:_texPrevIn atIndex:0];
                                    [enc setTexture:srcTex atIndex:1];
                                    [enc setTexture:_texMVGrid atIndex:2];
                                    [enc setTexture:_texMVGridPrev atIndex:3]; // 6377
                                    float usePrevF = (_tResetPending || _prevGmErr > 15.0f) ? 0.0f : 1.0f; // 6377
                                    [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                    [enc setBytes:&gsz length:sizeof(gsz) atIndex:1];
                                    [enc setBytes:&usePrevF length:sizeof(usePrevF) atIndex:2];
                                    float dzF = [udTS objectForKey:@"px.tempMVDead"] ? [udTS floatForKey:@"px.tempMVDead"] : 1.0f; // 6379
                                    [enc setBytes:&dzF length:sizeof(dzF) atIndex:3];
                                    float emF = [udTS objectForKey:@"px.tempMVErrMax"] ? [udTS floatForKey:@"px.tempMVErrMax"] : 1.2f; // 6384
                                    [enc setBytes:&emF length:sizeof(emF) atIndex:4];
                                    [self dispatch:enc pipe:_mvEstPipe w:gridW h:gridH]; // 6388
                                    [enc endEncoding];
                                    } // 6373 est zu
                                    if (tMask & 2) { // 6373 smooth
                                    enc = [cb computeCommandEncoder];
                                    [enc setTexture:_texMVGrid atIndex:0];
                                    [enc setTexture:srcTex atIndex:1];
                                    [enc setTexture:_texMVGrid2 atIndex:2];
                                    [enc setBytes:&gsz length:sizeof(gsz) atIndex:0];
                                    [enc setBytes:&isz length:sizeof(isz) atIndex:1];
                                    [self dispatch:enc pipe:_mvSmoothPipe w:gridW h:gridH]; // 6388
                                    [enc endEncoding];
                                    } // 6373 smooth zu
                                    { float aF = _tResetPending ? 1.0f : ([udTS objectForKey:@"px.tempMVAlpha"] ? [udTS floatForKey:@"px.tempMVAlpha"] : 0.45f); // 6376
                                      if (aF < 0.05f) aF = 0.05f;
                                      if (aF > 1.0f) aF = 1.0f;
                                      enc = [cb computeCommandEncoder];
                                      [enc setTexture:_texMVGrid2 atIndex:0];
                                      [enc setTexture:_texMVGridPrev atIndex:1];
                                      [enc setTexture:_texMVGrid3 atIndex:2];
                                      [enc setBytes:&gsz length:sizeof(gsz) atIndex:0];
                                      [enc setBytes:&aF length:sizeof(aF) atIndex:1];
                                      [self dispatch:enc pipe:_mvBlendPipe w:gridW h:gridH]; // 6388
                                      [enc endEncoding]; }
                                    if (tMask & 4) { // 6373 fused
                                    enc = [cb computeCommandEncoder];
                                    [enc setTexture:_texMVGrid3 atIndex:0]; // 6376 (6361: Grid2)
                                    { float mvSignF = [udTS objectForKey:@"px.mvSign"] ? [udTS floatForKey:@"px.mvSign"] : -1.0f; // 6364
                                      float gmvF[2] = { _prevGmX, _prevGmY }; // 6371
                                      [enc setTexture:_texMV atIndex:1];
                                      [enc setTexture:_texDepthFull atIndex:2]; // 6371
                                      [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                      [enc setBytes:&gmvF length:sizeof(gmvF) atIndex:1]; // 6371
                                      [enc setBytes:&mvSignF length:sizeof(mvSignF) atIndex:2];
                                      float dmF = [udTS objectForKey:@"px.tempDepthMix"] ? [udTS floatForKey:@"px.tempDepthMix"] : 0.5f; // 6379
                                      [enc setBytes:&dmF length:sizeof(dmF) atIndex:3];
                                      [self dispatch:enc pipe:_mvExpDepthPipe w:sw h:sh]; [enc endEncoding]; } // 6371
                                    } // 6373 fused zu
                                    { id<MTLBlitCommandEncoder> blitG = [cb blitCommandEncoder]; // 6376 Prev fortfuehren
                                      [blitG copyFromTexture:_texMVGrid3 sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(gridW, gridH, 1) toTexture:_texMVGridPrev destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                                      [blitG endEncoding]; }
                                    denseOn = [udTS objectForKey:@"px.denseFlow"] ? [udTS boolForKey:@"px.denseFlow"] : YES; // 6367/6369fix
                                    mvSignF2 = [udTS objectForKey:@"px.mvSign"] ? [udTS floatForKey:@"px.mvSign"] : -1.0f; // 6367/6369fix
                                    if (denseOn && (tMask & 8)) { // 6373 refine
                                        enc = [cb computeCommandEncoder];
                                        [enc setTexture:_texPrevIn atIndex:0];
                                        [enc setTexture:srcTex atIndex:1];
                                        [enc setTexture:_texMV atIndex:2];
                                        [enc setTexture:_texMVRef atIndex:3];
                                        [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                        [enc setBytes:&mvSignF2 length:sizeof(mvSignF2) atIndex:1];
                                        [self dispatch:enc pipe:_mvRefinePipe w:sw h:sh];
                                        [enc endEncoding];
                                    }
                                    } // 6396 visionMV-else ende
                                    jitOn = [udTS objectForKey:@"px.tempJitter"] ? [udTS boolForKey:@"px.tempJitter"] : NO; // 6363/6369fix
                                    jitSignF = [udTS objectForKey:@"px.jitSign"] ? [udTS floatForKey:@"px.jitSign"] : 1.0f; // 6366/6369fix
                                    if (jitOn && (tMask & 16)) { // 6373 jitter
                                        enc = [cb computeCommandEncoder];
                                        [enc setTexture:srcTex atIndex:0];
                                        [enc setTexture:_texJit atIndex:1];
                                        [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                        [enc setBytes:&jitV length:sizeof(jitV) atIndex:1];
                                        BOOL jitLin = [udTS objectForKey:@"px.tempJitterLin"] ? [udTS boolForKey:@"px.tempJitterLin"] : YES; // 6378
                                        [self dispatch:enc pipe:(jitLin && _jitCopyLinPipe) ? _jitCopyLinPipe : _jitCopyPipe w:sw h:sh]; // 6378
                                        [enc endEncoding];
                                    }
                                    reactiveOn = [udTS objectForKey:@"px.tempReactive"] ? [udTS boolForKey:@"px.tempReactive"] : NO; // 6380
                                    BOOL dbgOn0 = [udTS objectForKey:@"px.debugColors"] ? [udTS boolForKey:@"px.debugColors"] : NO; // 6385
                                    if ((reactiveOn || dbgOn0) && _texReactiveMask && _texDebugMask && _mvMaskPipe) { // 6380/6385
                                        float amtF = [udTS objectForKey:@"px.tempReactiveAmt"] ? [udTS floatForKey:@"px.tempReactiveAmt"] : 2.5f;
                                        float uiF = [udTS objectForKey:@"px.tempReactiveUI"] ? [udTS floatForKey:@"px.tempReactiveUI"] : 0.8f;
                                        enc = [cb computeCommandEncoder];
                                        [enc setTexture:(jitOn ? _texJit : srcTex) atIndex:0];
                                        [enc setTexture:_texPrevIn atIndex:1];
                                        [enc setTexture:(denseOn ? _texMVRef : _texMV) atIndex:2];
                                        [enc setTexture:_texReactiveMaskPrev atIndex:3]; // 6383
                                        [enc setTexture:_texReactiveMask atIndex:4];
                                        [enc setTexture:_texDebugMask atIndex:5]; // 6385
                                        [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                        [enc setBytes:&amtF length:sizeof(amtF) atIndex:1];
                                        [enc setBytes:&uiF length:sizeof(uiF) atIndex:2];
                                        float emaF = _tResetPending ? 1.0f : ([udTS objectForKey:@"px.tempMaskEMA"] ? [udTS floatForKey:@"px.tempMaskEMA"] : 0.5f); // 6383
                                        [enc setBytes:&emaF length:sizeof(emaF) atIndex:3];
                                        [self dispatch:enc pipe:_mvMaskPipe w:sw h:sh];
                                        [enc endEncoding];
                                        if (_texReactiveMask2 && _maskBlurPipe) { // 6381 Blur
                                            enc = [cb computeCommandEncoder];
                                            [enc setTexture:_texReactiveMask atIndex:0];
                                            [enc setTexture:_texReactiveMask2 atIndex:1];
                                            [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                                            [self dispatch:enc pipe:_maskBlurPipe w:sw h:sh];
                                            [enc endEncoding];
                                        }
                                        if (_texReactiveMask2 && _texReactiveMaskPrev) { // 6383 Prev fortschreiben
                                            id<MTLBlitCommandEncoder> blitM = [cb blitCommandEncoder];
                                            [blitM copyFromTexture:_texReactiveMask2 sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(sw, sh, 1) toTexture:_texReactiveMaskPrev destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                                            [blitM endEncoding];
                                        }
                                    }
                                    // 6371: Depth aus fused Expand (kein eigener Depth-Encoder mehr)
                                    } // 6369 kernelsOn-Ende
                                    _tScaler.colorTexture = jitOn ? _texJit : srcTex; // 6361
                                    int tDepthMode = [udTS objectForKey:@"px.tempDepthMode"] ? [udTS integerForKey:@"px.tempDepthMode"] : 0; // 6369
                                    _tScaler.depthTexture = (tDepthMode == 1) ? _texDepthDummy : _texDepthFull; // 6369
                                    _tScaler.motionTexture = denseOn ? _texMVRef : _texMV; // 6367
                                    _tScaler.outputTexture = _tOut1080 ? _texTempOut : _texRcas; // 6370
                                    _tScaler.reactiveMaskTexture = reactiveOn ? (_texReactiveMask2 ? _texReactiveMask2 : _texReactiveMask) : nil; // 6381
                                    float jitScaleF = [udTS objectForKey:@"px.tempJitterScale"] ? [udTS floatForKey:@"px.tempJitterScale"] : 1.0f; // 6379
                                    _tScaler.jitterOffsetX = jitOn ? jx * jitSignF * jitScaleF : 0.0f; // 6379
                                    _tScaler.jitterOffsetY = jitOn ? jy * jitSignF * jitScaleF : 0.0f; // 6379
                                    _tScaler.motionVectorScaleX = 1.0f;
                                    _tScaler.motionVectorScaleY = 1.0f;
                                    int tResetMode = [udTS objectForKey:@"px.tempResetMode"] ? [udTS integerForKey:@"px.tempResetMode"] : 0; // 6369
                                    _tScaler.reset = (tResetMode == 2) ? YES : (_tResetPending || (tResetMode == 0 && (_prevGmErr > 15.0f) && (_tResetCd <= 0))); // 6369
                                    _tResetPending = NO;
                                    if (_tScaler.reset) _tResetCd = 120; // 6360
                                    [_tScaler encodeToCommandBuffer:cb];
                                    id<MTLBlitCommandEncoder> blit1 = [cb blitCommandEncoder];
                                    [blit1 copyFromTexture:srcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(sw, sh, 1) toTexture:_texPrevIn destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                                    [blit1 endEncoding];
                                    useTemp = YES;
                                    // 6412: Stufen-Split – Temporal committet jetzt, CPU encodiert Stufe 2 waehrend GPU Stufe 1 rechnet (gleiche Queue, pixelidentisch)
                                    rendCb1 = cb; [cb commit]; cb = [_queue commandBuffer];
                                                                    }
                            }
                        }
                    }
                    if (!useTemp || _tOut1080) { // 6370: 1080p-Zwischenstufe -> Spatial aufs Panel
                        _scaler.colorTexture = (useTemp && _tOut1080) ? _texTempOut : srcTex; // 6370
                        _scaler.outputTexture = _texRcas;
                        [_scaler encodeToCommandBuffer:cb];
                    }
                    { NSUserDefaults *udC = [NSUserDefaults standardUserDefaults]; // 6400
                      float spatAmt = [udC objectForKey:@"px.tempSpatAmt"] ? [udC floatForKey:@"px.tempSpatAmt"] : 0.6f;
                      float pipAmt = [udC objectForKey:@"px.tempPiperAmt"] ? [udC floatForKey:@"px.tempPiperAmt"] : 0.0f;
                      id<MTLTexture> aiTex = nil; float useAmt = 0.0f;
                      if (useTemp && pipAmt > 0.001f) { // 6402 Piper auch Zwei-Stufen
                          int pw = PXPiperInW(); int ph = PXPiperInH();
                          if (pw > 0 && ph > 0) {
                              if (!_piperInBuf || CVPixelBufferGetWidth(_piperInBuf) != (size_t)pw || CVPixelBufferGetHeight(_piperInBuf) != (size_t)ph) {
                                  if (_piperInBuf) CVPixelBufferRelease(_piperInBuf);
                                  NSDictionary *piperAttrs = @{(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES};
                                  CVPixelBufferCreate(kCFAllocatorDefault, pw, ph, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)piperAttrs, &_piperInBuf);
                              }
                              if (_piperInBuf) {
                                  CVMetalTextureRef inRef = NULL;
                                  if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _piperInBuf, NULL, MTLPixelFormatBGRA8Unorm, pw, ph, 0, &inRef) == kCVReturnSuccess) {
                                      id<MTLTexture> inTex = CVMetalTextureGetTexture(inRef);
                                      uint32_t psz[2] = { (uint32_t)pw, (uint32_t)ph };
                                      float pipGate = [udC objectForKey:@"px.tempPiperGate"] ? [udC floatForKey:@"px.tempPiperGate"] : 2.0f; // 6406
                                      float pipMinMs = [udC objectForKey:@"px.tempPiperMinMs"] ? [udC floatForKey:@"px.tempPiperMinMs"] : 1500.0f; // 6406
                                      CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent(); // 6406
                                      (void)pipGate; BOOL pipGo = ((nowT - _piperLastSubmitT) * 1000.0 >= (double)pipMinMs); // 6406+6410: Submit-Takt wie 6409 (Gate-Bewegung ignoriert, damit Detail-Quelle im Bild unveraendert bleibt; _prevGm speist nur Akkumulation/Warp)
                                      if (pipGo) {
                                          enc = [cb computeCommandEncoder];
                                          [enc setTexture:srcTex atIndex:0];
                                          [enc setTexture:inTex atIndex:1];
                                          [enc setBytes:&psz length:sizeof(psz) atIndex:0];
                                          [self dispatch:enc pipe:_copyHdrPipe w:pw h:ph];
                                          [enc endEncoding];
                                          _piperSubmitPending = YES; _piperAccX = 0.0f; _piperAccY = 0.0f; // 6410: Submit nach Commit/waitUntilCompleted (sonst liest Swift vor GPU-Copy-Ende)
                                      }
                                      CFRelease(inRef);
                                  }
                              }
                          }
                          _piperAccX += _prevGmX; _piperAccY += _prevGmY; // 6401
                          CVPixelBufferRef pb = PXPiperLatest();
                          [[NSUserDefaults standardUserDefaults] setBool:(PXPiperOK() != 0) forKey:@"px.piperOK"];
                          if (pb && PXPiperDivisor() <= 14 && fabsf(_piperAccX) < 48.0f && fabsf(_piperAccY) < 48.0f) { // 6411: Cap zurueck auf 48 wie 6409 (6410s 480 liess den Detail-Warp mit echtem gm bis zu 480px verschieben)
                              size_t bppP = CVPixelBufferGetWidth(pb) ? (CVPixelBufferGetBytesPerRow(pb) / CVPixelBufferGetWidth(pb)) : 0;
                              MTLPixelFormat pf = (bppP == 4) ? MTLPixelFormatBGRA8Unorm : (bppP == 8) ? MTLPixelFormatRG32Float : (bppP == 16) ? MTLPixelFormatRGBA32Float : MTLPixelFormatInvalid;
                              CVMetalTextureRef outRef = NULL;
                              if (pf != MTLPixelFormatInvalid && CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, pb, NULL, pf, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &outRef) == kCVReturnSuccess) {
                                  aiTex = CVMetalTextureGetTexture(outRef);
                                  useAmt = pipAmt;
                                  CFRelease(outRef);
                              }
                          }
                      }
                      if (!aiTex && useTemp && spatAmt > 0.001f && _texSpatOut && _scaler && _detailPipe) { // 6400 Spatial-Detail (beide Modi)
                          _scaler.colorTexture = srcTex;
                          _scaler.outputTexture = _texSpatOut;
                          [_scaler encodeToCommandBuffer:cb];
                          aiTex = _texSpatOut;
                          useAmt = spatAmt;
                      }
                      if (aiTex && useAmt > 0.001f && _detailPipe && _texRcas) {
                          if (!_texDetail || _detW != outW || _detH != outH || _detFmt != _texRcas.pixelFormat) { _texDetail = nil; MTLTextureDescriptor *td2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_texRcas.pixelFormat width:outW height:outH mipmapped:NO]; td2.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; td2.storageMode = MTLStorageModePrivate; _texDetail = [_device newTextureWithDescriptor:td2]; _detW = outW; _detH = outH; _detFmt = _texRcas.pixelFormat; }
                          if (_texDetail) {
                              float detFloor2 = [udC objectForKey:@"px.detailFloor"] ? [udC floatForKey:@"px.detailFloor"] : 0.002f;
                              uint32_t csz[2] = { (uint32_t)outW, (uint32_t)outH };
                              enc = [cb computeCommandEncoder];
                              [enc setTexture:_texRcas atIndex:0];
                              [enc setTexture:aiTex atIndex:1];
                              [enc setTexture:_texDetail atIndex:2];
                              [enc setBytes:&csz length:sizeof(csz) atIndex:0];
                              [enc setBytes:&useAmt length:sizeof(useAmt) atIndex:1];
                              [enc setBytes:&detFloor2 length:sizeof(detFloor2) atIndex:2];
                              if (aiTex == _texSpatOut || !_detailWarpPipe) { [self dispatch:enc pipe:_detailPipe w:outW h:outH]; } // 6401 Spatial ohne Warp
                              else { float wMul = [udC objectForKey:@"px.tempPiperWarp"] ? [udC floatForKey:@"px.tempPiperWarp"] : -1.0f; float wv[2] = { _piperAccX * wMul / (float)outW, _piperAccY * wMul / (float)outH }; [enc setBytes:&wv length:sizeof(wv) atIndex:3]; [self dispatch:enc pipe:_detailWarpPipe w:outW h:outH]; } // 6401
                              [enc endEncoding];
                              id<MTLBlitCommandEncoder> blitS = [cb blitCommandEncoder];
                              [blitS copyFromTexture:_texDetail sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(outW, outH, 1) toTexture:_texRcas destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                              [blitS endEncoding];
                          }
                      } }
                }
            }
        }

        // 3. FSR1 RCAS sharpening (PXPlay default fsrSharpening 0.2 -> exp2(-0.2))
        uint32_t outSize[2] = { (uint32_t)outW, (uint32_t)outH };
        { BOOL dbgOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.debugColors"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.debugColors"] : NO; // 6385
          if (dbgOn && _texDebugMask && _dbgOverlayPipe && _texRcas) {
              if (!_texDbgOut || _texDbgOut.width != (NSUInteger)outW || _texDbgOut.height != (NSUInteger)outH || _texDbgOut.pixelFormat != _texRcas.pixelFormat) { _texDbgOut = nil; MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_texRcas.pixelFormat width:outW height:outH mipmapped:NO]; od.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; od.storageMode = MTLStorageModePrivate; _texDbgOut = [_device newTextureWithDescriptor:od]; }
              if (_texDbgOut) { enc = [cb computeCommandEncoder]; [enc setTexture:_texRcas atIndex:0]; [enc setTexture:_texDebugMask atIndex:1]; [enc setTexture:_texDbgOut atIndex:2]; [enc setBytes:&outSize length:sizeof(outSize) atIndex:0]; [self dispatch:enc pipe:_dbgOverlayPipe w:outW h:outH]; [enc endEncoding]; id<MTLBlitCommandEncoder> blitD = [cb blitCommandEncoder]; [blitD copyFromTexture:_texDbgOut sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(outW, outH, 1) toTexture:_texRcas destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)]; [blitD endEncoding]; }
          } } // 6385
        // 6227: Staerke aus px.fsr1Sharpness (0..1, kleiner = schaerfer).
        // 6319: 1.0 = RCAS komplett aus (reiner MetalFX-Pfad, keine Schaerfung).
        float rcasPref = 0.2f;
        NSNumber *rcasNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.fsr1Sharpness"];
        if (rcasNum) rcasPref = [rcasNum floatValue];
        // 6236: Bereich nach oben geoeffnet (negativ = staerker als RCAS-Maximum)
        if (rcasPref < -0.6f) rcasPref = -0.6f;
        if (rcasPref > 1.0f) rcasPref = 1.0f;
        id<MTLTexture> storeTex = preSharpTex;
        if (rcasPref < 0.999f) {
            float rcasSharp = exp2f(-rcasPref);
            enc = [cb computeCommandEncoder];
            [enc setTexture:preSharpTex atIndex:0];
            [enc setTexture:_texFinal atIndex:1];
            [enc setBytes:&rcasSharp length:sizeof(rcasSharp) atIndex:0];
            [enc setBytes:&outSize length:sizeof(outSize) atIndex:1];
            [self dispatch:enc pipe:_rcasPipe w:outW h:outH];
            [enc endEncoding];
            storeTex = _texFinal;
        }

        // 6329: Global-Motion-Schätzung (Opt-in px.flowAA, ersetzt den Vision-Flow aus
        // 6328 - dessen Initialisierer im SDK nicht verfuegbar sind). Blocksuche auf
        // skalierten BGRA-Puffern (Skala px.flowScale, Default 0.5): Vorlage aus der
        // Bildmitte des Vorframes wird im aktuellen Frame gesucht (grob->fein).
        // Ergebnis = globaler Shift in Ausgabepixeln fuer den Warp-Kernel.
        BOOL gmOk = NO;
        int gmShiftX = 0, gmShiftY = 0;
        BOOL tileOk = NO; // 6335
        float tileShifts[40][2]; // 6335: 8x5 in Ausgabepixeln
        float gmErrAvg = 999.0f; // 6341
        {
            NSUserDefaults *udF2 = [NSUserDefaults standardUserDefaults];
            BOOL flowOnPre = [udF2 objectForKey:@"px.flowAA"] ? [udF2 boolForKey:@"px.flowAA"] : NO;
            BOOL tileFlowOn = [udF2 objectForKey:@"px.tileFlow"] ? [udF2 boolForKey:@"px.tileFlow"] : NO; // 6335
            if (flowOnPre && _gmPipe && _prevSrcPB && src) {
                float fscale = [udF2 objectForKey:@"px.flowScale"] ? [udF2 floatForKey:@"px.flowScale"] : 0.35f; // 6330
                if (fscale < 0.1f) fscale = 0.1f;
                if (fscale > 1.0f) fscale = 1.0f;
                CFAbsoluteTime ft0 = CFAbsoluteTimeGetCurrent();
                CIImage *ciA = [CIImage imageWithCVPixelBuffer:_prevSrcPB];
                CIImage *ciB = [CIImage imageWithCVPixelBuffer:src];
                CVPixelBufferRef pbA = NULL, pbB = NULL;
                if (ciA && ciB) {
                    int fw2 = (int)lround(CVPixelBufferGetWidth(src) * fscale);
                    int fh2 = (int)lround(CVPixelBufferGetHeight(src) * fscale);
                    if (fw2 >= 64 && fh2 >= 48) {
                        if (!_flowCtx) _flowCtx = [CIContext contextWithMTLDevice:_device options:nil];
                        CGAffineTransform tr = CGAffineTransformMakeScale(fscale, fscale);
                        CIImage *sA = [ciA imageByApplyingTransform:tr];
                        CIImage *sB = [ciB imageByApplyingTransform:tr];
                        if (!_flowPbA || _flowPbW != fw2 || _flowPbH != fh2) { // 6330: Pool statt Create pro Frame
                            if (_flowPbA) { CFRelease(_flowPbA); _flowPbA = NULL; }
                            if (_flowPbB) { CFRelease(_flowPbB); _flowPbB = NULL; }
                            if (CVPixelBufferCreate(kCFAllocatorDefault, fw2, fh2, kCVPixelFormatType_32BGRA, NULL, &_flowPbA) == kCVReturnSuccess &&
                                CVPixelBufferCreate(kCFAllocatorDefault, fw2, fh2, kCVPixelFormatType_32BGRA, NULL, &_flowPbB) == kCVReturnSuccess) {
                                _flowPbW = fw2; _flowPbH = fh2;
                            } else {
                                if (_flowPbA) { CFRelease(_flowPbA); _flowPbA = NULL; }
                                if (_flowPbB) { CFRelease(_flowPbB); _flowPbB = NULL; }
                            }
                        }
                        pbA = _flowPbA; pbB = _flowPbB;
                        if (pbA && pbB) {
                            [_flowCtx render:sA toCVPixelBuffer:pbA];
                            [_flowCtx render:sB toCVPixelBuffer:pbB];
                            CVPixelBufferLockBaseAddress(pbA, kCVPixelBufferLock_ReadOnly);
                            CVPixelBufferLockBaseAddress(pbB, kCVPixelBufferLock_ReadOnly);
                            const uint8_t *pa = (const uint8_t *)CVPixelBufferGetBaseAddress(pbA);
                            const uint8_t *pb = (const uint8_t *)CVPixelBufferGetBaseAddress(pbB);
                            size_t stA = CVPixelBufferGetBytesPerRow(pbA), stB = CVPixelBufferGetBytesPerRow(pbB);
                            int tw = fw2 / 2 < 240 ? fw2 / 2 : 240;
                            int th = fh2 / 2 < 135 ? fh2 / 2 : 135;
                            int tx0 = (fw2 - tw) / 2, ty0 = (fh2 - th) / 2;
                            int bestDx = 0, bestDy = 0; long bestErr = ((long)1 << 60);
                            for (int pass = 0; pass < 2; pass++) {
                                int range = pass == 0 ? 24 : 3; // 6330
                                int step = pass == 0 ? 4 : 1;
                                int cdx = bestDx, cdy = bestDy;
                                for (int dy = -range; dy <= range; dy += step) {
                                    for (int dx = -range; dx <= range; dx += step) {
                                        int cx = cdx + dx, cy = cdy + dy;
                                        if (tx0 + cx < 0 || ty0 + cy < 0 || tx0 + cx + tw > fw2 || ty0 + cy + th > fh2) continue;
                                        long err = 0;
                                        for (int y = 0; y < th; y += 4) { // 6330
                                            const uint8_t *ra = pa + (size_t)(ty0 + y) * stA + (size_t)tx0 * 4;
                                            const uint8_t *rb = pb + (size_t)(ty0 + cy + y) * stB + (size_t)(tx0 + cx) * 4;
                                            for (int x = 0; x < tw; x += 4) { // 6330
                                                int la = (ra[x * 4 + 2] * 77 + ra[x * 4 + 1] * 150 + ra[x * 4] * 29) >> 8;
                                                int lb = (rb[x * 4 + 2] * 77 + rb[x * 4 + 1] * 150 + rb[x * 4] * 29) >> 8;
                                                err += llabs((long)la - (long)lb);
                                                if (err >= bestErr) break;
                                            }
                                            if (err >= bestErr) break;
                                        }
                                        if (err < bestErr) { bestErr = err; bestDx = cx; bestDy = cy; }
                                    }
                                }
                            }
                            { // 6335: Kachel-Suche, Seed = globaler Shift (bestDx/bestDy, Puffer noch gelockt)
                                long nsampG = (long)((tw + 3) / 4) * ((th + 3) / 4);
                                if (tileFlowOn && nsampG > 0 && bestErr / nsampG < 24) {
                                    float scX = CVPixelBufferGetWidth(src) / (float)fw2;
                                    float scY = CVPixelBufferGetHeight(src) / (float)fh2;
                                    const int GX = 8, GY = 5;
                                    int okCount = 0;
                                    for (int gy = 0; gy < GY; gy++) {
                                        for (int gx = 0; gx < GX; gx++) {
                                            int tx0 = gx * fw2 / GX, ty0 = gy * fh2 / GY;
                                            int pw = (gx == GX - 1) ? fw2 - tx0 : fw2 / GX;
                                            int ph = (gy == GY - 1) ? fh2 - ty0 : fh2 / GY;
                                            int bdx = bestDx, bdy = bestDy; long berr = ((long)1 << 60);
                                            for (int pass = 0; pass < 2; pass++) {
                                                int range = pass == 0 ? 12 : 3;
                                                int step = pass == 0 ? 4 : 1;
                                                int cdx = bdx, cdy = bdy;
                                                for (int dy = -range; dy <= range; dy += step) {
                                                    for (int dx = -range; dx <= range; dx += step) {
                                                        int cx = cdx + dx, cy = cdy + dy;
                                                        if (tx0 + cx < 0 || ty0 + cy < 0 || tx0 + cx + pw > fw2 || ty0 + cy + ph > fh2) continue;
                                                        long err = 0;
                                                        for (int y = 0; y < ph; y += 4) {
                                                            const uint8_t *ra = pa + (size_t)(ty0 + y) * stA + (size_t)tx0 * 4;
                                                            const uint8_t *rb = pb + (size_t)(ty0 + cy + y) * stB + (size_t)(tx0 + cx) * 4;
                                                            for (int x = 0; x < pw; x += 4) {
                                                                int la = (ra[x * 4 + 2] * 77 + ra[x * 4 + 1] * 150 + ra[x * 4] * 29) >> 8;
                                                                int lb = (rb[x * 4 + 2] * 77 + rb[x * 4 + 1] * 150 + rb[x * 4] * 29) >> 8;
                                                                err += llabs((long)la - (long)lb);
                                                                if (err >= berr) break;
                                                            }
                                                            if (err >= berr) break;
                                                        }
                                                        if (err < berr) { berr = err; bdx = cx; bdy = cy; }
                                                    }
                                                }
                                            }
                                            long nsT = (long)((pw + 3) / 4) * ((ph + 3) / 4);
                                            if (nsT > 0 && berr / nsT < 28) {
                                                tileShifts[gy * GX + gx][0] = bdx * scX;
                                                tileShifts[gy * GX + gx][1] = bdy * scY;
                                                okCount++;
                                            } else {
                                                tileShifts[gy * GX + gx][0] = bestDx * scX;
                                                tileShifts[gy * GX + gx][1] = bestDy * scY;
                                            }
                                        }
                                    }
                                    tileOk = okCount >= 30; // 6335: sonst globaler Pfad
                                }
                            }
                            CVPixelBufferUnlockBaseAddress(pbA, kCVPixelBufferLock_ReadOnly);
                            CVPixelBufferUnlockBaseAddress(pbB, kCVPixelBufferLock_ReadOnly);
                            long nsamp = (long)((tw + 3) / 4) * ((th + 3) / 4); // 6330
                            if (nsamp > 0) gmErrAvg = bestErr / (float)nsamp; _prevGmErr = gmErrAvg; // 6358 // 6341
                            if (nsamp > 0 && bestErr / nsamp < 24) {
                                gmOk = YES;
                                gmShiftX = (int)lround(bestDx * (CVPixelBufferGetWidth(src) / (float)fw2));
                                gmShiftY = (int)lround(bestDy * (CVPixelBufferGetHeight(src) / (float)fh2)); _prevGmX = gmShiftX * ((float)sw / (float)outW); _prevGmY = gmShiftY * ((float)sh / (float)outH); // 6358
                            }
                        }
                    }
                }
                // 6330: Pool-Puffer bleiben erhalten (kein Release pro Frame)
                double fms = (CFAbsoluteTimeGetCurrent() - ft0) * 1000.0;
                _flowMsEma = _flowMsEma * 0.9 + fms * 0.1;
                [udF2 setDouble:_flowMsEma forKey:@"px.flowMsAvg"];
            }
        }

        // 6324: Temporal Anti-Shimmer (Opt-in, Standard aus). Bewegungsadaptiver
        // History-Blend auf dem Skalierungs-Ergebnis: statische/ruhige Pixel
        // akkumulieren die Vorgeschichte (Krabbeln/Rauschen leiser), bewegte Pixel
        // (grosse Differenz zur History) nehmen das aktuelle Bild 1:1. Kein MV noetig;
        // Szenenschnitte fallen durch die Differenz-Ablehnung automatisch auf alpha=1.
        {
            NSUserDefaults *udT = [NSUserDefaults standardUserDefaults];
            BOOL tmpOn = gmOk || ([udT objectForKey:@"px.temporalAA"] ? [udT boolForKey:@"px.temporalAA"] : NO); // 6329
            if (tmpOn && (_tmpPipe || _flowPipe) && storeTex) {
                float tmpStr = [udT objectForKey:@"px.temporalAAStrength"] ? [udT floatForKey:@"px.temporalAAStrength"] : 0.5f;
                if (tmpStr < 0.0f) tmpStr = 0.0f;
                if (tmpStr > 1.0f) tmpStr = 1.0f;
                int tw = (int)storeTex.width, th = (int)storeTex.height;
                MTLPixelFormat tfmt = storeTex.pixelFormat;
                if (!_texTmpHist[0] || _tmpHistW != tw || _tmpHistH != th || _tmpHistFmt != tfmt) {
                    _texTmpHist[0] = nil; _texTmpHist[1] = nil;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tfmt width:tw height:th mipmapped:NO];
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td.storageMode = MTLStorageModePrivate;
                    _texTmpHist[0] = [_device newTextureWithDescriptor:td];
                    _texTmpHist[1] = [_device newTextureWithDescriptor:td];
                    _tmpHistW = tw; _tmpHistH = th; _tmpHistFmt = tfmt; _tmpHistIdx = 0; _tmpReady = NO;
                }
                if (_texTmpHist[0] && _texTmpHist[1] && tmpStr > 0.001f) {
                    id<MTLTexture> histPrev = _texTmpHist[_tmpHistIdx];
                    id<MTLTexture> histCur = _texTmpHist[_tmpHistIdx ^ 1];
                    uint32_t tsz[2] = { (uint32_t)tw, (uint32_t)th };
                    float effStr = _tmpReady ? tmpStr : 0.0f;
                    { // 6341: Fast-Motion-Fallback
                        int mm = abs(gmShiftX) + abs(gmShiftY);
                        float motF = 1.0f;
                        if (mm > 24) motF = fmaxf(0.0f, fminf(1.0f, 1.0f - (mm - 24) / 70.0f));
                        if (gmErrAvg > 15.0f) motF = 0.0f;
                        effStr *= motF;
                    }
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:histPrev atIndex:1];
                    if (tileOk && _tilePipe) { // 6335: Kachel-Warp
                        [enc setTexture:histCur atIndex:2];
                        [enc setBytes:&effStr length:sizeof(effStr) atIndex:0];
                        [enc setBytes:&tsz length:sizeof(tsz) atIndex:1];
                        [enc setBytes:&tileShifts length:sizeof(tileShifts) atIndex:2];
                        [self dispatch:enc pipe:_tilePipe w:tw h:th];
                    } else if (gmOk && _gmPipe) { // 6329: Global-Motion-warpte History
                        int32_t gsh[2] = { gmShiftX, gmShiftY };
                        [enc setTexture:histCur atIndex:2];
                        [enc setBytes:&effStr length:sizeof(effStr) atIndex:0];
                        [enc setBytes:&tsz length:sizeof(tsz) atIndex:1];
                        [enc setBytes:&gsh length:sizeof(gsh) atIndex:2];
                        [self dispatch:enc pipe:_gmPipe w:tw h:th];
                    } else {
                        [enc setTexture:histCur atIndex:2];
                        [enc setBytes:&effStr length:sizeof(effStr) atIndex:0];
                        [enc setBytes:&tsz length:sizeof(tsz) atIndex:1];
                        [self dispatch:enc pipe:_tmpPipe w:tw h:th];
                    }
                    [enc endEncoding];
                    _tmpHistIdx ^= 1;
                    _tmpReady = YES;
                    storeTex = histCur;
                }
            }
        }

        // 6328: Vorframe fuer den naechsten Flow-Lauf merken
        if (_prevSrcPB) { CFRelease(_prevSrcPB); _prevSrcPB = NULL; }
        if (tileOk || gmOk) memcpy(_prevTileShifts, tileShifts, sizeof(_prevTileShifts)); else memset(_prevTileShifts, 0, sizeof(_prevTileShifts)); // 6357
        if (src) _prevSrcPB = (CVPixelBufferRef)CFRetain(src);

        // 6230: wenn die Zielgroesse kleiner ist, selbst mit Lanczos verkleinern
        if (storeW != outW || storeH != outH) {
            if (!_texMagView || _magViewW != storeW || _magViewH != storeH) {
                _texMagView = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                _texMagView = [_device newTextureWithDescriptor:td];
                _magViewW = storeW;
                _magViewH = storeH;
            }
            if (_texMagView) {
                MPSImageLanczosScale *ls = [[MPSImageLanczosScale alloc] initWithDevice:_device];
                [ls encodeToCommandBuffer:cb sourceTexture:storeTex destinationTexture:_texMagView];
                storeTex = _texMagView;
            }
        }

        // 6251: zweite, schwache RCAS-Stufe GENAU auf der Anzeige-Zielgroesse.
        // Die erste RCAS laeuft bei 3840x2160; der Downscale danach nimmt einen
        // Teil der Schaerfung wieder weg. Diese Stufe stellt sie auf 2732x1537
        // wieder her, mit demselben Halo-Clamp. Nur wenn wirklich verkleinert
        // wurde (sonst waere es eine ungewollte Doppel-Schaerfung).
        float postPref = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicPostSharp"]
                       ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicPostSharp"] : 0.0f;
        if (postPref < -0.6f) postPref = -0.6f;
        if (postPref > 1.0f) postPref = 1.0f;
        if (fabsf(postPref) > 0.005f && (storeW != outW || storeH != outH)) {
            if (!_texPost || _postW != storeW || _postH != storeH) {
                _texPost = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texPost = [_device newTextureWithDescriptor:td];
                _postW = storeW;
                _postH = storeH;
            }
            if (_texPost) {
                uint32_t postSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
                float postSharp = exp2f(-postPref);
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texPost atIndex:1];
                [enc setBytes:&postSharp length:sizeof(postSharp) atIndex:0];
                [enc setBytes:&postSize length:sizeof(postSize) atIndex:1];
                [self dispatch:enc pipe:_rcasPipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texPost;
            }
        }

        // 6264: kantenbasiertes Anti-Aliasing (SMAA-artig, konservativ).
        // Nur mittlere Kanten werden entlang der Kante geglaettet; Flächen und
        // starke Konturen bleiben unangetastet. Danach laeuft die Entkoernung.
        BOOL smaaOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.smaa"]
                    ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.smaa"] : NO;
        smaaOn = smaaOn && _smaaReady;
        BOOL aaOn = [[NSUserDefaults standardUserDefaults] integerForKey:@"px.edgeAA"] != 0;
        if (smaaOn) aaOn = NO; // nicht doppelt glaetten
        float aaStr = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.aaStrength"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.aaStrength"] : 0.55f;
        if (aaStr < 0.0f) aaStr = 0.0f;
        if (aaStr > 1.0f) aaStr = 1.0f;
        // 6279: auch im 10-Bit-HDR-Pfad anwenden. Der Pass schreibt float4 in
        // dieselbe Zielformat-Familie; sauber fuer RGBA8 und BGR10A2.
        BOOL aaFmtOK = (_intermediateFormat == MTLPixelFormatRGBA8Unorm ||
                        _intermediateFormat == MTLPixelFormatBGR10A2Unorm ||
                         _intermediateFormat == MTLPixelFormatRGBA16Float);
        if (aaOn && _aaPipe && aaFmtOK) {
            if (!_texAA || _aaW != storeW || _aaH != storeH) {
                _texAA = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texAA = [_device newTextureWithDescriptor:td];
                _aaW = storeW;
                _aaH = storeH;
            }
            if (_texAA) {
                uint32_t aaSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texAA atIndex:1];
                [enc setBytes:&aaSize length:sizeof(aaSize) atIndex:0];
                [enc setBytes:&aaStr length:sizeof(aaStr) atIndex:1];
                [self dispatch:enc pipe:_aaPipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texAA;
            }
        }

        // 6283: SMAA 1x (Edges -> Weights -> Neighborhood Blend).
        // 6311: entfaellt, wenn bereits auf Quellaufloesung geglaettet wurde.
        BOOL smaaPostOn = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.smaaPost"]
                        ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.smaaPost"] : YES;
        if (smaaOn && (!smaaPreDone || smaaPostOn)) {
            if (!_texSmaaEdges || _smaaW != storeW || _smaaH != storeH) {
                _texSmaaEdges = nil;
                _texSmaaWeights = nil;
                _texSmaaOut = nil;
                MTLTextureDescriptor *ed = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                 width:storeW height:storeH mipmapped:NO];
                ed.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                ed.storageMode = MTLStorageModePrivate;
                _texSmaaEdges = [_device newTextureWithDescriptor:ed];
                MTLTextureDescriptor *wd = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                 width:storeW height:storeH mipmapped:NO];
                wd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                wd.storageMode = MTLStorageModePrivate;
                _texSmaaWeights = [_device newTextureWithDescriptor:wd];
                MTLTextureDescriptor *od = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:storeW height:storeH mipmapped:NO];
                od.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                od.storageMode = MTLStorageModePrivate;
                _texSmaaOut = [_device newTextureWithDescriptor:od];
                _smaaW = storeW; _smaaH = storeH;
            }
            if (_texSmaaEdges && _texSmaaWeights && _texSmaaOut) {
                uint32_t sz[2] = { (uint32_t)storeW, (uint32_t)storeH };
                int q = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.smaaQuality"];
                if (q < 0) q = 0;
                if (q > 3) q = 3;
                float threshold = (q == 0) ? 0.10f : ((q == 1) ? 0.075f : 0.05f);
                int maxSteps = (q == 0) ? 4 : ((q == 1) ? 8 : ((q == 2) ? 16 : 32));
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texSmaaEdges atIndex:1];
                [enc setBytes:&sz length:sizeof(sz) atIndex:0];
                [enc setBytes:&threshold length:sizeof(threshold) atIndex:1];
                [self dispatch:enc pipe:_smaaEdgePipe w:storeW h:storeH];
                [enc endEncoding];

                float m[4] __attribute__((aligned(16))) = { 1.0f / (float)storeW, 1.0f / (float)storeH,
                               (float)storeW, (float)storeH };
                enc = [cb computeCommandEncoder];
                [enc setTexture:_texSmaaEdges atIndex:0];
                [enc setTexture:_texSmaaArea atIndex:1];
                [enc setTexture:_texSmaaSearch atIndex:2];
                [enc setTexture:_texSmaaWeights atIndex:3];
                [enc setBytes:&m length:sizeof(m) atIndex:0];
                [enc setBytes:&maxSteps length:sizeof(maxSteps) atIndex:1];
                [self dispatch:enc pipe:_smaaWeightPipe w:storeW h:storeH];
                [enc endEncoding];

                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texSmaaWeights atIndex:1];
                [enc setTexture:_texSmaaOut atIndex:2];
                [enc setBytes:&m length:sizeof(m) atIndex:0];
                [self dispatch:enc pipe:_smaaFinalPipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texSmaaOut;
            }
        }

        // 6290: kantenadaptives Sharpening auf der finalen Groesse.
        float adAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.adaptiveSharp"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.adaptiveSharp"] : 0.0f;
        if (adAmt < 0.0f) adAmt = 0.0f;
        if (adAmt > 1.0f) adAmt = 1.0f;
        if (adAmt > 0.005f && _adaptPipe) {
            if (!_texAdapt || _adaptW != storeW || _adaptH != storeH) {
                _texAdapt = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texAdapt = [_device newTextureWithDescriptor:td];
                _adaptW = storeW; _adaptH = storeH;
            }
            if (_texAdapt) {
                uint32_t asz[2] = { (uint32_t)storeW, (uint32_t)storeH };
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texAdapt atIndex:1];
                [enc setBytes:&asz length:sizeof(asz) atIndex:0];
                [enc setBytes:&adAmt length:sizeof(adAmt) atIndex:1];
                [self dispatch:enc pipe:_adaptPipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texAdapt;
            }
        }

        // 6307: Luma-Refine auf Ausgabegroesse (hallo-begrenzt).
        float rfAmt = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.refine"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.refine"] : 0.0f;
        if (rfAmt < 0.0f) rfAmt = 0.0f;
        if (rfAmt > 1.0f) rfAmt = 1.0f;
        if (rfAmt > 0.005f && _refinePipe) {
            if (!_texRefine || _refineW != storeW || _refineH != storeH) {
                _texRefine = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texRefine = [_device newTextureWithDescriptor:td];
                _refineW = storeW; _refineH = storeH;
            }
            if (_texRefine) {
                uint32_t rsz[2] = { (uint32_t)storeW, (uint32_t)storeH };
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texRefine atIndex:1];
                [enc setBytes:&rsz length:sizeof(rsz) atIndex:0];
                [enc setBytes:&rfAmt length:sizeof(rfAmt) atIndex:1];
                [self dispatch:enc pipe:_refinePipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texRefine;
            }
        }

        // 6241: Entkoernung NACH der Skalierung. Messung vom 12.12.: die Stufe
        // vor der KI (6233) veraendert das fertige Bild nicht messbar (dn 0 vs 2
        // = +1,4 %, also im Rauschen) - das Modell erzeugt die Koernung neu.
        // Hier wirkt sie dort, wo sie sichtbar ist (2732x1537), ohne Texturverlust
        // an Kanten (Flaechenmaske).
        float dnOut = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.magicDenoiseOut"]
                    ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.magicDenoiseOut"] : 0.0f;
        if (dnOut < 0.0f) dnOut = 0.0f;
        if (dnOut > 2.0f) dnOut = 2.0f;
        // 6294: dnOut auch im 10-Bit-HDR-Pfad. Der Denoiser arbeitet auf
        // float4 und die Zieltextur uebernimmt das Zwischenformat.
        BOOL dnFmtOK = (_intermediateFormat == MTLPixelFormatRGBA8Unorm ||
                        _intermediateFormat == MTLPixelFormatBGR10A2Unorm ||
                         _intermediateFormat == MTLPixelFormatRGBA16Float);
        if (dnOut > 0.005f && _dnPipe && dnFmtOK) {
            if (!_texDnOut || _dnOutW != storeW || _dnOutH != storeH) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:_intermediateFormat
                                                 width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texDnOut = [_device newTextureWithDescriptor:td];
                _texDnOut2 = [_device newTextureWithDescriptor:td];
                _dnOutW = storeW;
                _dnOutH = storeH;
            }
            if (_texDnOut) {
                uint32_t dnOutSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
                float o1 = dnOut > 1.0f ? 1.0f : dnOut;
                enc = [cb computeCommandEncoder];
                [enc setTexture:storeTex atIndex:0];
                [enc setTexture:_texDnOut atIndex:1];
                [enc setBytes:&dnOutSize length:sizeof(dnOutSize) atIndex:0];
                [enc setBytes:&o1 length:sizeof(o1) atIndex:1];
                [enc setBytes:&dnLo length:sizeof(dnLo) atIndex:2];
                [enc setBytes:&dnHi length:sizeof(dnHi) atIndex:3];
                [self dispatch:enc pipe:_dnPipe w:storeW h:storeH];
                [enc endEncoding];
                storeTex = _texDnOut;
                if (dnOut > 1.0f && _texDnOut2) {
                    float o2 = dnOut - 1.0f;
                    if (o2 > 1.0f) o2 = 1.0f;
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:_texDnOut atIndex:0];
                    [enc setTexture:_texDnOut2 atIndex:1];
                    [enc setBytes:&dnOutSize length:sizeof(dnOutSize) atIndex:0];
                    [enc setBytes:&o2 length:sizeof(o2) atIndex:1];
                    [enc setBytes:&dnLo length:sizeof(dnLo) atIndex:2];
                    [enc setBytes:&dnHi length:sizeof(dnHi) atIndex:3];
                    [self dispatch:enc pipe:_dnPipe w:storeW h:storeH];
                    [enc endEncoding];
                    storeTex = _texDnOut2;
                }
            }
        }

        // 6337: Detail-Transfer (Opt-in px.detailAmt, Default 0). Hochfrequenz der
        // eigenen Textur mit Rauschschwelle wird addiert (kein Sync, kein Clamp-Verlust).
        {
            NSUserDefaults *udD = [NSUserDefaults standardUserDefaults];
            float detAmt = [udD objectForKey:@"px.detailAmt"] ? [udD floatForKey:@"px.detailAmt"] : 0.0f;
            if (detAmt > 0.001f && _detailPipe && storeTex) {
                float detFloor = [udD objectForKey:@"px.detailFloor"] ? [udD floatForKey:@"px.detailFloor"] : 0.008f;
                if (!_texDetail || _detW != storeW || _detH != storeH || _detFmt != storeTex.pixelFormat) {
                    _texDetail = nil;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storeTex.pixelFormat width:storeW height:storeH mipmapped:NO];
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td.storageMode = MTLStorageModePrivate;
                    _texDetail = [_device newTextureWithDescriptor:td];
                    _detW = storeW; _detH = storeH; _detFmt = storeTex.pixelFormat;
                }
                if (_texDetail) {
                    uint32_t detSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:storeTex atIndex:1];
                    [enc setTexture:_texDetail atIndex:2];
                    [enc setBytes:&detSize length:sizeof(detSize) atIndex:0];
                    [enc setBytes:&detAmt length:sizeof(detAmt) atIndex:1];
                    [enc setBytes:&detFloor length:sizeof(detFloor) atIndex:2];
                    [self dispatch:enc pipe:_detailPipe w:storeW h:storeH];
                    [enc endEncoding];
                    storeTex = _texDetail;
                }
            }
        }

        // 6353: Lokaler Kontrast (Opt-in px.localContrast, Default 0)
        {
            NSUserDefaults *udLC = [NSUserDefaults standardUserDefaults];
            float lcAmt = [udLC objectForKey:@"px.localContrast"] ? [udLC floatForKey:@"px.localContrast"] : 0.0f;
            if (lcAmt > 0.001f && _lcPipe && storeTex) {
                if (!_texLC || _lcW != storeW || _lcH != storeH || _lcFmt != storeTex.pixelFormat) {
                    _texLC = nil;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storeTex.pixelFormat width:storeW height:storeH mipmapped:NO];
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td.storageMode = MTLStorageModePrivate;
                    _texLC = [_device newTextureWithDescriptor:td];
                    _lcW = storeW; _lcH = storeH; _lcFmt = storeTex.pixelFormat;
                }
                if (_texLC) {
                    uint32_t lcSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:_texLC atIndex:1];
                    [enc setBytes:&lcSize length:sizeof(lcSize) atIndex:0];
                    [enc setBytes:&lcAmt length:sizeof(lcAmt) atIndex:1];
                    [self dispatch:enc pipe:_lcPipe w:storeW h:storeH];
                    [enc endEncoding];
                    storeTex = _texLC;
                }
            }
        }

        // 6354: Auto-Belichtung (Opt-in px.autoGain, Default aus). Ziel: Top-Helligkeit
        // konstant -> Sonne dunkelt ab, Schatten/Wolken bleiben, ohne Pumpen (EMA).
        {
            NSUserDefaults *udAG = [NSUserDefaults standardUserDefaults];
            BOOL autoOn = [udAG objectForKey:@"px.autoGain"] ? [udAG boolForKey:@"px.autoGain"] : NO;
            if (!autoOn) {
                _autoFactor = 1.0f;
                [udAG setDouble:1.0 forKey:@"px.autoFactorLive"]; // 6354fix
            } else {
                if (_autoFactor < 0.01f) _autoFactor = 1.0f;
                if (!_atmBuf) {
                    _atmBuf = [_device newBufferWithLength:64 * 36 * sizeof(float) * 4 options:MTLResourceStorageModeShared];
                }
                _autoTick++;
                if ((_autoTick % 20) == 0 && _atmBuf) {
                    const float *ab2 = (const float *)[_atmBuf contents];
                    if (ab2) {
                        float mxL = 0.0f;
                        for (int i = 0; i < 64 * 36; i++) {
                            float lum = ab2[i * 4] * 0.2126f + ab2[i * 4 + 1] * 0.7152f + ab2[i * 4 + 2] * 0.0722f;
                            mxL = fmaxf(mxL, lum);
                        }
                        if (mxL > 0.001f) {
                            float sumT = 0.0f; int cntT = 0;
                            for (int i = 0; i < 64 * 36; i++) {
                                float lum = ab2[i * 4] * 0.2126f + ab2[i * 4 + 1] * 0.7152f + ab2[i * 4 + 2] * 0.0722f;
                                if (lum > 0.85f * mxL) { sumT += lum; cntT++; }
                            }
                            float topMean = cntT ? (sumT / cntT) : mxL;
                            float meanEff = fmaxf(topMean * _autoFactor, 1e-5f);
                            float ratio = 0.025f / meanEff; // 6356: Ziel an gemessener Skala (TopMean ~0.022 sonnig)
                            if (ratio < 0.92f || ratio > 1.08f) {
                                float targetF = sqrtf(ratio) * _autoFactor;
                                if (targetF < 0.65f) targetF = 0.65f;
                                if (targetF > 1.35f) targetF = 1.35f; // 6355
                                _autoFactor = _autoFactor * 0.85f + targetF * 0.15f;
                                [udAG setDouble:(double)_autoFactor forKey:@"px.autoFactorLive"]; // 6354fix
                            }
                        }
                    }
                    if (_atmPipe && storeTex) {
                        uint32_t sszA[2] = { (uint32_t)storeW, (uint32_t)storeH };
                        enc = [cb computeCommandEncoder];
                        [enc setTexture:storeTex atIndex:0];
                        [enc setBuffer:_atmBuf offset:0 atIndex:0];
                        [enc setBytes:&sszA length:sizeof(sszA) atIndex:1];
                        [self dispatch:enc pipe:_atmPipe w:64 h:36];
                        [enc endEncoding];
                    }
                }
            }
        }

        // 6345: Dehaze (Opt-in px.dehaze, Default 0). Dunkelkanal -> Transmission ->
        // Rekonstruktion (Hazedefy-artig, Echtzeit). Himmel-Schutz im Kernel.
        {
            NSUserDefaults *udZ = [NSUserDefaults standardUserDefaults];
            float dehAmt = [udZ objectForKey:@"px.dehaze"] ? [udZ floatForKey:@"px.dehaze"] : 0.0f;
            if (dehAmt > 0.001f && _darkPipe && _dehazePipe && storeTex) {
                int dw = MAX(16, storeW / 4), dh = MAX(16, storeH / 4);
                if (!_texDark || _darkW != dw || _darkH != dh) {
                    _texDark = nil; _texDehaze = nil;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:dw height:dh mipmapped:NO];
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td.storageMode = MTLStorageModePrivate;
                    _texDark = [_device newTextureWithDescriptor:td];
                    MTLTextureDescriptor *td2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storeTex.pixelFormat width:storeW height:storeH mipmapped:NO];
                    td2.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td2.storageMode = MTLStorageModePrivate;
                    _texDehaze = [_device newTextureWithDescriptor:td2];
                    _texDarkSm[0] = nil; _texDarkSm[1] = nil; _darkSmIdx = 0; // 6349
                    _texDarkSm[0] = [_device newTextureWithDescriptor:td];
                    _texDarkSm[1] = [_device newTextureWithDescriptor:td];
                    _darkW = dw; _darkH = dh;
                }
                if (!_atmBuf) {
                    _atmBuf = [_device newBufferWithLength:64 * 36 * sizeof(float) * 4 options:MTLResourceStorageModeShared];
                    _atmEst[0] = 0.14f; _atmEst[1] = 0.15f; _atmEst[2] = 0.16f; _atmEst[3] = 0.0f;
                }
                _dehazeTick++;
                if ((_dehazeTick % 20) == 0 && _atmBuf) { // alle 20 Frames: A aus Vorframe-Buffer lesen
                    const float *ab = (const float *)[_atmBuf contents];
                    if (ab) {
                        float mxv[3] = {0, 0, 0};
                        for (int i = 0; i < 64 * 36; i++) for (int c = 0; c < 3; c++) mxv[c] = fmaxf(mxv[c], ab[i * 4 + c]);
                        float sum[3] = {0, 0, 0}; int cnt = 0;
                        for (int i = 0; i < 64 * 36; i++) {
                            float lum = ab[i * 4] * 0.2126f + ab[i * 4 + 1] * 0.7152f + ab[i * 4 + 2] * 0.0722f;
                            float mxAll = fmaxf(mxv[0], fmaxf(mxv[1], mxv[2]));
                            if (lum > 0.9f * mxAll) { for (int c = 0; c < 3; c++) sum[c] += ab[i * 4 + c]; cnt++; }
                        }
                        if (cnt > 0) for (int c = 0; c < 3; c++) _atmEst[c] = _atmEst[c] * 0.92f + (sum[c] / cnt) * 0.08f; // 6349: EMA statt Sprung
                    }
                }
                if (_texDark && _texDehaze && _texDarkSm[0] && _texDarkSm[1]) { // 6349
                    uint32_t dsz[2] = { (uint32_t)dw, (uint32_t)dh };
                    uint32_t ssz[2] = { (uint32_t)storeW, (uint32_t)storeH };
                    float atmV[4] = { _atmEst[0], _atmEst[1], _atmEst[2], 0.0f }; // 6345fix
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:_texDark atIndex:1];
                    [enc setBytes:&dsz length:sizeof(dsz) atIndex:0];
                    [self dispatch:enc pipe:_darkPipe w:dw h:dh];
                    [enc endEncoding];
                    if ((_dehazeTick % 20) == 0 && _atmPipe && _atmBuf) {
                        enc = [cb computeCommandEncoder];
                        [enc setTexture:storeTex atIndex:0];
                        [enc setBuffer:_atmBuf offset:0 atIndex:0];
                        [enc setBytes:&ssz length:sizeof(ssz) atIndex:1];
                        [self dispatch:enc pipe:_atmPipe w:64 h:36];
                        [enc endEncoding];
                    }
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:_texDark atIndex:1];
                    [enc setTexture:_texDehaze atIndex:2];
                    [enc setTexture:_texDarkSm[_darkSmIdx] atIndex:3]; // 6349 prev
                    [enc setTexture:_texDarkSm[_darkSmIdx ^ 1] atIndex:4]; // 6349 out
                    [enc setBytes:&ssz length:sizeof(ssz) atIndex:0];
                    [enc setBytes:&dehAmt length:sizeof(dehAmt) atIndex:1];
                    [enc setBytes:&atmV length:sizeof(atmV) atIndex:2];
                    [self dispatch:enc pipe:_dehazePipe w:storeW h:storeH];
                    [enc endEncoding];
                    _darkSmIdx ^= 1; // 6349 Ping-Pong
                    storeTex = _texDehaze;
                }
            }
        }

        // 6338: Frame-Interpolation (Opt-in px.frameInterp, Default aus). Erzeugt das
        // Halbzeit-Bild aus PrevFinal+Ist (Kachel-Vektoren) und speichert es in den
        // Mid-Puffer; der Callback enqueued es mit Halbzeit-PTS vor dem echten Frame.
        BOOL interpOnHost = NO;
        {
            NSUserDefaults *udI = [NSUserDefaults standardUserDefaults];
            interpOnHost = [udI objectForKey:@"px.frameInterp"] ? [udI boolForKey:@"px.frameInterp"] : NO;
            if (interpOnHost && tileOk && _interpPipe && _prevFinalOK && storeTex && gmErrAvg < 10.0f && (abs(gmShiftX) + abs(gmShiftY)) < 80) { // 6342: nur sicher+moderatem Tempo
                if (!_texInterpMid || _midW != storeW || _midH != storeH) {
                    _texInterpMid = nil;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storeTex.pixelFormat width:storeW height:storeH mipmapped:NO];
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    td.storageMode = MTLStorageModePrivate;
                    _texInterpMid = [_device newTextureWithDescriptor:td];
                }
                if (!_outMidPool[0] || _midW != storeW || _midH != storeH || _midTen != tenBit) {
                    for (int mi = 0; mi < 3; mi++) { if (_outMidPool[mi]) { CVPixelBufferRelease(_outMidPool[mi]); _outMidPool[mi] = NULL; } } // 6342
                    _outMidPool[0] = [self newOutputBuffer:storeW h:storeH tenBit:tenBit];
                    _outMidPool[1] = [self newOutputBuffer:storeW h:storeH tenBit:tenBit];
                    _outMidPool[2] = [self newOutputBuffer:storeW h:storeH tenBit:tenBit];
                    _midW = storeW; _midH = storeH; _midTen = tenBit;
                    _prevFinalOK = NO; // Groessewechsel: PrevFinal ungueltig
                }
                _midRot = (_midRot + 1) % 3; // 6342: naechster freier Slot
                if (_texInterpMid && _prevFinalOK && _outMidPool[_midRot]) {
                    CVMetalTextureRef myRef = NULL, mcRef = NULL;
                    id<MTLTexture> myTex = nil, mcTex = nil;
                    if (tenBit) {
                        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _outMidPool[_midRot], NULL, MTLPixelFormatR16Unorm, storeW, storeH, 0, &myRef); // 6342
                        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _outMidPool[_midRot], NULL, MTLPixelFormatRG16Unorm, (storeW + 1) / 2, (storeH + 1) / 2, 1, &mcRef); // 6342
                    } else {
                        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _outMidPool[_midRot], NULL, MTLPixelFormatBGRA8Unorm, storeW, storeH, 0, &myRef); // 6342
                    }
                    myTex = myRef ? CVMetalTextureGetTexture(myRef) : nil;
                    mcTex = mcRef ? CVMetalTextureGetTexture(mcRef) : nil;
                    if (myTex && (!tenBit || mcTex)) {
                        uint32_t isz[2] = { (uint32_t)storeW, (uint32_t)storeH };
                        enc = [cb computeCommandEncoder];
                        [enc setTexture:_texPrevFinal atIndex:0];
                        [enc setTexture:storeTex atIndex:1];
                        [enc setTexture:_texInterpMid atIndex:2];
                        [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                        [enc setBytes:&tileShifts length:sizeof(tileShifts) atIndex:1];
                        [self dispatch:enc pipe:_interpPipe w:storeW h:storeH];
                        [enc endEncoding];
                        enc = [cb computeCommandEncoder];
                        [enc setTexture:_texInterpMid atIndex:0];
                        [enc setTexture:myTex atIndex:1];
                        if (tenBit) {
                            [enc setTexture:mcTex atIndex:2];
                            [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                            if (_useLinYuv && _p010LinPipe) { float shL = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.shadowLift"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.shadowLift"] : 0.0f; [enc setBytes:&shL length:sizeof(shL) atIndex:1]; float pwA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.paperWhite"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.paperWhite"] : 0.0f; [enc setBytes:&pwA length:sizeof(pwA) atIndex:2]; float satA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.saturation"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.saturation"] : 1.0f; [enc setBytes:&satA length:sizeof(satA) atIndex:3]; float tmA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.tonemap"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tonemap"] : 0.0f; [enc setBytes:&tmA length:sizeof(tmA) atIndex:4]; float afA = (_autoFactor > 0.01f) ? _autoFactor : 1.0f; [enc setBytes:&afA length:sizeof(afA) atIndex:5]; } // 6354
                            [self dispatch:enc pipe:(_useLinYuv && _p010LinPipe) ? _p010LinPipe : _p010Pipe w:storeW h:storeH];
                        } else {
                            [enc setBytes:&isz length:sizeof(isz) atIndex:0];
                            [self dispatch:enc pipe:_bgraPipe w:storeW h:storeH];
                        }
                        [enc endEncoding];
                        g_pMidPB = _outMidPool[_midRot]; g_pMidReady = YES; g_pInterpFrames++; // 6342
                    }
                    if (myRef) CFRelease(myRef);
                    if (mcRef) CFRelease(mcRef);
                }
            }
        }

        // 6356: RGB-Direkt-Praesentation (Opt-in px.directRGB, Default aus). Wie PXPlay:
        // Finaltextur direkt aufs Drawable (BGR10A2/PQ), kein P010-Roundtrip.
        g_directPresented = NO;
        {
            NSUserDefaults *udDR = [NSUserDefaults standardUserDefaults];
            BOOL directOn = [udDR objectForKey:@"px.directRGB"] ? [udDR boolForKey:@"px.directRGB"] : NO;
            if (directOn && _directPipe && g_pLayerRef && storeTex) {
                id<CAMetalDrawable> drawable = nil;
                @try { drawable = [g_pLayerRef nextDrawable]; } @catch (NSException *ex) { drawable = nil; }
                if (drawable && drawable.texture.pixelFormat == MTLPixelFormatBGR10A2Unorm) {
                    id<MTLTexture> dt = drawable.texture;
                    float scDR = (float)dt.width / (float)storeW;
                    float vwDR = storeW * scDR, vhDR = storeH * scDR;
                    float vxDR = (dt.width - vwDR) * 0.5f, vyDR = (dt.height - vhDR) * 0.5f;
                    uint32_t dszDR[2] = { (uint32_t)dt.width, (uint32_t)dt.height };
                    uint32_t vszDR[2] = { (uint32_t)storeW, (uint32_t)storeH };
                    float rectDR[4] = { vxDR, vyDR, vwDR, vhDR };
                    float shLDR = [udDR objectForKey:@"px.shadowLift"] ? [udDR floatForKey:@"px.shadowLift"] : 0.0f;
                    float pwHDR = [udDR objectForKey:@"px.paperWhite"] ? [udDR floatForKey:@"px.paperWhite"] : 0.0f;
                    float satDR = [udDR objectForKey:@"px.saturation"] ? [udDR floatForKey:@"px.saturation"] : 1.0f;
                    float tmDR = [udDR objectForKey:@"px.tonemap"] ? [udDR floatForKey:@"px.tonemap"] : 0.0f;
                    float afDR = (_autoFactor > 0.01f) ? _autoFactor : 1.0f;
                    enc = [cb computeCommandEncoder];
                    [enc setTexture:storeTex atIndex:0];
                    [enc setTexture:dt atIndex:1];
                    [enc setBytes:&dszDR length:sizeof(dszDR) atIndex:0];
                    [enc setBytes:&vszDR length:sizeof(vszDR) atIndex:1];
                    [enc setBytes:&rectDR length:sizeof(rectDR) atIndex:2];
                    [enc setBytes:&shLDR length:sizeof(shLDR) atIndex:3];
                    [enc setBytes:&pwHDR length:sizeof(pwHDR) atIndex:4];
                    [enc setBytes:&satDR length:sizeof(satDR) atIndex:5];
                    [enc setBytes:&tmDR length:sizeof(tmDR) atIndex:6];
                    [enc setBytes:&afDR length:sizeof(afDR) atIndex:7];
                    [self dispatch:enc pipe:_directPipe w:dt.width h:dt.height];
                    [enc endEncoding];
                    [cb presentDrawable:drawable];
                    g_directPresented = YES;
                }
            }
        }

        // 4. Store
        uint32_t storeSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
        enc = [cb computeCommandEncoder];
        if (tenBit) {
            [enc setTexture:storeTex atIndex:0];
            [enc setTexture:oyTex atIndex:1];
            [enc setTexture:ocTex atIndex:2];
            [enc setBytes:&storeSize length:sizeof(storeSize) atIndex:0];
            if (_useLinYuv && _p010LinPipe) { float shL = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.shadowLift"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.shadowLift"] : 0.0f; [enc setBytes:&shL length:sizeof(shL) atIndex:1]; float pwA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.paperWhite"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.paperWhite"] : 0.0f; [enc setBytes:&pwA length:sizeof(pwA) atIndex:2]; float satA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.saturation"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.saturation"] : 1.0f; [enc setBytes:&satA length:sizeof(satA) atIndex:3]; float tmA = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.tonemap"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tonemap"] : 0.0f; [enc setBytes:&tmA length:sizeof(tmA) atIndex:4]; float afA = (_autoFactor > 0.01f) ? _autoFactor : 1.0f; [enc setBytes:&afA length:sizeof(afA) atIndex:5]; } // 6354
            [self dispatch:enc pipe:(_useLinYuv && _p010LinPipe) ? _p010LinPipe : _p010Pipe w:storeW h:storeH]; // 6326
        } else {
            [enc setTexture:storeTex atIndex:0];
            [enc setTexture:oyTex atIndex:1];
            [enc setBytes:&storeSize length:sizeof(storeSize) atIndex:0];
            [self dispatch:enc pipe:_bgraPipe w:storeW h:storeH];
        }
        [enc endEncoding];

        if (interpOnHost && storeTex) { // 6338: Ist-Frame als naechstes PrevFinal sichern
            if (!_texPrevFinal || _texPrevFinal.width != (NSUInteger)storeW || _texPrevFinal.height != (NSUInteger)storeH || _texPrevFinal.pixelFormat != storeTex.pixelFormat) {
                _texPrevFinal = nil;
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:storeTex.pixelFormat width:storeW height:storeH mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                td.storageMode = MTLStorageModePrivate;
                _texPrevFinal = [_device newTextureWithDescriptor:td];
            }
            if (_texPrevFinal) {
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit copyFromTexture:storeTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(storeW, storeH, 1) toTexture:_texPrevFinal destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                _prevFinalOK = YES;
            }
        }

        // 6234: optionaler Bilddump direkt aus der fertigen Textur
        id<MTLBuffer> shotBuf = nil;
        size_t shotPitch = 0;
        if (g_pWantShot && _intermediateFormat != MTLPixelFormatRGBA16Float) {
            g_pWantShot = NO;
            shotPitch = (size_t)storeW * 4;
            shotBuf = [_device newBufferWithLength:shotPitch * (size_t)storeH
                                           options:MTLResourceStorageModeShared];
            if (shotBuf) {
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit copyFromTexture:storeTex
                          sourceSlice:0
                          sourceLevel:0
                         sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(storeW, storeH, 1)
                             toBuffer:shotBuf
                    destinationOffset:0
               destinationBytesPerRow:shotPitch
             destinationBytesPerImage:shotPitch * (size_t)storeH];
                [blit endEncoding];
            }
        }

        { double cpuMs = (CFAbsoluteTimeGetCurrent() - rendT0) * 1000.0; if (cpuMs > 0 && cpuMs < 1000) g_rendCpuMs = cpuMs; } // 6412
        [cb commit];
        [cb waitUntilCompleted];
        { double g1 = rendCb1 ? (rendCb1.GPUEndTime - rendCb1.GPUStartTime) * 1000.0 : 0; double g2 = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0; if (g1 > 0 && g1 < 1000) g_rendStage1Ms = g1; if (g2 > 0 && g2 < 1000) g_rendStage2Ms = g2; double gTot = rendCb1 ? g1 + g2 : g2; if (gTot > 0 && gTot < 1000) g_pSecRenderMs = gTot; } // 6412: GPU-Zeiten (cb1 vor cb2 fertig, gleiche Queue)
        if (_piperSubmitPending) { _piperSubmitPending = NO; if (!cb.error && _piperInBuf) { PXPiperSubmit(_piperInBuf); _piperLastSubmitT = CFAbsoluteTimeGetCurrent(); } } // 6410: GPU-Copy ist durch, Swift darf den Puffer jetzt lesen

        if (shotBuf) {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            if (docs.length) {
                NSData *raw = [NSData dataWithBytes:shotBuf.contents length:shotPitch * (size_t)storeH];
                [raw writeToFile:[docs stringByAppendingPathComponent:@"shot.raw"] atomically:YES];
                int fmtFlag = (_intermediateFormat == MTLPixelFormatRGBA8Unorm) ? 1 : 0;
                NSDictionary *meta = @{ @"w": @(storeW), @"h": @(storeH),
                                        @"pitch": @(shotPitch), @"fmt": @(fmtFlag) };
                NSData *mj = [NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
                [mj writeToFile:[docs stringByAppendingPathComponent:@"shot.json"] atomically:YES];
            }
            shotBuf = nil;
        }

        if (cb.error) {
            if (!_loggedError) {
                _loggedError = YES;
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[FSR] GPU error: %{public}@", cb.error.localizedDescription);
            }
            if (oyRef) CFRelease(oyRef);
            if (ocRef) CFRelease(ocRef);
            CFRelease(yRef); CFRelease(cRef);
            CVPixelBufferRelease(out);
            return NULL;
        }

        // 6223: Bildrate und optionaler Bilddump fuer diesen Pfad
        PXMagicDiag(out, storeW, storeH, superRes);
        if (tenBit) {
            CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
        } else {
            // 6225: Der Puffer ist RGB (BGRA). 6222 hatte hier BT.709-Video-
            // angaben gesetzt - der Layer wendet darauf eine Videomatrix an,
            // daher kamen die flauen, angehobenen Farben. Fuer RGB ist der
            // Farbraum die richtige Angabe.
            CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (srgb) {
                CVBufferSetAttachment(out, kCVImageBufferCGColorSpaceKey, srgb,
                                      kCVAttachmentMode_ShouldPropagate);
                CGColorSpaceRelease(srgb);
            }
        }

        if (oyRef) CFRelease(oyRef);
        if (ocRef) CFRelease(ocRef);
        CFRelease(yRef); CFRelease(cRef);
        return out;
    }
    } // 6369 Pool-Ende
}

@end

#pragma mark - libplacebo renderer (PXPlay's renderer code)

#ifdef PX_HAVE_LIBPLACEBO
@interface PXPlaceboRenderer : NSObject
+ (instancetype)shared;
- (CVPixelBufferRef)render:(CVPixelBufferRef)src width:(int)ow height:(int)oh CF_RETURNS_RETAINED;
@end

@implementation PXPlaceboRenderer {
    pl_log _log;
    pl_vulkan _vk;
    pl_gpu _gpu;
    pl_renderer _rr;
    pl_tex _texY;
    pl_tex _texC;
    pl_tex _texOut;
    pl_fmt _fmtY;
    pl_fmt _fmtC;
    pl_fmt _fmtOut;
    int _sw, _sh, _ow, _oh;
    BOOL _tenBit;
    CVPixelBufferPoolRef _pool;
    BOOL _ready;
    BOOL _failed;
}

+ (instancetype)shared {
    static PXPlaceboRenderer *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[PXPlaceboRenderer alloc] init]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    struct pl_log_params lp = {0};
    lp.log_level = PL_LOG_WARN;
    _log = pl_log_create(PL_API_VER, &lp);
    if (!_log) return self;
#ifdef PX_HAVE_MOLTENVK
    struct pl_vulkan_params vp = pl_vulkan_default_params;
    vp.get_proc_addr = vkGetInstanceProcAddr;
    vp.allow_software = false;
    _vk = pl_vulkan_create(_log, &vp);
    if (!_vk) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] pl_vulkan_create failed");
        return self;
    }
    _gpu = _vk->gpu;
    _rr = pl_renderer_create(_log, _gpu);
    if (!_rr) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] pl_renderer_create failed");
        return self;
    }
    _ready = YES;
    os_log(g_vdec_log, "[Placebo] renderer ready gpu=%{public}p", _gpu);
#endif
    return self;
}

- (void)ensureTexturesSW:(int)sw sh:(int)sh ow:(int)ow oh:(int)oh tenBit:(BOOL)tenBit {
    if (_texY && _sw == sw && _sh == sh && _ow == ow && _oh == oh && _tenBit == tenBit)
        return;
    if (_texY) { pl_tex_destroy(_gpu, &_texY); _texY = NULL; }
    if (_texC) { pl_tex_destroy(_gpu, &_texC); _texC = NULL; }
    if (_texOut) { pl_tex_destroy(_gpu, &_texOut); _texOut = NULL; }

    int depth = tenBit ? 16 : 8;
    _fmtY = pl_find_fmt(_gpu, PL_FMT_UNORM, 1, depth, depth,
                        PL_FMT_CAP_SAMPLEABLE);
    _fmtC = pl_find_fmt(_gpu, PL_FMT_UNORM, 2, depth, depth,
                        PL_FMT_CAP_SAMPLEABLE);
    _fmtOut = pl_find_fmt(_gpu, PL_FMT_UNORM, 4, 8, 8,
                          PL_FMT_CAP_RENDERABLE | PL_FMT_CAP_HOST_READABLE);
    if (!_fmtY || !_fmtC || !_fmtOut) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                         "[Placebo] no format y=%{public}p c=%{public}p out=%{public}p",
                         _fmtY, _fmtC, _fmtOut);
        return;
    }

    _texY = pl_tex_create(_gpu, pl_tex_params(.w = sw, .h = sh, .format = _fmtY,
                                              .sampleable = true, .host_writable = true));
    _texC = pl_tex_create(_gpu, pl_tex_params(.w = (sw + 1) / 2, .h = (sh + 1) / 2, .format = _fmtC,
                                              .sampleable = true, .host_writable = true));
    _texOut = pl_tex_create(_gpu, pl_tex_params(.w = ow, .h = oh, .format = _fmtOut,
                                                .renderable = true, .host_readable = true));
    if (!_texY || !_texC || !_texOut) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] texture creation failed");
        return;
    }
    _sw = sw; _sh = sh; _ow = ow; _oh = oh; _tenBit = tenBit;
    os_log(g_vdec_log, "[Placebo] textures %{public}dx%{public}d -> %{public}dx%{public}d tenBit=%d",
           sw, sh, ow, oh, tenBit);
}

- (CVPixelBufferRef)newOutput:(int)w h:(int)h {
    OSType fmt = kCVPixelFormatType_32BGRA;
    if (_pool && (_ow != w || _oh != h)) { CVPixelBufferPoolRelease(_pool); _pool = NULL; }
    if (!_pool) {
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @2
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &_pool) != kCVReturnSuccess)
            return NULL;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &pb) != kCVReturnSuccess)
        return NULL;
    return pb;
}

- (CVPixelBufferRef)render:(CVPixelBufferRef)src width:(int)ow height:(int)oh {
    if (!_ready || _failed || !src) return NULL;
    @synchronized (self) {
        int sw = (int)CVPixelBufferGetWidth(src);
        int sh = (int)CVPixelBufferGetHeight(src);
        if (sw <= 0 || sh <= 0) return NULL;
        OSType fmt = CVPixelBufferGetPixelFormatType(src);
        BOOL tenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
        [self ensureTexturesSW:sw sh:sh ow:ow oh:oh tenBit:tenBit];
        if (!_texY || !_texC || !_texOut) return NULL;

        if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            return NULL;
        }
        void *yPtr = CVPixelBufferGetBaseAddressOfPlane(src, 0);
        size_t yPitch = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
        void *cPtr = CVPixelBufferGetBaseAddressOfPlane(src, 1);
        size_t cPitch = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
        BOOL upY = pl_tex_upload(_gpu, pl_tex_transfer_params(.tex = _texY, .ptr = yPtr, .row_pitch = yPitch));
        BOOL upC = pl_tex_upload(_gpu, pl_tex_transfer_params(.tex = _texC, .ptr = cPtr, .row_pitch = cPitch));
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        if (!upY || !upC) {
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] upload failed y=%d c=%d", upY, upC);
            return NULL;
        }

        struct pl_frame srcFrame = {0};
        srcFrame.num_planes = 2;
        srcFrame.planes[0] = (struct pl_plane){
            .texture = _texY, .components = 1, .component_mapping = {0, -1, -1, -1}
        };
        srcFrame.planes[1] = (struct pl_plane){
            .texture = _texC, .components = 2, .component_mapping = {1, 2, -1, -1}
        };
        if (tenBit) {
            // PS5 HDR is BT.2020 non-constant-luminance (NCL), not CL.
            srcFrame.repr.sys = PL_COLOR_SYSTEM_BT_2020_NC;
            srcFrame.repr.levels = PL_COLOR_LEVELS_LIMITED;
            srcFrame.repr.alpha = PL_ALPHA_NONE;
            srcFrame.color = pl_color_space_hdr10;
        } else {
            srcFrame.repr.sys = PL_COLOR_SYSTEM_BT_709;
            srcFrame.repr.levels = PL_COLOR_LEVELS_LIMITED;
            srcFrame.repr.alpha = PL_ALPHA_NONE;
            srcFrame.color = pl_color_space_bt709;
        }
        srcFrame.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = sw, .y1 = sh };

        struct pl_frame dstFrame = {0};
        dstFrame.num_planes = 1;
        dstFrame.planes[0] = (struct pl_plane){
            .texture = _texOut, .components = 4, .component_mapping = {0, 1, 2, 3}
        };
        dstFrame.repr = pl_color_repr_rgb;
        dstFrame.color = pl_color_space_srgb;
        dstFrame.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = ow, .y1 = oh };

        if (!pl_render_image(_rr, &srcFrame, &dstFrame, &pl_render_high_quality_params)) {
            if (!_failed) {
                _failed = YES;
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] pl_render_image failed");
            }
            return NULL;
        }

        CVPixelBufferRef out = [self newOutput:ow h:oh];
        if (!out) return NULL;
        if (CVPixelBufferLockBaseAddress(out, 0) != kCVReturnSuccess) {
            CVPixelBufferRelease(out);
            return NULL;
        }
        void *oPtr = CVPixelBufferGetBaseAddress(out);
        size_t oPitch = CVPixelBufferGetBytesPerRow(out);
        BOOL dl = pl_tex_download(_gpu, pl_tex_transfer_params(.tex = _texOut, .ptr = oPtr, .row_pitch = oPitch));
        CVPixelBufferUnlockBaseAddress(out, 0);
        if (!dl) {
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] download failed");
            CVPixelBufferRelease(out);
            return NULL;
        }
        // 6224: Der Puffer enthaelt sRGB (voller Wertebereich). Ohne diese
        // Angabe interpretiert der AVSampleBufferDisplayLayer ihn als
        // Video-Bereich - daher das angehobene Schwarz und die blassen Farben.
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb) {
            CVBufferSetAttachment(out, kCVImageBufferCGColorSpaceKey, srgb,
                                  kCVAttachmentMode_ShouldPropagate);
            CGColorSpaceRelease(srgb);
        }
        PXMagicDiag(out, ow, oh, 0);
        static BOOL logged = NO;
        if (!logged) {
            logged = YES;
            os_log(g_vdec_log, "[Placebo] rendering %{public}dx%{public}d -> %{public}dx%{public}d (libplacebo high quality)",
                   sw, sh, ow, oh);
        }
        return out;
    }
}

@end
#endif



#ifdef PX_HAVE_LIBPLACEBO
#ifdef PX_HAVE_MOLTENVK
static pl_log g_pLog;
static pl_vulkan g_pVk;
static pl_renderer g_pRr;
static pl_swapchain g_pSc;
static VkInstance g_pInst;
static VkSurfaceKHR g_pSurf;
static pl_tex g_pTY;
static pl_tex g_pTC;
static int g_pSW, g_pSH;
static BOOL g_pTenBit;
static BOOL g_pReady;
// 6359fix: Deklaration nach oben verlegt (vor PXCreateFSRBuffer/directRGB)
// 6117: VK_EXT_metal_objects lets MetalFX read libplacebo's offscreen texture
// directly instead of round-tripping through the CPU.
static PFN_vkExportMetalObjectsEXT g_pExportMetal;
static BOOL g_pVkMetalObjects;
static BOOL g_pLogged;
static const struct pl_hook *g_pRcasHook;
static const struct pl_hook *g_pFsrHook;
static const struct pl_hook *g_pCustomHook;
static pl_cache g_pCache;
static struct pl_render_params g_pRenderParams;
static struct pl_color_map_params g_pHdrMapParams;
static NSInteger g_pLastFsrMode = -1;
// 6177: which EWA kernel is active (0 = lanczossharp, 1 = lanczos4sharpest).
static NSInteger g_pLastEwaSharp = -1;
static float g_pLastFsrSharp = -1.0f;
static NSInteger g_pLastPreset = -1;
static BOOL g_pLastDeband = NO;
static BOOL g_pLastAA = YES;

// 6094: one built-in "Photoreal" post-process (CAS-style detail + subtle
// 6106: back to a single hook at MAIN (measured 9 ms) after the full-res
// PREOUTPUT pass cost ~8 ms and caused frame drops. CAS + grade + .cube LUT
// + grain all run here, at source resolution, before scaling.
// 6221: Entkoernung in ruhigen Flaechen mit 4 bilinearen Abtastpunkten.
// Die vier Punkte bei +-0,5 px bilden ueber die Bilinear-Filterung der GPU
// einen 3x3-Tent (1-2-1 / 2-4-2 / 1-2-1) - gleiche Wirkung wie 25 Punkte mit
// exp(), aber ohne exp und mit einem Viertel der Abtastungen.
// Gemessen: Korn -28,7 % (hf2) bzw. -50,1 % (hf3), Textur -2,3 %, Kanten -0,1 %.
// Nur die Helligkeit wird gefiltert: Farben und Saettigung bleiben unberuehrt.
// Standard aus.
static const char *px_denoise_shader =
    "//!DESC px flat denoise\n"
    "//!HOOK MAIN\n"
    "//!BIND HOOKED\n"
    "#define DN_AMT {{AMT}}\n"
    "#define DN_LO  {{LO}}\n"
    "#define DN_HI  {{HI}}\n"
    "vec4 hook() {\n"
    "    vec3 c = HOOKED_tex(HOOKED_pos).rgb;\n"
    "    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));\n"
    "    vec3 t = HOOKED_tex(HOOKED_pos + vec2( 0.5,  0.5) * HOOKED_pt).rgb;\n"
    "    t += HOOKED_tex(HOOKED_pos + vec2(-0.5,  0.5) * HOOKED_pt).rgb;\n"
    "    t += HOOKED_tex(HOOKED_pos + vec2( 0.5, -0.5) * HOOKED_pt).rgb;\n"
    "    t += HOOKED_tex(HOOKED_pos + vec2(-0.5, -0.5) * HOOKED_pt).rgb;\n"
    "    float fl = dot(t * 0.25, vec3(0.2126, 0.7152, 0.0722));\n"
    "    float flatness = 1.0 - smoothstep(DN_LO, DN_HI, abs(l - fl));\n"
    "    float outl = mix(l, fl, DN_AMT * flatness);\n"
    "    return vec4(clamp(c + (outl - l), 0.0, 1.0), 1.0);\n"
    "}\n";

static struct pl_hook *g_pDenoiseHook;
static float g_pLastDnAmt = -1.0f;

// 6217/6218: Clamp-Schaerfung. Luma-Unsharp, Ergebnis auf lokales Min/Max begrenzt
// (Prinzip von bacondithers adaptive-sharpen und NVIDIA Image Scaling).
// 6218: Abtastung ueber HOOKED_tex(HOOKED_pos + offset) statt HOOKED_texOff -
// die Offset-Variante hat in dieser libplacebo-Fassung keine Wirkung gezeigt
// (Hook wurde gebaut, Bild blieb unveraendert). Alle Konstanten lokal, weil der
// Photoreal-Shader (der nachweislich wirkt) ebenfalls ohne Globals arbeitet.
static const char *px_clamp_shader =
    "//!DESC px clamp sharpen\n"
    "//!HOOK MAIN\n"
    "//!BIND HOOKED\n"
    "#define CA_AMT {{AMT}}\n"
    "#define CA_R   {{R}}\n"
    "vec4 hook() {\n"
    "    vec3 c = HOOKED_tex(HOOKED_pos).rgb;\n"
    "    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));\n"
    "    float sum = 0.0;\n"
    "    float mn = 1.0;\n"
    "    float mx = 0.0;\n"
    "    for (int y = -1; y <= 1; ++y) {\n"
    "        for (int x = -1; x <= 1; ++x) {\n"
    "            vec2 o = vec2(float(x), float(y)) * CA_R * HOOKED_pt;\n"
    "            float s = dot(HOOKED_tex(HOOKED_pos + o).rgb, vec3(0.2126, 0.7152, 0.0722));\n"
    "            sum += s;\n"
    "            mn = min(mn, s);\n"
    "            mx = max(mx, s);\n"
    "        }\n"
    "    }\n"
    "    float mean = sum / 9.0;\n"
    "    float sharp = l + CA_AMT * (l - mean);\n"
    "    float outl = clamp(sharp, mn, mx);\n"
    "    return vec4(clamp(c + (outl - l), 0.0, 1.0), 1.0);\n"
    "}\n";

static struct pl_hook *g_pClampHook;
static int   g_pLastClampMode = -1;
static float g_pLastClampAmt = -1.0f;

static const char *px_photoreal_shader =
    "//!HOOK MAIN\n"
    "//!BIND HOOKED\n"
    "//!DESC PlayNation Photoreal (CAS + grade + LUT + grain)\n"
    "#define PR_CAS 0.30\n"
    "#define PR_DETAIL 0.0\n"
    "#define PR_GRAIN 0.015\n"
    "vec4 hook() {\n"
    "    vec4 c = HOOKED_tex(HOOKED_pos);\n"
    "    vec4 n = HOOKED_texOff(vec2(0.0, -1.0));\n"
    "    vec4 s = HOOKED_texOff(vec2(0.0, 1.0));\n"
    "    vec4 w = HOOKED_texOff(vec2(-1.0, 0.0));\n"
    "    vec4 e = HOOKED_texOff(vec2(1.0, 0.0));\n"
    "    vec4 blur = (n + s + w + e) * 0.25;\n"
    "    vec4 n3 = HOOKED_texOff(vec2(0.0, -3.0));\n"
    "    vec4 s3 = HOOKED_texOff(vec2(0.0, 3.0));\n"
    "    vec4 w3 = HOOKED_texOff(vec2(-3.0, 0.0));\n"
    "    vec4 e3 = HOOKED_texOff(vec2(3.0, 0.0));\n"
    "    vec4 blur3 = (n3 + s3 + w3 + e3) * 0.25;\n"
    "    vec3 col = c.rgb + (c.rgb - blur.rgb) * PR_CAS\n"
    "             + (c.rgb - blur3.rgb) * PR_DETAIL * 0.5;\n"
    "    float g = fract(sin(dot(HOOKED_pos * 1000.0, vec2(12.9898, 78.233))) * 43758.5453);\n"
    "    col += (g - 0.5) * PR_GRAIN;\n"
    "    return vec4(clamp(col, 0.0, 1.0), c.a);\n"
    "}\n";
static BOOL g_pLastPhotoreal = YES;
static float g_pLastPrCAS = -1.0f, g_pLastPrGrain = -1.0f;
static float g_pLastPrDetail = -99.0f, g_pLastPrDeband = -99.0f;
static struct pl_deband_params g_pDebandParams;
static BOOL g_pLastMetalFX = NO;
static BOOL g_pWantShot = NO;
static BOOL g_pLastShotReq = NO;

// 6181: burst capture. A single still cannot show what happens during motion
// (sparkles, the camera walking away, alternating frames), so the app can write
// a numbered run of frames: px.rec = how many, px.recEvery = every Nth presented
// frame. Pull them over Wi-Fi and they can be measured frame to frame.
static int g_pRecLeft;
static int g_pRecEvery = 3;
static int g_pRecTick;
static char g_pShotName[64] = "final.jpg";

static BOOL PXRecordTick(void) {
    if (g_pRecLeft <= 0) return NO;
    g_pRecTick++;
    int every = g_pRecEvery > 1 ? g_pRecEvery : 1;
    if ((g_pRecTick % every) != 0) return NO;
    g_pRecLeft--;
    snprintf(g_pShotName, sizeof(g_pShotName), "rec_%04d.jpg", g_pRecTick / every);
    return YES;
}
static float g_pLastHdrPeak = -1.0f;
static NSUInteger g_pLastCustomHash;
static int g_pParamTick;
static const struct pl_hook *g_pHooks[4];
static int g_pNumHooks;
// 6142: HDR display-light gain hook (1.0 = off, no hook at all).
// 6179: edge-cored fine sharpening for the EWA path (OUTPUT hook).
static const struct pl_hook *g_pFineHook;

// 6216: eigener EWA-Filter (Kopie von ewa_lanczossharp mit eigenen Koeffizienten)
static struct pl_filter_config g_pCustomFilter;
static bool g_pCustomFilterBuilt = false;
static float g_pLastFilterBlur = -1.0f;
static float g_pLastFilterRadius = -1.0f;
static float g_pLastFilterAntiring = -1.0f;
static float g_pLastFilterClamp = -1.0f;
static int   g_pLastFilterCustom = -1;
static float g_pLastFine = -1.0f;
static float g_pLastCasSeen = -1.0f;
// 6211: track the two opt-in stages so a toggle rebuilds the params once.
static int g_pLastDebandStage = -1;
static BOOL g_pFsrEnabled;
static BOOL g_pHdr10Supported;
// 6179: forward declaration - used by PXUpdateRenderParams before its definition.
static BOOL PXMetalFXWanted(void);

// HDR calibration values from the PXVideoSettings UI. The 6077 build read
// px.hdrPeak only for change detection and hardcoded a 1000-nit PQ target;
// px.hdrGamePeak was ignored completely. With GTA's calculator values
// (game peak 3200) libplacebo therefore believed the source was 1000 nits
// and clipped everything above it - the grell/oversaturated highlights.
static float PXHdrPrefFloat(NSString *key, float fallback, float minValue, float maxValue) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (![ud objectForKey:key]) return fallback;
    float value = [ud floatForKey:key];
    if (!isfinite(value)) return fallback;
    if (value < minValue) value = minValue;
    if (value > maxValue) value = maxValue;
    return value;
}

static float PXHdrDisplayPeak(void) {
    // iPad13,8 Mini-LED reference is 1600 nits, but 6054's photoreal look
    // used 1000. Default to 1000 and let the Display-Peak stepper raise it.
    return PXHdrPrefFloat(@"px.hdrPeak", 1000.0f, 100.0f, 4000.0f);
}

static float PXHdrGamePeak(void) {
    // GTA HDR calculator "Max Brightness" (3200 on iPad13,8).
    return PXHdrPrefFloat(@"px.hdrGamePeak", 1000.0f, 100.0f, 10000.0f);
}

static void PXApplyHdrSwapchainHint(float peak) {
    if (!g_pSc) return;
    struct pl_color_space hint = pl_color_space_hdr10;
    hint.hdr.prim = *pl_raw_primaries_get(PL_COLOR_PRIM_BT_2020);
    hint.hdr.min_luma = PL_COLOR_HDR_BLACK;
    hint.hdr.max_luma = peak;
    hint.hdr.max_cll = peak;
    hint.hdr.max_fall = peak;
    pl_swapchain_colorspace_hint(g_pSc, &hint);
    os_log(g_vdec_log, "[Placebo] PQ colorspace hint applied (target %.0f nits)", peak);
}

// AMD FidelityFX FSR1 RCAS (same math as PXPlay's plConfigureFsr1 sharpening),
// expressed as a libplacebo/mpv user shader. sharp = exp2(-0.2) = 0.87055.

// 6214: Klarheits-Stufe. Lokaler Kontrast auf Luminanz, amplituden-bandpassiert:
// kleine Unterschiede (Rauschen) werden unterdrueckt, mittlere verstaerkt,
// sehr grosse (harte Kanten) gedrosselt - daher kein Halo an Kanten.
static const char *px_clarity_shader =
    "//!DESC px clarity\n"
    "//!HOOK MAIN\n"
    "//!BIND HOOKED\n"
    "//!COMPONENTS 4\n"
    "#define CL_AMT  {{AMT}}\n"
    "#define CL_T0   {{T0}}\n"
    "#define CL_T1   {{T1}}\n"
    "#define CL_E0   {{E0}}\n"
    "#define CL_E1   {{E1}}\n"
    "#define CL_STEP {{STEP}}\n"
    "#define CL_NORM {{NORM}}\n"
    "vec3 cl_luma = vec3(0.2126, 0.7152, 0.0722);\n"
    "vec4 hook() {\n"
    "    vec3 c = HOOKED_tex(HOOKED_pos).rgb;\n"
    "    float l = dot(c, cl_luma);\n"
    "    float sum = 0.0;\n"
    "{{SAMPLES}}"
    "    float mean = sum * CL_NORM;\n"
    "    float diff = l - mean;\n"
    "    float ad = abs(diff);\n"
    "    float band = smoothstep(CL_T0, CL_T1, ad) * (1.0 - smoothstep(CL_E0, CL_E1, ad));\n"
    "    float g = CL_AMT * band;\n"
    "    return vec4(clamp(c + g * diff, 0.0, 1.0), 1.0);\n"
    "}\n";

static const struct pl_hook *g_pClarityHook;
static float g_pLastClarity = -1.0f;
static float g_pLastClarityT = -1.0f;
static float g_pLastClarityE = -1.0f;
static int   g_pLastClarityR = -1;
static int   g_pLastClarityGrid = -1;

static const char *px_fine_shader =
    "//!HOOK OUTPUT\n"
    "//!BIND HOOKED\n"
    "//!DESC PlayNation fine sharpen\n"
    "#define PF_AMT 0.0\n"
    "#define PF_THR 0.0\n"
    "vec4 hook() {\n"
    "    vec4 c = HOOKED_texOff(vec2(0.0));\n"
    "    vec3 n = HOOKED_texOff(vec2(0.0, -1.0)).rgb;\n"
    "    vec3 s = HOOKED_texOff(vec2(0.0, 1.0)).rgb;\n"
    "    vec3 w = HOOKED_texOff(vec2(-1.0, 0.0)).rgb;\n"
    "    vec3 e = HOOKED_texOff(vec2(1.0, 0.0)).rgb;\n"
    "    vec3 blur = (n + s + w + e) * 0.25;\n"
    "    vec3 hp = c.rgb - blur;\n"
    // Coring: only lift what is clearly an edge. Encoder noise in flat areas
    // sits far below PF_THR, so it is never amplified - that is the difference
    // between this and CAS, which produced the grain.
    "    float m = max(max(abs(hp.r), abs(hp.g)), abs(hp.b));\n"
    "    float g = smoothstep(PF_THR, PF_THR * 3.0, m);\n"
    "    return vec4(clamp(c.rgb + hp * (PF_AMT * g), 0.0, 1.0), c.a);\n"
    "}\n";

static const char *px_rcas_shader =
    "//!HOOK MAIN\n"
    "//!BIND HOOKED\n"
    "//!DESC PlayNation FSR1 RCAS\n"
    "vec4 hook() {\n"
    "    vec4 b = HOOKED_texOff(vec2(0.0, -1.0));\n"
    "    vec4 d = HOOKED_texOff(vec2(-1.0, 0.0));\n"
    "    vec4 e = HOOKED_texOff(vec2(0.0, 0.0));\n"
    "    vec4 f = HOOKED_texOff(vec2(1.0, 0.0));\n"
    "    vec4 h = HOOKED_texOff(vec2(0.0, 1.0));\n"
    "    float bL = b.b * 0.5 + (b.r * 0.5 + b.g);\n"
    "    float dL = d.b * 0.5 + (d.r * 0.5 + d.g);\n"
    "    float eL = e.b * 0.5 + (e.r * 0.5 + e.g);\n"
    "    float fL = f.b * 0.5 + (f.r * 0.5 + f.g);\n"
    "    float hL = h.b * 0.5 + (h.r * 0.5 + h.g);\n"
    "    float mn4R = min(min(b.r, d.r), min(f.r, h.r));\n"
    "    float mn4G = min(min(b.g, d.g), min(f.g, h.g));\n"
    "    float mn4B = min(min(b.b, d.b), min(f.b, h.b));\n"
    "    float mx4R = max(max(b.r, d.r), max(f.r, h.r));\n"
    "    float mx4G = max(max(b.g, d.g), max(f.g, h.g));\n"
    "    float mx4B = max(max(b.b, d.b), max(f.b, h.b));\n"
    "    float hitMinR = min(mn4R, e.r) / max(4.0 * mx4R, 1e-6);\n"
    "    float hitMinG = min(mn4G, e.g) / max(4.0 * mx4G, 1e-6);\n"
    "    float hitMinB = min(mn4B, e.b) / max(4.0 * mx4B, 1e-6);\n"
    "    float dMaxR = min(4.0 * mn4R - 4.0, -1e-6);\n"
    "    float dMaxG = min(4.0 * mn4G - 4.0, -1e-6);\n"
    "    float dMaxB = min(4.0 * mn4B - 4.0, -1e-6);\n"
    "    float hitMaxR = (1.0 - max(mx4R, e.r)) / dMaxR;\n"
    "    float hitMaxG = (1.0 - max(mx4G, e.g)) / dMaxG;\n"
    "    float hitMaxB = (1.0 - max(mx4B, e.b)) / dMaxB;\n"
    "    float lobeR = max(-hitMinR, hitMaxR);\n"
    "    float lobeG = max(-hitMinG, hitMaxG);\n"
    "    float lobeB = max(-hitMinB, hitMaxB);\n"
    "    float lobe = max(-0.1875, min(max(max(lobeR, lobeG), lobeB), 0.0)) * 0.87055;\n"
    "    float rcpL = 1.0 / (4.0 * lobe + 1.0);\n"
    "    vec3 res = (lobe * b.rgb + lobe * d.rgb + lobe * h.rgb + lobe * f.rgb + e.rgb) * rcpL;\n"
    "    return vec4(clamp(res, 0.0, 1.0), e.a);\n"
    "}\n";

// 6116: MetalFX spatial upscaler state (defined next to the presenter below).
static void PXMetalFXRelease(void);

// Destroys the renderer/surface/swapchain and the GPU objects that depend on
// them. Needed when the stream view (and therefore the CAMetalLayer) changes:
// reusing the old swapchain presents to a dead layer and stays black.
#ifdef PX_HAVE_LIBPLACEBO
// 6137: motion-compensated frame generation. The implementation is
// Vendor/placebo/include/libplacebo/placebo_framegen.cpp, already part of the
// Xcode target; it exports a C bridge at the bottom of that file.
extern void *PXFG_Create(void *gpu);
extern void  PXFG_Destroy(void *ctx);
extern bool  PXFG_Ensure(void *ctx, int w, int h);
extern void *PXFG_WriteTarget(void *ctx);
extern void  PXFG_Commit(void *ctx);
extern void *PXFG_Latest(void *ctx);
extern void *PXFG_PresentRenderer(void *ctx);
extern bool  PXFG_CanInterpolate(void *ctx);
extern void *PXFG_Interpolate(void *ctx, float phase);
extern void  PXFG_Reset(void *ctx);
extern void  PXFG_SetSnapFallback(int on);
static void *g_pFg = NULL;
static BOOL g_pFgLogged = NO;
// 6175: contrast-adaptive sharpening applied on the UPSCALED image in the final
// MetalFX blit (0 = off). Live via remote.json "cas".
static float g_pCasAmount = 0.25f;
static int g_pFgW = 0, g_pFgH = 0;
static uint64_t g_pFgInterp = 0;
static uint64_t g_pFgWin = 0;   // interpolated presents since the last perf window
// 6140: cost of the interpolated present, kept apart from the real-frame
// number so the tail of the 120 Hz budget can be attributed.
static double g_pFgSumMs = 0.0, g_pFgMaxMs = 0.0;
static uint64_t g_pFgTimed = 0;

// 6138: frame generation is on when the module came up and the (experimental)
// Frame Generation switch is set. Off by default; any failure leaves the normal
// 60 fps presentation untouched.
static BOOL PXFgActive(void) {
    if (!g_pFg) return NO;
    // 6204: the optical flow is the most expensive thing we do (5-10 ms per
    // synthesized frame). Under thermal pressure it is dropped first, otherwise
    // the device heats itself into a spiral.
    if ([NSProcessInfo processInfo].thermalState >= NSProcessInfoThermalStateSerious) return NO;
    return [[NSUserDefaults standardUserDefaults] integerForKey:@"px.frameGeneration"] > 0;
}
#endif

static void PXPlaceboTeardown(void) {
#ifdef PX_HAVE_LIBPLACEBO
    PXMetalFXRelease();
    // 6137: the frame generator owns pl_tex handles; it must be gone before the
    // pl_vulkan that allocated them.
    if (g_pFg) { PXFG_Destroy(g_pFg); g_pFg = NULL; }
    if (g_pVk && g_pVk->gpu) pl_gpu_finish(g_pVk->gpu);
    if (g_pFsrHook) { pl_mpv_user_shader_destroy(&g_pFsrHook); g_pFsrHook = NULL; }
    if (g_pCustomHook) { pl_mpv_user_shader_destroy(&g_pCustomHook); g_pCustomHook = NULL; }
    if (g_pFineHook) { pl_mpv_user_shader_destroy(&g_pFineHook); g_pFineHook = NULL; }
    g_pLastFine = -1.0f;
    g_pNumHooks = 0;
    g_pFsrEnabled = NO;
    if (g_pTY && g_pVk && g_pVk->gpu) pl_tex_destroy(g_pVk->gpu, &g_pTY);
    if (g_pTC && g_pVk && g_pVk->gpu) pl_tex_destroy(g_pVk->gpu, &g_pTC);
    if (g_pRr) pl_renderer_destroy(&g_pRr);
    if (g_pSc) pl_swapchain_destroy(&g_pSc);
    if (g_pSurf && g_pInst) vkDestroySurfaceKHR(g_pInst, g_pSurf, NULL);
    if (g_pVk) pl_vulkan_destroy(&g_pVk);
    if (g_pCache) pl_cache_destroy(&g_pCache);
    if (g_pInst) vkDestroyInstance(g_pInst, NULL);
    g_pSurf = VK_NULL_HANDLE;
    g_pInst = VK_NULL_HANDLE;
    g_pSW = g_pSH = 0;
    g_pTenBit = NO;
    g_pReady = NO;
    g_pHdr10Supported = NO;
    g_pLastFsrMode = -1;
    g_pLastPreset = -1;
    g_pLastHdrPeak = -1.0f;
    g_pLastCustomHash = 0;
    g_pLastDeband = NO;
    g_pLastAA = YES;
    g_pLastPhotoreal = YES;
    g_pLastPrCAS = -1.0f;
    g_pLastPrGrain = -1.0f;
#endif
}

// 6146: tag the CAMetalLayer for what the renderer actually writes, and record
// what it really carries afterwards. Must run AFTER vkCreateSwapchainKHR:
// MoltenVK reconfigures the layer (pixel format and colours from the surface
// format) when the swapchain is created, which silently undid the PQ tagging -
// a PQ-encoded frame was then displayed as sRGB (pale grey sky, white sun) and
// nothing in the prefs showed it, because we only logged our own write.
static void PXApplyLayerColorSpace(BOOL hdrOn) {
    if (!g_pLayerRef) return;
    if (hdrOn) {
        g_pLayerRef.pixelFormat = MTLPixelFormatBGR10A2Unorm;
        g_pLayerRef.wantsExtendedDynamicRangeContent = YES;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        if (cs) { g_pLayerRef.colorspace = cs; CGColorSpaceRelease(cs); }
    } else {
        g_pLayerRef.pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_pLayerRef.wantsExtendedDynamicRangeContent = NO;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (cs) { g_pLayerRef.colorspace = cs; CGColorSpaceRelease(cs); }
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:(g_pLayerRef.wantsExtendedDynamicRangeContent ? 1 : 0) forKey:@"px.layerEDR"];
    [ud setInteger:(NSInteger)g_pLayerRef.pixelFormat forKey:@"px.layerFmtFinal"];
    CGColorSpaceRef cur = g_pLayerRef.colorspace;
    CFStringRef nm = cur ? CGColorSpaceCopyName(cur) : NULL;
    [ud setObject:(nm ? (__bridge NSString *)nm : @"nil") forKey:@"px.layerCSFinal"];
    if (nm) CFRelease(nm);
    os_log(g_vdec_log, "[Placebo] layer tagged: hdr=%d fmt=%d edr=%d cs=%{public}@",
           hdrOn ? 1 : 0, (int)g_pLayerRef.pixelFormat,
           (int)g_pLayerRef.wantsExtendedDynamicRangeContent,
           nm ? (__bridge NSString *)nm : @"nil");
}

bool PXPlaceboProbeLayer(void *layerPtr) {
    if (!g_vdec_log)
        g_vdec_log = os_log_create("com.pylux.stream", "VideoDecoder");
    os_log(g_vdec_log, "[Placebo] setup enter layer=%{public}p", layerPtr);
    if (!layerPtr) return false;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)layerPtr;
    if (g_pReady && g_pLayerRef == layer) return true;
    // New layer (stream reconnect) or first setup: rebuild the surface and
    // swapchain bound to this layer.
    PXPlaceboTeardown();
    g_pLayerRef = layer;

    if (!g_pLog) {
        struct pl_log_params lp = {0};
        lp.log_level = PL_LOG_WARN;
        g_pLog = pl_log_create(PL_API_VER, &lp);
    }
    if (!g_pLog) return false;

    const char *exts[] = { "VK_KHR_surface", "VK_EXT_metal_surface" };
    VkApplicationInfo app = {0};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "PlayNation";
    app.apiVersion = VK_API_VERSION_1_2;
    VkInstanceCreateInfo ici = {0};
    ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ici.pApplicationInfo = &app;
    ici.enabledExtensionCount = 2;
    ici.ppEnabledExtensionNames = exts;
    VkResult vr = vkCreateInstance(&ici, NULL, &g_pInst);
    if (vr != VK_SUCCESS) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] vkCreateInstance=%d", (int)vr);
        return false;
    }

    PFN_vkCreateMetalSurfaceEXT createMetalSurface =
        (PFN_vkCreateMetalSurfaceEXT)vkGetInstanceProcAddr(g_pInst, "vkCreateMetalSurfaceEXT");
    if (!createMetalSurface) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] vkCreateMetalSurfaceEXT missing");
        return false;
    }
    VkMetalSurfaceCreateInfoEXT sci = {0};
    sci.sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT;
    sci.pLayer = (const CAMetalLayer *)layer;
    vr = createMetalSurface(g_pInst, &sci, NULL, &g_pSurf);
    if (vr != VK_SUCCESS) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] vkCreateMetalSurfaceEXT=%d", (int)vr);
        return false;
    }

    struct pl_vulkan_params vp = pl_vulkan_default_params;
    vp.instance = g_pInst;
    vp.get_proc_addr = vkGetInstanceProcAddr;
    vp.surface = g_pSurf;
    vp.allow_software = false;
    // 6117: MetalFX consumes libplacebo's offscreen texture through the native
    // Metal handle. Optional: without it we fall back to the CPU download path.
    static const char *pxMetalObjectExts[] = { "VK_EXT_metal_objects" };
    vp.opt_extensions = pxMetalObjectExts;
    vp.num_opt_extensions = 1;
    g_pVk = pl_vulkan_create(g_pLog, &vp);
    if (!g_pVk) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] pl_vulkan_create(surface) failed");
        return false;
    }
    {
        BOOL hasMO = NO;
        for (int i = 0; i < g_pVk->num_extensions; i++) {
            const char *e = g_pVk->extensions ? g_pVk->extensions[i] : NULL;
            if (e && strcmp(e, "VK_EXT_metal_objects") == 0) { hasMO = YES; break; }
        }
        g_pExportMetal = hasMO
            ? (PFN_vkExportMetalObjectsEXT)vkGetDeviceProcAddr(g_pVk->device, "vkExportMetalObjectsEXT")
            : NULL;
        g_pVkMetalObjects = (g_pExportMetal != NULL);
        os_log(g_vdec_log, "[MetalFX] VK_EXT_metal_objects enabled=%d proc=%d",
               (int)hasMO, (int)g_pVkMetalObjects);
    }
    // PXPlay shader cache (plCacheCreate/LoadFile/SaveFile): the large FSR
    // shader must not be recompiled on every launch, which otherwise leaves
    // the first frames black until the shader is ready.
    {
        struct pl_cache_params cp = pl_cache_default_params;
        cp.log = g_pLog;
        g_pCache = pl_cache_create(&cp);
        if (g_pCache) {
            NSString *cacheDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            if (cacheDir) {
                NSString *cachePath = [cacheDir stringByAppendingPathComponent:@"playnation_shadercache.bin"];
                FILE *f = fopen(cachePath.fileSystemRepresentation, "rb");
                if (f) {
                    pl_cache_load_file(g_pCache, f);
                    fclose(f);
                }
            }
            pl_gpu_set_cache(g_pVk->gpu, g_pCache);
        }
    }
    // PXPlay HDR path probe: which surface formats/colorspaces does MoltenVK
    // expose for this CAMetalLayer? HDR10 needs A2B10G10R10 + ST2084 PQ.
    {
        PFN_vkGetPhysicalDeviceSurfaceFormatsKHR getFmts =
            (PFN_vkGetPhysicalDeviceSurfaceFormatsKHR)vkGetInstanceProcAddr(
                g_pInst, "vkGetPhysicalDeviceSurfaceFormatsKHR");
        uint32_t fcount = 0;
        int hdr10 = 0, scrgb = 0;
        if (getFmts && getFmts(g_pVk->phys_device, g_pSurf, &fcount, NULL) == VK_SUCCESS && fcount > 0) {
            VkSurfaceFormatKHR *fmts = (VkSurfaceFormatKHR *)calloc(fcount, sizeof(*fmts));
            if (fmts) {
                if (getFmts(g_pVk->phys_device, g_pSurf, &fcount, fmts) == VK_SUCCESS) {
                    for (uint32_t i = 0; i < fcount; i++) {
                        VkFormat f = fmts[i].format;
                        VkColorSpaceKHR cs = fmts[i].colorSpace;
                        if (f == VK_FORMAT_A2B10G10R10_UNORM_PACK32 &&
                            cs == VK_COLOR_SPACE_HDR10_ST2084_EXT) hdr10 = 1;
                        if (cs == VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT) scrgb = 1;
                        os_log(g_vdec_log, "[Placebo] surface fmt=%{public}d cs=%{public}d",
                               (int)f, (int)cs);
                    }
                }
                free(fmts);
            }
        }
        os_log(g_vdec_log, "[Placebo] HDR probe: count=%{public}u hdr10=%{public}d scrgb=%{public}d",
               fcount, hdr10, scrgb);
        g_pHdr10Supported = hdr10 ? YES : NO;
        NSUserDefaults *probeDefaults2 = [NSUserDefaults standardUserDefaults];
        [probeDefaults2 setInteger:hdr10 forKey:@"px.hdr10Supported"];
        [probeDefaults2 setInteger:scrgb forKey:@"px.scrgbSupported"];
        [probeDefaults2 setInteger:(int)fcount forKey:@"px.surfaceFormatCount"];
        [probeDefaults2 synchronize];
    }
    // 6092: the HDR stream stays HDR10 (measured: px.streamCodec=2). The
    // px.hdr10 toggle now chooses only the OUTPUT: SDR sRGB (tone-mapped,
    // comfortable, the PXPlay-on-SDR look) or HDR PQ (passthrough).
    NSUserDefaults *hdrDefaults = [NSUserDefaults standardUserDefaults];
    BOOL hdrOn = [hdrDefaults boolForKey:@"px.hdr10"];
    PXApplyLayerColorSpace(hdrOn);
    g_pRr = pl_renderer_create(g_pLog, g_pVk->gpu);
    // 6137: create the frame generator once the GPU is up. No presentation
    // change yet - px.fgReady only reports whether the module can run here.
    if (g_pVk) {
        if (g_pFg) { PXFG_Destroy(g_pFg); g_pFg = NULL; }
        g_pFg = PXFG_Create(g_pVk->gpu);
        [[NSUserDefaults standardUserDefaults] setInteger:(g_pFg ? 1 : 0) forKey:@"px.fgReady"];
        os_log(g_vdec_log, "[FrameGen] create -> %{public}s", g_pFg ? "ok" : "unsupported");
    }
    g_pSc = pl_vulkan_create_swapchain(g_pVk, pl_vulkan_swapchain_params(
        .surface = g_pSurf,
        // 6205: back to FIFO. With IMMEDIATE the GPU never waits for vsync, so
        // it runs flat out - measured 12-21 ms per frame (was 1-2 ms) and the
        // device ends up thermally throttled. The wait simply moved from
        // swap_buffers() into start_frame(), which is inside our render timer.
        // Frame generation is gone anyway, so nothing needs an unpaced present.
        .present_mode = VK_PRESENT_MODE_FIFO_KHR,
        // 6213: Tiefe ist jetzt ein Pref. Gemessen: Renderzeit 1,5 ms Median /
        // 6,7 ms Maximum gegen 16,7 ms Budget - ein drittes Bild im Umlauf
        // kostet nur Present-Latenz (~17 ms), nie Rechenzeit. 3 bleibt als
        // Rueckfall waehlbar (px.swapDepth = 3).
        .swapchain_depth = ([[NSUserDefaults standardUserDefaults] objectForKey:@"px.swapDepth"]
                            ? (int)MAX(2, MIN(4, [[NSUserDefaults standardUserDefaults] integerForKey:@"px.swapDepth"]))
                            : 2),
        .color_bits = hdrOn ? 10 : 8,
        .alpha_bits = hdrOn ? 2 : 0));
    if (g_pSc) {
        if (hdrOn) {
            PXApplyHdrSwapchainHint(1000.0f);
        } else {
            struct pl_color_space sdr = pl_color_space_srgb;
            pl_swapchain_colorspace_hint(g_pSc, &sdr);
        }
    }
    // 6146: vkCreateSwapchainKHR reconfigures the CAMetalLayer (format and
    // colours come from the surface format), which silently undid the PQ
    // tagging set above. Re-apply it now that the swapchain exists, and record
    // what the layer really carries so this cannot regress unnoticed.
    PXApplyLayerColorSpace(hdrOn);
    g_pReady = (g_pRr != NULL && g_pSc != NULL);
    os_log(g_vdec_log, "[Placebo] direct present surface=%{public}p swapchain=%{public}p renderer=%{public}p ready=%d",
           g_pSurf, g_pSc, g_pRr, g_pReady);
    NSUserDefaults *probeDefaults = [NSUserDefaults standardUserDefaults];
    [probeDefaults setInteger:(g_pReady ? 1 : 0) forKey:@"px.placeboProbeOK"];
    [probeDefaults setInteger:(int)vr forKey:@"px.placeboProbeVR"];
    [probeDefaults synchronize];
    return g_pReady;
}

bool PXPlaceboIsReady(void) {
    return g_pReady;
}

void PXPlaceboSaveShaderCache(void) {
    if (!g_pCache) return;
    NSString *cacheDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!cacheDir) return;
    NSString *cachePath = [cacheDir stringByAppendingPathComponent:@"playnation_shadercache.bin"];
    FILE *f = fopen(cachePath.fileSystemRepresentation, "wb");
    if (!f) return;
    pl_cache_save_file(g_pCache, f);
    fclose(f);
    os_log(g_vdec_log, "[Placebo] shader cache saved");
}

// Live FSR sharpness (PXPlay FSR1): rebuild the combined shader only when the
// setting changes, so the slider applies without restarting the app.
//
// 6101: optional user 3D LUT. Documents/look.cube (Adobe .cube, 3D) is parsed
// on the fly and embedded into the Photoreal mpv user shader as a linearly
// filtered 3D texture via the `//!TEXTURE` directive. That means any public
// film/colour LUT can be dropped in over Wi-Fi (pymobiledevice3 apps push)
// and becomes part of the final SDR output, without rebuilding the app.


// 6211: two independent, opt-in image stages. Each has its own function, its
// own toggle and its own parameters, so one can be enabled without touching the
// other. Both default to OFF, which keeps the accepted 6209 picture identical.
static struct pl_deband_params g_pDebandStage;

static void PXConfigureDebandStage(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud integerForKey:@"px.debandStage"] == 0) {
        g_pRenderParams.deband_params = NULL;
        return;
    }
    float strength = [ud objectForKey:@"px.debandStrength"] ? [ud floatForKey:@"px.debandStrength"] : 3.0f;
    if (strength < 0.5f) strength = 0.5f;
    if (strength > 12.0f) strength = 12.0f;
    g_pDebandStage = pl_deband_default_params;
    g_pDebandStage.iterations = 2;
    g_pDebandStage.threshold = strength;
    g_pDebandStage.radius = 16.0f;
    // HDR: any grain shifts absolute luminance, so it stays at zero here.
    g_pDebandStage.grain = 0.0f;
    g_pRenderParams.deband_params = &g_pDebandStage;
}

static void PXUpdateRenderParams(void) {
    if (!g_pVk || !g_pVk->gpu) return;
    if (g_pLastFsrMode >= 0 && (g_pParamTick++ % 15) != 0) return;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger mode = [ud objectForKey:@"px.fsr1"] ? [ud integerForKey:@"px.fsr1"] : 0;
    NSInteger ewaSharp = [ud objectForKey:@"px.ewaSharp"] ? [ud integerForKey:@"px.ewaSharp"] : 0;
    float sharp = [ud objectForKey:@"px.fsr1Sharpness"] ? [ud floatForKey:@"px.fsr1Sharpness"] : 0.2f;
    if (sharp < 0.0f) sharp = 0.0f;
    if (sharp > 1.0f) sharp = 1.0f;
    BOOL customOn = [ud objectForKey:@"px.customShader"] ? [ud boolForKey:@"px.customShader"] : NO;
    NSString *customText = [ud stringForKey:@"px.customShaderText"];
    NSUInteger customHash = (customOn && customText.length > 0) ? customText.hash : 0;
    BOOL debandOn = [ud objectForKey:@"px.deband"] ? [ud boolForKey:@"px.deband"] : YES;
    float debandStrength = [ud objectForKey:@"px.debandStrength"] ? [ud floatForKey:@"px.debandStrength"] : 3.0f;
    if (debandStrength < 0.5f) debandStrength = 0.5f;
    if (debandStrength > 12.0f) debandStrength = 12.0f;
    BOOL aaOn = [ud objectForKey:@"px.antiAliasing"] ? [ud boolForKey:@"px.antiAliasing"] : YES;
    BOOL photorealOn = [ud objectForKey:@"px.photoreal"] ? [ud boolForKey:@"px.photoreal"] : YES;
    float prCAS = [ud objectForKey:@"px.prCAS"] ? [ud floatForKey:@"px.prCAS"] : 0.30f;
    float prGrain = [ud objectForKey:@"px.prGrain"] ? [ud floatForKey:@"px.prGrain"] : 0.015f;
    float prDetail = [ud objectForKey:@"px.prDetail"] ? [ud floatForKey:@"px.prDetail"] : 0.25f;
    float prDeband = [ud objectForKey:@"px.prDeband"] ? [ud floatForKey:@"px.prDeband"] : 1.0f;
    // 6133: when px.metalFX was never written, keep the last applied state.
    // Before this, any remote.json without a "metalFX" key reset it to NO and
    // the stream silently fell back to the EWA upscaler.
    BOOL metalFX = [ud objectForKey:@"px.metalFX"] ? [ud boolForKey:@"px.metalFX"] : [ud boolForKey:@"px.metalFXWanted"];
    // 6131: LUT loading disabled - the LUT only fed the graded shader, which
    // is commented out below. Delete this comment marker to restore.
    // 6097: live remote control. Documents/remote.json can be pushed over Wi-Fi
    // (pymobiledevice3 apps push) and overrides the sliders without touching
    // the iPad. Missing keys keep the on-device values.
    NSString *remoteDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (remoteDocs.length) {
        NSString *remoteFile = [remoteDocs stringByAppendingPathComponent:@"remote.json"];
        NSData *remoteData = [NSData dataWithContentsOfFile:remoteFile];
        if (remoteData) {
            NSDictionary *rj = [NSJSONSerialization JSONObjectWithData:remoteData options:0 error:nil];
            if ([rj isKindOfClass:[NSDictionary class]]) {
                if (rj[@"photoreal"] != nil) photorealOn = [rj[@"photoreal"] boolValue];
                if (rj[@"prCAS"] != nil) prCAS = [rj[@"prCAS"] floatValue];
                if (rj[@"prGrain"] != nil) prGrain = [rj[@"prGrain"] floatValue];
                if (rj[@"prDetail"] != nil) prDetail = [rj[@"prDetail"] floatValue];
                if (rj[@"prDeband"] != nil) prDeband = [rj[@"prDeband"] floatValue];
                if (rj[@"metalFX"] != nil) metalFX = [rj[@"metalFX"] boolValue];
    // 6151: HDR peak targets live, so the display mapping can be tuned without
    // leaving the game (px.hdrPeak = target, px.hdrGamePeak = source).
    if (rj[@"hdrPeak"] != nil) [ud setFloat:[rj[@"hdrPeak"] floatValue] forKey:@"px.hdrPeak"];
    if (rj[@"hdrGamePeak"] != nil) [ud setFloat:[rj[@"hdrGamePeak"] floatValue] forKey:@"px.hdrGamePeak"];
    // 6147: frame generation live (0/1), for A/B without leaving the game.
    if (rj[@"frameGeneration"] != nil) [ud setInteger:[rj[@"frameGeneration"] integerValue] forKey:@"px.frameGeneration"];
    // 6145: source primaries for the HDR path (0 = BT.2020 container, 1 = BT.709).
    if (rj[@"srcPrim"] != nil) [ud setInteger:[rj[@"srcPrim"] integerValue] forKey:@"px.srcPrim"];
    // 6142: HDR display-light gain for the next update (1.0 = off).
    if (rj[@"hdrLight"] != nil) [ud setFloat:[rj[@"hdrLight"] floatValue] forKey:@"px.hdrLight"];
    // 6134: HDR output toggle for the NEXT connection. The swapchain format,
    // the layer colours and the EDR flag are fixed when the session opens, so
    // this cannot switch a running stream.
    if (rj[@"hdr10"] != nil) [ud setBool:[rj[@"hdr10"] boolValue] forKey:@"px.hdr10"];
    // 6133: set the bitrate for the NEXT connection. The video profile is
    // negotiated once at session start, so this cannot change a running stream.
    if (rj[@"bitrate"] != nil) {
        int v = [rj[@"bitrate"] intValue];
        if (v >= 2000 && v <= 1000000) [ud setInteger:v forKey:@"px.bitrateValue"]; // 6322
    }
    // 6212: the mode as well. effectiveBitrate() only honours px.bitrateValue
    // when px.bitrateMode == 2 (manual); with the mode unset the app silently
    // fell back to the auto value (15 Mbit at 1080p H.265), so a bitrate
    // request never arrived at the console. 0 = auto, 1 = start value,
    // 2 = manual - same meaning as the settings picker.
    if (rj[@"bitrateMode"] != nil) {
        int m = [rj[@"bitrateMode"] intValue];
        if (m < 0) m = 0;
        if (m > 2) m = 2;
        [ud setInteger:m forKey:@"px.bitrateMode"];
    }
    // 6124: diagnostic split-screen (left = libplacebo/lanczos, right = MetalFX).
    if (rj[@"mfxSplit"] != nil) {
        [ud setInteger:[rj[@"mfxSplit"] integerValue] forKey:@"px.mfxSplit"];
    }
    // 6127: 16-bit intermediate (live).
    if (rj[@"mfx16"] != nil) [ud setInteger:[rj[@"mfx16"] integerValue] forKey:@"px.mfx16"];
    // 6175: post-upscale CAS amount (0 = off) and frame-gen fallback mode,
    // both live so they can be compared without leaving the game.
    if (rj[@"cas"] != nil) [ud setFloat:[rj[@"cas"] floatValue] forKey:@"px.cas"];
    if (rj[@"fgFallback"] != nil) [ud setInteger:[rj[@"fgFallback"] integerValue]
                                          forKey:@"px.fgFallback"];
    // 6176: 0 = MetalFX Spatial + frame generation, 1 = libplacebo EWA Lanczos
    // (quality, 60 Hz). Live.
    if (rj[@"upscaler"] != nil) [ud setInteger:[rj[@"upscaler"] integerValue]
                                        forKey:@"px.upscaler"];
    // 6226: Fernschalter fuer den Ausgabepfad (Menue-Wahl bleibt nicht haengen).
    if (rj[@"superRes"] != nil) {
        NSInteger sr = [rj[@"superRes"] integerValue];
        if (sr < 0) sr = 0;
        if (sr > 4) sr = 4;
        [ud setInteger:sr forKey:@"px.superRes"];
    }
    if (rj[@"placebo"] != nil) {
        NSInteger pl = [rj[@"placebo"] integerValue];
        [ud setInteger:(pl > 0 ? 1 : 0) forKey:@"px.placebo"];
    }
    if (rj[@"magicDenoise"] != nil) {
        float dv = [rj[@"magicDenoise"] floatValue];
        if (dv < 0.0f) dv = 0.0f;
        if (dv > 1.0f) dv = 1.0f;
        [ud setFloat:dv forKey:@"px.magicDenoise"];
    }
    if (rj[@"magicLanczos"] != nil) {
        [ud setBool:[rj[@"magicLanczos"] boolValue] forKey:@"px.magicLanczos"];
    }
    if (rj[@"fsr1Sharpness"] != nil) {
        float sv = [rj[@"fsr1Sharpness"] floatValue];
        if (sv < -0.6f) sv = -0.6f;
        if (sv > 1.0f) sv = 1.0f;
        [ud setFloat:sv forKey:@"px.fsr1Sharpness"];
    }
    // 6204: 60/120 Hz live. Without frame generation 120 Hz buys nothing and
    // only doubles the display-link work and the panel power.
    if (rj[@"displayHz"] != nil) [ud setInteger:[rj[@"displayHz"] integerValue]
                                         forKey:@"px.displayHz"];
    // 6213: Present-Tiefe und Input-Frequenz. Beide werden beim Verbinden
    // gelesen (Swapchain bzw. Poll-Timer), also nicht live umschaltbar.
    if (rj[@"swapDepth"] != nil) {
        int v = [rj[@"swapDepth"] intValue];
        if (v < 2) v = 2;
        if (v > 4) v = 4;
        [ud setInteger:v forKey:@"px.swapDepth"];
    }
    // 6214: Klarheits-Stufe, live einstellbar (Staerke in Prozent, Schwelle,
    // Kantengrenze, Radius in Quellpixeln).
    // 6216: eigener EWA-Kernel
    // 6219: Entkoernung in ruhigen Flaechen
    if (rj[@"denoiseFlat"] != nil) {
        float v = [rj[@"denoiseFlat"] floatValue];
        if (v < 0.0f) v = 0.0f;
        if (v > 1.0f) v = 1.0f;
        [ud setFloat:v forKey:@"px.denoiseFlat"];
    }
    if (rj[@"denoiseLo"] != nil) [ud setFloat:[rj[@"denoiseLo"] floatValue] forKey:@"px.denoiseLo"];
    if (rj[@"denoiseHi"] != nil) [ud setFloat:[rj[@"denoiseHi"] floatValue] forKey:@"px.denoiseHi"];
    // 6217: Clamp-Schaerfung
    if (rj[@"clampMode"] != nil) [ud setBool:[rj[@"clampMode"] boolValue] forKey:@"px.clampMode"];
    if (rj[@"clampAmount"] != nil) {
        float v = [rj[@"clampAmount"] floatValue];
        if (v < 0.0f) v = 0.0f;
        if (v > 2.0f) v = 2.0f;
        [ud setFloat:v forKey:@"px.clampAmount"];
    }
    if (rj[@"filterCustom"] != nil) [ud setBool:[rj[@"filterCustom"] boolValue] forKey:@"px.filterCustom"];
    if (rj[@"filterBlur"] != nil) [ud setFloat:[rj[@"filterBlur"] floatValue] forKey:@"px.filterBlur"];
    if (rj[@"filterRadius"] != nil) [ud setFloat:[rj[@"filterRadius"] floatValue] forKey:@"px.filterRadius"];
    if (rj[@"filterAntiring"] != nil) [ud setFloat:[rj[@"filterAntiring"] floatValue] forKey:@"px.filterAntiring"];
    if (rj[@"filterClamp"] != nil) [ud setFloat:[rj[@"filterClamp"] floatValue] forKey:@"px.filterClamp"];
    if (rj[@"clarity"] != nil) {
        float v = [rj[@"clarity"] floatValue] / 100.0f;
        if (v < 0.0f) v = 0.0f;
        if (v > 1.5f) v = 1.5f;
        [ud setFloat:v forKey:@"px.clarity"];
    }
    if (rj[@"clarityT"] != nil) {
        float v = [rj[@"clarityT"] floatValue];
        if (v < 0.0005f) v = 0.0005f;
        [ud setFloat:v forKey:@"px.clarityT"];
    }
    if (rj[@"clarityE"] != nil) {
        float v = [rj[@"clarityE"] floatValue];
        if (v < 0.02f) v = 0.02f;
        [ud setFloat:v forKey:@"px.clarityE"];
    }
    if (rj[@"clarityGrid"] != nil) {
        int v = [rj[@"clarityGrid"] intValue];
        if (v != 5) v = 3;
        [ud setInteger:v forKey:@"px.clarityGrid"];
    }
    if (rj[@"clarityR"] != nil) {
        int v = [rj[@"clarityR"] intValue];
        if (v < 3) v = 3;
        if (v > 31) v = 31;
        [ud setInteger:v forKey:@"px.clarityR"];
    }
    if (rj[@"inputHz"] != nil) {
        int v = [rj[@"inputHz"] intValue];
        if (v < 60) v = 60;
        if (v > 240) v = 240;
        [ud setInteger:v forKey:@"px.inputHz"];
    }
    // 6211: the two opt-in image stages, independent of each other.
    if (rj[@"deband"] != nil) [ud setInteger:[rj[@"deband"] integerValue]
                                      forKey:@"px.debandStage"];
    if (rj[@"debandStrength"] != nil) [ud setFloat:[rj[@"debandStrength"] floatValue]
                                            forKey:@"px.debandStrength"];
    // 6187: prCAS/prDetail are also written to defaults so they can be set
    // remotely without the key having to stay in remote.json.
    if (rj[@"prCAS"] != nil) {
        prCAS = [rj[@"prCAS"] floatValue];
        [ud setFloat:prCAS forKey:@"px.prCAS"];
    }
    if (rj[@"prDetail"] != nil) {
        prDetail = [rj[@"prDetail"] floatValue];
        [ud setFloat:prDetail forKey:@"px.prDetail"];
    }
    // 6190: the FSR1 and custom hooks are the last two that can run at all;
    // they are worth ~1 ms at 1080p, which decides whether 120 Hz fits.
    if (rj[@"fsr1"] != nil) {
        mode = [rj[@"fsr1"] integerValue];
        [ud setInteger:mode forKey:@"px.fsr1"];
    }
    if (rj[@"customShader"] != nil) {
        BOOL on = [rj[@"customShader"] boolValue];
        [ud setBool:on forKey:@"px.customShader"];
        customOn = on;
    }
    if (rj[@"photoreal"] != nil) {
        [ud setBool:photorealOn forKey:@"px.photoreal"];
    }
    // 6177: 0 = EWA lanczossharp, 1 = EWA lanczos4sharpest (sharper, ~5-7 ms).
    if (rj[@"ewaSharp"] != nil) [ud setInteger:[rj[@"ewaSharp"] integerValue]
                                        forKey:@"px.ewaSharp"];
    // 6178: throw the stored stick centre away and learn it again.
    if (rj[@"stickRecal"] != nil) [ud setInteger:[rj[@"stickRecal"] integerValue]
                                          forKey:@"px.stickRecal"];
                if (rj[@"shot"] != nil) {
                    BOOL s = [rj[@"shot"] boolValue];
                    if (s && !g_pLastShotReq) g_pWantShot = YES;
                    g_pLastShotReq = s;
                }
                // 6181: burst capture for motion analysis.
                if (rj[@"rec"] != nil) {
                    g_pRecLeft = [rj[@"rec"] intValue];
                    g_pRecTick = 0;
                    if (rj[@"recEvery"] != nil) {
                        g_pRecEvery = [rj[@"recEvery"] intValue];
                        if (g_pRecEvery < 1) g_pRecEvery = 1;
                    }
                    os_log(g_vdec_log, "[Record] %d frames, every %d",
                           g_pRecLeft, g_pRecEvery);
                }
            }
        }
    }
    float hdrPeak = [ud objectForKey:@"px.hdrPeak"] ? [ud floatForKey:@"px.hdrPeak"] : 1000.0f;
    if (hdrPeak < 100.0f) hdrPeak = 1000.0f;
    // 6175: both are cheap, live, and read on every update (not only when the
    // renderer rebuilds a hook), so they can be A/B'd from remote.json without
    // touching the game.
    g_pCasAmount = [ud objectForKey:@"px.cas"] ? [ud floatForKey:@"px.cas"] : 0.25f;
    if (g_pCasAmount < 0.0f) g_pCasAmount = 0.0f;
    if (g_pCasAmount > 1.0f) g_pCasAmount = 1.0f;
    PXFG_SetSnapFallback([ud objectForKey:@"px.fgFallback"]
                         ? (int)[ud integerForKey:@"px.fgFallback"] : 1);
    NSInteger preset = [ud objectForKey:@"px.renderingPreset"] ? [ud integerForKey:@"px.renderingPreset"] : 1;

    BOOL changed = (mode != g_pLastFsrMode) ||
                   (ewaSharp != g_pLastEwaSharp) ||
                   (fabsf(([ud objectForKey:@"px.denoiseFlat"] ? [ud floatForKey:@"px.denoiseFlat"] : 0.0f) - g_pLastDnAmt) > 0.005f) ||
                   (([ud objectForKey:@"px.clampMode"] ? (int)[ud boolForKey:@"px.clampMode"] : 0) != g_pLastClampMode) ||
                   (fabsf(([ud objectForKey:@"px.clampAmount"] ? [ud floatForKey:@"px.clampAmount"] : 0.6f) - g_pLastClampAmt) > 0.005f) ||
                   (([ud objectForKey:@"px.filterCustom"] ? (int)[ud boolForKey:@"px.filterCustom"] : 0) != g_pLastFilterCustom) ||
                   (fabsf(([ud objectForKey:@"px.filterBlur"] ? [ud floatForKey:@"px.filterBlur"] : 0.88f) - g_pLastFilterBlur) > 0.005f) ||
                   (fabsf(([ud objectForKey:@"px.filterRadius"] ? [ud floatForKey:@"px.filterRadius"] : 3.2f) - g_pLastFilterRadius) > 0.005f) ||
                   (fabsf(([ud objectForKey:@"px.filterAntiring"] ? [ud floatForKey:@"px.filterAntiring"] : 0.0f) - g_pLastFilterAntiring) > 0.005f) ||
                   (fabsf(g_pCasAmount - g_pLastCasSeen) > 0.01f) ||
                   ((int)[ud integerForKey:@"px.debandStage"] != g_pLastDebandStage) ||
                   // 6214: Klarheits-Stufe muss das Parameter-Update ausloesen
                   (fabsf(([ud objectForKey:@"px.clarity"] ? [ud floatForKey:@"px.clarity"] : 0.0f) - g_pLastClarity) > 0.005f) ||
                   (fabsf(([ud objectForKey:@"px.clarityT"] ? [ud floatForKey:@"px.clarityT"] : 0.010f) - g_pLastClarityT) > 0.0005f) ||
                   (fabsf(([ud objectForKey:@"px.clarityE"] ? [ud floatForKey:@"px.clarityE"] : 0.18f) - g_pLastClarityE) > 0.005f) ||
                   (([ud objectForKey:@"px.clarityR"] ? (int)[ud integerForKey:@"px.clarityR"] : 9) != g_pLastClarityR) ||
                   (([ud objectForKey:@"px.clarityGrid"] ? (int)[ud integerForKey:@"px.clarityGrid"] : 3) != g_pLastClarityGrid) ||
                   (sharp > g_pLastFsrSharp + 0.0001f) ||
                   (sharp < g_pLastFsrSharp - 0.0001f) ||
                   (debandOn != g_pLastDeband) ||
                   (aaOn != g_pLastAA) ||
                   (photorealOn != g_pLastPhotoreal) ||
                   (prCAS != g_pLastPrCAS) ||
                   (prGrain != g_pLastPrGrain) ||
                   (prDetail != g_pLastPrDetail) ||
                   (prDeband != g_pLastPrDeband) ||
                   (metalFX != g_pLastMetalFX) ||
                   (preset != g_pLastPreset) ||
                   (fabsf(hdrPeak - g_pLastHdrPeak) > 0.5f) ||
                   (customHash != g_pLastCustomHash);
    if (!changed) return;

    if (g_pFsrHook) {
        pl_gpu_finish(g_pVk->gpu);
        pl_mpv_user_shader_destroy(&g_pFsrHook);
        g_pFsrHook = NULL;
    }
    if (g_pCustomHook) {
        pl_gpu_finish(g_pVk->gpu);
        pl_mpv_user_shader_destroy(&g_pCustomHook);
        g_pCustomHook = NULL;
    }
    g_pNumHooks = 0;
    // 6131: ------------------------------------------------------------------
    // DISABLED: every hook that changed the picture.
    //   photoreal shader = CAS + saturation + contrast + gamma + lift + teal
    //                     + detail + grain + .cube LUT
    //   FSR1            = sharpening upscaler
    //   custom shader   = user hook (CAS / sharpen / grain / imported hook)
    // libplacebo now renders the stream untouched; MetalFX only upscales.
    // 6166: photoreal grade re-enabled: CAS + saturation + contrast + gamma
    // + temp + lift + teal + detail + grain + optional .cube LUT.
    if (photorealOn) {
        // 6219: Entkoernung vor der Schaerfung (eigener Hook, zuerst in der Kette)
        float dnAmt = [ud objectForKey:@"px.denoiseFlat"] ? [ud floatForKey:@"px.denoiseFlat"] : 0.0f;
        float dnLo = [ud objectForKey:@"px.denoiseLo"] ? [ud floatForKey:@"px.denoiseLo"] : 0.002f;
        float dnHi = [ud objectForKey:@"px.denoiseHi"] ? [ud floatForKey:@"px.denoiseHi"] : 0.010f;
        if (dnAmt < 0.0f) dnAmt = 0.0f;
        if (dnAmt > 1.0f) dnAmt = 1.0f;
        if (g_pDenoiseHook) {
            pl_gpu_finish(g_pVk->gpu);
            pl_mpv_user_shader_destroy(&g_pDenoiseHook);
            g_pDenoiseHook = NULL;
        }
        if (dnAmt > 0.005f) {
            NSString *ds = [NSString stringWithUTF8String:px_denoise_shader];
            ds = [ds stringByReplacingOccurrencesOfString:@"{{AMT}}"
                    withString:[NSString stringWithFormat:@"%g", dnAmt]];
            ds = [ds stringByReplacingOccurrencesOfString:@"{{LO}}"
                    withString:[NSString stringWithFormat:@"%g", dnLo]];
            ds = [ds stringByReplacingOccurrencesOfString:@"{{HI}}"
                    withString:[NSString stringWithFormat:@"%g", dnHi]];
            g_pDenoiseHook = (struct pl_hook *)pl_mpv_user_shader_parse(g_pVk->gpu, ds.UTF8String,
                                                                       strlen(ds.UTF8String));
            os_log(g_vdec_log, "[Placebo] flat denoise amt=%.2f -> %{public}s",
                   dnAmt, g_pDenoiseHook ? "ok" : "parse failed");
            if (g_pDenoiseHook && g_pNumHooks < 3) g_pHooks[g_pNumHooks++] = g_pDenoiseHook;
        }
        g_pLastDnAmt = dnAmt;

        // 6217: Clamp-Schaerfung statt CAS/Photoreal, wenn px.clampMode = 1.
        BOOL clampOn = [ud objectForKey:@"px.clampMode"] ? [ud boolForKey:@"px.clampMode"] : NO;
        float clampAmt = [ud objectForKey:@"px.clampAmount"] ? [ud floatForKey:@"px.clampAmount"] : 0.6f;
        if (clampAmt < 0.0f) clampAmt = 0.0f;
        if (clampAmt > 2.0f) clampAmt = 2.0f;
        if (g_pClampHook) {
            pl_gpu_finish(g_pVk->gpu);
            pl_mpv_user_shader_destroy(&g_pClampHook);
            g_pClampHook = NULL;
        }
        if (clampOn && clampAmt > 0.005f) {
            NSString *cs = [NSString stringWithUTF8String:px_clamp_shader];
            cs = [cs stringByReplacingOccurrencesOfString:@"{{AMT}}"
                    withString:[NSString stringWithFormat:@"%g", clampAmt]];
            cs = [cs stringByReplacingOccurrencesOfString:@"{{R}}"
                    withString:@"2.0"];
            g_pClampHook = (struct pl_hook *)pl_mpv_user_shader_parse(g_pVk->gpu, cs.UTF8String,
                                                                      strlen(cs.UTF8String));
            os_log(g_vdec_log, "[Placebo] clamp sharpen amt=%.2f -> %{public}s",
                   clampAmt, g_pClampHook ? "ok" : "parse failed");
            if (g_pClampHook) g_pHooks[g_pNumHooks++] = g_pClampHook;
            g_pFsrEnabled = YES;
        } else {
        // 6106: one hook at MAIN (CAS + grade + LUT). The PREOUTPUT variant was
        // ~8 ms more expensive at full resolution and caused drops.
        NSString *prShader = [NSString stringWithUTF8String:px_photoreal_shader];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_CAS 0.30"
                     withString:[NSString stringWithFormat:@"#define PR_CAS %g", prCAS]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_DETAIL 0.0"
                     withString:[NSString stringWithFormat:@"#define PR_DETAIL %g", prDetail]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_GRAIN 0.015"
                     withString:[NSString stringWithFormat:@"#define PR_GRAIN %g", prGrain]];
        if (!g_pFsrHook) {
            g_pFsrHook = pl_mpv_user_shader_parse(g_pVk->gpu, prShader.UTF8String,
                                                  strlen(prShader.UTF8String));
        }
        if (g_pFsrHook) g_pHooks[g_pNumHooks++] = g_pFsrHook;
        g_pFsrEnabled = YES;
        }
    } else {
        g_pFsrEnabled = (mode != 0);
        if (g_pFsrEnabled) {
            NSString *fsrShader = [NSString stringWithUTF8String:px_fsr_shader];
            fsrShader = [fsrShader stringByReplacingOccurrencesOfString:@"#define FSR1_SHARPNESS 0.2"
                                                             withString:[NSString stringWithFormat:@"#define FSR1_SHARPNESS %g", sharp]];
            g_pFsrHook = pl_mpv_user_shader_parse(g_pVk->gpu, fsrShader.UTF8String,
                                                  strlen(fsrShader.UTF8String));
            if (!g_pFsrHook) {
                g_pFsrHook = pl_mpv_user_shader_parse(g_pVk->gpu, px_fsr_shader,
                                                      strlen(px_fsr_shader));
            }
            if (g_pFsrHook) {
                g_pHooks[g_pNumHooks++] = g_pFsrHook;
            }
        }
        // PXPlay custom shader (plSetCustomShaderText): an optional second hook
        // after FSR1, e.g. CAS / adaptive sharpen / film grain / an imported .hook.
        if (customOn && customText.length > 0) {
            g_pCustomHook = pl_mpv_user_shader_parse(g_pVk->gpu, customText.UTF8String,
                                                     strlen(customText.UTF8String));
            if (g_pCustomHook) {
                if (g_pNumHooks < 3) g_pHooks[g_pNumHooks++] = g_pCustomHook;
                os_log(g_vdec_log, "[Placebo] PXPlay custom shader loaded (%lu chars)",
                       (unsigned long)customText.length);
            } else {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[Placebo] PXPlay custom shader parse failed");
            }
        }
    }

    // 6179: fine sharpening on the OUTPUT (after scaling, in display space) for
    // the EWA path. The MetalFX path sharpens in its blit instead, so without
    // this the sharpness slider did nothing while EWA was active. Amount comes
    // from the same px.cas, so one slider drives both paths. Coring keeps it
    // off the flat areas where the encoder noise lives.
    BOOL ewaPath = !PXMetalFXWanted();
    float fineAmt = ewaPath ? g_pCasAmount : 0.0f;
    if (fabsf(fineAmt - g_pLastFine) > 0.01f) {
        if (g_pFineHook) {
            pl_gpu_finish(g_pVk->gpu);
            pl_mpv_user_shader_destroy(&g_pFineHook);
            g_pFineHook = NULL;
        }
        g_pLastFine = fineAmt;
        if (fineAmt > 0.005f) {
            NSString *fine = [NSString stringWithUTF8String:px_fine_shader];
            fine = [fine stringByReplacingOccurrencesOfString:@"#define PF_AMT 0.0"
                    withString:[NSString stringWithFormat:@"#define PF_AMT %g",
                                fineAmt * 0.9f]];
            fine = [fine stringByReplacingOccurrencesOfString:@"#define PF_THR 0.0"
                    withString:[NSString stringWithFormat:@"#define PF_THR %g", 0.006f]];
            g_pFineHook = pl_mpv_user_shader_parse(g_pVk->gpu, fine.UTF8String,
                                                   strlen(fine.UTF8String));
            os_log(g_vdec_log, "[Placebo] fine sharpen amt=%.2f -> %{public}s",
                   fineAmt, g_pFineHook ? "ok" : "parse failed");
        }
    }
    // 6214: Klarheits-Stufe. Wird nur gebaut, wenn px.clarity > 0 ist; jede
    // Aenderung an Staerke/Schwelle/Kante/Radius baut sie neu auf.
    float clarityAmt = [ud objectForKey:@"px.clarity"] ? [ud floatForKey:@"px.clarity"] : 0.0f;
    if (clarityAmt < 0.0f) clarityAmt = 0.0f;
    if (clarityAmt > 1.5f) clarityAmt = 1.5f;
    float clarityT = [ud objectForKey:@"px.clarityT"] ? [ud floatForKey:@"px.clarityT"] : 0.010f;
    float clarityE = [ud objectForKey:@"px.clarityE"] ? [ud floatForKey:@"px.clarityE"] : 0.18f;
    int   clarityR = [ud objectForKey:@"px.clarityR"] ? (int)[ud integerForKey:@"px.clarityR"] : 9;
    int   clarityGrid = [ud objectForKey:@"px.clarityGrid"] ? (int)[ud integerForKey:@"px.clarityGrid"] : 3;
    if (clarityT < 0.0005f) clarityT = 0.0005f;
    if (clarityE < 0.02f) clarityE = 0.02f;
    if (clarityR < 3) clarityR = 3;
    if (clarityR > 31) clarityR = 31;

    BOOL clarityChanged = (fabsf(clarityAmt - g_pLastClarity) > 0.005f) ||
                          (fabsf(clarityT - g_pLastClarityT) > 0.0005f) ||
                          (fabsf(clarityE - g_pLastClarityE) > 0.005f) ||
                          (clarityR != g_pLastClarityR) ||
                          (clarityGrid != g_pLastClarityGrid);
    if (clarityChanged) {
        if (g_pClarityHook) {
            pl_gpu_finish(g_pVk->gpu);
            pl_mpv_user_shader_destroy(&g_pClarityHook);
            g_pClarityHook = NULL;
        }
        g_pLastClarity = clarityAmt;
        g_pLastClarityT = clarityT;
        g_pLastClarityE = clarityE;
        g_pLastClarityR = clarityR;
        g_pLastClarityGrid = clarityGrid;
        if (clarityAmt > 0.005f) {
            // 6215: Abtastgitter zur Laufzeit erzeugen - 3 (9 Punkte) oder 5 (25).
            int grid = [ud objectForKey:@"px.clarityGrid"] ? (int)[ud integerForKey:@"px.clarityGrid"] : 3;
            if (grid != 5) grid = 3;
            int half = (grid - 1) / 2;
            int taps = grid * grid;
            float stepDiv = (grid == 5) ? 2.0f : 1.0f;
            NSMutableString *samples = [NSMutableString string];
            [samples appendFormat:@"    for (int y = -%d; y <= %d; ++y) {\n", half, half];
            [samples appendString:@"        for (int x = -" ];
            [samples appendFormat:@"%d; x <= %d; ++x) {\n", half, half];
            [samples appendString:@"            vec2 off = vec2(float(x), float(y)) * CL_STEP * HOOKED_pt;\n"];
            [samples appendString:@"            sum += dot(HOOKED_texOff(off).rgb, cl_luma);\n"];
            [samples appendString:@"        }\n    }\n"];

            NSString *cl = [NSString stringWithUTF8String:px_clarity_shader];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{SAMPLES}}" withString:samples];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{NORM}}"
                    withString:[NSString stringWithFormat:@"%g", 1.0f / (float)taps]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{AMT}}"
                    withString:[NSString stringWithFormat:@"%g", clarityAmt]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{T0}}"
                    withString:[NSString stringWithFormat:@"%g", clarityT]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{T1}}"
                    withString:[NSString stringWithFormat:@"%g", clarityT * 2.0f]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{E0}}"
                    withString:[NSString stringWithFormat:@"%g", clarityE]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{E1}}"
                    withString:[NSString stringWithFormat:@"%g", clarityE * 1.6f]];
            cl = [cl stringByReplacingOccurrencesOfString:@"{{STEP}}"
                    withString:[NSString stringWithFormat:@"%g", (float)clarityR / stepDiv]];
            g_pClarityHook = pl_mpv_user_shader_parse(g_pVk->gpu, cl.UTF8String,
                                                      strlen(cl.UTF8String));
            os_log(g_vdec_log, "[Placebo] clarity amt=%.2f t=%.4f e=%.3f r=%d -> %{public}s",
                   clarityAmt, clarityT, clarityE, clarityR,
                   g_pClarityHook ? "ok" : "parse failed");
        }
    }
    if (g_pClarityHook && g_pNumHooks < 4) g_pHooks[g_pNumHooks++] = g_pClarityHook;

    if (g_pFineHook && g_pNumHooks < 3) g_pHooks[g_pNumHooks++] = g_pFineHook;

    // 6054 renderer exactly: libplacebo's high-quality defaults unchanged,
    // plus only the FSR / custom user-shader hooks. No custom color map, no
    // contrast recovery, no live peak detect, no deband. The only live HDR
    // control is the PQ output target: the 6054 path was fixed at 1000 nits,
    // which is also the default here, but the Display-Peak stepper can now
    // lower/raise it without restarting the stream.
    g_pRenderParams = pl_render_high_quality_params;
    // Kein Tone-Mapping, kein Gamut-Mapping: out-of-range wird nur geklippt.
    // pl_tone_map_clip ist laut libplacebo "performs no tone-mapping".
    g_pHdrMapParams = pl_color_map_default_params;
    g_pHdrMapParams.tone_mapping_function = &pl_tone_map_clip;
    g_pHdrMapParams.gamut_mapping = &pl_gamut_map_clip;
    g_pHdrMapParams.contrast_recovery = 0.0f;
    g_pHdrMapParams.mastering_clip = 0.0f;
    g_pHdrMapParams.film_strength = 0.0f;
    g_pRenderParams.color_map_params = &g_pHdrMapParams;
    // 6177/6191: EWA filter, live. Measured on the device: ewa_lanczossharp
    // costs ~16 ms at 2732x1536, which rules out 120 Hz. The cheaper kernels
    // below are the candidates for quality at 120 fps; px.ewaSharp picks one:
    //   0 = lanczossharp (default), 1 = lanczos4sharpest, 2 = robidouxsharp,
    //   3 = robidoux, 4 = bilinear (cheapest, only for measurement)
    // 6216: optionaler eigener Kernel. Wird nur gebaut, wenn px.filterCustom = 1;
    // dann ersetzt er die Auswahl darunter.
    BOOL filterCustom = [ud objectForKey:@"px.filterCustom"] ? [ud boolForKey:@"px.filterCustom"] : NO;
    float filterBlur = [ud objectForKey:@"px.filterBlur"] ? [ud floatForKey:@"px.filterBlur"] : 0.88f;
    float filterRadius = [ud objectForKey:@"px.filterRadius"] ? [ud floatForKey:@"px.filterRadius"] : 3.2f;
    float filterAntiring = [ud objectForKey:@"px.filterAntiring"] ? [ud floatForKey:@"px.filterAntiring"] : 0.0f;
    float filterClamp = [ud objectForKey:@"px.filterClamp"] ? [ud floatForKey:@"px.filterClamp"] : 0.0f;
    if (filterBlur < 0.5f) filterBlur = 0.5f;
    if (filterBlur > 1.5f) filterBlur = 1.5f;
    if (filterRadius < 2.0f) filterRadius = 2.0f;
    if (filterRadius > 4.0f) filterRadius = 4.0f;
    if (filterAntiring < 0.0f) filterAntiring = 0.0f;
    if (filterAntiring > 1.0f) filterAntiring = 1.0f;
    if (filterClamp < 0.0f) filterClamp = 0.0f;
    if (filterClamp > 1.0f) filterClamp = 1.0f;

    BOOL filterChanged = ((int)filterCustom != g_pLastFilterCustom) ||
                         (fabsf(filterBlur - g_pLastFilterBlur) > 0.005f) ||
                         (fabsf(filterRadius - g_pLastFilterRadius) > 0.005f) ||
                         (fabsf(filterAntiring - g_pLastFilterAntiring) > 0.005f) ||
                         (fabsf(filterClamp - g_pLastFilterClamp) > 0.005f);
    if (filterChanged) {
        g_pCustomFilterBuilt = false;
        if (filterCustom) {
            g_pCustomFilter = pl_filter_ewa_lanczossharp;
            g_pCustomFilter.name = "px-custom";
            g_pCustomFilter.description = "EWA Lanczos (eigene Koeffizienten)";
            g_pCustomFilter.radius = filterRadius;
            g_pCustomFilter.blur = filterBlur;
            g_pCustomFilter.antiring = filterAntiring;
            g_pCustomFilter.clamp = filterClamp;
            g_pCustomFilter.polar = true;
            g_pCustomFilterBuilt = true;
            os_log(g_vdec_log, "[Placebo] custom filter blur=%.2f radius=%.2f antiring=%.2f",
                   filterBlur, filterRadius, filterAntiring);
        }
        g_pLastFilterCustom = (int)filterCustom;
        g_pLastFilterBlur = filterBlur;
        g_pLastFilterRadius = filterRadius;
        g_pLastFilterAntiring = filterAntiring;
        g_pLastFilterClamp = filterClamp;
    }

    switch ([ud integerForKey:@"px.ewaSharp"]) {
    case 1:  g_pRenderParams.upscaler = &pl_filter_ewa_lanczos4sharpest; break;
    case 2:  g_pRenderParams.upscaler = &pl_filter_ewa_robidouxsharp; break;
    case 3:  g_pRenderParams.upscaler = &pl_filter_ewa_robidoux; break;
    case 4:  g_pRenderParams.upscaler = &pl_filter_bilinear; break;
    default: g_pRenderParams.upscaler = &pl_filter_ewa_lanczossharp; break;
    }
    if (g_pCustomFilterBuilt) g_pRenderParams.upscaler = &g_pCustomFilter;
    // 6131: deband disabled - it is our own processing on top of the stream.
    // To restore: delete the /* and */ lines below.
    /*
    // 6111 (C): edge-aware deband. Removes the banding that shows up in hazy
    // skies, fog and water gradients after SDR tone mapping. Cheap.
    g_pDebandParams = pl_deband_default_params;
    if (prDeband < 0.0f) prDeband = 0.0f;
    if (prDeband > 1.0f) prDeband = 1.0f;
    g_pDebandParams.threshold *= prDeband;
    g_pDebandParams.grain *= prDeband;
    g_pRenderParams.deband_params = (prDeband > 0.01f) ? &g_pDebandParams : NULL;
    */
    g_pRenderParams.deband_params = NULL;
    // 6174: px.hdr10 entscheidet jetzt beide Wege, nicht nur den HDR-Fall.
    //  - AN  (HDR10/PQ): reines PQ-Passthrough an einen 10-bit-EDR-Layer. Kein
    //    Colour-Map, kein Peak-Detect, kein Dither, kein Deband.
    //  - AUS (SDR): der Stream wird als BT.709/H.265 angefordert (StreamSession)
    //    und die GPU macht nur die Matrix nach sRGB. Kommt trotzdem ein PQ-Frame
    //    an (Codec-Aushandlung fehlgeschlagen, oder px.hdr10 mitten in der
    //    Session umgeschaltet), tone-mappt der Spline-Mapper HDR->SDR statt das
    //    PQ-Bild unverändert als sRGB zu zeigen (das war milchig/ausgewaschen).
    // Dither bleibt fuer 8-bit SDR an (gegen Banding), fuer 10-bit HDR aus.
    BOOL hdrOut = [[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"];
    // Kein Tone-Mapping in irgendeinem Fall: Clip-Parameter gelten immer.
    g_pRenderParams.color_map_params = &g_pHdrMapParams;
    g_pRenderParams.peak_detect_params = NULL;
    // SDR behaelt das Dither aus pl_render_high_quality_params (8-bit-Ausgabe);
    // fuer 10-bit HDR ist es aus.
    if (hdrOut) g_pRenderParams.dither_params = NULL;
    g_pRenderParams.deband_params = NULL;
    g_pRenderParams.sigmoid_params = NULL;
    // 6211: the two opt-in stages. Separate calls, separate prefs - if either is
    // off (default) the pointer stays NULL exactly as before.
    PXConfigureDebandStage();
    if (g_pNumHooks) {
        g_pRenderParams.hooks = g_pHooks;
        g_pRenderParams.num_hooks = g_pNumHooks;
    } else {
        g_pRenderParams.hooks = NULL;
        g_pRenderParams.num_hooks = 0;
    }
    g_pLastFsrMode = mode;
    g_pLastEwaSharp = ewaSharp;
    g_pLastClampMode = [ud objectForKey:@"px.clampMode"] ? (int)[ud boolForKey:@"px.clampMode"] : 0;
    g_pLastClampAmt = [ud objectForKey:@"px.clampAmount"] ? [ud floatForKey:@"px.clampAmount"] : 0.6f;
    g_pLastDebandStage = (int)[ud integerForKey:@"px.debandStage"];
    g_pLastCasSeen = g_pCasAmount;
    g_pLastFsrSharp = sharp;
    g_pLastPreset = preset;
    g_pLastDeband = debandOn;
    g_pLastAA = aaOn;
    g_pLastPhotoreal = photorealOn;
    g_pLastPrCAS = prCAS;
    g_pLastPrGrain = prGrain;
    g_pLastPrDetail = prDetail;
    g_pLastPrDeband = prDeband;
    g_pLastMetalFX = metalFX;
    g_pLastHdrPeak = hdrPeak;
    g_pLastCustomHash = customHash;
    [ud setInteger:(g_pFsrHook ? 1 : 0) forKey:@"px.fsrHook"];
    [ud setInteger:(g_pCustomHook ? 1 : 0) forKey:@"px.customShaderHook"];
    [ud setInteger:g_pNumHooks forKey:@"px.fsrHooks"];
    [ud setBool:metalFX forKey:@"px.metalFXWanted"];
    // px.metalFXActive is owned by the presenter: it flips to 1 only once a
    // frame actually went through MetalFX; turning MetalFX off resets it.
    if (!metalFX) [ud setInteger:0 forKey:@"px.metalFXActive"];
    os_log(g_vdec_log, "[Placebo] live update: fsr=%ld sharp=%.2f custom=%d hooks=%d",
           (long)mode, sharp, (g_pCustomHook ? 1 : 0), g_pNumHooks);
}

// PXPlay FramePacingHandler model: a one-frame render queue pulled by the
// display link at the display refresh, instead of presenting every decoded
// frame immediately (which jitters with network decode timing).
// 6080: small jitter buffer instead of a single "latest frame" slot. The
// remote-play decoder delivers frames in pairs (2 per ~33 ms); with one slot
// the pacer dropped one of every pair (6079 measured 120 presented / 116
// replaced / 116 noFrame per window). Presenting the oldest of up to three
// slots on consecutive ticks keeps every frame and absorbs network jitter,
// without touching the renderer or the image.
#define PX_PACE_CAP 6
// 6136: the queue depth is no longer fixed at 3. px.bufferedFrames ("Gepufferte
// Videobilder") was a dead UI setting - it is now the real depth:
//   0 = Wenige (3, the old fixed value), 1 = Mittel (4), 2 = Viele (6).
// Ticks drain at the display rate (120/s) while frames arrive at 60/s, so the
// depth only grows when the renderer stalls; a deeper queue keeps those frames
// instead of dropping them, and costs no latency in steady state.
static int PXPaceCap(void) {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:@"px.bufferedFrames"];
    static const int caps[3] = {3, 4, 6};
    if (v < 0) v = 0;
    if (v > 2) v = 2;
    return caps[v];
}
static CVPixelBufferRef g_pPaceQueue[PX_PACE_CAP];
static int g_pPaceHead = 0;
static int g_pPaceCount = 0;
static dispatch_semaphore_t g_pPaceSem;

// 6079 frame-pacing diagnostics. Read-only counters; they do not change the
// renderer or the image. They separate stream/decode drops from renderer/gpu
// misses so the cause can be fixed without downgrading quality.
// 6207: which presentation path actually runs, and whether the
// display layer's queue is the thing that grows.
static uint64_t g_pAvEnq, g_pAvDrop, g_pSecAvEnq, g_pSecAvDrop, g_pSecLastAvEnq, g_pSecLastAvDrop;
static uint64_t g_pFsrDrop, g_pSecLastFsrDrop; // 6410: FSR-Semaphor-Verwuerfe im Decode-Callback zaehlen (bisher unsichtbar); Estimator-Globals s. vor estimateGlobalMotion6410
static uint64_t g_pDupSkip, g_pSecLastDupSkip; // 6407
static CVPixelBufferRef g_pLastOutPB; // 6407
static uint8_t g_dupPrev[48*27]; static BOOL g_dupPrevValid; static int g_dupPrevW, g_dupPrevH; // 6407
static float g_dupLastMean, g_dupLastFrac; // 6408 Diagnose
static __weak AVSampleBufferDisplayLayer *g_pAvLayer; // 6409 Pacer-Ziel
static CVPixelBufferRef g_pPaceLatestPB; static CMTime g_pPaceLatestPts; static uint64_t g_pPaceLatestNum, g_pPacePresentedNum; static BOOL g_pPaceHasLatest; // 6409
static double g_enqGapEmaMs, g_enqGapMaxMs; static CFAbsoluteTime g_lastEnqT; // 6409 Diagnose
static void PXEnqueueFrame(AVSampleBufferDisplayLayer *layer, CVImageBufferRef displayBuffer, CMTime pts, uint64_t frameNum); // 6409 fwd
static uint64_t g_pPerfTicks, g_pPerfBusy, g_pPerfNoFrame, g_pPerfReplaced, g_pPerfLateTicks;
// 6197: forward declaration - sampled from PXPlaceboTick below.
static void PXPerfTickSample(void);
static uint64_t g_pPerfLastTicks, g_pPerfLastBusy, g_pPerfLastNoFrame, g_pPerfLastReplaced, g_pPerfLastLate;
static double g_pPerfLastTickTime;
static double g_pPerfSumRenderMs, g_pPerfMaxRenderMs, g_pPerfSumTotalMs, g_pPerfMaxTotalMs;
static uint64_t g_pPerfWindowFrames;

void PXPlaceboSubmitFrame(CVPixelBufferRef src) {
    if (!src) return;
    CVPixelBufferRef dropped = NULL;
    int cap = PXPaceCap();
    @synchronized ([NSNull null]) {
        if (g_pPaceCount >= cap) {
            // Queue full: drop the oldest frame to bound latency.
            dropped = g_pPaceQueue[g_pPaceHead];
            g_pPaceQueue[g_pPaceHead] = NULL;
            g_pPaceHead = (g_pPaceHead + 1) % PX_PACE_CAP;
            g_pPaceCount--;
            g_pPerfReplaced++;
        }
        int tail = (g_pPaceHead + g_pPaceCount) % PX_PACE_CAP;
        g_pPaceQueue[tail] = (CVPixelBufferRef)CFRetain(src);
        g_pPaceCount++;
    }
    if (dropped) CVPixelBufferRelease(dropped);
}

static BOOL PXMetalFGPresentInterp(void);
static BOOL PXMetalFXWanted(void);
// 6183: frame generation for the EWA path (interpolated frame presented through
// the libplacebo scaler instead of MetalFX).
static BOOL PXEwaPresentInterp(void);
static BOOL PXEwaPresentTexture(pl_tex tex, int w, int h);

void PXPlaceboTick(void) {
    // 6317: Live-Kanal zuerst, damit er in JEDEM Modus greift - auch ohne
    // libplacebo-Kontext (z. B. keine Skalierung) und ohne FSR-Durchlauf.
    PXApplyLiveParams();
    PXPerfTickSample();
    { // 6409 Praesentations-Pacer: neuestes fertiges Frame gleichmaessig (~60 Hz) enqueuen
        NSUserDefaults *udP = [NSUserDefaults standardUserDefaults];
        BOOL pacerOn = [udP objectForKey:@"px.pacer"] ? [udP boolForKey:@"px.pacer"] : YES;
        if (pacerOn && g_pAvLayer) {
            static CFAbsoluteTime lastPaceT = 0;
            CFAbsoluteTime nowP = CFAbsoluteTimeGetCurrent();
            if (nowP - lastPaceT >= 0.014) {
                CVPixelBufferRef holdP = NULL; CMTime ptsP = kCMTimeInvalid; uint64_t fnP = 0;
                @synchronized ([NSNull null]) {
                    if (g_pPaceHasLatest && g_pPaceLatestPB && g_pPaceLatestNum != g_pPacePresentedNum) {
                        holdP = (CVPixelBufferRef)CFRetain(g_pPaceLatestPB);
                        ptsP = g_pPaceLatestPts; fnP = g_pPaceLatestNum;
                        g_pPacePresentedNum = g_pPaceLatestNum;
                    }
                }
                if (holdP) { lastPaceT = nowP; PXEnqueueFrame(g_pAvLayer, (CVImageBufferRef)holdP, ptsP, fnP); CFRelease(holdP); }
            }
        }
    }
    if (!g_pReady) return;
    // 6079 diagnostics: a tick >1.5 frame intervals after the previous one
    // means the display link itself was late (main-thread/system stall), not
    // that a decoded frame was missing.
    CFAbsoluteTime tickNow = CFAbsoluteTimeGetCurrent();
    g_pPerfTicks++;
    if (g_pPerfLastTickTime > 0.0) {
        NSInteger hz = [[NSUserDefaults standardUserDefaults] integerForKey:@"px.displayHz"];
        double budget = 1.0 / (double)(hz == 120 ? 120 : 60);
        if ((tickNow - g_pPerfLastTickTime) > budget * 1.5) g_pPerfLateTicks++;
    }
    g_pPerfLastTickTime = tickNow;
    // MagicSR (superRes 3/4) renders through AVSampleBufferDisplayLayer; the
    // libplacebo CAMetalLayer must not cover it.
    if (g_pLayerRef) {
        NSInteger sr = [[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];
        BOOL placeboOn = [[NSUserDefaults standardUserDefaults] integerForKey:@"px.placebo"] > 0;
        g_pLayerRef.hidden = (sr >= 3) || !placeboOn;
        if (sr >= 3) return;
    }
    PXFSRInitQueue();
    if (!g_pPaceSem) g_pPaceSem = dispatch_semaphore_create(1);
    if (dispatch_semaphore_wait(g_pPaceSem, DISPATCH_TIME_NOW) != 0) {
        g_pPerfBusy++;
        return;
    }
    CVPixelBufferRef frame = NULL;
    @synchronized ([NSNull null]) {
        if (g_pPaceCount > 0) {
            frame = g_pPaceQueue[g_pPaceHead];
            g_pPaceQueue[g_pPaceHead] = NULL;
            g_pPaceHead = (g_pPaceHead + 1) % PX_PACE_CAP;
            g_pPaceCount--;
        }
    }
    if (!frame) {
        g_pPerfNoFrame++;
        // 6138: no decoded frame on this tick - let the frame generator fill the
        // gap, so the panel receives 120 distinct frames per second instead of
        // holding every real frame for two refreshes.
        // 6178: only while MetalFX is the presenter. On the EWA path the
        // generator presented its own frames into the same drawable, so the
        // picture alternated between two different images (the "two frames
        // flickering" report). Those two paths cannot coexist.
        if (PXFgActive() && PXMetalFXWanted()) {
            dispatch_async(gPXFSRQueue, ^{
                PXMetalFGPresentInterp();
                dispatch_semaphore_signal(g_pPaceSem);
            });
            return;
        }
        // 6183: EWA path. The synthesized frame is rendered through the same
        // libplacebo scaler as the real ones, so 120 Hz keeps the clean EWA
        // image instead of switching to MetalFX for half the frames.
        if (PXFgActive() && !PXMetalFXWanted()) {
            dispatch_async(gPXFSRQueue, ^{
                PXEwaPresentInterp();
                dispatch_semaphore_signal(g_pPaceSem);
            });
            return;
        }
        dispatch_semaphore_signal(g_pPaceSem);
        return;
    }
    dispatch_async(gPXFSRQueue, ^{
        PXPlaceboPresentFrame(frame);
        CVPixelBufferRelease(frame);
        dispatch_semaphore_signal(g_pPaceSem);
    });
}

// 6100: final-frame capture. Renders the exact SDR+shader output (same source,
    // same g_pRenderParams) into an offscreen RGBA8 texture, downloads it and
    // writes Documents/final.jpg every ~3 s. This is the real picture, not the
    // raw decoded frame that live.jpg shows.
#ifdef PX_HAVE_LIBPLACEBO
static pl_tex g_pFinalTex;
static int g_pFinalW = 0, g_pFinalH = 0;
static CFAbsoluteTime g_pFinalLast = 0;

static void PXCaptureFinalFrame(struct pl_frame *sf, struct pl_frame *tf, int w, int h) {
    if (!g_pVk || !g_pRr || w < 2 || h < 2) return;
    BOOL rec = PXRecordTick();
    if (!g_pWantShot && !rec) return;
    g_pWantShot = NO;   // one-shot, so there is no periodic capture hitch
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    g_pFinalLast = now;
    if (!g_pFinalTex || g_pFinalW != w || g_pFinalH != h) {
        if (g_pFinalTex) pl_tex_destroy(g_pVk->gpu, &g_pFinalTex);
        pl_fmt fmt = pl_find_fmt(g_pVk->gpu, PL_FMT_UNORM, 4, 8, 8,
                                 PL_FMT_CAP_RENDERABLE | PL_FMT_CAP_HOST_READABLE);
        if (!fmt) return;
        g_pFinalTex = pl_tex_create(g_pVk->gpu, pl_tex_params(.w = w, .h = h, .format = fmt,
                                                             .renderable = true,
                                                             .host_readable = true));
        g_pFinalW = w; g_pFinalH = h;
    }
    if (!g_pFinalTex) return;
    struct pl_frame tfShot = *tf;
    tfShot.planes[0] = (struct pl_plane){ .texture = g_pFinalTex, .components = 4,
        .component_mapping = {0, 1, 2, 3}, .flipped = false };
    if (!pl_render_image(g_pRr, sf, &tfShot, &g_pRenderParams)) return;
    size_t pitch = (size_t)w * 4;
    void *data = malloc((size_t)h * pitch);
    if (!data) return;
    if (pl_tex_download(g_pVk->gpu, pl_tex_transfer_params(.tex = g_pFinalTex, .ptr = data,
                                                          .row_pitch = pitch))) {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, data, (size_t)h * pitch, NULL);
        if (cs && prov) {
            CGImageRef cg = CGImageCreate(w, h, 8, 32, pitch, cs,
                kCGBitmapByteOrderDefault | kCGImageAlphaNoneSkipLast,
                prov, NULL, false, kCGRenderingIntentDefault);
            if (cg) {
                NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                if (docs.length) {
                    NSString *leaf = rec ? [NSString stringWithUTF8String:g_pShotName] : @"final.jpg";
                    NSString *path = [docs stringByAppendingPathComponent:leaf];
                    NSURL *url = [NSURL fileURLWithPath:path];
                    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                        CFSTR("public.jpeg"), 1, NULL);
                    if (dest) {
                        CGImageDestinationAddImage(dest, cg, NULL);
                        CGImageDestinationFinalize(dest);
                        CFRelease(dest);
                    }
                }
                CGImageRelease(cg);
            }
        }
        if (prov) CGDataProviderRelease(prov);
        if (cs) CGColorSpaceRelease(cs);
    }
    free(data);
}
#endif

// 6079 pacing diagnostics shared by both present paths (read-only counters;
// they never change the rendered image).
// 6197: live frame-rate instrument. NSUserDefaults writes are cached by
// cfprefsd and were 18 hours stale on disk, so every measurement above was
// reading a fossil. Documents is flushed immediately, so this writes a small
// JSON once per second: display ticks, presented frames, interpolated frames
// and the render cost. This is the number that decides whether 120 Hz is real.
static uint64_t g_pSecTicks, g_pSecPresents, g_pSecInterp;
static uint64_t g_pSecLastBusy, g_pSecLastNoFrame;
static CFAbsoluteTime g_pSecStart;
// g_pSecRenderMs: Deklaration steht oben bei g_rend* (6412), hier keine zweite


// 6206: app memory footprint. The user's observation - fast right after a
// restart, slow a few minutes later - is exactly what a leak looks like, so this
// makes it visible next to the frame timings.
static double PXFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return -1.0;
    return (double)info.phys_footprint / (1024.0 * 1024.0);
}

static void PXPerfTickSample(void) {
    g_pSecTicks++;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (g_pSecStart <= 0) { g_pSecStart = now; return; }
    double dt = now - g_pSecStart;
    if (dt < 1.0) return;

    NSDictionary *d = @{
        @"tickHz":   @(g_pSecTicks / dt),
        @"presHz":   @(g_pSecPresents / dt),
        @"interpHz": @(g_pSecInterp / dt),
        @"renderMs": @(g_pSecRenderMs),
        @"cpuMs":    @(g_rendCpuMs), @"stage1Ms": @(g_rendStage1Ms), @"stage2Ms": @(g_rendStage2Ms), // 6412
        @"linkDurMs": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.linkDurMs"]),
        @"upscaler": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.upscaler"]),
        @"fg":       @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.frameGeneration"]),
        @"busy":     @((double)(g_pPerfBusy - g_pSecLastBusy) / dt),
        // 6204: iOS thermal pressure (0 nominal, 1 fair, 2 serious, 3 critical)
        // and the low-power switch. When these climb the GPU is being throttled.
        @"thermal":  @([[NSProcessInfo processInfo] thermalState]),
        @"lowPower": @([[NSProcessInfo processInfo] isLowPowerModeEnabled]),
        @"memMB":    @(PXFootprintMB()),
        @"avEnq":    @((double)(g_pAvEnq - g_pSecLastAvEnq) / dt),
        @"fsrDrop":  @((double)(g_pFsrDrop - g_pSecLastFsrDrop) / dt), // 6410
        @"gmEst":    @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.gmEst"] != nil && [[NSUserDefaults standardUserDefaults] boolForKey:@"px.gmEst"]), // 6411: Default aus wie 6409
        @"gmX":      @(g_gmX6410), @"gmY":    @(g_gmY6410), @"gmErr":  @(g_gmErr6410), // 6410
        @"dupSkip":  @((double)(g_pDupSkip - g_pSecLastDupSkip) / dt), // 6407
        @"dupMean":  @(g_dupLastMean), // 6408
        @"dupFrac":  @(g_dupLastFrac), // 6408
        @"enqGapMs": @(g_enqGapEmaMs), // 6409
        @"enqGapMaxMs": @(g_enqGapMaxMs), // 6409
        @"avDrop":   @((double)(g_pAvDrop - g_pSecLastAvDrop) / dt),
        @"paceDepth": @(g_pPaceCount),
        // 6212: delivered and requested bitrate in the same file as the rest of
        // the live metrics - the preferences plist is cached and can be hours
        // stale, which made bitrate checks unreliable.
        @"br":       @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statBitrate"]),
        @"targetBr": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statTargetBrRaw"]),
        @"upBr":     @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statUpstreamBrRaw"]),
        @"declRttMs": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statDeclRttMs"]),
        @"declMtu":   @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statDeclMtu"]),
        @"declBw":    @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statDeclBw"]),
        @"fecPct":    @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statFecPct"]),
        @"adaptResize": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.adaptiveResize"] == nil || [[NSUserDefaults standardUserDefaults] boolForKey:@"px.adaptiveResize"]),
        @"tmpAA": @([[NSUserDefaults standardUserDefaults] boolForKey:@"px.temporalAA"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.temporalAAStrength"] : 0.0), // 6324
        @"hdrLin": @([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdrLinear"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.hdrLinGain"] : 0.0), // 6327: Gain-Wert
        @"shadowLift": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.shadowLift"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.shadowLift"] : 0.0), // 6331
        @"paperWhite": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.paperWhite"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.paperWhite"] : 0.0), // 6333
        @"detailAmt": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.detailAmt"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.detailAmt"] : 0.0), // 6337
        @"saturation": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.saturation"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.saturation"] : 1.0), // 6344
        @"tonemap": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tonemap"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tonemap"] : 0.0), // 6346
        @"dehaze": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.dehaze"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.dehaze"] : 0.0), // 6345
        @"localContrast": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.localContrast"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.localContrast"] : 0.0), // 6353
        @"autoFactor": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.autoFactorLive"] ? [[NSUserDefaults standardUserDefaults] doubleForKey:@"px.autoFactorLive"] : 1.0), // 6354fix
        @"directRGB": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.directRGB"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.directRGB"] : NO), // 6356
        @"tempScalerOK": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempScalerOK"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempScalerOK"] : NO), // 6357
        @"tempJitter": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempJitter"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempJitter"] : NO), // 6363
        @"mvSign": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.mvSign"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.mvSign"] : -1.0), // 6364
        @"jitSign": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.jitSign"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.jitSign"] : 1.0), // 6366
        @"denseFlow": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.denseFlow"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.denseFlow"] : YES), // 6367
        @"tempAutoExp": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempAutoExp"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempAutoExp"] : YES), // 6369
        @"tempKernels": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempKernels"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempKernels"] : YES), // 6369
        @"tempDepthMode": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempDepthMode"]), // 6369
        @"tempResetMode": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempResetMode"]), // 6369
        @"tempRecreate": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempRecreate"]), // 6369
        @"tempOut1080": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempOut1080"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempOut1080"] : YES), // 6370
        @"tempKernelMask": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempKernelMask"] ? [[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempKernelMask"] : 31), // 6373/6374
        @"tempMVAlpha": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempMVAlpha"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempMVAlpha"] : 0.45), // 6376
        @"tempJitterLin": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempJitterLin"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempJitterLin"] : YES), // 6378
        @"tempMVDead": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempMVDead"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempMVDead"] : 1.0), // 6379
        @"tempJitterScale": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempJitterScale"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempJitterScale"] : 1.0), // 6379
        @"tempJitterPeriod": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempJitterPeriod"]), // 6379
        @"tempDepthMix": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempDepthMix"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempDepthMix"] : 0.5), // 6379
        @"tempReactive": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempReactive"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempReactive"] : NO), // 6380
        @"tempReactiveAmt": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempReactiveAmt"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempReactiveAmt"] : 2.5), // 6380
        @"tempReactiveUI": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempReactiveUI"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempReactiveUI"] : 0.8), // 6380
        @"tempMaskEMA": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempMaskEMA"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempMaskEMA"] : 0.5), // 6383
        @"tempMVErrMax": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempMVErrMax"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempMVErrMax"] : 1.2), // 6384
        @"tempSpatAmt": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempSpatAmt"] ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.tempSpatAmt"] : 0.6), // 6397
        @"piperOK": @([[NSUserDefaults standardUserDefaults] boolForKey:@"px.piperOK"]), // 6398
        @"piperMs": @(PXPiperMs()), // 6398
        @"piperMsIn": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.piperMsIn"]), // 6403
        @"piperMsPred": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.piperMsPred"]), // 6403
        @"piperMsOut": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.piperMsOut"]), // 6403
        @"piperErr": ([[NSUserDefaults standardUserDefaults] stringForKey:@"px.piperErr"] ?: @""), // 6398fix
        @"piperSpec": ([[NSUserDefaults standardUserDefaults] stringForKey:@"px.piperSpec"] ?: @""), // 6398fix4
        @"visionOn": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.tempVisionFlow"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.tempVisionFlow"] : NO), // 6396
        @"visionOK": @([[NSUserDefaults standardUserDefaults] boolForKey:@"px.visionOK"]), // 6396
        @"visionFmt": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.visionFmt"]), // 6396
        @"tempGrid": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.tempGrid"]), // 6388
        @"debugColors": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.debugColors"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.debugColors"] : NO), // 6385
        @"reactiveFmt": @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.reactiveFmt"]), // 6380
        @"tileInterp": @(g_pInterpFrames), // 6338: Mid-Frames gesamt
        @"flowMs": @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.flowMsAvg"]), // 6328
        @"reqBr":    @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.bitrateValue"]),
        @"brMode":   @([[NSUserDefaults standardUserDefaults] integerForKey:@"px.bitrateMode"]),
        // 6213: effektive Present-Tiefe, damit die Latenz-Aenderung messbar ist
        @"filterCustom": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.filterCustom"]
                             ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.filterCustom"] : NO),
        @"denoiseFlat": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.denoiseFlat"]
                            ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.denoiseFlat"] : 0.0),
        @"denoiseHook": @(g_pDenoiseHook ? 1 : 0),
        @"clampMode": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.clampMode"]
                         ? [[NSUserDefaults standardUserDefaults] boolForKey:@"px.clampMode"] : NO),
        @"clampAmount": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.clampAmount"]
                           ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.clampAmount"] : 0.6),
        @"clampHook": @(g_pClampHook ? 1 : 0),
        @"filterBlur": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.filterBlur"]
                          ? [[NSUserDefaults standardUserDefaults] floatForKey:@"px.filterBlur"] : 0.88),
        @"clarity": @([[NSUserDefaults standardUserDefaults] floatForKey:@"px.clarity"]),
        @"clarityHook": @(g_pClarityHook ? 1 : 0),
        @"clarityGrid": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.clarityGrid"]
                          ? [[NSUserDefaults standardUserDefaults] integerForKey:@"px.clarityGrid"] : 3),
        @"swapDepth": @([[NSUserDefaults standardUserDefaults] objectForKey:@"px.swapDepth"]
                        ? MAX(2, MIN(4, [[NSUserDefaults standardUserDefaults] integerForKey:@"px.swapDepth"]))
                        : 2),
        @"noFrame":  @((double)(g_pPerfNoFrame - g_pSecLastNoFrame) / dt),
        @"t":        @([[NSDate date] timeIntervalSince1970]),
    };
    g_pSecLastBusy = g_pPerfBusy;
    g_pSecLastNoFrame = g_pPerfNoFrame;
    g_pSecLastAvEnq = g_pAvEnq;
    g_pSecLastFsrDrop = g_pFsrDrop; // 6410
    g_pSecLastDupSkip = g_pDupSkip; // 6407
    g_enqGapMaxMs = 0; // 6409
    g_pSecLastAvDrop = g_pAvDrop;
    // 6202: write off the display-link thread. A synchronous disk write once per
    // second on the main run loop can stall input handling for tens of ms.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (!docs.length) return;
        NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        if (json) [json writeToFile:[docs stringByAppendingPathComponent:@"perf.json"] atomically:YES];
    });
    g_pSecTicks = 0; g_pSecPresents = 0; g_pSecInterp = 0; g_pSecRenderMs = 0;
    g_pSecStart = now;
}

static void PXPerfAccount(CFAbsoluteTime t0, CFAbsoluteTime tSubmitted, CFAbsoluteTime tDone) {    double renderMs = (tSubmitted - t0) * 1000.0;
    double totalMs = (tDone - t0) * 1000.0;
    g_pPerfSumRenderMs += renderMs;
    g_pPerfSumTotalMs += totalMs;
    if (renderMs > g_pPerfMaxRenderMs) g_pPerfMaxRenderMs = renderMs;
    if (totalMs > g_pPerfMaxTotalMs) g_pPerfMaxTotalMs = totalMs;
    g_pPerfWindowFrames++;
    g_pSecPresents++;
    g_pSecRenderMs = renderMs;
    if (g_pPerfWindowFrames >= 120) {
        double avgRender = g_pPerfSumRenderMs / (double)g_pPerfWindowFrames;
        double avgTotal = g_pPerfSumTotalMs / (double)g_pPerfWindowFrames;
        uint64_t dTicks = g_pPerfTicks - g_pPerfLastTicks;
        uint64_t dBusy = g_pPerfBusy - g_pPerfLastBusy;
        uint64_t dNoFr = g_pPerfNoFrame - g_pPerfLastNoFrame;
        uint64_t dRepl = g_pPerfReplaced - g_pPerfLastReplaced;
        uint64_t dLate = g_pPerfLateTicks - g_pPerfLastLate;
        os_log(g_vdec_log,
               "[Perf] %llu frames: ticks=%llu busy=%llu noFrame=%llu replaced=%llu late=%llu",
               (unsigned long long)g_pPerfWindowFrames,
               (unsigned long long)dTicks, (unsigned long long)dBusy,
               (unsigned long long)dNoFr, (unsigned long long)dRepl,
               (unsigned long long)dLate);
        os_log(g_vdec_log, "[Perf] render=%.1f/%.1fms total=%.1f/%.1fms",
               avgRender, g_pPerfMaxRenderMs, avgTotal, g_pPerfMaxTotalMs);
        NSUserDefaults *perfDefaults = [NSUserDefaults standardUserDefaults];
        [perfDefaults setInteger:(NSInteger)dTicks forKey:@"px.perfTicks"];
        [perfDefaults setInteger:(NSInteger)g_pPerfWindowFrames forKey:@"px.perfPresented"];
        [perfDefaults setInteger:(NSInteger)dBusy forKey:@"px.perfBusy"];
        [perfDefaults setInteger:(NSInteger)dNoFr forKey:@"px.perfNoFrame"];
        [perfDefaults setInteger:(NSInteger)dRepl forKey:@"px.perfReplaced"];
        [perfDefaults setInteger:(NSInteger)dLate forKey:@"px.perfLate"];
        [perfDefaults setFloat:(float)avgRender forKey:@"px.perfAvgMs"];
        [perfDefaults setFloat:(float)g_pPerfMaxRenderMs forKey:@"px.perfMaxMs"];
        [perfDefaults setFloat:(float)avgTotal forKey:@"px.perfAvgTotalMs"];
        [perfDefaults setFloat:(float)g_pPerfMaxTotalMs forKey:@"px.perfMaxTotalMs"];
        // 6139: interpolated presents per 120 real presents. ~120 means every
        // display tick got a frame (120 fps out of a 60 fps stream); ~0 means
        // frame generation is not producing anything.
        [perfDefaults setInteger:(NSInteger)g_pFgWin forKey:@"px.fgWin"];
        g_pFgWin = 0;
        if (g_pFgTimed > 0) {
            [perfDefaults setFloat:(float)(g_pFgSumMs / (double)g_pFgTimed) forKey:@"px.fgAvgMs"];
            [perfDefaults setFloat:(float)g_pFgMaxMs forKey:@"px.fgMaxMs"];
        }
        g_pFgSumMs = 0.0; g_pFgMaxMs = 0.0; g_pFgTimed = 0;
        g_pPerfLastTicks = g_pPerfTicks;
        g_pPerfLastBusy = g_pPerfBusy;
        g_pPerfLastNoFrame = g_pPerfNoFrame;
        g_pPerfLastReplaced = g_pPerfReplaced;
        g_pPerfLastLate = g_pPerfLateTicks;
        g_pPerfSumRenderMs = 0;
        g_pPerfMaxRenderMs = 0;
        g_pPerfSumTotalMs = 0;
        g_pPerfMaxTotalMs = 0;
        g_pPerfWindowFrames = 0;
    }
}

// ---------------------------------------------------------------------------
// 6116: MetalFX Spatial as the *final* upscaler of the libplacebo path.
//
// libplacebo keeps doing everything it did before (PQ->SDR tone mapping, HQ
// colour map, deband, Photoreal shader with the live grade/LUT/grain), but
// renders into an SDR BGRA8 offscreen texture that is source-sized with the
// video letterboxed into the drawable aspect (1920x1440 for 1080p into 4:3,
// i.e. 1:1 horizontally). MetalFX Spatial then scales that texture to the
// CAMetalLayer drawable and the drawable is presented directly.
//
// MetalFX therefore replaces ONLY the EWA upscaler at the very end. No
// colour/contrast/saturation/gamma/lift/LUT/grain/deband value is touched and
// no extra sharpening is added. If anything fails (no drawable, no device,
// format missing, scaler init), this returns NO and the caller runs the exact
// 6115 swapchain path instead, so a missing MetalFX never black-screens.
static pl_tex g_pMfxTex;
static int g_pMfxTexW, g_pMfxTexH;
// 6127: -1 = undecided, 0 = 8-bit BGRA8, 1 = 16-bit RGBA16Float intermediate.
// Decided once per stream: 16-bit is only attempted when the zero-copy export
// path is available, and every failure falls back to 8-bit instead of
// disabling MetalFX.
static int g_pMfx16Mode = -1;
// 6117: when VK_EXT_metal_objects is available, libplacebo's BGRA8 offscreen
// texture is exported as an id<MTLTexture> and MetalFX samples it directly
// (zero CPU copies). Otherwise the 6116 download/upload path is used.
static id<MTLTexture> g_pMfxDirectTex;
static BOOL g_pMfxDirect;
static id<MTLDevice> g_pMfxDev;
static id<MTLCommandQueue> g_pMfxQueue;
static id<MTLFXSpatialScaler> g_pMfxScaler;
static id<MTLTexture> g_pMfxIn[2];
static int g_pMfxInW, g_pMfxInH, g_pMfxInIdx;
static id<MTLTexture> g_pMfxOut;
static int g_pMfxOutW, g_pMfxOutH;
static id<MTLTexture> g_pMfxShot;
static int g_pMfxShotW, g_pMfxShotH;
static BOOL g_pMfxShot16;
// 6124 diagnostic: split-screen reference. The same frame is rendered a second
// time with the plain libplacebo scaler into a full-resolution offscreen, so a
// single captured frame shows lanczos (left) next to MetalFX (right) with
// identical grading, lighting and content. Off by default; costs a second
// upscale and is only meant for judging the upscaler.
static pl_tex g_pMfxFull;
static id<MTLTexture> g_pMfxFullTex;
static int g_pMfxFullW, g_pMfxFullH;
// 6124: lossless readback of the lanczos reference (final_ref.png), captured
// from the very same frame as the MetalFX image (final.png).
static id<MTLTexture> g_pRefShot;
static int g_pRefShotW, g_pRefShotH;
static void *g_pMfxStage;
static size_t g_pMfxStageSize;
static dispatch_semaphore_t g_pMfxSem;
static BOOL g_pMfxFailed;
static int g_pMfxConsecFails;
// 6122: soft-miss backoff. A stalled stream (game paused, network hiccup)
// makes -nextDrawable return nil; that must never disable MetalFX for the
// rest of the session, so soft misses only skip frames and retry.
static int g_pMfxSkipTicks;
static int g_pMfxSoftFails;
static uint64_t g_pMfxFrames;
static BOOL g_pMfxLoggedOK;
static BOOL g_pMfxLoggedNoDrawable;
// 6120: last failure point, persisted to px.mfxFail so a remote tester can
// see exactly where the MetalFX path bailed out without needing syslog.
static int g_pMfxFailCode;
static int g_pMfxMode;

static void PXMfxFail(int code, const char *what) {
    if (g_pMfxFailCode == code) return;
    g_pMfxFailCode = code;
    [[NSUserDefaults standardUserDefaults] setInteger:code forKey:@"px.mfxFail"];
    os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                     "[MetalFX] fail code %d (%{public}s)", code, what);
}

static void PXMfxModeSet(int mode) {
    if (g_pMfxMode == mode) return;
    g_pMfxMode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:@"px.mfxMode"];
    [[NSUserDefaults standardUserDefaults] setInteger:0 forKey:@"px.mfxFail"];
    g_pMfxFailCode = 0;
    os_log(g_vdec_log, "[MetalFX] mode=%{public}d (1=direct export, 2=CPU download)", mode);
}

// 6123: the drawable is not always BGRA8. MoltenVK follows the CAMetalLayer,
// and the layer ends up 10-bit (bgr10a2) whenever the libplacebo swapchain
// was (re)built with a 10-bit target - which happens after a live update
// (measured: only then does a plain blit fail, because blits require identical
// pixel formats). Drawing the MetalFX result with a fullscreen quad converts
// any 8-bit source into whatever the drawable is, so MetalFX never depends on
// the swapchain colour depth.
// 6129: pipelines are cached per colour-attachment format. The drawable, the
// 16-bit capture target and the RGBA8 scene targets all use different formats;
// a single-slot cache would rebuild (and recompile the Metal library) on every
// switch, so there are four slots.
static id<MTLRenderPipelineState> g_pMfxPipes[4];
static MTLPixelFormat g_pMfxPipeFmts[4];
static int g_pMfxPipeNext;

static const char *kMfxBlitMSL =
    // 6175: the fragment stage now does contrast-adaptive sharpening on the
    // UPSCALED image, at output resolution. Sharpening before the upscale (the
    // 6166 photoreal shader) can only sharpen what the 1080p stream carries;
    // here the detail MetalFX created is what gets local contrast, which is
    // where perceived sharpness comes from. The amplitude is clamped by the
    // local min/max window, so flat areas and the PQ highlight roll-off stay
    // untouched and nothing rings or clips.
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct VOut { float4 pos [[position]]; float2 uv; };\n"
    "vertex VOut mfxvs(uint vid [[vertex_id]]) {\n"
    "    float2 p[3] = { float2(-1.0,-1.0), float2(3.0,-1.0), float2(-1.0,3.0) };\n"
    "    float2 t[3] = { float2(0.0,1.0), float2(2.0,1.0), float2(0.0,-1.0) };\n"
    "    VOut o; o.pos = float4(p[vid], 0.0, 1.0); o.uv = t[vid]; return o;\n"
    "}\n"
    "fragment float4 mfxfs(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],\n"
    "                       constant float &sharp [[buffer(0)]]) {\n"
    "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
    "    float3 c = tex.sample(s, in.uv).rgb;\n"
    "    if (sharp < 0.001) return float4(c, 1.0);\n"
    "    float2 d = 1.0 / float2((float)tex.get_width(), (float)tex.get_height());\n"
    "    float3 n  = tex.sample(s, in.uv + float2(0.0, -d.y)).rgb;\n"
    "    float3 so = tex.sample(s, in.uv + float2(0.0,  d.y)).rgb;\n"
    "    float3 w  = tex.sample(s, in.uv + float2(-d.x, 0.0)).rgb;\n"
    "    float3 e  = tex.sample(s, in.uv + float2( d.x, 0.0)).rgb;\n"
    "    float3 mn = min(min(min(n, so), min(w, e)), c);\n"
    "    float3 mx = max(max(max(n, so), max(w, e)), c);\n"
    "    float3 amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 1e-5), 0.0, 1.0));\n"
    "    float peak = -3.0 * sharp + 8.0;\n"
    "    float3 wgt = -amp / max(peak * min(mn, 1.0 - mx), 1e-4);\n"
    "    float3 sum = (n + so + w + e) * wgt + c;\n"
    "    float3 res = sum / (4.0 * wgt + 1.0);\n"
    "    return float4(clamp(res, 0.0, 1.0), 1.0);\n"
    "}\n";

static id<MTLRenderPipelineState> PXMfxPipelineFor(MTLPixelFormat fmt) {
    if (!g_pMfxDev || fmt == MTLPixelFormatInvalid) return nil;
    for (int i = 0; i < 4; i++) {
        if (g_pMfxPipes[i] && g_pMfxPipeFmts[i] == fmt) return g_pMfxPipes[i];
    }
    NSError *err = nil;
    id<MTLLibrary> lib = [g_pMfxDev newLibraryWithSource:[NSString stringWithUTF8String:kMfxBlitMSL]
                                                 options:nil error:&err];
    if (!lib) { PXMfxFail(38, "metal lib compile"); return nil; }
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = [lib newFunctionWithName:@"mfxvs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"mfxfs"];
    pd.colorAttachments[0].pixelFormat = fmt;
    id<MTLRenderPipelineState> ps = [g_pMfxDev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) { PXMfxFail(39, "metal pipeline"); return nil; }
    int slot = g_pMfxPipeNext++ & 3;
    g_pMfxPipes[slot] = ps;
    g_pMfxPipeFmts[slot] = fmt;
    os_log(g_vdec_log, "[MetalFX] pipeline for fmt %{public}d", (int)fmt);
    return ps;
}

static void PXMfxQuadPassSharp(id<MTLCommandBuffer> cb, id<MTLTexture> dst,
                               id<MTLTexture> src, id<MTLRenderPipelineState> ps,
                               float sharp);

static void PXMfxQuadPass(id<MTLCommandBuffer> cb, id<MTLTexture> dst,
                          id<MTLTexture> src, id<MTLRenderPipelineState> ps) {
    PXMfxQuadPassSharp(cb, dst, src, ps, 0.0f);
}

static void PXMfxQuadPassSharp(id<MTLCommandBuffer> cb, id<MTLTexture> dst,
                               id<MTLTexture> src, id<MTLRenderPipelineState> ps,
                               float sharp) {
    if (!cb || !dst || !src || !ps) return;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return;
    [e setRenderPipelineState:ps];
    [e setViewport:(MTLViewport){ 0.0, 0.0, (double)dst.width, (double)dst.height, 0.0, 1.0 }];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:&sharp length:sizeof(sharp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}
// Colour space/repr of the swapchain target, recorded on every swapchain
// frame. The MetalFX intermediate must use exactly the same one, otherwise
// the grade would shift (the MoltenVK SDR surface reports BT.709/BT.1886
// RGB full-range, not sRGB). Measured defaults are used until the first
// swapchain frame has been seen.
static BOOL g_pOutKnown;
static BOOL g_pOutLoggedMfx;
static struct pl_color_space g_pOutColor;
// 6183: colour space of the frames fed to the generator on the EWA path.
static struct pl_color_space g_pSrcColor;
static struct pl_color_repr g_pOutRepr;

static BOOL PXMetalFXWanted(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    // 6176: quality mode. MetalFX Spatial has no temporal component and
    // sharpens inside the scaler, which turns a low-bitrate stream into
    // sparkle on grass and foliage. px.upscaler == 1 switches to libplacebo's
    // EWA Lanczos at the output resolution: a real resampling kernel, no
    // internal sharpening, so the grain stays in the encoder where it belongs.
    // Live: this is read on every frame.
    if ([ud integerForKey:@"px.upscaler"] == 1) return NO;
    return [ud boolForKey:@"px.metalFXWanted"];
}

static void PXMetalFXRelease(void) {
    g_pMfxScaler = nil;
    g_pMfxIn[0] = nil; g_pMfxIn[1] = nil;
    g_pMfxOut = nil;
    g_pMfxShot = nil;
    g_pRefShot = nil;
    g_pMfx16Mode = -1;
    for (int i = 0; i < 4; i++) {
        g_pMfxPipes[i] = nil;
        g_pMfxPipeFmts[i] = MTLPixelFormatInvalid;
    }
    g_pMfxPipeNext = 0;
    g_pMfxQueue = nil;
    g_pMfxDev = nil;
    g_pMfxSem = nil;
    g_pMfxInW = g_pMfxInH = 0;
    g_pMfxOutW = g_pMfxOutH = 0;
    g_pMfxShotW = g_pMfxShotH = 0;
    g_pRefShotW = g_pRefShotH = 0;
    g_pMfxInIdx = 0;
    g_pMfxFailed = NO;
    g_pMfxConsecFails = 0;
    g_pMfxSkipTicks = 0;
    g_pMfxSoftFails = 0;
    g_pMfxFrames = 0;
    g_pMfxLoggedOK = NO;
    g_pMfxLoggedNoDrawable = NO;
    g_pMfxFailCode = 0;
    g_pMfxMode = 0;
    g_pOutKnown = NO;
    g_pOutLoggedMfx = NO;
    if (g_pMfxStage) { free(g_pMfxStage); g_pMfxStage = NULL; g_pMfxStageSize = 0; }
    g_pMfxDirectTex = nil;
    g_pMfxDirect = NO;
    if (g_pMfxTex && g_pVk && g_pVk->gpu) pl_tex_destroy(g_pVk->gpu, &g_pMfxTex);
    g_pMfxTexW = g_pMfxTexH = 0;
    g_pMfxFullTex = nil;
    if (g_pMfxFull && g_pVk && g_pVk->gpu) pl_tex_destroy(g_pVk->gpu, &g_pMfxFull);
    g_pMfxFullW = g_pMfxFullH = 0;
}

// 6117: create the offscreen BGRA8 target and export its native MTLTexture.
// Returns NO when VK_EXT_metal_objects is unavailable so the caller can keep
// the 6116 CPU path.
// 6124: export any libplacebo texture as an id<MTLTexture> through
// VK_EXT_metal_objects (same zero-copy handle MetalFX samples directly).
static id<MTLTexture> PXMfxExportMTL(pl_tex tex) {
    if (!g_pVkMetalObjects || !g_pExportMetal || !g_pVk || !g_pVk->gpu || !tex) return nil;
    VkFormat vkFmt = VK_FORMAT_UNDEFINED;
    VkImage img = pl_vulkan_unwrap(g_pVk->gpu, tex, &vkFmt, NULL);
    if (!img) return nil;
    VkExportMetalObjectsInfoEXT info = {0};
    info.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT;
    VkExportMetalTextureInfoEXT ti = {0};
    ti.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT;
    ti.image = img;
    ti.plane = VK_IMAGE_ASPECT_COLOR_BIT;
    info.pNext = &ti;
    g_pExportMetal(g_pVk->device, &info);
    return ti.mtlTexture;
}

// 0 = off, 1 = upscaler A/B (reference has the same grade),
// 2 = look A/B (reference is the raw tone-mapped source, no grade/CAS/LUT).
static int PXMetalFXSplitMode(void) {
    return (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.mfxSplit"];
}

// 6127: 16-bit MetalFX intermediate. MetalFX Spatial accepts RGBA16Float on
// both sides, which keeps 16 bits through the upscale instead of rounding the
// graded frame to 8 bit first. Decided once per stream; any failure falls back
// to BGRA8 rather than disabling MetalFX.
static BOOL PXMfxWants16(void) {
    // 6132: HDR (PQ) always needs the 16-bit intermediate - an 8-bit PQ frame
    // bands in the shadows and gradients.
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"]) return YES;
    // 6131: 16-bit intermediate disabled for SDR. It costs a second full-size
    // texture and the extra bandwidth, and only the grade needed the precision.
    // To restore: delete the "return NO;" line and uncomment the line below.
    // return [[NSUserDefaults standardUserDefaults] integerForKey:@"px.mfx16"] != 0;
    return NO;
}

static const char *PXMfxPlFmtName(void) {
    return (g_pMfx16Mode == 1) ? "rgba16f" : "bgra8";
}

static MTLPixelFormat PXMfxMTLFmt(void) {
    return (g_pMfx16Mode == 1) ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
}

// Full-resolution libplacebo reference target for the split-screen diagnostic.
static BOOL PXMetalFXEnsureFull(int w, int h) {
    if (g_pMfxFull && g_pMfxFullTex && g_pMfxFullW == w && g_pMfxFullH == h) return YES;
    if (g_pMfxFull) {
        pl_gpu_finish(g_pVk->gpu);
        pl_tex_destroy(g_pVk->gpu, &g_pMfxFull);
        g_pMfxFullTex = nil;
    }
    pl_fmt fmt = pl_find_named_fmt(g_pVk->gpu, "bgra8");
    if (!fmt || !(fmt->caps & PL_FMT_CAP_RENDERABLE)) return NO;
    g_pMfxFull = pl_tex_create(g_pVk->gpu, pl_tex_params(
        .w = w, .h = h, .format = fmt, .renderable = true, .sampleable = true));
    if (!g_pMfxFull) return NO;
    g_pMfxFullTex = PXMfxExportMTL(g_pMfxFull);
    if (!g_pMfxFullTex) { pl_tex_destroy(g_pVk->gpu, &g_pMfxFull); return NO; }
    g_pMfxFullW = w; g_pMfxFullH = h;
    os_log(g_vdec_log, "[MetalFX] split reference %dx%d ready", w, h);
    return YES;
}

static BOOL PXMetalFXCreateDirect(int w, int h) {
    if (g_pMfxDirect) return YES;
    if (!g_pVkMetalObjects || !g_pExportMetal || !g_pVk || !g_pVk->gpu) return NO;
    pl_fmt fmt = pl_find_named_fmt(g_pVk->gpu, PXMfxPlFmtName());
    if (!fmt || !(fmt->caps & PL_FMT_CAP_RENDERABLE) || !(fmt->caps & PL_FMT_CAP_SAMPLEABLE)) return NO;
    if (!g_pMfxTex) {
        g_pMfxTex = pl_tex_create(g_pVk->gpu, pl_tex_params(
            .w = w, .h = h, .format = fmt,
            .renderable = true, .sampleable = true));
        if (!g_pMfxTex) return NO;
    }
    id<MTLTexture> tex = PXMfxExportMTL(g_pMfxTex);
    if (!tex) return NO;
    // Exported handle must match the MetalFX descriptor.
    if (tex.pixelFormat != PXMfxMTLFmt()) return NO;
    // MTLTexture_id is already `__unsafe_unretained id<MTLTexture>` in ObjC;
    // assigning to the __strong static retains the handle.
    g_pMfxDirectTex = tex;
    g_pMfxDirect = YES;
    os_log(g_vdec_log, "[MetalFX] direct Vulkan->Metal texture %dx%d", w, h);
    return YES;
}

// 6127: probe whether MetalFX accepts a given intermediate format before any
// texture is built, so a 16-bit attempt can never leave a half-built pipeline.
static BOOL PXMfxScalerSupported(int inW, int inH, int outW, int outH, MTLPixelFormat fmt) {
    if (@available(iOS 16.0, *)) {
        MTLFXSpatialScalerDescriptor *sd = [[MTLFXSpatialScalerDescriptor alloc] init];
        sd.inputWidth = inW;
        sd.inputHeight = inH;
        sd.outputWidth = outW;
        sd.outputHeight = outH;
        sd.colorTextureFormat = fmt;
        sd.outputTextureFormat = fmt;
        BOOL hdrFmt = (fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatBGR10A2Unorm);
        sd.colorProcessingMode = hdrFmt ? MTLFXSpatialScalerColorProcessingModeLinear
                                        : MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScaler> s = [sd newSpatialScalerWithDevice:g_pMfxDev];
        return s != nil;
    }
    return NO;
}

static BOOL PXMetalFXEnsure(int inW, int inH, int outW, int outH) {
    if (g_pMfxFailed) return NO;
    if (!g_pVk || !g_pVk->gpu || !g_pLayerRef) { PXMfxFail(30, "no vulkan/layer"); return NO; }
    if (inW < 32 || inH < 32 || outW < inW || outH < inH) { PXMfxFail(37, "size out of range"); return NO; }
    if (!g_pMfxDev) {
        // Use MoltenVK's own MTLDevice so exported VkImages are shareable with
        // MetalFX without any copy. Fall back to the system device.
        if (g_pVkMetalObjects && g_pExportMetal && g_pVk) {
            VkExportMetalObjectsInfoEXT info = {0};
            info.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT;
            VkExportMetalDeviceInfoEXT devInfo = {0};
            devInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT;
            info.pNext = &devInfo;
            g_pExportMetal(g_pVk->device, &info);
            if (devInfo.mtlDevice) g_pMfxDev = devInfo.mtlDevice;
        }
        if (!g_pMfxDev) g_pMfxDev = MTLCreateSystemDefaultDevice();
    }
    if (!g_pMfxDev) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[MetalFX] no Metal device, using libplacebo path");
        PXMfxFail(31, "no metal device");
        g_pMfxFailed = YES;
        return NO;
    }
    // CAMetalLayer.nextDrawable needs the device; MoltenVK normally sets it,
    // but the portal is the only place that guarantees it.
    if (g_pLayerRef.device != g_pMfxDev) g_pLayerRef.device = g_pMfxDev;
    if (!g_pMfxQueue) g_pMfxQueue = [g_pMfxDev newCommandQueue];
    if (!g_pMfxQueue) { PXMfxFail(32, "no command queue"); g_pMfxFailed = YES; return NO; }

    // 6127: decide the intermediate depth once per stream. 16-bit keeps the
    // graded frame at RGBA16Float through the upscale; it is only attempted on
    // the zero-copy export path and only if MetalFX reports support.
    if (g_pMfx16Mode < 0) {
        g_pMfx16Mode = 0;
        if (PXMfxWants16() && g_pVkMetalObjects && g_pExportMetal) {
            if (PXMfxScalerSupported(inW, inH, outW, outH, MTLPixelFormatRGBA16Float)) {
                g_pMfx16Mode = 1;
            } else {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_DEFAULT,
                                 "[MetalFX] RGBA16Float unsupported, staying 8-bit");
            }
        }
        os_log(g_vdec_log, "[MetalFX] intermediate %{public}s",
               g_pMfx16Mode == 1 ? "RGBA16Float (16-bit)" : "BGRA8 (8-bit)");
        [[NSUserDefaults standardUserDefaults] setInteger:g_pMfx16Mode forKey:@"px.mfxFmt"];
    }

    if (!g_pMfxTex || g_pMfxTexW != inW || g_pMfxTexH != inH) {
        if (g_pMfxTex) { pl_gpu_finish(g_pVk->gpu); pl_tex_destroy(g_pVk->gpu, &g_pMfxTex); }
        g_pMfxDirectTex = nil;
        g_pMfxDirect = NO;
        if (!PXMetalFXCreateDirect(inW, inH)) {
            // 6127: a failed 16-bit attempt is not fatal; rebuild as 8-bit.
            if (g_pMfx16Mode == 1) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_DEFAULT,
                                 "[MetalFX] 16-bit export failed, falling back to 8-bit");
                g_pMfx16Mode = 0;
                g_pMfxDirectTex = nil;
                g_pMfxDirect = NO;
                if (g_pMfxTex) { pl_gpu_finish(g_pVk->gpu); pl_tex_destroy(g_pVk->gpu, &g_pMfxTex); }
                PXMetalFXCreateDirect(inW, inH);
            }
        }
        if (!g_pMfxDirect) {
            // 6116 CPU fallback: render to a host-readable texture and upload
            // it into a shared Metal texture. Slower, but keeps MetalFX alive
            // on MoltenVK builds without VK_EXT_metal_objects. The CPU path
            // always uses BGRA8, so the intermediate depth is reset here.
            g_pMfx16Mode = 0;
            if (g_pMfxTex) pl_tex_destroy(g_pVk->gpu, &g_pMfxTex);
            pl_fmt fmt = pl_find_named_fmt(g_pVk->gpu, "bgra8");
            if (!fmt || !(fmt->caps & PL_FMT_CAP_RENDERABLE) ||
                !(fmt->caps & PL_FMT_CAP_HOST_READABLE)) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[MetalFX] bgra8 renderable/host-readable missing, using libplacebo path");
                PXMfxFail(33, "bgra8 fmt missing");
                g_pMfxFailed = YES;
                return NO;
            }
            g_pMfxTex = pl_tex_create(g_pVk->gpu, pl_tex_params(
                .w = inW, .h = inH, .format = fmt,
                .renderable = true, .host_readable = true));
            if (!g_pMfxTex) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[MetalFX] offscreen pl_tex create failed");
                PXMfxFail(34, "offscreen pl_tex create");
                g_pMfxFailed = YES;
                return NO;
            }
        }
        g_pMfxTexW = inW; g_pMfxTexH = inH;
    }
    // 6132: HDR needs the 16-bit intermediate. If MetalFX could not give us
    // RGBA16Float (probe unsupported, export failed, or the BGRA8 CPU
    // fallback was taken), an 8-bit PQ upscale would band, so we keep the
    // plain libplacebo path instead of degrading the picture.
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"] && g_pMfx16Mode != 1) {
        os_log(g_vdec_log, "[MetalFX] HDR needs 16-bit intermediate, keeping libplacebo path");
        PXMfxFail(36, "HDR needs 16-bit");
        g_pMfxFailed = YES;
        return NO;
    }
    PXMfxModeSet(g_pMfxDirect ? 1 : 2);

    // 6117: the direct path renders into ONE shared texture that MetalFX reads
    // asynchronously, so only one frame may be in flight (the next libplacebo
    // render must not overwrite it while MetalFX is still sampling it). The CPU
    // path uses two private input textures and can keep two frames in flight.
    if (!g_pMfxSem) g_pMfxSem = dispatch_semaphore_create(g_pMfxDirect ? 1 : 2);

    if (!g_pMfxDirect) {
        size_t need = (size_t)inW * (size_t)inH * 4u;
        if (!g_pMfxStage || g_pMfxStageSize < need) {
            if (g_pMfxStage) free(g_pMfxStage);
            g_pMfxStage = malloc(need);
            g_pMfxStageSize = g_pMfxStage ? need : 0;
            if (!g_pMfxStage) { g_pMfxFailed = YES; return NO; }
        }

        if (!g_pMfxIn[0] || g_pMfxInW != inW || g_pMfxInH != inH) {
            for (int i = 0; i < 2; i++) {
                MTLTextureDescriptor *d = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                 width:inW height:inH mipmapped:NO];
                d.usage = MTLTextureUsageShaderRead;
                d.storageMode = MTLStorageModeShared;
                g_pMfxIn[i] = [g_pMfxDev newTextureWithDescriptor:d];
            }
            if (!g_pMfxIn[0] || !g_pMfxIn[1]) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[MetalFX] input texture create failed");
                PXMfxFail(35, "cpu input texture create");
                g_pMfxFailed = YES;
                return NO;
            }
            g_pMfxInW = inW; g_pMfxInH = inH;
            g_pMfxInIdx = 0;
        }
    }

    if (!g_pMfxOut || g_pMfxOutW != outW || g_pMfxOutH != outH || !g_pMfxScaler) {
        MTLPixelFormat mf = PXMfxMTLFmt();
        MTLTextureDescriptor *d = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:mf
                                         width:outW height:outH mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModePrivate;
        g_pMfxOut = [g_pMfxDev newTextureWithDescriptor:d];
        g_pMfxOutW = outW; g_pMfxOutH = outH;
        g_pMfxScaler = nil;
        if (@available(iOS 16.0, *)) {
            MTLFXSpatialScalerDescriptor *sd = [[MTLFXSpatialScalerDescriptor alloc] init];
            sd.inputWidth = inW;
            sd.inputHeight = inH;
            sd.outputWidth = outW;
            sd.outputHeight = outH;
            sd.colorTextureFormat = mf;
            sd.outputTextureFormat = mf;
            // 6170: HDR (16F/10-bit PQ) must not get the perceptual SDR curve.
            BOOL hdrFmt = (mf == MTLPixelFormatRGBA16Float || mf == MTLPixelFormatBGR10A2Unorm);
            sd.colorProcessingMode = hdrFmt ? MTLFXSpatialScalerColorProcessingModeLinear
                                            : MTLFXSpatialScalerColorProcessingModePerceptual;
            g_pMfxScaler = [sd newSpatialScalerWithDevice:g_pMfxDev];
        }
        if (!g_pMfxOut || !g_pMfxScaler) {
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                             "[MetalFX] scaler %dx%d -> %dx%d unsupported, using libplacebo path",
                             inW, inH, outW, outH);
            PXMfxFail(36, "spatial scaler unsupported");
            g_pMfxFailed = YES;
            return NO;
        }
    }
    // The final blit copies straight into the drawable texture.
    g_pLayerRef.framebufferOnly = NO;
    return YES;
}

static void PXMetalFXWriteImage(void *base, int w, int h, size_t pitch,
                                NSString *name, BOOL lossless) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, base, (size_t)h * pitch, NULL);
    if (!cs || !prov) {
        if (prov) CGDataProviderRelease(prov);
        if (cs) CGColorSpaceRelease(cs);
        return;
    }
    // MetalFX output is BGRA8Unorm in memory.
    CGImageRef cg = CGImageCreate(w, h, 8, 32, pitch, cs,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
        prov, NULL, false, kCGRenderingIntentDefault);
    if (cg) {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs.length) {
            NSString *path = [docs stringByAppendingPathComponent:name];
            NSURL *url = [NSURL fileURLWithPath:path];
            CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                lossless ? CFSTR("public.png") : CFSTR("public.jpeg"), 1, NULL);
            if (dest) {
                CGImageDestinationAddImage(dest, cg, NULL);
                CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
        }
        CGImageRelease(cg);
    }
    CGDataProviderRelease(prov);
    CGColorSpaceRelease(cs);
}

static void PXMetalFXWriteJPEG(void *base, int w, int h, size_t pitch) {
    PXMetalFXWriteImage(base, w, h, pitch, @"final.jpg", NO);
}

// Renders the graded frame at source resolution and lets MetalFX scale it to
// the drawable. Returns YES only when a frame was actually presented.
static BOOL PXMetalFXPresent(struct pl_frame *sf, int srcW, int srcH,
                             CFAbsoluteTime *tSubmittedOut, BOOL skipSourceRender) {
    if (g_pMfxFailed || !g_pLayerRef) return NO;
    // 6120: Ensure() sets layer.device + framebufferOnly and creates the
    // offscreen target. It MUST run before -nextDrawable: a CAMetalLayer
    // without a device returns nil, which previously made every attempt fail
    // and the consecutive-failure guard disabled the path after 8 frames.
    CGSize layerSize = g_pLayerRef.drawableSize;
    int dw = (int)lround((double)layerSize.width);
    int dh = (int)lround((double)layerSize.height);
    if (dw < 64 || dh < 64) { PXMfxFail(1, "layer drawableSize not laid out"); return NO; }

    // 6117: MetalFX only ever sees the video content (16:9), never the
    // letterbox. The graded frame is upscaled to the widest 16:9 rect that
    // fits the drawable and then centred; the bars are cleared to black.
    int outW = dw, outH = (int)lround((double)dw * (double)srcH / (double)srcW);
    if (outH > dh) {
        outH = dh;
        outW = (int)lround((double)dh * (double)srcW / (double)srcH);
    }
    outW &= ~1; outH &= ~1;
    int inW = srcW & ~1, inH = srcH & ~1;
    if (inW < 32 || inH < 32 || outW < inW || outH < inH) { PXMfxFail(2, "geometry"); return NO; }
    if (!PXMetalFXEnsure(inW, inH, outW, outH)) return NO;

    id<CAMetalDrawable> drawable = [g_pLayerRef nextDrawable];
    if (!drawable) {
        if (!g_pMfxLoggedNoDrawable) {
            g_pMfxLoggedNoDrawable = YES;
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                             "[MetalFX] nextDrawable returned nil (layer %.0fx%.0f, dev=%d)",
                             layerSize.width, layerSize.height, g_pLayerRef.device != nil);
        }
        return NO;
    }
    id<MTLTexture> drawTex = drawable.texture;
    if (!drawTex) { PXMfxFail(5, "drawable has no texture"); return NO; }
    // 6123: the drawable format is not restricted any more; the final quad pass
    // converts the 8-bit MetalFX result into BGRA8 or 10-bit BGR10A2.
    dw = (int)drawTex.width;
    dh = (int)drawTex.height;
    if (dw < 64 || dh < 64) { PXMfxFail(52, "drawable size"); return NO; }

    // 6123: build the format-converting draw pipeline once, before any work is
    // done for this frame, so a pipeline failure costs neither a render nor a
    // semaphore slot.
    id<MTLRenderPipelineState> blitPipe = PXMfxPipelineFor(drawTex.pixelFormat);
    if (!blitPipe) return NO;

    // Wait for a free input slot. The direct path serialises on one shared
    // offscreen texture (count 1), the CPU fallback keeps two in flight.
    dispatch_semaphore_wait(g_pMfxSem, DISPATCH_TIME_FOREVER);

    struct pl_frame tf = {0};
    tf.num_planes = 1;
    tf.planes[0] = (struct pl_plane){
        .texture = g_pMfxTex, .components = 4,
        .component_mapping = {0, 1, 2, 3}, .flipped = false
    };
    // Exactly the swapchain target's colour space/repr (recorded per swapchain
    // frame), only the size differs. Never a different transfer curve, or the
    // MetalFX image would not match the 6114 grade. Measured swapchain values
    // on this iPad: prim BT.709 (3), transfer sRGB (2), sys RGB (12).
    if (!g_pOutKnown) {
        g_pOutColor = pl_color_space_srgb;
        g_pOutRepr = pl_color_repr_rgb;
        g_pOutRepr.alpha = PL_ALPHA_NONE;
        g_pOutKnown = YES;
    }
    // 6135: in HDR the CAMetalLayer is tagged ITUR_2100_PQ with EDR enabled, so
    // iOS reads the drawable as PQ. MoltenVK still reports the swapchain frame
    // as sRGB/BT.1886 (measured: px.plOutTransfer stayed 2 while the layer was
    // PQ), so the frame must be PQ-encoded here or the SDR-encoded image is
    // shown as PQ and washes out. Source and target are both HDR10 at 1000
    // nits, so this is a pure encode, no tone mapping.
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"]) {
        g_pOutColor = pl_color_space_hdr10;
        // 6141: HDR10 mastering can go far above 1000 nits. Declare the real
        // ceiling so libplacebo neither clamps the source nor tone-maps against
        // a lower target; the panel clips at its own peak. Source and target
        // stay identical, so this is still pure PQ pass-through.
        g_pOutColor.hdr.max_luma = PXHdrDisplayPeak();   // 6148: display peak -> real tone mapping
        g_pOutKnown = YES;
        // 6135: report what is actually rendered (the placebo path only writes
        // these on its first frame, which never happens in a pure MetalFX run).
        if (!g_pOutLoggedMfx) {
            g_pOutLoggedMfx = YES;
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setInteger:(NSInteger)g_pOutColor.transfer forKey:@"px.plOutTransfer"];
            [ud setFloat:g_pOutColor.hdr.max_luma forKey:@"px.plDstPeak"];
            [ud setInteger:1 forKey:@"px.plOutPQ"];
        }
    }
    tf.repr = g_pOutRepr;
    tf.color = g_pOutColor;
    // 6117: libplacebo renders the full 16:9 frame; the letterbox is added
    // AFTER MetalFX (see the blit below), so the scaler never processes bars.
    tf.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = (float)inW, .y1 = (float)inH };

    BOOL rendered = YES;
    if (!skipSourceRender) {
        PXUpdateRenderParams();
        rendered = pl_render_image(g_pRr, sf, &tf, &g_pRenderParams);
        if (!rendered && g_pRenderParams.num_hooks > 0) {
            struct pl_render_params saved = g_pRenderParams;
            g_pRenderParams.hooks = NULL;
            g_pRenderParams.num_hooks = 0;
            rendered = pl_render_image(g_pRr, sf, &tf, &g_pRenderParams);
            g_pRenderParams = saved;
        }
    }
    if (!rendered) {
        dispatch_semaphore_signal(g_pMfxSem);
        return NO;
    }
    // 6138: hand the freshly rendered frame to the motion-compensated frame
    // generator, so it can synthesize the in-between frames for the ticks that
    // would otherwise present nothing. Costs one 1080p copy per real frame.
    if (!skipSourceRender && PXFgActive() && PXFG_Ensure(g_pFg, inW, inH)) {
        pl_tex fgDst = PXFG_WriteTarget(g_pFg);
        if (fgDst) {
            pl_tex_blit(g_pVk->gpu, pl_tex_blit_params(.src = g_pMfxTex, .dst = fgDst));
            PXFG_Commit(g_pFg);
            if (!g_pFgLogged) {
                g_pFgLogged = YES;
                NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                [ud setInteger:1 forKey:@"px.fgActive"];
                [ud setInteger:inW forKey:@"px.fgW"];
                [ud setInteger:inH forKey:@"px.fgH"];
            }
            g_pFgW = inW;
            g_pFgH = inH;
        }
    }

    // 6124: optional reference render of the SAME frame with the plain
    // libplacebo scaler at output resolution (left half of the split).
    // 6126: split 2 renders that reference WITHOUT the look shader, so one
    // frame shows the raw tone-mapped source next to the graded result.
    int split = skipSourceRender ? 0 : PXMetalFXSplitMode();
    if (split) {
        if (!PXMetalFXEnsureFull(outW, outH)) {
            split = 0;
        } else {
            struct pl_frame tfull = tf;
            tfull.planes[0].texture = g_pMfxFull;
            tfull.crop = (pl_rect2df){ .x0 = 0, .y0 = 0,
                                       .x1 = (float)outW, .y1 = (float)outH };
            struct pl_render_params rp = g_pRenderParams;
            if (split >= 2) {
                rp.hooks = NULL;
                rp.num_hooks = 0;
                rp.deband_params = NULL;
            }
            if (!pl_render_image(g_pRr, sf, &tfull, &rp)) split = 0;
            else pl_gpu_finish(g_pVk->gpu);
        }
    }

    id<MTLTexture> inTex = nil;
    if (g_pMfxDirect && g_pMfxDirectTex) {
        // 6117: zero-copy. The Vulkan render must be finished before Metal
        // samples the exported image; the two APIs are only ordered by the
        // GPU, not by any Metal/Vulkan queue relationship.
        pl_gpu_finish(g_pVk->gpu);
        inTex = g_pMfxDirectTex;
    } else {
        // 6116 CPU fallback: render to a host-readable texture and upload it
        // into a shared Metal texture.
        size_t pitch = (size_t)inW * 4u;
        if (!g_pMfxStage || !pl_tex_download(g_pVk->gpu, pl_tex_transfer_params(
                .tex = g_pMfxTex, .ptr = g_pMfxStage, .row_pitch = pitch))) {
            dispatch_semaphore_signal(g_pMfxSem);
            return NO;
        }
        g_pMfxInIdx ^= 1;
        inTex = g_pMfxIn[g_pMfxInIdx];
        [inTex replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0
                   withBytes:g_pMfxStage bytesPerRow:pitch];
    }
    if (!inTex) {
        dispatch_semaphore_signal(g_pMfxSem);
        return NO;
    }

    BOOL shot = g_pWantShot;
    g_pWantShot = NO;
    BOOL shot16 = (g_pMfx16Mode == 1);
    if (shot && (!g_pMfxShot || g_pMfxShotW != outW || g_pMfxShotH != outH || g_pMfxShot16 != shot16)) {
        MTLTextureDescriptor *sd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:PXMfxMTLFmt()
                                         width:outW height:outH mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        sd.storageMode = MTLStorageModeShared;
        g_pMfxShot = [g_pMfxDev newTextureWithDescriptor:sd];
        g_pMfxShotW = outW; g_pMfxShotH = outH;
        g_pMfxShot16 = shot16;
    }
    if (shot && !g_pMfxShot) shot = NO;
    if (shot && split && (!g_pRefShot || g_pRefShotW != outW || g_pRefShotH != outH)) {
        MTLTextureDescriptor *rd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                         width:outW height:outH mipmapped:NO];
        rd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        rd.storageMode = MTLStorageModeShared;
        g_pRefShot = [g_pMfxDev newTextureWithDescriptor:rd];
        g_pRefShotW = outW; g_pRefShotH = outH;
    }

    id<MTLCommandBuffer> cb = [g_pMfxQueue commandBuffer];
    if (!cb) {
        PXMfxFail(6, "no command buffer");
        dispatch_semaphore_signal(g_pMfxSem);
        return NO;
    }
    g_pMfxScaler.colorTexture = inTex;
    g_pMfxScaler.outputTexture = g_pMfxOut;
    [g_pMfxScaler encodeToCommandBuffer:cb];

    // 6117: clear the letterbox bars, then draw the upscaled 16:9 image into
    // the centre of the drawable. 6123: a textured quad instead of a blit, so
    // the drawable may be BGRA8 or 10-bit BGR10A2 (after a live update).
    int dstX = (dw - outW) / 2;
    int dstY = (dh - outH) / 2;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawTex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    id<MTLRenderCommandEncoder> rpe = [cb renderCommandEncoderWithDescriptor:rp];
    if (!rpe) {
        PXMfxFail(40, "no render encoder");
        dispatch_semaphore_signal(g_pMfxSem);
        return NO;
    }
    [rpe setRenderPipelineState:blitPipe];
    [rpe setViewport:(MTLViewport){ (double)dstX, (double)dstY,
                                    (double)outW, (double)outH, 0.0, 1.0 }];
    if (split) {
        // 6124: left half = plain libplacebo scaler, right half = MetalFX.
        // Same frame, same grade, same lighting: the only difference is the
        // upscaler, so any halo/ringing/oversharpening is directly visible.
        int half = outW / 2;
        float noSharp = 0.0f;
        [rpe setScissorRect:(MTLScissorRect){ dstX, dstY, half, outH }];
        [rpe setFragmentTexture:g_pMfxFullTex atIndex:0];
        [rpe setFragmentBytes:&noSharp length:sizeof(float) atIndex:0];
        [rpe drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [rpe setScissorRect:(MTLScissorRect){ dstX + half, dstY, outW - half, outH }];
        [rpe setFragmentTexture:g_pMfxOut atIndex:0];
        [rpe setFragmentBytes:&g_pCasAmount length:sizeof(float) atIndex:0];
        [rpe drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    } else {
        [rpe setFragmentTexture:g_pMfxOut atIndex:0];
        [rpe setFragmentBytes:&g_pCasAmount length:sizeof(float) atIndex:0];
        [rpe drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [rpe endEncoding];

    if (shot) {
        // 6124: in split mode capture BOTH upscalers from the same frame,
        // losslessly, so the comparison has zero motion and zero JPEG noise.
        // 6130: the capture is a plain quad draw (no grading), so it stays
        // format-safe for 8-bit and 16-bit intermediates alike.
        PXMfxQuadPass(cb, g_pMfxShot, g_pMfxOut,
                      PXMfxPipelineFor(g_pMfxShot.pixelFormat));
        if (split && g_pRefShot && g_pMfxFullTex) {
            if (split == 2) {
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                if (blit) {
                    [blit copyFromTexture:g_pMfxFullTex sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(outW, outH, 1)
                                toTexture:g_pRefShot destinationSlice:0 destinationLevel:0
                       destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                }
            } else {
                PXMfxQuadPass(cb, g_pRefShot, g_pMfxFullTex,
                              PXMfxPipelineFor(MTLPixelFormatBGRA8Unorm));
            }
        }
    }
    [cb presentDrawable:drawable];

    dispatch_semaphore_t sem = g_pMfxSem;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> buf) {
        if (buf.status != MTLCommandBufferStatusCompleted) {
            int code = buf.error ? 7 : 8;
            PXMfxFail(code, buf.error ? "command buffer error" : "command buffer not completed");
            if (buf.error) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[MetalFX] command buffer failed: %{public}@",
                                 buf.error.localizedDescription);
            }
        }
        dispatch_semaphore_signal(sem);
    }];
    [cb commit];
    *tSubmittedOut = CFAbsoluteTimeGetCurrent();
    PXMfxFail(0, "ok");

    if (shot) {
        // Only on demand: waiting here is the ~1 frame hitch of a capture.
        [cb waitUntilCompleted];
        size_t pitch8 = (size_t)outW * 4u;
        void *base = malloc((size_t)outH * pitch8);
        if (base) {
            BOOL ok = YES;
            if (g_pMfxShot16) {
                // 6127: RGBA16Float readback, converted to 8-bit BGRA here so
                // the capture path stays byte-identical to the 8-bit one.
                size_t pitch16 = (size_t)outW * 8u;
                void *h = malloc((size_t)outH * pitch16);
                ok = NO;
                if (h) {
                    [g_pMfxShot getBytes:h bytesPerRow:pitch16
                            fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                    const _Float16 *s = (const _Float16 *)h;
                    uint8_t *d = (uint8_t *)base;
                    size_t n = (size_t)outW * (size_t)outH;
                    for (size_t i = 0; i < n; i++) {
                        for (int k = 0; k < 4; k++) {
                            float v = (float)s[i * 4 + k];
                            v = v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
                            d[i * 4 + k] = (uint8_t)(v * 255.0f + 0.5f);
                        }
                        // RGBA -> BGRA
                        uint8_t t = d[i * 4 + 0];
                        d[i * 4 + 0] = d[i * 4 + 2];
                        d[i * 4 + 2] = t;
                    }
                    free(h);
                    ok = YES;
                }
            } else {
                [g_pMfxShot getBytes:base bytesPerRow:pitch8
                        fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
            }
            if (ok) {
                if (split) {
                    PXMetalFXWriteImage(base, outW, outH, pitch8, @"final.png", YES);
                } else {
                    PXMetalFXWriteJPEG(base, outW, outH, pitch8);
                }
            }
            if (split && g_pRefShot) {
                [g_pRefShot getBytes:base bytesPerRow:pitch8
                        fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                PXMetalFXWriteImage(base, outW, outH, pitch8, @"final_ref.png", YES);
            }
            free(base);
        }
    }

    g_pMfxFrames++;
    if (!g_pMfxLoggedOK || (g_pMfxFrames % 240) == 1) {
        g_pMfxLoggedOK = YES;
        os_log(g_vdec_log, "[MetalFX] %dx%d -> %dx%d active (frames=%llu)",
               inW, inH, outW, outH, (unsigned long long)g_pMfxFrames);
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setInteger:1 forKey:@"px.metalFXActive"];
        [ud setInteger:inW forKey:@"px.mfxInW"];
        [ud setInteger:inH forKey:@"px.mfxInH"];
        [ud setInteger:outW forKey:@"px.mfxOutW"];
        [ud setInteger:outH forKey:@"px.mfxOutH"];
        [ud setInteger:(NSInteger)g_pMfxFrames forKey:@"px.mfxFrames"];
        [ud synchronize];
    }
    return YES;
}

// 6183: EWA presentation. The generator's output is a pl_tex at stream
// resolution; it is rendered to the swapchain with exactly the params (scaler,
// hooks, HDR encode) the real frames use, so both halves of the 120 Hz output
// look the same.
static BOOL PXEwaPresentInterp(void) {
    if (PXMetalFXWanted()) return NO;
    if (!PXFgActive() || !g_pFg || !g_pSc || !g_pRr) return NO;
    if (g_pFgW < 32 || g_pFgH < 32) return NO;
    if (!PXFG_CanInterpolate(g_pFg)) return NO;
    pl_tex tex = PXFG_Interpolate(g_pFg, 0.5f);
    if (!tex) return NO;
    g_pSecInterp++;
    return PXEwaPresentTexture(tex, g_pFgW, g_pFgH);
}

// 6192: present any 1080p texture (real or synthesized) through the same
// libplacebo path. The real frame is now rendered into the generator's ring
// buffer first and presented from there, so both halves of the 120 Hz output go
// through exactly one renderer pass with exactly the same hooks.
static BOOL PXEwaPresentTexture(pl_tex tex, int w, int h) {
    if (!tex || !g_pSc || !g_pRr) return NO;
    struct pl_swapchain_frame frame;
    if (!pl_swapchain_start_frame(g_pSc, &frame)) return NO;

    struct pl_frame sf = {0};
    sf.num_planes = 1;
    sf.planes[0] = (struct pl_plane){ .texture = tex, .components = 4,
        .component_mapping = {0, 1, 2, 3} };
    sf.repr = pl_color_repr_rgb;
    sf.repr.alpha = PL_ALPHA_NONE;
    sf.color = g_pSrcColor;
    sf.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = (float)w, .y1 = (float)h };

    struct pl_frame tf = {0};
    tf.num_planes = 1;
    tf.planes[0] = (struct pl_plane){ .texture = frame.fbo, .components = 4,
        .component_mapping = {0, 1, 2, 3}, .flipped = frame.flipped };
    tf.repr = frame.color_repr;
    tf.color = frame.color_space;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"]) {
        tf.color = pl_color_space_hdr10;
        tf.color.hdr.max_luma = PXHdrDisplayPeak();
    }
    int fw = frame.fbo->params.w, fh = frame.fbo->params.h;
    float dar = (float)w / (float)h;
    float vw = fw, vh = fw / dar;
    if (vh > fh) { vh = fh; vw = fh * dar; }
    tf.crop = (pl_rect2df){ .x0 = (fw - vw) * 0.5f, .y0 = (fh - vh) * 0.5f,
                            .x1 = (fw + vw) * 0.5f, .y1 = (fh + vh) * 0.5f };

    PXUpdateRenderParams();
    BOOL ok = pl_render_image(g_pRr, &sf, &tf, &g_pRenderParams);
    if (!pl_swapchain_submit_frame(g_pSc)) return NO;
    pl_swapchain_swap_buffers(g_pSc);
    return ok;
}

// 6138: present a synthesized frame on a display tick that has no decoded
// frame. Same MetalFX presentation path as a real frame; only the 1080p input
// is produced by the frame generator (motion-compensated warp at phase 0.5)
// instead of by the decoder. Returns NO when it cannot, in which case the tick
// simply presents nothing, exactly like before.
static BOOL PXMetalFGPresentInterp(void) {
    // 6178: never present a synthesized frame while the stream is rendered by
    // the libplacebo/EWA path - it would alternate between two images.
    if (!PXMetalFXWanted()) return NO;
    if (!PXFgActive() || !g_pFg || g_pFgW < 32 || g_pFgH < 32) return NO;
    if (!g_pMfxTex || g_pMfxFailed) return NO;
    if (!PXFG_CanInterpolate(g_pFg)) return NO;
    pl_tex tex = PXFG_Interpolate(g_pFg, 0.5f);
    if (!tex) return NO;
    // 6165: the synthesized frame is blitted into the SAME g_pMfxTex that the
    // previous MetalFX present may still be sampling. The semaphore is released
    // from the command-buffer completion handler, so acquire it BEFORE the
    // blit: otherwise the overwrite races the GPU and produces large blocks/
    // tearing during motion.
    BOOL semHeld = NO;
    if (g_pMfxSem) {
        dispatch_semaphore_wait(g_pMfxSem, DISPATCH_TIME_FOREVER);
        semHeld = YES;
    }
    pl_tex_blit(g_pVk->gpu, pl_tex_blit_params(.src = tex, .dst = g_pMfxTex));
    if (g_pVk && g_pVk->gpu) pl_gpu_finish(g_pVk->gpu);
    if (semHeld) dispatch_semaphore_signal(g_pMfxSem);
    CFAbsoluteTime tSubmit = 0;
    CFAbsoluteTime fgT0 = CFAbsoluteTimeGetCurrent();
    BOOL ok = PXMetalFXPresent(NULL, g_pFgW, g_pFgH, &tSubmit, YES);
    // 6140: this is the cost that has to fit into an 8.3 ms display tick.
    double fgMs = (CFAbsoluteTimeGetCurrent() - fgT0) * 1000.0;
    if (ok) {
        g_pFgSumMs += fgMs;
        if (fgMs > g_pFgMaxMs) g_pFgMaxMs = fgMs;
        g_pFgTimed++;
        g_pFgInterp++;
        g_pFgWin++;
        if ((g_pFgInterp % 60) == 1) {
            [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)g_pFgInterp
                                                       forKey:@"px.fgInterp"];
        }
    }
    return ok;
}

void PXPlaceboPresentFrame(CVPixelBufferRef src) {
    if (!g_pReady || !src) return;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    int sw = (int)CVPixelBufferGetWidth(src);
    int sh = (int)CVPixelBufferGetHeight(src);
    if (sw <= 0 || sh <= 0) return;
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    BOOL tenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                   fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);

    if (g_pSW != sw || g_pSH != sh || g_pTenBit != tenBit) {
        if (g_pTY) pl_tex_destroy(g_pVk->gpu, &g_pTY);
        if (g_pTC) pl_tex_destroy(g_pVk->gpu, &g_pTC);
        int depth = tenBit ? 16 : 8;
        pl_fmt fy = pl_find_fmt(g_pVk->gpu, PL_FMT_UNORM, 1, depth, depth, PL_FMT_CAP_SAMPLEABLE);
        pl_fmt fc = pl_find_fmt(g_pVk->gpu, PL_FMT_UNORM, 2, depth, depth, PL_FMT_CAP_SAMPLEABLE);
        if (!fy || !fc) return;
        g_pTY = pl_tex_create(g_pVk->gpu, pl_tex_params(.w = sw, .h = sh, .format = fy,
                                                        .sampleable = true, .host_writable = true));
        g_pTC = pl_tex_create(g_pVk->gpu, pl_tex_params(.w = (sw + 1) / 2, .h = (sh + 1) / 2, .format = fc,
                                                        .sampleable = true, .host_writable = true));
        g_pSW = sw; g_pSH = sh; g_pTenBit = tenBit;
    }
    if (!g_pTY || !g_pTC) return;

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    void *yPtr = CVPixelBufferGetBaseAddressOfPlane(src, 0);
    size_t yPitch = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
    void *cPtr = CVPixelBufferGetBaseAddressOfPlane(src, 1);
    size_t cPitch = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
    BOOL upY = pl_tex_upload(g_pVk->gpu, pl_tex_transfer_params(.tex = g_pTY, .ptr = yPtr, .row_pitch = yPitch));
    BOOL upC = pl_tex_upload(g_pVk->gpu, pl_tex_transfer_params(.tex = g_pTC, .ptr = cPtr, .row_pitch = cPitch));
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    if (!upY || !upC) return;

    struct pl_frame sf = {0};
    sf.num_planes = 2;
    sf.planes[0] = (struct pl_plane){ .texture = g_pTY, .components = 1, .component_mapping = {0, -1, -1, -1} };
    sf.planes[1] = (struct pl_plane){ .texture = g_pTC, .components = 2, .component_mapping = {1, 2, -1, -1} };
    // 6090 / 6054: source is the stream's HDR10 PQ, with no manual peak.
    // libplacebo then targets the fixed 1000-nit PQ hint (PXPlay's hdrPeak).
    if (tenBit) {
        sf.repr.sys = PL_COLOR_SYSTEM_BT_2020_NC;
        sf.repr.levels = PL_COLOR_LEVELS_LIMITED;
        sf.repr.alpha = PL_ALPHA_NONE;
        sf.color = pl_color_space_hdr10;
    // 6141: same ceiling as the MetalFX path - a game calibrated above 1000
    // nits must not be clipped by our declaration.
    sf.color.hdr.max_luma = PXHdrGamePeak();   // 6150: the game's own peak (px.hdrGamePeak) so libplacebo rolls highlights off instead of clipping at a hardcoded value
    } else {
        sf.repr.sys = PL_COLOR_SYSTEM_BT_709;
        sf.repr.levels = PL_COLOR_LEVELS_LIMITED;
        sf.repr.alpha = PL_ALPHA_NONE;
        sf.color = pl_color_space_bt709;
    }
    sf.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = sw, .y1 = sh };

    // 6192: 120 Hz path for EWA. The decoded frame is rendered ONCE into the
    // generator's ring buffer (1080p, no scaling, no hooks), and every
    // presentation - real or synthesized - is scaled by the same EWA pass with
    // the same hooks. One renderer pass per presented frame is what makes 120 Hz
    // fit: the old design rendered the frame twice (swapchain + feed).
    if (!PXMetalFXWanted() && PXFgActive() && g_pFg && PXFG_Ensure(g_pFg, sw, sh)) {
        pl_tex dst = (pl_tex)PXFG_WriteTarget(g_pFg);
        if (dst) {
            struct pl_frame tfg = {0};
            tfg.num_planes = 1;
            tfg.planes[0] = (struct pl_plane){ .texture = dst, .components = 4,
                .component_mapping = {0, 1, 2, 3} };
            tfg.repr = pl_color_repr_rgb;
            tfg.repr.alpha = PL_ALPHA_NONE;
            tfg.color = sf.color;
            tfg.crop = (pl_rect2df){ .x0 = 0, .y0 = 0, .x1 = (float)sw, .y1 = (float)sh };

            PXUpdateRenderParams();
            struct pl_render_params p = g_pRenderParams;
            p.hooks = NULL;
            p.num_hooks = 0;
            p.dither_params = NULL;
            if (pl_render_image(g_pRr, &sf, &tfg, &p)) {
                PXFG_Commit(g_pFg);
                g_pSrcColor = sf.color;
                g_pFgW = sw;
                g_pFgH = sh;
                CFAbsoluteTime tPre = CFAbsoluteTimeGetCurrent();
                if (PXEwaPresentTexture((pl_tex)PXFG_Latest(g_pFg), sw, sh)) {
                    PXPerfAccount(t0, tPre, CFAbsoluteTimeGetCurrent());
                    return;
                }
            }
        }
    }

    // 6116: MetalFX as the final upscaler (default off). On any failure this
    // falls through to the unchanged 6115 swapchain path, so a broken or
    // unsupported MetalFX path can never black-screen the stream.
    if (PXMetalFXWanted()) {
        if (g_pMfxFailed) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setInteger:0 forKey:@"px.metalFXActive"];
        } else if (g_pMfxSkipTicks > 0) {
            // Backoff after soft misses (stalled stream / no drawable yet).
            // Not an error: frames keep flowing on the proven swapchain path.
            g_pMfxSkipTicks--;
        } else {
            CFAbsoluteTime tSubmit = 0;
            if (PXMetalFXPresent(&sf, sw, sh, &tSubmit, NO)) {
                g_pMfxConsecFails = 0;
                g_pMfxSkipTicks = 0;
                PXPerfAccount(t0, tSubmit, CFAbsoluteTimeGetCurrent());
                return;
            }
            // 6122: never disable permanently on a soft miss. Codes 1/2/4/5/52
            // happen before/without rendering (no drawable, layer not laid out,
            // stalled stream), so retrying costs nothing. After 30 misses skip
            // 90 frames (~1.5 s) and try again: a pause menu or a network stall
            // recovers by itself instead of needing a stream reconnect.
            if (++g_pMfxConsecFails >= 30) {
                g_pMfxConsecFails = 0;
                g_pMfxSkipTicks = 90;
                g_pMfxSoftFails++;
                [[NSUserDefaults standardUserDefaults] setInteger:g_pMfxSoftFails
                                                           forKey:@"px.mfxSoft"];
                os_log(g_vdec_log, "[MetalFX] soft miss #%{public}d, backing off 90 frames",
                       g_pMfxSoftFails);
            }
        }
    } else {
        // MetalFX is off this frame: clear the latched state so a later
        // remote "metalFX":1 (or the user re-enabling it) really retries.
        g_pMfxFailed = NO;
        g_pMfxConsecFails = 0;
        g_pMfxSkipTicks = 0;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if ([ud integerForKey:@"px.metalFXActive"] != 0) {
            [ud setInteger:0 forKey:@"px.metalFXActive"];
        }
    }

    struct pl_swapchain_frame frame;
    if (!pl_swapchain_start_frame(g_pSc, &frame)) return;
    // Remember what the SDR swapchain target really is (MoltenVK reports
    // BT.709 / BT.1886, RGB, full range; the 10-bit bits are not relevant for
    // our 8-bit MetalFX intermediate).
    g_pOutColor = frame.color_space;
    g_pOutRepr = frame.color_repr;
    g_pOutRepr.bits = (struct pl_bit_encoding){0};
    g_pOutKnown = YES;

    struct pl_frame tf = {0};
    tf.num_planes = 1;
    tf.planes[0] = (struct pl_plane){
        .texture = frame.fbo, .components = 4, .component_mapping = {0, 1, 2, 3}, .flipped = frame.flipped
    };
    tf.repr = frame.color_repr;
    tf.color = frame.color_space;
    // 6135: the layer is tagged ITUR_2100_PQ (EDR on) but MoltenVK reports the
    // swapchain surface as sRGB, so an SDR-encoded frame would be displayed as
    // PQ and wash out. Encode PQ explicitly. This is the transfer curve, not the
    // 6083 max_luma override that caused the earlier wash-out.
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"]) {
        tf.color = pl_color_space_hdr10;
        tf.color.hdr.max_luma = PXHdrDisplayPeak();   // 6148: display peak
        g_pOutColor = pl_color_space_hdr10;
        g_pOutColor.hdr.max_luma = PXHdrDisplayPeak();   // 6148: display peak -> real tone mapping
    }
    // 6086: like PXPlay's pl_frame_from_swapchain(), use the swapchain colour
    // space as-is. The 6083 manual tf.color.hdr.max_luma override was the
    // regression that washed out / brightened the image.
    // Preserve the video aspect ratio inside the drawable (letterbox), like
    // PXPlay's target aspect handling.
    float fw = (float)frame.fbo->params.w;
    float fh = (float)frame.fbo->params.h;
    float dar = (float)sw / (float)sh;
    float vw = fw, vh = fw / dar;
    if (vh > fh) { vh = fh; vw = fh * dar; }
    tf.crop = (pl_rect2df){
        .x0 = (fw - vw) * 0.5f, .y0 = (fh - vh) * 0.5f,
        .x1 = (fw + vw) * 0.5f, .y1 = (fh + vh) * 0.5f
    };

    // PXPlay: HQ preset + optional FSR hook, updated live from the slider.
    PXUpdateRenderParams();
    BOOL rendered = pl_render_image(g_pRr, &sf, &tf, &g_pRenderParams);
    if (!rendered && g_pRenderParams.num_hooks > 0) {
        g_pRenderParams.hooks = NULL;
        g_pRenderParams.num_hooks = 0;
        rendered = pl_render_image(g_pRr, &sf, &tf, &g_pRenderParams);
    }
    if (!rendered) {
        if (!g_pLogged) {
            g_pLogged = YES;
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Placebo] pl_render_image failed");
        }
        return;
    }
    if (!pl_swapchain_submit_frame(g_pSc)) return;
    CFAbsoluteTime tSubmitted = CFAbsoluteTimeGetCurrent();
    pl_swapchain_swap_buffers(g_pSc);
    PXCaptureFinalFrame(&sf, &tf, (int)fw, (int)fh);
    CFAbsoluteTime tDone = CFAbsoluteTimeGetCurrent();

    // 6079 pacing diagnostics (read-only; never changes the rendered image).
    PXPerfAccount(t0, tSubmitted, tDone);
    if (!g_pLogged) {
        g_pLogged = YES;
        NSUserDefaults *fmtDefaults = [NSUserDefaults standardUserDefaults];
        [fmtDefaults setInteger:(NSInteger)tf.color.transfer forKey:@"px.plOutTransfer"];
        [fmtDefaults setInteger:(NSInteger)frame.color_space.primaries forKey:@"px.plOutPrim"];
        [fmtDefaults setInteger:(NSInteger)frame.color_repr.sys forKey:@"px.plOutSys"];
        [fmtDefaults setInteger:(NSInteger)frame.fbo->params.w forKey:@"px.plOutW"];
        [fmtDefaults setInteger:(NSInteger)frame.fbo->params.h forKey:@"px.plOutH"];
        [fmtDefaults setInteger:sw forKey:@"px.plSrcW"];
        [fmtDefaults setInteger:sh forKey:@"px.plSrcH"];
        [fmtDefaults setInteger:(NSInteger)sf.color.transfer forKey:@"px.plSrcTransfer"];
        [fmtDefaults setInteger:(NSInteger)sf.color.primaries forKey:@"px.plSrcPrim"];
        [fmtDefaults setFloat:sf.color.hdr.max_luma forKey:@"px.plSrcPeak"];
        [fmtDefaults setFloat:tf.color.hdr.max_luma forKey:@"px.plDstPeak"];
        if (frame.fbo->params.format && frame.fbo->params.format->name) {
            [fmtDefaults setObject:[NSString stringWithUTF8String:frame.fbo->params.format->name]
                            forKey:@"px.plOutFmt"];
        }
        [fmtDefaults synchronize];
        os_log(g_vdec_log, "[Placebo] presenting %dx%d -> %dx%d outTransfer=%d outPrim=%d outFmt=%{public}s srcTransfer=%d srcPeak=%.0f dstPeak=%.0f",
               sw, sh, frame.fbo->params.w, frame.fbo->params.h,
               (int)frame.color_space.transfer, (int)frame.color_space.primaries,
               frame.fbo->params.format ? frame.fbo->params.format->name : "-",
               (int)sf.color.transfer,
               sf.color.hdr.max_luma, tf.color.hdr.max_luma);
    }
}
#endif
#endif

/// Runs PXPlay's Apple upscaling path (MetalFX, Super Resolution 2K/4K).
/// Returns a +1 buffer or NULL when upscaling is off / unsupported.
static CVPixelBufferRef PXCreateFSRBuffer(CVPixelBufferRef src) {
    if (!src) return NULL;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    int superRes = (int)[defaults integerForKey:@"px.superRes"];
    if (superRes <= 0) return NULL;
    double mult = (superRes == 2 || superRes >= 3) ? 2.0 : 1.5;
    int sw = (int)CVPixelBufferGetWidth(src);
    int sh = (int)CVPixelBufferGetHeight(src);
    if (sw <= 0 || sh <= 0) return NULL;
    int ow = (int)lround((double)sw * mult);
    int oh = (int)lround((double)sh * mult);
    // 6320: MetalFX direkt auf die Panelgroesse (2732x1537) statt 2x + Display-Downscale.
    // Standard an fuer superRes >= 3; px.mfxPanel=0 stellt das alte 2x-Verhalten wieder her.
    BOOL panelNative = (superRes >= 3) &&
        ([defaults objectForKey:@"px.mfxPanel"] == nil ? YES : [defaults boolForKey:@"px.mfxPanel"]);
    if (panelNative) {
        CGSize bs = UIScreen.mainScreen.bounds.size;
        CGFloat sc = UIScreen.mainScreen.scale;
        int scrW = (int)lround(bs.width * sc);
        int scrH = (int)lround(bs.height * sc);
        if (scrW >= 320 && scrH >= 180) {
            int vw = scrW;
            int vh = (int)lround((double)scrW * (double)sh / (double)sw);
            if (vh > scrH) { vh = scrH; vw = (int)lround((double)vh * (double)sw / (double)sh); }
            if (vw > sw && vh > sh) { ow = vw; oh = vh; }
        }
    }
    if (ow > 4096) { ow = 4096; }
    if (oh > 2304) { oh = 2304; }
    if (ow <= sw || oh <= sh) { ow = sw; oh = sh; }
#ifdef PX_HAVE_LIBPLACEBO
    if ([[NSUserDefaults standardUserDefaults] integerForKey:@"px.placebo"] > 0) {
        CVPixelBufferRef placeboOut = [[PXPlaceboRenderer shared] render:src width:ow height:oh];
        if (placeboOut) return placeboOut;
    }
#endif
    CVPixelBufferRef out = [[PXFSRRenderer shared] render:src width:ow height:oh sharpness:1.0f];
    static BOOL loggedUpscale = NO;
    if (out && !loggedUpscale) {
        loggedUpscale = YES;
        os_log(g_vdec_log, "[Upscale] MetalFX %{public}dx%{public}d -> %{public}dx%{public}d",
               sw, sh, ow, oh);
    }
    return out;
}


// MARK: - Async display enqueue (keeps the decoder thread free)

static void PXEnqueueFrame(AVSampleBufferDisplayLayer *layer,
                           CVImageBufferRef displayBuffer,
                           CMTime pts,
                           uint64_t frameNum) {
    if (!layer || !displayBuffer) return;
    // 6207: never enqueue into a layer that cannot take it. Those blocks piled up
    // on the main queue, each holding a full frame buffer - that is the memory
    // growth, and the queue was also the reason the picture lagged behind.
    if (!layer.readyForMoreMediaData) {
        g_pAvDrop++;
        g_pSecAvDrop++;
        return;
    }
    g_pAvEnq++;
    g_pSecAvEnq++;
    { CFAbsoluteTime nowE = CFAbsoluteTimeGetCurrent(); if (g_lastEnqT > 0) { double gapMs = (nowE - g_lastEnqT) * 1000.0; g_enqGapEmaMs = g_enqGapEmaMs * 0.9 + gapMs * 0.1; if (gapMs > g_enqGapMaxMs) g_enqGapMaxMs = gapMs; } g_lastEnqT = nowE; } // 6409
    CMVideoFormatDescriptionRef fmtDesc = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, &fmtDesc) != noErr || !fmtDesc) return;
    CMSampleBufferRef sbuf = NULL;
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = pts,
        .decodeTimeStamp = kCMTimeInvalid
    };
    OSStatus err = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, true,
                                                      NULL, NULL, fmtDesc, &timing, &sbuf);
    CFRelease(fmtDesc);
    if (err != noErr || !sbuf) return;
    CMSetAttachment(sbuf, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue, kCMAttachmentMode_ShouldNotPropagate);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (frameNum <= 2) {
            os_log(g_vdec_log, "[outputCallback] enqueue frame %llu bounds=%.0fx%.0f",
                   (unsigned long long)frameNum, layer.bounds.size.width, layer.bounds.size.height);
        }
        [layer enqueueSampleBuffer:sbuf];
        CFRelease(sbuf);
    });
}

static dispatch_queue_t gPXFSRQueue;
static dispatch_semaphore_t gPXFSRSem;
static dispatch_once_t gPXFSROnce;
static CVPixelBufferRef g_pFsrPendingPB; static CMTime g_pFsrPendingPts; static uint64_t g_pFsrPendingNum; // 6411 Mailbox (unter @synchronized([NSNull null]))

static void PXFSRInitQueue(void) {
    dispatch_once(&gPXFSROnce, ^{
        gPXFSRQueue = dispatch_queue_create("com.playnation.fsr", DISPATCH_QUEUE_SERIAL);
        // 6411: nur 1 in flight + Latest-Wins-Mailbox statt 2 in flight: bei Ueberlast rendert die
        // GPU sonst erst ein veraltetes Queue-Frame, waehrend das frische verworfen wird (Latenz +10-30ms).
        gPXFSRSem = dispatch_semaphore_create(1);
    });
}

static NSLock *PXDupOutLock(void) { // 6407 Lock fuer g_pLastOutPB (kein dispatch_sync noetig)
    static NSLock *lk = nil;
    static dispatch_once_t onceTok;
    dispatch_once(&onceTok, ^{ lk = [[NSLock alloc] init]; });
    return lk;
}

static BOOL PXIsDuplicateDecodedFrame(CVImageBufferRef buf, float meanMax, float fracMax) { // 6407
    if (!buf) return NO;
    int w = (int)CVPixelBufferGetWidth(buf), h = (int)CVPixelBufferGetHeight(buf);
    if (w < 64 || h < 48) return NO;
    OSType fmt = CVPixelBufferGetPixelFormatType(buf);
    BOOL biplanar = (CVPixelBufferGetPlaneCount(buf) >= 2);
    BOOL bgra = (fmt == kCVPixelFormatType_32BGRA || fmt == kCVPixelFormatType_32ARGB);
    if (!biplanar && !bgra) return NO;
    if (CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    const int GW = 48, GH = 27;
    uint8_t cur[48*27];
    if (biplanar) {
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 0);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
        int pw = (int)CVPixelBufferGetWidthOfPlane(buf, 0), ph = (int)CVPixelBufferGetHeightOfPlane(buf, 0);
        if (!base || stride == 0 || pw < 64 || ph < 48) { CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly); return NO; }
        for (int y = 0; y < GH; y++) { int sy = (y * ph) / GH; const uint8_t *row = base + (size_t)sy * stride; for (int x = 0; x < GW; x++) { cur[y*GW+x] = row[(x * pw) / GW]; } }
    } else {
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(buf);
        size_t stride = CVPixelBufferGetBytesPerRow(buf);
        int comp = (fmt == kCVPixelFormatType_32BGRA) ? 1 : 2;
        if (!base || stride == 0) { CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly); return NO; }
        for (int y = 0; y < GH; y++) { int sy = (y * h) / GH; const uint8_t *row = base + (size_t)sy * stride; for (int x = 0; x < GW; x++) { cur[y*GW+x] = row[((x * w) / GW) * 4 + comp]; } }
    }
    CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
    BOOL dup = NO;
    if (g_dupPrevValid && g_dupPrevW == w && g_dupPrevH == h) {
        long sum = 0; int changed = 0;
        for (int i = 0; i < GW*GH; i++) { int d = (int)cur[i] - (int)g_dupPrev[i]; if (d < 0) d = -d; sum += d; if (d > 6) changed++; }
        float mean = (float)sum / (float)(GW*GH);
        float frac = (float)changed / (float)(GW*GH);
        g_dupLastMean = mean; g_dupLastFrac = frac; // 6408
        dup = (mean <= meanMax && frac <= fracMax);
    }
    if (!dup) memcpy(g_dupPrev, cur, sizeof(cur)); // 6410: Referenz = letztes akzeptiertes Frame; sonst vergleicht jede langsame Bewegung nur gegen ihr direktes Vorframe und bleibt fuer immer "Duplikat" (Stick-Slip)
    g_dupPrevW = w; g_dupPrevH = h; g_dupPrevValid = YES;
    return dup;
}

static void outputCallback(void *decompressionOutputRefCon,
                           void *sourceFrameRefCon,
                           OSStatus status,
                           VTDecodeInfoFlags infoFlags,
                           CVImageBufferRef imageBuffer,
                           CMTime presentationTimeStamp,
                           CMTime presentationDuration) {
    (void)sourceFrameRefCon;
    (void)infoFlags;
    (void)presentationDuration;
    PyluxVideoDecoder *dec = (__bridge PyluxVideoDecoder *)decompressionOutputRefCon;
    if (status != noErr || !imageBuffer) {
#if DEBUG
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[outputCallback] VT decode status %d", (int)status);
#else
        /* kVTVideoDecoderBadDataErr (-12909): common when upstream drops/corrupts frames (FEC gaps). */
        if (status != -12909)
            os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[outputCallback] VT decode status %d", (int)status);
#endif
        return;
    }
    dec.framesDecoded++;
    PXWriteLiveSnapshot((CVPixelBufferRef)imageBuffer);
    if (!dec.loggedFirstFrame) {
        dec.loggedFirstFrame = YES;
        os_log(g_vdec_log, "[outputCallback] First decoded frame (status=%d)", (int)status);
    } else if (dec.framesDecoded % 300 == 0) {
        os_log(g_vdec_log, "[outputCallback] Decoded frame %llu", (unsigned long long)dec.framesDecoded);
    }
    if (dec.frameCallback) {
        dec.frameCallback(imageBuffer, presentationTimeStamp);
    }
    __strong AVSampleBufferDisplayLayer *layer = dec.displayLayer;
    if (!layer && dec.framesDecoded <= 3) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_DEFAULT, "[outputCallback] No displayLayer attached, frame %llu", (unsigned long long)dec.framesDecoded);
    }
    if (layer) {
        g_pAvLayer = layer; // 6409 Pacer-Ziel
        CVPixelBufferRef filtered = PXCreateFilteredBuffer((CVPixelBufferRef)imageBuffer);
        CVImageBufferRef displayBuffer = filtered ? (CVImageBufferRef)filtered : imageBuffer;
        CMVideoFormatDescriptionRef fmtDesc = NULL;
        int pxfUpscaleMode = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];

#ifdef PX_HAVE_LIBPLACEBO
        // PXPlay renderer: libplacebo -> Vulkan swapchain -> CAMetalLayer.
        // MagicSR (3/4) deliberately uses the Metal AI path below instead.
        int pxfPlacebo = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.placebo"];
        if (pxfPlacebo > 0 && PXPlaceboIsReady() && pxfUpscaleMode < 3) {
            // Hand the newest frame to the display-link pacer.
            PXPlaceboSubmitFrame((CVPixelBufferRef)imageBuffer);
            if (filtered) CVPixelBufferRelease(filtered);
            return;
        }
#endif

        // Upscaling (MetalFX / MagicSR): render on a dedicated serial queue so
        // the VideoToolbox output callback never blocks. At most two frames in
        // flight; when the GPU falls behind we drop display frames instead of
        // building latency.
        if (pxfUpscaleMode > 0) {
            PXFSRInitQueue();
            { // 6407 Duplikat-Skip: identisches Bild -> letztes Ergebnis erneut zeigen, GPU-Kette auslassen
                NSUserDefaults *udDup = [NSUserDefaults standardUserDefaults];
                BOOL dupOn = [udDup objectForKey:@"px.dupSkip"] ? [udDup boolForKey:@"px.dupSkip"] : YES;
                if (dupOn && g_pLastOutPB) {
                    float dupMean = [udDup objectForKey:@"px.dupThresh"] ? [udDup floatForKey:@"px.dupThresh"] : 1.5f;
                    float dupFrac = [udDup objectForKey:@"px.dupFrac"] ? [udDup floatForKey:@"px.dupFrac"] : 0.01f;
                    if (PXIsDuplicateDecodedFrame(imageBuffer, dupMean, dupFrac)) {
                        g_pDupSkip++;
                        CMTime ptsD = presentationTimeStamp;
                        if (!CMTIME_IS_VALID(ptsD) || !CMTIME_IS_NUMERIC(ptsD)) ptsD = CMTimeMake((int64_t)dec.framesDecoded, 90000);
                        BOOL pacerOnD = [udDup objectForKey:@"px.pacer"] ? [udDup boolForKey:@"px.pacer"] : YES; // 6409
                        BOOL hasLatestD = NO;
                        @synchronized ([NSNull null]) { hasLatestD = g_pPaceHasLatest; }
                        if (pacerOnD && hasLatestD) {
                            @synchronized ([NSNull null]) { g_pPaceLatestNum = dec.framesDecoded; g_pPaceLatestPts = ptsD; }
                            if (filtered) CVPixelBufferRelease(filtered);
                            return;
                        }
                        CVPixelBufferRef hold = NULL;
                        [PXDupOutLock() lock];
                        if (g_pLastOutPB) hold = (CVPixelBufferRef)CFRetain(g_pLastOutPB);
                        [PXDupOutLock() unlock];
                        if (hold) {
                            PXEnqueueFrame(layer, (CVImageBufferRef)hold, ptsD, dec.framesDecoded);
                            CFRelease(hold);
                            if (filtered) CVPixelBufferRelease(filtered);
                            return;
                        }
                    }
                }
            }
            if (dispatch_semaphore_wait(gPXFSRSem, DISPATCH_TIME_NOW) == 0) {
                CVPixelBufferRef input = (CVPixelBufferRef)imageBuffer;
                CFRetain(input);
                CMTime pts = presentationTimeStamp;
                if (!CMTIME_IS_VALID(pts) || !CMTIME_IS_NUMERIC(pts)) {
                    pts = CMTimeMake((int64_t)dec.framesDecoded, 90000);
                }
                __strong AVSampleBufferDisplayLayer *layerStrong = layer;
                uint64_t frameNum = dec.framesDecoded;
                dispatch_async(gPXFSRQueue, ^{
                    CVPixelBufferRef curIn = input; CMTime curPts = pts; uint64_t curNum = frameNum;
                    while (curIn) {
                        CVPixelBufferRef out = PXCreateFSRBuffer(curIn);
                        if (out) {
                            [PXDupOutLock() lock];
                            if (g_pLastOutPB) CFRelease(g_pLastOutPB);
                            g_pLastOutPB = (CVPixelBufferRef)CFRetain(out); // 6407 fuer Duplikat-Skip
                            [PXDupOutLock() unlock];
                            if (g_pMidReady && g_pMidPB && g_pPrevPtsValid) { // 6338: Mid vor dem echten Frame
                                CMTime diffT = CMTimeSubtract(curPts, g_pPrevPts);
                                CMTime midPts = CMTimeAdd(g_pPrevPts, CMTimeMultiplyByRatio(diffT, 1, 2));
                                if (CMTimeCompare(midPts, g_pPrevPts) > 0 && CMTimeCompare(midPts, curPts) < 0)
                                    PXEnqueueFrame(layerStrong, (CVImageBufferRef)g_pMidPB, midPts, curNum);
                            }
                            g_pMidReady = NO;
                            if (!g_directPresented) { // 6409 Pacer: Latest speichern statt sofort enqueuen
                                NSUserDefaults *udP2 = [NSUserDefaults standardUserDefaults];
                                BOOL pacerOn2 = [udP2 objectForKey:@"px.pacer"] ? [udP2 boolForKey:@"px.pacer"] : YES;
                                if (pacerOn2) {
                                    @synchronized ([NSNull null]) {
                                        if (g_pPaceLatestPB) CFRelease(g_pPaceLatestPB);
                                        g_pPaceLatestPB = (CVPixelBufferRef)CFRetain(out);
                                        g_pPaceLatestPts = curPts; g_pPaceLatestNum = curNum; g_pPaceHasLatest = YES;
                                    }
                                } else {
                                    PXEnqueueFrame(layerStrong, (CVImageBufferRef)out, curPts, curNum);
                                }
                            }
                            g_pPrevPts = curPts; g_pPrevPtsValid = YES; // 6338
                            CVPixelBufferRelease(out);
                        } else {
                            PXEnqueueFrame(layerStrong, (CVImageBufferRef)curIn, curPts, curNum);
                        }
                        CVPixelBufferRelease(curIn);
                        curIn = NULL;
                        // 6411 Mailbox: kam waehrend des Renderns ein neueres Frame an, sofort weiter (statt zu signalisieren und das Pending bis zum naechsten Decode liegenzulassen)
                        @synchronized ([NSNull null]) {
                            if (g_pFsrPendingPB && g_pFsrPendingNum > curNum) {
                                curIn = g_pFsrPendingPB; curPts = g_pFsrPendingPts; curNum = g_pFsrPendingNum;
                                g_pFsrPendingPB = NULL; g_pFsrPendingPts = kCMTimeInvalid; g_pFsrPendingNum = 0;
                            } else if (g_pFsrPendingPB) {
                                CFRelease(g_pFsrPendingPB); g_pFsrPendingPB = NULL; g_pFsrPendingPts = kCMTimeInvalid; g_pFsrPendingNum = 0; // nicht neuer als das gerade gerenderte -> verwerfen
                            }
                        }
                    }
                    dispatch_semaphore_signal(gPXFSRSem);
                });
            } else {
                // 6411 Mailbox: Renderer beschaeftigt -> frisches Frame als Pending behalten (ersetzt aelteres Pending, statt frisches zu werfen und Altes zu rendern)
                CVPixelBufferRef inPB = (CVPixelBufferRef)imageBuffer; CFRetain(inPB);
                CMTime pPts = presentationTimeStamp;
                if (!CMTIME_IS_VALID(pPts) || !CMTIME_IS_NUMERIC(pPts)) pPts = CMTimeMake((int64_t)dec.framesDecoded, 90000);
                @synchronized ([NSNull null]) {
                    if (g_pFsrPendingPB) { CFRelease(g_pFsrPendingPB); g_pFsrDrop++; }
                    g_pFsrPendingPB = inPB; g_pFsrPendingPts = pPts; g_pFsrPendingNum = dec.framesDecoded;
                }
            }
            if (filtered) CVPixelBufferRelease(filtered);
            return;
        }

        OSStatus err = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, &fmtDesc);
        if (err == noErr && fmtDesc) {
            CMSampleBufferRef sbuf = NULL;
            // Order: duration, presentationTimeStamp, decodeTimeStamp (not PTS first).
            CMTime pts = presentationTimeStamp;
            if (!CMTIME_IS_VALID(pts) || !CMTIME_IS_NUMERIC(pts)) {
                pts = CMTimeMake((int64_t)dec.framesDecoded, 90000);
            }
            CMSampleTimingInfo timing = {
                .duration = kCMTimeInvalid,
                .presentationTimeStamp = pts,
                .decodeTimeStamp = kCMTimeInvalid
            };
            err = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, true, NULL, NULL, fmtDesc, &timing, &sbuf);
            CFRelease(fmtDesc);
            if (err == noErr && sbuf) {
                CMSetAttachment(sbuf, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue, kCMAttachmentMode_ShouldNotPropagate);
                __strong AVSampleBufferDisplayLayer *layerStrong = layer;
                uint64_t frameNum = dec.framesDecoded;
                dispatch_async(dispatch_get_main_queue(), ^{
                    CGRect b = layerStrong.bounds;
                    if (frameNum <= 2) {
                        os_log(g_vdec_log, "[outputCallback] enqueue frame %llu bounds=%.0fx%.0f", (unsigned long long)frameNum, b.size.width, b.size.height);
                    }
                    [layerStrong enqueueSampleBuffer:sbuf];
                    CFRelease(sbuf);
                });
            }
        }
        if (filtered) CVPixelBufferRelease(filtered);
    }
}

@implementation PyluxVideoDecoder

+ (void)initialize {
    if (self == [PyluxVideoDecoder class]) {
        g_vdec_log = os_log_create("com.pylux.stream", "VideoDecoder");
#ifdef PX_HAVE_LIBPLACEBO
        struct pl_log_params lp = {0};
        lp.log_level = PL_LOG_WARN;
        pl_log pllog = pl_log_create(PL_API_VER, &lp);
        os_log(g_vdec_log, "[Placebo] libplacebo linked, api=%d log=%{public}p", PL_API_VER, pllog);
#ifdef PX_HAVE_MOLTENVK
        VkApplicationInfo app = {0};
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "PlayNation";
        app.apiVersion = VK_API_VERSION_1_2;
        VkInstanceCreateInfo ici = {0};
        ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ici.pApplicationInfo = &app;
        VkInstance inst = VK_NULL_HANDLE;
        VkResult vr = vkCreateInstance(&ici, NULL, &inst);
        os_log(g_vdec_log, "[Placebo] MoltenVK vkCreateInstance=%d instance=%{public}p", (int)vr, inst);
        if (vr == VK_SUCCESS)
            vkDestroyInstance(inst, NULL);
#ifdef PX_HAVE_LIBPLACEBO
        if (pllog) {
            struct pl_vulkan_params vp = pl_vulkan_default_params;
            vp.get_proc_addr = vkGetInstanceProcAddr;
            vp.allow_software = false;
            pl_vulkan pvk = pl_vulkan_create(pllog, &vp);
            os_log(g_vdec_log, "[Placebo] pl_vulkan_create=%{public}p gpu=%{public}p",
                   pvk, pvk ? pvk->gpu : NULL);
            if (pvk)
                pl_vulkan_destroy(&pvk);
        }
#endif
#endif
        if (pllog)
            pl_log_destroy(&pllog);
#endif
    }
}

- (instancetype)initWithWidth:(int32_t)width height:(int32_t)height codec:(PyluxVideoCodec)codec {
    self = [super init];
    if (self) {
        _width = width;
        _height = height;
        _codec = codec;
        _presentationTimeStamp = 0;
        _framesDecoded = 0;
        _loggedFirstFrame = NO;
        os_log(g_vdec_log, "[init] VideoDecoder %dx%d codec=%{public}@", width, height, codec == PyluxVideoCodecH265 ? @"HEVC" : @"H264");
    }
    return self;
}

- (void)dealloc {
    [self reset];
}

static BOOL findNextNAL(const uint8_t *data, size_t size, size_t *startOut, size_t *lenOut) {
    // A NAL begins after a 3-byte (00 00 01) or 4-byte (00 00 00 01) start code
    // and ends at the next start code OF EITHER STYLE (or the buffer end).
    // Streams freely mix styles within one access unit — PSNOW PS3 frames carry
    // slice 1 behind a 4-byte code and slice 2 behind a 3-byte code. Scanning
    // only for the same style (as this function once did) merges the slices into
    // one corrupt "NAL" with an embedded start code, which hardware VideoToolbox
    // rejects (-12909) for every frame.
    size_t i = 0;
    while (i + 3 <= size) {
        size_t nalStart;
        if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1)
            nalStart = i + 3;
        else if (i + 4 <= size && data[i] == 0 && data[i+1] == 0 && data[i+2] == 0 && data[i+3] == 1)
            nalStart = i + 4;
        else {
            i++;
            continue;
        }
        if (nalStart >= size) return NO;
        size_t j = nalStart;
        while (j + 3 <= size) {
            if (data[j] == 0 && data[j+1] == 0
                && (data[j+2] == 1 || (j + 4 <= size && data[j+2] == 0 && data[j+3] == 1)))
                break;
            j++;
        }
        size_t nalEnd = (j + 3 <= size) ? j : size;
        if (nalEnd == nalStart) {
            // Adjacent start codes (zero-length NAL, only in malformed streams):
            // skip past it and keep scanning instead of dropping the rest of the
            // buffer's NALs.
            i = nalStart;
            continue;
        }
        *startOut = nalStart;
        *lenOut = nalEnd - nalStart;
        return YES;
    }
    return NO;
}

static uint8_t h264NALType(const uint8_t *nal, size_t len) {
    if (len < 1) return 0;
    return nal[0] & 0x1f;
}

static uint8_t h265NALType(const uint8_t *nal, size_t len) {
    if (len < 2) return 0;
    return (nal[0] >> 1) & 0x3f;
}

- (BOOL)updateFormatFromAnnexB:(const uint8_t *)buf size:(size_t)bufSize {
    const uint8_t *params[3] = { NULL, NULL, NULL }; // H265: VPS/SPS/PPS, H264: SPS/PPS
    size_t paramSizes[3] = { 0, 0, 0 };
    size_t paramCount = 0;
    BOOL isH265 = (self.codec == PyluxVideoCodecH265);
    size_t off = 0;
    size_t start, len;
    while (findNextNAL(buf + off, bufSize - off, &start, &len)) {
        const uint8_t *nal = buf + off + start;
        uint8_t type = isH265 ? h265NALType(nal, len) : h264NALType(nal, len);
        if (isH265) {
            if (type == 32) { params[0] = nal; paramSizes[0] = len; } // VPS
            else if (type == 33) { params[1] = nal; paramSizes[1] = len; } // SPS
            else if (type == 34) { params[2] = nal; paramSizes[2] = len; } // PPS
            if (params[1] && params[2]) {
                // Prefer VPS+SPS+PPS when available, but still accept SPS+PPS only.
                paramCount = params[0] ? 3 : 2;
                break;
            }
        } else {
            if (type == 7) { params[0] = nal; paramSizes[0] = len; } // SPS
            else if (type == 8 && params[0]) { params[1] = nal; paramSizes[1] = len; paramCount = 2; break; } // PPS
        }
        off += start + len;
    }
    if (paramCount < 2 && !isH265) {
        if (params[0]) { paramCount = 1; params[1] = NULL; paramSizes[1] = 0; }
    }
    if (paramCount < 1) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[updateFormatFromAnnexB] No param sets found");
        return NO;
    }
    CMVideoFormatDescriptionRef newFmt = NULL;
    if (isH265) {
        if (paramCount < 2) return NO;
        const uint8_t *paramSetPointers[3] = { 0 };
        size_t paramSetSizes[3] = { 0 };
        if (paramCount == 3) {
            // VPS + SPS + PPS
            paramSetPointers[0] = params[0];
            paramSetPointers[1] = params[1];
            paramSetPointers[2] = params[2];
            paramSetSizes[0] = paramSizes[0];
            paramSetSizes[1] = paramSizes[1];
            paramSetSizes[2] = paramSizes[2];
        } else {
            // SPS + PPS fallback
            paramSetPointers[0] = params[1];
            paramSetPointers[1] = params[2];
            paramSetSizes[0] = paramSizes[1];
            paramSetSizes[1] = paramSizes[2];
        }
        OSStatus err = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, paramCount, paramSetPointers, paramSetSizes, 4, NULL, &newFmt);
        if (err != noErr) return NO;
    } else {
        OSStatus err = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, paramCount, params, paramSizes, 4, &newFmt);
        if (err != noErr) return NO;
    }
    if (self.formatDesc) CFRelease(self.formatDesc);
    self.formatDesc = newFmt;
    os_log(g_vdec_log, "[updateFormatFromAnnexB] Format created paramCount=%zu %{public}s", (size_t)paramCount, isH265 ? "HEVC" : "H264");
    [self createSession];
    PXStartLiveParamTimer();
    return YES;
}

- (void)createSession {
    if (self.session) {
        os_log(g_vdec_log, "[createSession] invalidating previous session");
        VTDecompressionSessionInvalidate(self.session);
        CFRelease(self.session);
        self.session = NULL;
    }
    self.presentationTimeStamp = 0;
    if (!self.formatDesc) return;
    os_log(g_vdec_log, "[createSession] VTDecompressionSessionCreate");
    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    VTDecompressionOutputCallbackRecord cb = { outputCallback, (__bridge void *)self };
    OSStatus err = VTDecompressionSessionCreate(kCFAllocatorDefault, self.formatDesc, NULL, (__bridge CFDictionaryRef)attrs, &cb, &_session);
    os_log(g_vdec_log, "[createSession] err=%d session=%p", (int)err, (void *)self.session);
    if (err != noErr) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);
    }
}

- (void)setDisplayLayer:(AVSampleBufferDisplayLayer *)layer {
    _displayLayer = layer;
    if (layer) {
        CGRect b = layer.bounds;
        os_log(g_vdec_log, "[setDisplayLayer] bounds=%.0fx%.0f superlayer=%d", b.size.width, b.size.height, layer.superlayer ? 1 : 0);
    } else {
        os_log(g_vdec_log, "[setDisplayLayer] cleared");
    }
}

- (void)reset {
    if (self.session) {
        VTDecompressionSessionInvalidate(self.session);
        CFRelease(self.session);
        _session = NULL;
    }
    if (self.formatDesc) {
        CFRelease(self.formatDesc);
        _formatDesc = NULL;
    }
}

- (BOOL)feedSample:(const uint8_t *)buf size:(size_t)bufSize framesLost:(int32_t)framesLost frameRecovered:(BOOL)frameRecovered {
    static uint64_t s_callbackCount = 0;
    s_callbackCount++;
    if (s_callbackCount <= 3 || (s_callbackCount % 300 == 0)) {
        os_log(g_vdec_log, "[feedSample] #%llu size=%zu lost=%d recovered=%{public}s", (unsigned long long)s_callbackCount, bufSize, (int)framesLost, frameRecovered ? "Y" : "N");
    }
    if (!buf || bufSize == 0) return YES;
    BOOL isH265 = (self.codec == PyluxVideoCodecH265);
    size_t off = 0;
    size_t start, len;
    BOOL hasSlice = NO;
    BOOL needsFormatUpdate = NO;  // Track if we have param NALs; update format once per buffer
    while (findNextNAL(buf + off, bufSize - off, &start, &len)) {
        const uint8_t *nal = buf + off + start;
        uint8_t type = isH265 ? h265NALType(nal, len) : h264NALType(nal, len);
        if (isH265) {
            if (type == 32 || type == 33 || type == 34) {
                needsFormatUpdate = YES;
            } else if (type <= 31) {
                hasSlice = YES;
            }
        } else {
            if (type == 7 || type == 8) {
                needsFormatUpdate = YES;
            } else if (type == 5 || type == 1) hasSlice = YES;
        }
        off += start + len;
    }
    if (needsFormatUpdate && [self updateFormatFromAnnexB:buf size:bufSize]) {
        os_log(g_vdec_log, "[feedSample] format updated from param NALs");
    }
    // Header-only buffers (SPS/PPS or VPS/SPS/PPS): always acknowledge without decoding.
    if (!hasSlice) {
        if (s_callbackCount <= 5) os_log(g_vdec_log, "[feedSample] header-only size=%zu, ack", bufSize);
        return YES;
    }
    if (!self.formatDesc && ![self updateFormatFromAnnexB:buf size:bufSize]) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                         "[feedSample] No format description (codec=%{public}s, buf=%zu, lost=%d, recovered=%{public}s)",
                         isH265 ? "H265" : "H264",
                         bufSize,
                         (int)framesLost,
                         frameRecovered ? "true" : "false");
        return NO;
    }
    if (!self.session) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[feedSample] Decoder session not available");
        return NO;
    }
    NSMutableData *avcc = [NSMutableData dataWithCapacity:bufSize + 256];
    off = 0;
    while (findNextNAL(buf + off, bufSize - off, &start, &len)) {
        const uint8_t *nal = buf + off + start;
        uint32_t lenBe = CFSwapInt32HostToBig((uint32_t)len);
        [avcc appendBytes:&lenBe length:4];
        [avcc appendBytes:nal length:len];
        off += start + len;
    }
    if (avcc.length < 5) return YES;
    void *avccCopy = CFAllocatorAllocate(kCFAllocatorDefault, avcc.length, 0);
    if (!avccCopy) return YES;
    memcpy(avccCopy, avcc.bytes, avcc.length);
    CMBlockBufferRef blockBuf = NULL;
    OSStatus err = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, avccCopy, avcc.length, kCFAllocatorDefault, NULL, 0, avcc.length, kCMBlockBufferAssureMemoryNowFlag, &blockBuf);
    if (err != noErr || !blockBuf) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[feedSample] CMBlockBufferCreateWithMemoryBlock failed: %d", (int)err);
        CFAllocatorDeallocate(kCFAllocatorDefault, avccCopy);
        return NO;
    }
    CMSampleBufferRef sampleBuf = NULL;
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMTimeMake(self.presentationTimeStamp, 90000),
        .decodeTimeStamp = kCMTimeInvalid
    };
    err = CMSampleBufferCreate(kCFAllocatorDefault, blockBuf, TRUE, NULL, NULL, self.formatDesc, 1, 1, &timing, 0, NULL, &sampleBuf);
    CFRelease(blockBuf);
    if (err != noErr || !sampleBuf) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[feedSample] CMSampleBufferCreate failed: %d", (int)err);
        return NO;
    }
    self.presentationTimeStamp++;
    VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
    // 6208: pass NULL as sourceFrameRefCon. Handing the sample buffer itself
    // made VideoToolbox keep one reference per frame alive; at a 25 Mbit
    // stream that leaked ~3 MB/s (the compressed data), until iOS killed the
    // app after a few minutes. The output callback never used the refcon.
    err = VTDecompressionSessionDecodeFrame(self.session, sampleBuf, flags, NULL, NULL);
    CFRelease(sampleBuf);
    if (err != noErr) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[feedSample] VTDecompressionSessionDecodeFrame err=%d buf=%zu lost=%d", (int)err, bufSize, (int)framesLost);
        return NO;
    }
    if (s_callbackCount <= 5 || (self.presentationTimeStamp > 0 && self.presentationTimeStamp % 300 == 1)) {
        os_log(g_vdec_log, "[feedSample] queued frame pts=%llu", (unsigned long long)self.presentationTimeStamp);
    }
    return YES;
}

@end

bool PyluxVideoDecoderVideoSampleCallback(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user) {
    if (!user) return true;
    PyluxVideoDecoder *dec = (__bridge PyluxVideoDecoder *)user;
    // 6209: this callback runs on chiaki's receive thread, which has no
    // autorelease pool. Every frame builds an NSMutableData with the compressed
    // payload (~bitrate/60), and those objects were only freed when the thread
    // died - measured +1.5 MB/s after the refcon fix. One pool per frame keeps
    // it flat.
    @autoreleasepool {
        return [dec feedSample:buf size:buf_size framesLost:frames_lost frameRecovered:frame_recovered];
    }
}

