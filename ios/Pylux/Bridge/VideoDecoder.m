// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// VideoToolbox-based H.264/HEVC decoder

#import "VideoDecoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <os/log.h>
#include <math.h>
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
        if ([k isEqualToString:@"magicDenoise"] || [k isEqualToString:@"px.magicDenoise"]) {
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
        NSString *docs0 = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs0.length) {
            NSString *flag = [docs0 stringByAppendingPathComponent:@"shotflag"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:flag]) {
                [[NSFileManager defaultManager] removeItemAtPath:flag error:nil];
                g_pWantShot = YES;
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
                                        : 0.010) };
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

        CIFilter *colors = [CIFilter filterWithName:@"CIColorControls"];
        [colors setValue:@(1.0 + texture * 0.08) forKey:@"inputContrast"];
        [colors setValue:@(1.0 + texture * 0.04) forKey:@"inputSaturation"];
        [colors setValue:image forKey:kCIInputImageKey];
        if (colors.outputImage) image = colors.outputImage;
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
    CIImage *img = [CIImage imageWithCVPixelBuffer:src];
    if (!img) return;
    CGFloat sw = img.extent.size.width, sh = img.extent.size.height;
    if (sw < 2 || sh < 2) return;
    CGFloat tw = 480.0, th = 480.0 * sh / sw;
    CIImage *small = [img imageByApplyingTransform:CGAffineTransformMakeScale(tw / sw, th / sh)];
    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:small fromRect:CGRectMake(0, 0, tw, th)];
    if (!cg) return;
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
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = (float2(gid) + 0.5) / float2(size);\n"
     "    float y = texY.sample(s, uv).r;\n"
     "    float2 c = texC.sample(s, uv).rg;\n"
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
     "    outTex.write(float4(saturate(rgb), 1.0), gid);\n"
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
     "    float n = (px_hash(ip) - 0.5) / 255.0;\n"
     "    dst.write(float4(saturate(c.rgb + n), 1.0), ip);\n"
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
     "    float dtr = px_hash(ip) - 0.5;\n"
     "    float y10 = clamp(64.0 + 876.0 * y + dtr, 64.0, 940.0);\n"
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
     "        float c10b = clamp(512.0 + 896.0 * cb + dtr * 0.5, 64.0, 960.0);\n"
     "        float c10r = clamp(512.0 + 896.0 * cr + dtr * 0.5, 64.0, 960.0);\n"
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
     "}\n";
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
    id<MTLComputePipelineState> _yuvPipe;
    id<MTLComputePipelineState> _bgraPipe;
    id<MTLComputePipelineState> _p010Pipe;
    id<MTLComputePipelineState> _rcasPipe;
    id<MTLComputePipelineState> _dnPipe;
    id<MTLFXSpatialScaler> _scaler;
    CVMetalTextureCacheRef _texCache;
    id<MTLTexture> _texYUV;
    id<MTLTexture> _texEasu;
    id<MTLTexture> _texRcas;
    id<MTLTexture> _texFinal;
    id<MTLTexture> _texDn;
    id<MTLTexture> _texDn2;
    // 6241: Entkoernung auf der fertigen Zielgroesse (nach der Skalierung)
    id<MTLTexture> _texDnOut;
    id<MTLTexture> _texDnOut2;
    int _dnOutW, _dnOutH;
    id<MTLTexture> _texMagView;
    int _magViewW;
    int _magViewH;
    MTLPixelFormat _intermediateFormat;
    BOOL _srcTenBit;
    int _texW, _texH, _outW, _outH;
    CVPixelBufferPoolRef _pool;
    int _poolW, _poolH;
    OSType _poolFmt;
    BOOL _ready;
    BOOL _loggedError;
#ifdef PX_HAVE_MAGICSR
    void *_magicHandle;
    int _magicSrcW, _magicSrcH, _magicOutW, _magicOutH;
    int _magicMode;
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
    _dnPipe = [self pipeline:lib name:@"px_denoise"];
    if (!_yuvPipe || !_bgraPipe || !_p010Pipe || !_rcasPipe || !_dnPipe) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[Upscale] Pipeline creation failed");
        return self;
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
    _texRcas = nil;
    _texFinal = nil;
    _scaler = nil;
    _texW = _texH = _outW = _outH = 0;
#ifdef PX_HAVE_MAGICSR
    if (_magicHandle) {
        mc_nscaler_disable(_magicHandle);
        _magicHandle = NULL;
    }
    _magicSrcW = _magicSrcH = _magicOutW = _magicOutH = 0;
    _magicMode = 0;
#endif
}

#ifdef PX_HAVE_MAGICSR
// MagicSR (MagicCode) spatial AI upscaling: the PXPlay custom-shader slot
// cannot express a neural model, so this is the optional experimental
// Metal upscaler. The caller owns the RGBA8 textures; the model file is
// loaded from the app bundle.
- (BOOL)ensureMagicSR:(int)sw srcH:(int)sh outW:(int)ow outH:(int)oh mode:(int)mode {
    if (_magicHandle && _magicSrcW == sw && _magicSrcH == sh &&
        _magicOutW == ow && _magicOutH == oh && _magicMode == mode) {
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
    ctrl.alg_mode = (mode == 4) ? SR_BALANCED_MODE_FOR_IMAGE : SR_SPEED_MODE_FOR_IMAGE;
    ctrl.backend = MAGIC_BACKEND_METAL;
    ctrl.log_level = MAGIC_LOG_ERROR;
    ctrl.spatial_sharpen_level = 0;
    ctrl.gpu_context.device = (__bridge void *)_device;
    ctrl.width = (unsigned)sw;
    ctrl.height = (unsigned)sh;
    int rc = mc_nscaler_control(&_magicHandle, MC_NSCALER_CMD_SET_PARAM, &ctrl, NULL);
    if (rc != 0 || !_magicHandle) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                         "[Upscale] MagicSR init failed rc=%d (%s)", rc, mc_nscaler_version());
        _magicHandle = NULL;
        return NO;
    }
    _magicSrcW = sw; _magicSrcH = sh;
    _magicOutW = ow; _magicOutH = oh;
    _magicMode = mode;
    os_log(g_vdec_log, "[Upscale] MagicSR ready %dx%d -> %dx%d (%s)",
           sw, sh, ow, oh, (mode == 4) ? "balanced" : "speed");
    return YES;
}
#endif

- (void)ensureTexturesSrcW:(int)sw srcH:(int)sh outW:(int)ow outH:(int)oh tenBit:(BOOL)tenBit {
    int superRes = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];
    BOOL magic = (superRes == 3 || superRes == 4);
    if (magic) tenBit = NO; // MagicSR image path is RGBA8/LDR
    MTLPixelFormat want = magic ? MTLPixelFormatRGBA8Unorm
                                : (tenBit ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm);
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
            desc.colorProcessingMode = hdrFmt ? MTLFXSpatialScalerColorProcessingModeLinear
                                             : MTLFXSpatialScalerColorProcessingModePerceptual;
            _scaler = [desc newSpatialScalerWithDevice:_device];
            if (!_scaler && _intermediateFormat == MTLPixelFormatBGR10A2Unorm) {
                // Some iPadOS builds reject 10-bit MetalFX; fall back to 8-bit
                // instead of losing the upscaler entirely.
                os_log(g_vdec_log, "[Upscale] BGR10A2 MetalFX unsupported, falling back to BGRA8");
                _intermediateFormat = MTLPixelFormatBGRA8Unorm;
                [self resetTextures];
                [self ensureTexturesSrcW:sw srcH:sh outW:ow outH:oh tenBit:tenBit];
            }
        }
    }
}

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

- (void)dispatch:(id<MTLComputeCommandEncoder>)enc pipe:(id<MTLComputePipelineState>)pipe w:(int)w h:(int)h {
    [enc setComputePipelineState:pipe];
    NSUInteger tw = pipe.threadExecutionWidth;
    NSUInteger th = MAX(1, MIN(pipe.maxTotalThreadsPerThreadgroup / tw, 8));
    [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

- (CVPixelBufferRef)render:(CVPixelBufferRef)src width:(int)outW height:(int)outH sharpness:(float)sharp {
    if (!_ready || !src || outW <= 0 || outH <= 0) return NULL;
    if (CVPixelBufferGetPlaneCount(src) < 2) return NULL;
    @synchronized (self) {
        int sw = (int)CVPixelBufferGetWidth(src);
        int sh = (int)CVPixelBufferGetHeight(src);
        if (sw <= 0 || sh <= 0) return NULL;
        int superRes = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"px.superRes"];
        BOOL magic = (superRes == 3 || superRes == 4);
        OSType fmt = CVPixelBufferGetPixelFormatType(src);
        BOOL tenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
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
        [enc setBytes:&srcSize length:sizeof(srcSize) atIndex:0];
        [enc setBytes:&ten length:sizeof(ten) atIndex:1];
        [enc setBytes:&use2020 length:sizeof(use2020) atIndex:2];
        [self dispatch:enc pipe:_yuvPipe w:sw h:sh];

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
            if (![self ensureMagicSR:sw srcH:sh outW:outW outH:outH mode:superRes]) {
                if (oyRef) CFRelease(oyRef);
                if (ocRef) CFRelease(ocRef);
                CFRelease(yRef); CFRelease(cRef);
                CVPixelBufferRelease(out);
                return NULL;
            }
            mc_nscaler_input_frame_t inFrame;
            mc_nscaler_output_frame_t outFrame;
            memset(&inFrame, 0, sizeof(inFrame));
            memset(&outFrame, 0, sizeof(outFrame));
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
            // 2b. MetalFX spatial upscale (PXPlay's Apple renderer path: 1.5x / 2.0x).
            _scaler.colorTexture = srcTex;
            _scaler.outputTexture = _texRcas;
            [_scaler encodeToCommandBuffer:cb];
        }

        // 3. FSR1 RCAS sharpening (PXPlay default fsrSharpening 0.2 -> exp2(-0.2))
        uint32_t outSize[2] = { (uint32_t)outW, (uint32_t)outH };
        // 6227: Staerke aus px.fsr1Sharpness (0..1, kleiner = schaerfer).
        float rcasPref = 0.2f;
        NSNumber *rcasNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"px.fsr1Sharpness"];
        if (rcasNum) rcasPref = [rcasNum floatValue];
        // 6236: Bereich nach oben geoeffnet (negativ = staerker als RCAS-Maximum)
        if (rcasPref < -0.6f) rcasPref = -0.6f;
        if (rcasPref > 1.0f) rcasPref = 1.0f;
        float rcasSharp = exp2f(-rcasPref);
        enc = [cb computeCommandEncoder];
        [enc setTexture:_texRcas atIndex:0];
        [enc setTexture:_texFinal atIndex:1];
        [enc setBytes:&rcasSharp length:sizeof(rcasSharp) atIndex:0];
        [enc setBytes:&outSize length:sizeof(outSize) atIndex:1];
        [self dispatch:enc pipe:_rcasPipe w:outW h:outH];
        [enc endEncoding];

        // 6230: wenn die Zielgroesse kleiner ist, selbst mit Lanczos verkleinern
        id<MTLTexture> storeTex = _texFinal;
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
                [ls encodeToCommandBuffer:cb sourceTexture:_texFinal destinationTexture:_texMagView];
                storeTex = _texMagView;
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
        if (dnOut > 0.005f && _dnPipe && _intermediateFormat == MTLPixelFormatRGBA8Unorm) {
            if (!_texDnOut || _dnOutW != storeW || _dnOutH != storeH) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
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

        // 4. Store
        uint32_t storeSize[2] = { (uint32_t)storeW, (uint32_t)storeH };
        enc = [cb computeCommandEncoder];
        if (tenBit) {
            [enc setTexture:storeTex atIndex:0];
            [enc setTexture:oyTex atIndex:1];
            [enc setTexture:ocTex atIndex:2];
            [enc setBytes:&storeSize length:sizeof(storeSize) atIndex:0];
            [self dispatch:enc pipe:_p010Pipe w:storeW h:storeH];
        } else {
            [enc setTexture:storeTex atIndex:0];
            [enc setTexture:oyTex atIndex:1];
            [enc setBytes:&storeSize length:sizeof(storeSize) atIndex:0];
            [self dispatch:enc pipe:_bgraPipe w:storeW h:storeH];
        }
        [enc endEncoding];

        // 6234: optionaler Bilddump direkt aus der fertigen Textur
        id<MTLBuffer> shotBuf = nil;
        size_t shotPitch = 0;
        if (g_pWantShot) {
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

        [cb commit];
        [cb waitUntilCompleted];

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
static __weak CAMetalLayer *g_pLayerRef;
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
static NSInteger g_pLastToneMode = -1;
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
    "#define PR_SAT 1.04\n"
    "#define PR_CON 1.06\n"
    "#define PR_GRAIN 0.015\n"
    "#define PR_GAMMA 0.90\n"
    "#define PR_TEMP 0.0\n"
    "#define PR_LIFT 0.0\n"
    "#define PR_TEAL 0.0\n"
    "#define PR_LUT 0\n"
    "#define PRLUT_N 2.0\n"
    "#if PR_LUT\n"
    "vec3 prLut(vec3 c) {\n"
    "    float n = PRLUT_N;\n"
    "    c = clamp(c, 0.0, 1.0);\n"
    "    float z = c.b * (n - 1.0);\n"
    "    float z0 = floor(z);\n"
    "    float z1 = min(z0 + 1.0, n - 1.0);\n"
    "    float tz = z - z0;\n"
    "    float gy = c.g * (n - 1.0);\n"
    "    float x = (c.r * (n - 1.0) + 0.5) / n;\n"
    "    vec2 uv0 = vec2(x, (z0 * n + gy + 0.5) / (n * n));\n"
    "    vec2 uv1 = vec2(x, (z1 * n + gy + 0.5) / (n * n));\n"
    "    vec3 a = PRLUT_tex(uv0).rgb;\n"
    "    vec3 b = PRLUT_tex(uv1).rgb;\n"
    "    return mix(a, b, tz);\n"
    "}\n"
    "#endif\n"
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
    "    col.r *= 1.0 + PR_TEMP * 0.12;\n"
    "    col.b *= 1.0 - PR_TEMP * 0.12;\n"
    "    float l = dot(col, vec3(0.2126, 0.7152, 0.0722));\n"
    "    col = mix(vec3(l), col, PR_SAT);\n"
    "    col = clamp((col - 0.5) * PR_CON + 0.5, 0.0, 1.0);\n"
    "    col = pow(max(col, vec3(0.0)), vec3(PR_GAMMA));\n"
    "#if PR_LUT\n"
    "    col = prLut(col);\n"
    "#endif\n"
    "    float lum = dot(col, vec3(0.2126, 0.7152, 0.0722));\n"
    "    col += (vec3(-0.020, 0.006, 0.030) * (1.0 - lum)\n"
    "          + vec3( 0.030, 0.012, -0.020) * lum) * PR_TEAL;\n"
    "    vec3 sh = 1.0 - col;\n"
    "    col += PR_LIFT * sh * sh * sh * sh;\n"
    "    float g = fract(sin(dot(HOOKED_pos * 1000.0, vec2(12.9898, 78.233))) * 43758.5453);\n"
    "    col += (g - 0.5) * PR_GRAIN;\n"
    "    return vec4(clamp(col, 0.0, 1.0), c.a);\n"
    "}\n";
static BOOL g_pLastPhotoreal = YES;
static float g_pLastPrCAS = -1.0f, g_pLastPrGrain = -1.0f, g_pLastPrSat = -1.0f, g_pLastPrCon = -1.0f, g_pLastPrGamma = -1.0f;
static float g_pLastPrTemp = -99.0f, g_pLastPrLift = -99.0f, g_pLastPrTeal = -99.0f;
static float g_pLastPrDetail = -99.0f, g_pLastPrDeband = -99.0f;
static struct pl_deband_params g_pDebandParams;
static BOOL g_pLastLutOn = YES;
static NSUInteger g_pLastLutHash = 0;
static BOOL g_pLastMetalFX = NO;
static NSString *g_pLutBlock;
static NSUInteger g_pLutHash;
static int g_pLutN;
static BOOL g_pLutValid;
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
static const struct pl_hook *g_pHdrLightHook;
static float g_pLastHdrLight = -1.0f;
static float g_pLastHdrGamePeak = -1.0f;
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
static int g_pLastSigmoidStage = -1;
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
    if (g_pHdrLightHook) { pl_mpv_user_shader_destroy(&g_pHdrLightHook); g_pHdrLightHook = NULL; }
    if (g_pFineHook) { pl_mpv_user_shader_destroy(&g_pFineHook); g_pFineHook = NULL; }
    g_pLastFine = -1.0f;
    g_pLastHdrLight = -1.0f;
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
    g_pLastToneMode = -1;
    g_pLastPreset = -1;
    g_pLastHdrPeak = -1.0f;
    g_pLastCustomHash = 0;
    g_pLastDeband = NO;
    g_pLastAA = YES;
    g_pLastPhotoreal = YES;
    g_pLastPrCAS = -1.0f;
    g_pLastPrGrain = -1.0f;
    g_pLastPrSat = -1.0f;
    g_pLastPrCon = -1.0f;
    g_pLastPrGamma = -1.0f;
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
static void PXLoadLut(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *path = docs.length ? [docs stringByAppendingPathComponent:@"look.cube"] : nil;
    NSDictionary *attrs = path ? [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] : nil;
    NSUInteger sig = attrs ? (NSUInteger)([[attrs objectForKey:NSFileSize] unsignedLongLongValue]
                        ^ (NSUInteger)[[attrs objectForKey:NSFileModificationDate] timeIntervalSince1970]) : 0;
    if (sig == g_pLutHash) return;
    g_pLutHash = sig;
    g_pLutBlock = nil;
    g_pLutValid = NO;
    if (!sig) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length) return;
    int n = 0, got = 0;
    NSMutableString *hex = [NSMutableString string];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!line.length || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"LUT_3D_SIZE"]) {
            n = [[line substringFromIndex:12] intValue];
            continue;
        }
        if ([line hasPrefix:@"LUT_1D_SIZE"] || [line hasPrefix:@"DOMAIN_MIN"] ||
            [line hasPrefix:@"DOMAIN_MAX"] || [line hasPrefix:@"TITLE"]) continue;
        if (n < 1) continue;
        float r = 0, g = 0, b = 0;
        if (sscanf(line.UTF8String, "%f %f %f", &r, &g, &b) != 3) continue;
        int ri = (int)lrintf(fminf(fmaxf(r, 0.0f), 1.0f) * 255.0f);
        int gi = (int)lrintf(fminf(fmaxf(g, 0.0f), 1.0f) * 255.0f);
        int bi = (int)lrintf(fminf(fmaxf(b, 0.0f), 1.0f) * 255.0f);
        [hex appendFormat:@"%02x%02x%02xff", ri, gi, bi];
        if (++got >= n * n * n) break;
    }
    if (n < 2 || n > 64 || got < n * n * n) return;
    g_pLutN = n;
    // 2D atlas: width n (red), height n*n (green row + blue slice), so the
    // linear texel order matches the .cube order (red fastest, then green,
    // then blue). prLut() samples it trilinearly with two fetches.
    g_pLutBlock = [NSString stringWithFormat:
        @"//!TEXTURE PRLUT\n//!SIZE %d %d\n//!FORMAT rgba8\n//!FILTER LINEAR\n//!BORDER CLAMP\n%@\n//!BIND PRLUT\n",
        n, n * n, hex];
    g_pLutValid = YES;
}


// 6211: two independent, opt-in image stages. Each has its own function, its
// own toggle and its own parameters, so one can be enabled without touching the
// other. Both default to OFF, which keeps the accepted 6209 picture identical.
static struct pl_deband_params g_pDebandStage;
static struct pl_sigmoid_params g_pSigmoidStage;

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

static void PXConfigureSigmoidStage(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud integerForKey:@"px.sigmoidStage"] == 0) {
        g_pRenderParams.sigmoid_params = NULL;
        return;
    }
    float slope = [ud objectForKey:@"px.sigmoidSlope"] ? [ud floatForKey:@"px.sigmoidSlope"] : 6.5f;
    if (slope < 1.0f) slope = 1.0f;
    if (slope > 20.0f) slope = 20.0f;
    g_pSigmoidStage = pl_sigmoid_default_params;
    g_pSigmoidStage.slope = slope;
    g_pRenderParams.sigmoid_params = &g_pSigmoidStage;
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
    NSInteger toneMode = [ud objectForKey:@"px.toneMode"] ? [ud integerForKey:@"px.toneMode"] : 1;
    BOOL debandOn = [ud objectForKey:@"px.deband"] ? [ud boolForKey:@"px.deband"] : YES;
    float debandStrength = [ud objectForKey:@"px.debandStrength"] ? [ud floatForKey:@"px.debandStrength"] : 3.0f;
    if (debandStrength < 0.5f) debandStrength = 0.5f;
    if (debandStrength > 12.0f) debandStrength = 12.0f;
    BOOL aaOn = [ud objectForKey:@"px.antiAliasing"] ? [ud boolForKey:@"px.antiAliasing"] : YES;
    BOOL photorealOn = [ud objectForKey:@"px.photoreal"] ? [ud boolForKey:@"px.photoreal"] : YES;
    float prCAS = [ud objectForKey:@"px.prCAS"] ? [ud floatForKey:@"px.prCAS"] : 0.30f;
    float prGrain = [ud objectForKey:@"px.prGrain"] ? [ud floatForKey:@"px.prGrain"] : 0.015f;
    float prSat = [ud objectForKey:@"px.prSat"] ? [ud floatForKey:@"px.prSat"] : 1.06f;
    float prCon = [ud objectForKey:@"px.prContrast"] ? [ud floatForKey:@"px.prContrast"] : 1.06f;
    float prGamma = [ud objectForKey:@"px.prGamma"] ? [ud floatForKey:@"px.prGamma"] : 0.90f;
    float prTemp = [ud objectForKey:@"px.prTemp"] ? [ud floatForKey:@"px.prTemp"] : 0.0f;
    float prLift = [ud objectForKey:@"px.prLift"] ? [ud floatForKey:@"px.prLift"] : 0.0f;
    float prTeal = [ud objectForKey:@"px.prTeal"] ? [ud floatForKey:@"px.prTeal"] : 0.0f;
    float prDetail = [ud objectForKey:@"px.prDetail"] ? [ud floatForKey:@"px.prDetail"] : 0.25f;
    float prDeband = [ud objectForKey:@"px.prDeband"] ? [ud floatForKey:@"px.prDeband"] : 1.0f;
    BOOL lutOn = [ud objectForKey:@"px.prLUT"] ? [ud boolForKey:@"px.prLUT"] : YES;
    // 6133: when px.metalFX was never written, keep the last applied state.
    // Before this, any remote.json without a "metalFX" key reset it to NO and
    // the stream silently fell back to the EWA upscaler.
    BOOL metalFX = [ud objectForKey:@"px.metalFX"] ? [ud boolForKey:@"px.metalFX"] : [ud boolForKey:@"px.metalFXWanted"];
    // 6131: LUT loading disabled - the LUT only fed the graded shader, which
    // is commented out below. Delete this comment marker to restore.
    PXLoadLut();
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
                if (rj[@"prSat"] != nil) prSat = [rj[@"prSat"] floatValue];
                if (rj[@"prContrast"] != nil) prCon = [rj[@"prContrast"] floatValue];
                if (rj[@"prGamma"] != nil) prGamma = [rj[@"prGamma"] floatValue];
                if (rj[@"prTemp"] != nil) prTemp = [rj[@"prTemp"] floatValue];
                if (rj[@"prLift"] != nil) prLift = [rj[@"prLift"] floatValue];
                if (rj[@"prTeal"] != nil) prTeal = [rj[@"prTeal"] floatValue];
                if (rj[@"prDetail"] != nil) prDetail = [rj[@"prDetail"] floatValue];
                if (rj[@"prDeband"] != nil) prDeband = [rj[@"prDeband"] floatValue];
                if (rj[@"prLUT"] != nil) lutOn = [rj[@"prLUT"] boolValue];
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
        if (v >= 2000 && v <= 200000) [ud setInteger:v forKey:@"px.bitrateValue"];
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
    if (rj[@"sigmoid"] != nil) [ud setInteger:[rj[@"sigmoid"] integerValue]
                                       forKey:@"px.sigmoidStage"];
    if (rj[@"sigmoidSlope"] != nil) [ud setFloat:[rj[@"sigmoidSlope"] floatValue]
                                          forKey:@"px.sigmoidSlope"];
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
    // 6142: HDR display-light gain (1.0 = off). Read before the change check so
    // a live change rebuilds the hook.
    float hdrLight = [ud floatForKey:@"px.hdrLight"];
    if (hdrLight < 0.25f) hdrLight = 1.0f;
    if (hdrLight > 4.0f) hdrLight = 4.0f;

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
                   ((int)[ud integerForKey:@"px.sigmoidStage"] != g_pLastSigmoidStage) ||
                   // 6214: Klarheits-Stufe muss das Parameter-Update ausloesen
                   (fabsf(([ud objectForKey:@"px.clarity"] ? [ud floatForKey:@"px.clarity"] : 0.0f) - g_pLastClarity) > 0.005f) ||
                   (fabsf(([ud objectForKey:@"px.clarityT"] ? [ud floatForKey:@"px.clarityT"] : 0.010f) - g_pLastClarityT) > 0.0005f) ||
                   (fabsf(([ud objectForKey:@"px.clarityE"] ? [ud floatForKey:@"px.clarityE"] : 0.18f) - g_pLastClarityE) > 0.005f) ||
                   (([ud objectForKey:@"px.clarityR"] ? (int)[ud integerForKey:@"px.clarityR"] : 9) != g_pLastClarityR) ||
                   (([ud objectForKey:@"px.clarityGrid"] ? (int)[ud integerForKey:@"px.clarityGrid"] : 3) != g_pLastClarityGrid) ||
                   (fabsf(hdrLight - g_pLastHdrLight) > 0.005f) ||
                   (sharp > g_pLastFsrSharp + 0.0001f) ||
                   (sharp < g_pLastFsrSharp - 0.0001f) ||
                   (toneMode != g_pLastToneMode) ||
                   (debandOn != g_pLastDeband) ||
                   (aaOn != g_pLastAA) ||
                   (photorealOn != g_pLastPhotoreal) ||
                   (prCAS != g_pLastPrCAS) ||
                   (prGrain != g_pLastPrGrain) ||
                   (prSat != g_pLastPrSat) ||
                   (prCon != g_pLastPrCon) ||
                   (prGamma != g_pLastPrGamma) ||
                   (prTemp != g_pLastPrTemp) ||
                   (prLift != g_pLastPrLift) ||
                   (prTeal != g_pLastPrTeal) ||
                   (prDetail != g_pLastPrDetail) ||
                   (prDeband != g_pLastPrDeband) ||
                   (lutOn != g_pLastLutOn) ||
                   (metalFX != g_pLastMetalFX) ||
                   (g_pLutHash != g_pLastLutHash) ||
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
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_SAT 1.04"
                     withString:[NSString stringWithFormat:@"#define PR_SAT %g", prSat]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_CON 1.06"
                     withString:[NSString stringWithFormat:@"#define PR_CON %g", prCon]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_GAMMA 0.90"
                     withString:[NSString stringWithFormat:@"#define PR_GAMMA %g", prGamma]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_TEMP 0.0"
                     withString:[NSString stringWithFormat:@"#define PR_TEMP %g", prTemp]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_LIFT 0.0"
                     withString:[NSString stringWithFormat:@"#define PR_LIFT %g", prLift]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PR_TEAL 0.0"
                     withString:[NSString stringWithFormat:@"#define PR_TEAL %g", prTeal]];
        prShader = [prShader stringByReplacingOccurrencesOfString:@"#define PRLUT_N 2.0"
                     withString:[NSString stringWithFormat:@"#define PRLUT_N %d.0", g_pLutN > 1 ? g_pLutN : 2]];
        if (lutOn && g_pLutValid && g_pLutBlock) {
            // The mpv parser only dispatches `//!TEXTURE` at the very start of
            // a section, so the texture block must precede the first //!HOOK.
            NSString *withLut = [g_pLutBlock stringByAppendingString:prShader];
            withLut = [withLut stringByReplacingOccurrencesOfString:@"#define PR_LUT 0"
                                                       withString:@"#define PR_LUT 1"];
            g_pFsrHook = pl_mpv_user_shader_parse(g_pVk->gpu, withLut.UTF8String,
                                                  strlen(withLut.UTF8String));
            if (!g_pFsrHook) {
                os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR,
                                 "[Placebo] LUT shader parse failed, retrying without LUT");
            }
        }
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

    // 6153: real HDR roll-off in the hook. pl_color_map_params is only applied
    // for HDR->SDR / wide->standard gamut (renderer.h), so PQ->PQ skipped it and
    // px.hdrPeak did nothing (measured twice: 700 vs 450 identical). This hook
    // does the mapping itself: PQ -> linear light -> compress above a knee set
    // at the display peak -> PQ. Everything below the knee keeps its absolute
    // nits, only the highlights roll off instead of clipping to white.
    float hdrGamePeakV = PXHdrGamePeak();
    // 6203: the custom PQ roll-off hook costs 14-18 ms because it runs a pow()
    // based EOTF/OETF per pixel at panel resolution. libplacebo's own colour map
    // does the same job in its own shader, far cheaper - so the hook is opt-in
    // only (px.hdrRollHook = 1) and the renderer handles the mapping by default.
    BOOL wantRoll = ([[NSUserDefaults standardUserDefaults] integerForKey:@"px.hdrRollHook"] == 1 &&
                     [[NSUserDefaults standardUserDefaults] boolForKey:@"px.hdr10"] &&
                     (fabsf(hdrLight - 1.0f) > 0.005f ||
                      fabsf(hdrGamePeakV - hdrPeak) > 0.5f));
    if (wantRoll && g_pVk) {
        if (!g_pHdrLightHook ||
            fabsf(hdrLight - g_pLastHdrLight) > 0.005f ||
            fabsf(hdrGamePeakV - g_pLastHdrGamePeak) > 0.5f ||
            fabsf(hdrPeak - g_pLastHdrPeak) > 0.5f) {
            if (g_pHdrLightHook) {
                pl_gpu_finish(g_pVk->gpu);
                pl_mpv_user_shader_destroy(&g_pHdrLightHook);
                g_pHdrLightHook = NULL;
            }
            float srcN = hdrGamePeakV / 10000.0f;
            float dstN = hdrPeak / 10000.0f;
            float knee = dstN / (srcN > 1e-6f ? srcN : 1e-6f);
            if (knee < 0.20f) knee = 0.20f;
            if (knee > 0.95f) knee = 0.95f;
            NSString *src = [NSString stringWithFormat:
                @"//!HOOK MAIN\n//!BIND HOOKED\n//!DESC PlayNation HDR roll-off\n"
                 "float pxEotf(float v) {\n"
                 "    float p = pow(max(v, 0.0), 1.0/78.84375);\n"
                 "    float num = max(p - 0.8359375, 0.0);\n"
                 "    float den = max(18.8515625 - 18.6875 * p, 1e-6);\n"
                 "    return pow(num / den, 1.0/0.1593017578125);\n"
                 "}\n"
                 "float pxInv(float y) {\n"
                 "    float L = pow(clamp(y, 0.0, 1.0), 0.1593017578125);\n"
                 "    return pow((0.8359375 + 18.8515625*L) / (1.0 + 18.6875*L), 78.84375);\n"
                 "}\n"
                 "float pxTanh(float v) {\n"
                 "    float e = exp(clamp(2.0*v, -20.0, 20.0));\n"
                 "    return (e - 1.0) / (e + 1.0);\n"
                 "}\n"
                 "vec4 hook() {\n"
                 "    vec4 c = HOOKED_texOff(vec2(0.0));\n"
                 "    vec3 lin = vec3(pxEotf(c.r), pxEotf(c.g), pxEotf(c.b));\n"
                 "    float sN = %.8f, dN = %.8f, K = %.6f, gain = %.6f;\n"
                 // 6154: the roll-off must act on luminance, not on R/G/B
                 // separately. Per-channel compression squeezes blue (the
                 // highest channel in a bright sky) harder than red/green, which
                 // drops the ratio and turns the sky grey. Scaling all three by
                 // the same factor keeps hue and saturation.
                 "    float Y = dot(lin, vec3(0.2627, 0.6780, 0.0593));\n"
                 "    float x = Y / max(sN, 1e-6);\n"
                 "    float y = x;\n"
                 "    if (x > K) y = K + (1.0-K)*pxTanh((x-K)/(1.0-K));\n"
                 "    lin *= (y * dN * gain) / max(Y, 1e-9);\n"
                 "    c.rgb = vec3(pxInv(lin.r), pxInv(lin.g), pxInv(lin.b));\n"
                 "    return c;\n"
                 "}\n", srcN, dstN, knee, hdrLight];
            g_pHdrLightHook = pl_mpv_user_shader_parse(g_pVk->gpu, src.UTF8String,
                                                       strlen(src.UTF8String));
            g_pLastHdrLight = hdrLight;
            g_pLastHdrGamePeak = hdrGamePeakV;
            os_log(g_vdec_log, "[Placebo] HDR roll-off %.0f->%.0f nit knee %.2f gain %.2f -> %{public}s",
                   hdrGamePeakV, hdrPeak, knee, hdrLight,
                   g_pHdrLightHook ? "ok" : "parse failed");
        }
        if (g_pHdrLightHook && g_pNumHooks < 3) g_pHooks[g_pNumHooks++] = g_pHdrLightHook;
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
    // 6152: force an explicit tone mapper. Measured with 6151: changing
    // px.hdrPeak 700 -> 450 produced a byte-identical frame (max 1299 nit in
    // both), i.e. libplacebo did no tone mapping at PQ->PQ even though the
    // target peak differed. With the mapper set explicitly the target peak is
    // honoured instead of only being metadata.
    g_pHdrMapParams = pl_color_map_default_params;
    g_pHdrMapParams.tone_mapping_function = &pl_tone_map_spline;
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
    // 6203: when the game's peak is above the display target, let libplacebo do
    // the roll-off (spline tone map). Identical peaks = identity = raw PQ, no
    // mapping, no cost. SDR always maps.
    float peakNow = [ud floatForKey:@"px.hdrPeak"];
    float gamePeakNow = [ud floatForKey:@"px.hdrGamePeak"];
    BOOL hdrRoll = hdrOut && fabsf(gamePeakNow - peakNow) > 0.5f;
    g_pRenderParams.color_map_params = (hdrOut && !hdrRoll) ? NULL : &g_pHdrMapParams;
    g_pRenderParams.peak_detect_params = NULL;
    // SDR behaelt das Dither aus pl_render_high_quality_params (8-bit-Ausgabe);
    // fuer 10-bit HDR ist es aus.
    if (hdrOut) g_pRenderParams.dither_params = NULL;
    g_pRenderParams.deband_params = NULL;
    g_pRenderParams.sigmoid_params = NULL;
    // 6211: the two opt-in stages. Separate calls, separate prefs - if either is
    // off (default) the pointer stays NULL exactly as before.
    PXConfigureDebandStage();
    PXConfigureSigmoidStage();
    g_pRenderParams.color_adjustment = &pl_color_adjustment_neutral;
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
    g_pLastSigmoidStage = (int)[ud integerForKey:@"px.sigmoidStage"];
    g_pLastCasSeen = g_pCasAmount;
    g_pLastFsrSharp = sharp;
    g_pLastToneMode = toneMode;
    g_pLastPreset = preset;
    g_pLastDeband = debandOn;
    g_pLastAA = aaOn;
    g_pLastPhotoreal = photorealOn;
    g_pLastPrCAS = prCAS;
    g_pLastPrGrain = prGrain;
    g_pLastPrSat = prSat;
    g_pLastPrCon = prCon;
    g_pLastPrGamma = prGamma;
    g_pLastPrTemp = prTemp;
    g_pLastPrLift = prLift;
    g_pLastPrTeal = prTeal;
    g_pLastPrDetail = prDetail;
    g_pLastPrDeband = prDeband;
    g_pLastLutOn = lutOn;
    g_pLastMetalFX = metalFX;
    g_pLastLutHash = g_pLutHash;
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
    if (!g_pReady) return;
    // 6079 diagnostics: a tick >1.5 frame intervals after the previous one
    // means the display link itself was late (main-thread/system stall), not
    // that a decoded frame was missing.
    CFAbsoluteTime tickNow = CFAbsoluteTimeGetCurrent();
    g_pPerfTicks++;
    // 6244: Live-Kanal (params.txt) in jedem Modus, nicht nur im FSR-Pfad.
    PXApplyLiveParams();
    PXPerfTickSample();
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
static double g_pSecRenderMs;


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
        @"avDrop":   @((double)(g_pAvDrop - g_pSecLastAvDrop) / dt),
        @"paceDepth": @(g_pPaceCount),
        // 6212: delivered and requested bitrate in the same file as the rest of
        // the live metrics - the preferences plist is cached and can be hours
        // stale, which made bitrate checks unreliable.
        @"br":       @([[NSUserDefaults standardUserDefaults] doubleForKey:@"px.statBitrate"]),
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
    // 6145: the container says BT.2020, but the picture is a game render and
    // reads pale that way. px.srcPrim 1 declares BT.709 primaries so libplacebo
    // expands them into the BT.2020 layer instead of showing the 709 codes as
    // if they were wide-gamut. Live, no reconnect: it is per-frame state.
    if ([[NSUserDefaults standardUserDefaults] integerForKey:@"px.srcPrim"] == 1) {
        sf.color.primaries = PL_COLOR_PRIM_BT_709;
    }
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

static void PXFSRInitQueue(void) {
    dispatch_once(&gPXFSROnce, ^{
        gPXFSRQueue = dispatch_queue_create("com.playnation.fsr", DISPATCH_QUEUE_SERIAL);
        // At most two frames in flight: enough to keep the GPU busy without
        // building a latency queue when 4K is slower than real time.
        gPXFSRSem = dispatch_semaphore_create(2);
    });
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
                    CVPixelBufferRef out = PXCreateFSRBuffer(input);
                    if (out) {
                        PXEnqueueFrame(layerStrong, (CVImageBufferRef)out, pts, frameNum);
                        CVPixelBufferRelease(out);
                    } else {
                        PXEnqueueFrame(layerStrong, (CVImageBufferRef)input, pts, frameNum);
                    }
                    CVPixelBufferRelease(input);
                    dispatch_semaphore_signal(gPXFSRSem);
                });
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
    // 6246: Timer hier starten - dieser Pfad laeuft bei JEDEM Frame, egal
    // welcher Ausgabemodus aktiv ist. Vorher hing er am AnnexB-Formatpfad,
    // der bei HEVC/HDR nie erreicht wird (params.txt blieb ungelesen liegen).
    PXStartLiveParamTimer();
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

