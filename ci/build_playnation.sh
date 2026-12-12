#!/usr/bin/env bash
# PlayNation - nativer HDR-Renderer + PXPlay-Qualitaets-Patches (97 Mbit, 10-bit PQ)
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode_26.3.app}"
export BUILD_NUM="${BUILD_NUM:-6000}"
echo "=== PlayNation Build $BUILD_NUM ==="

git config --global url."https://github.com/thestr4ng3r/jerasure".insteadOf "https://git.sr.ht/~thestr4ng3r/jerasure"
git config --global url."https://github.com/thestr4ng3r/gf-complete".insteadOf "https://git.sr.ht/~thestr4ng3r/gf-complete"
git submodule update --init --recursive \
  third-party/jerasure third-party/gf-complete third-party/nanopb third-party/curl

# ---------- PXPlay-Qualitaets-Patches ----------
python3 - <<'PATCH_HDR'
import io
h='ios/Pylux/Bridge/VideoDecoder.h'
s=open(h,encoding='utf-8').read()
a='@property (nonatomic, copy, nullable) PyluxVideoDecoderFrameCallback frameCallback;'
if 'output10Bit' not in s and a in s:
    s=s.replace(a,a+'\n@property (nonatomic, assign) BOOL output10Bit;',1)
    open(h,'w',encoding='utf-8').write(s)
m='ios/Pylux/Bridge/VideoDecoder.m'
s=open(m,encoding='utf-8').read()
old_fmt='(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),'
new_fmt='(id)kCVPixelBufferPixelFormatTypeKey: @(self.output10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),'
if old_fmt in s and 'self.output10Bit ?' not in s:
    s=s.replace(old_fmt,new_fmt,1)
old_err='    if (err != noErr) {\n        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);\n    }'
new_err=('    if (err != noErr && self.output10Bit) {\n'
 '        NSDictionary *attrs8 = @{\n'
 '            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),\n'
 '            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}\n'
 '        };\n'
 '        err = VTDecompressionSessionCreate(kCFAllocatorDefault, self.formatDesc, NULL, (__bridge CFDictionaryRef)attrs8, &cb, &_session);\n'
 '        os_log(g_vdec_log, "[createSession] 10-bit Fallback 8-bit err=%d", (int)err);\n'
 '    }\n'
 '    if (err != noErr) {\n'
 '        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);\n'
 '    }')
if old_err in s and 'Fallback 8-bit' not in s:
    s=s.replace(old_err,new_err,1)
old_hdr='    if (layer) {\n        CVPixelBufferRef filtered = PXCreateFilteredBuffer((CVPixelBufferRef)imageBuffer);\n        CVImageBufferRef displayBuffer = filtered ? (CVImageBufferRef)filtered : imageBuffer;\n        CMVideoFormatDescriptionRef fmtDesc = NULL;'
new_hdr=('    if (layer) {\n'
 '        CVPixelBufferRef filtered = PXCreateFilteredBuffer((CVPixelBufferRef)imageBuffer);\n'
 '        CVImageBufferRef displayBuffer = filtered ? (CVImageBufferRef)filtered : imageBuffer;\n'
 '        OSType pxFmt = CVPixelBufferGetPixelFormatType(imageBuffer);\n'
 '        if (dec.output10Bit &&\n'
 '            (pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||\n'
 '             pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)) {\n'
 '            CVBufferSetAttachment(imageBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);\n'
 '            CVBufferSetAttachment(imageBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);\n'
 '        }\n'
 '        CMVideoFormatDescriptionRef fmtDesc = NULL;')
if old_hdr in s and 'SMPTE_ST_2084_PQ' not in s:
    s=s.replace(old_hdr,new_hdr,1)
open(m,'w',encoding='utf-8').write(s)
p='ios/Pylux/Services/StreamSession.swift'
s=open(p,encoding='utf-8').read()
if 'output10Bit = ' not in s:
    s=s.replace('        var cInfo = ChiakiSessionBridgeConnectInfo()\n        var err: Int32 = 0',
                '        decoder.output10Bit = (connectInfo.videoCodec == 2 && UserDefaults.standard.bool(forKey: "px.hdr10"))\n\n        var cInfo = ChiakiSessionBridgeConnectInfo()\n        var err: Int32 = 0',2)
    open(p,'w',encoding='utf-8').write(s)
print('HDR patches applied')
PATCH_HDR

python3 - <<'PATCH_BW'
p='lib/src/streamconnection.c'
s=open(p,encoding='utf-8').read()
old='launch_spec.bw_kbps_sent = session->connect_info.video_profile.bitrate;'
new=('launch_spec.bw_kbps_sent = session->connect_info.video_profile.bitrate;\n'
 '\tif(launch_spec.bw_kbps_sent < 100000)\n'
 '\t\tlaunch_spec.bw_kbps_sent = 100000;')
if old in s and 'bw_kbps_sent < 100000' not in s:
    s=s.replace(old,new,1); open(p,'w',encoding='utf-8').write(s)
print('launchspec bitrate floor 100000')
PATCH_BW

python3 - <<'PATCH_Q'
p='lib/src/takion.c'
s=open(p,encoding='utf-8').read()
old='#define TAKION_REORDER_QUEUE_SIZE_EXP 8 // => 256 entries'
new='#define TAKION_REORDER_QUEUE_SIZE_EXP 10 // => 1024 entries'
if old in s:
    s=s.replace(old,new,1); open(p,'w',encoding='utf-8').write(s)
print('takion queue 1024')
PATCH_Q

python3 - <<'PATCH_4K'
p='ios/Pylux/Views/SettingsView.swift'
s=open(p,encoding='utf-8').read()
old='    StreamResolution(width: 1920, height: 1080),\n]'
new='    StreamResolution(width: 1920, height: 1080),\n    StreamResolution(width: 3840, height: 2160),\n]'
if old in s and 'width: 3840' not in s:
    s=s.replace(old,new,1); open(p,'w',encoding='utf-8').write(s)
print('4K option')
PATCH_4K

# ---------- Pylux-Reste entfernen (PlayNation = PXPlay, nicht Pylux) ----------
python3 - <<'PATCH_DEBRAND'
import re

# 1) "Support Pylux"/Spenden-Sektion komplett entfernen.
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
s2 = re.sub(r'    private var supportSection: some View \{.*?\n    \}\n',
            '    private var supportSection: some View { EmptyView() }\n',
            s, count=1, flags=re.S)
if s2 != s:
    open(p, 'w', encoding='utf-8').write(s2)
    print('support section removed')
else:
    print('support section: anchor not found')

# 2) xbgamestream "Manual Login" entfernen.
s = open(p, encoding='utf-8').read()
btn = '''                Button {
                    showManualLogin = true
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: "keyboard")
                        Text("Manual Login")
                        Spacer()
                    }
                }
                .disabled(isLoggingIn)
                .buttonStyle(.bordered)
                .controlSize(.large)
'''
if btn in s:
    s = s.replace(btn, '', 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('manual login button removed')
else:
    print('manual login button: anchor not found')

# 3) Fussnote ohne xbgamestream-Verweis.
s = open(p, encoding='utf-8').read()
s = s.replace("Login opens a browser to sign in. If that doesn't work, try Manual Login.",
              "Sign in with your PlayStation Network account.")
open(p, 'w', encoding='utf-8').write(s)

# 4) Keine Pylux-Versionsnummer anzeigen.
s = open(p, encoding='utf-8').read()
s = s.replace('Text(String(cString: pylux_version_string()))',
              'Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")')
open(p, 'w', encoding='utf-8').write(s)

# 5) Spenden-Aufforderung abschalten.
p2 = 'ios/Pylux/Donation/DonationPromptCoordinator.swift'
s2 = open(p2, encoding='utf-8').read()
a = '    func scheduleOfferIfEligible() {\n'
if a in s2 and 'PLAYNATION_OFF' not in s2:
    s2 = s2.replace(a, a + '        return  // PLAYNATION_OFF\n', 1)
    open(p2, 'w', encoding='utf-8').write(s2)
    print('donation prompt off')

# 6) Pylux-Cloud-Tab (xbgamestream) entfernen.
p3 = 'ios/Pylux/App/ContentView.swift'
s3 = open(p3, encoding='utf-8').read()
cloud_tab = '''                    CloudPlayView(npssoToken: npsso) {
                        showAccountView = true
                    }
                    .tag(1)
'''
cloud_btn = '                    modeButton(icon: "cloud.fill", tab: 1)\n'
s3n = s3.replace(cloud_tab, '', 1).replace(cloud_btn, '', 1)
if s3n != s3:
    open(p3, 'w', encoding='utf-8').write(s3n)
    print('cloud tab removed')
else:
    print('cloud tab: anchor not found')

# 7) Sichtbare Pylux-Texte in der UI ersetzen (falls noch vorhanden).
for f in ('ios/Pylux/Views/SettingsView.swift', 'ios/Pylux/Views/AccountView.swift'):
    try:
        t = open(f, encoding='utf-8').read()
        t2 = t.replace('Support Pylux', 'PlayNation').replace('Thank you for using Pylux', 'Thank you for using PlayNation')
        if t2 != t:
            open(f, 'w', encoding='utf-8').write(t2)
    except FileNotFoundError:
        pass

print('debrand done')
PATCH_DEBRAND

# ---------- Branding ----------
sed -i '' 's/PRODUCT_BUNDLE_IDENTIFIER = com\.pylux\.stream;/PRODUCT_BUNDLE_IDENTIFIER = com.playnation.app;/g' \
  ios/Pylux.xcodeproj/project.pbxproj
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string PlayNation" ios/Pylux/Info.plist \
  || /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName PlayNation" ios/Pylux/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleName string PlayNation" ios/Pylux/Info.plist \
  || /usr/libexec/PlistBuddy -c "Set :CFBundleName PlayNation" ios/Pylux/Info.plist
/usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string PlayNation needs local network access to find and stream from your PlayStation." ios/Pylux/Info.plist \
  || /usr/libexec/PlistBuddy -c "Set :NSLocalNetworkUsageDescription PlayNation needs local network access to find and stream from your PlayStation." ios/Pylux/Info.plist
cat > ios/Pylux/Pylux.entitlements <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
</dict>
</plist>
PLIST

# ---------- Build ----------
step() { echo "=== $(date +%H:%M:%S)  $* ==="; }
step "Abhaengigkeiten"
# Kein Homebrew mehr auf dem kritischen Pfad:
# "brew install protobuf@29" zog cmake 4.5.1 + abseil nach und baute beide aus
# Quellcode ("Homebrew no longer builds bottles for this configuration",
# macos-15-intel) -> 32 von 36 Minuten Buildzeit.
# protoc 29.6 ist dieselbe Version, die Homebrew vorher geliefert hat, und passt
# exakt zur Python-Bibliothek protobuf 5.29.6.
PROTOC_VER=29.6
if ! command -v protoc >/dev/null 2>&1; then
  mkdir -p "$RUNNER_TEMP/protoc"
  curl -fsSL -o "$RUNNER_TEMP/protoc.zip" \
    "https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VER}/protoc-${PROTOC_VER}-osx-x86_64.zip"
  unzip -q -o "$RUNNER_TEMP/protoc.zip" -d "$RUNNER_TEMP/protoc"
  chmod +x "$RUNNER_TEMP/protoc/bin/protoc"
  export PATH="$RUNNER_TEMP/protoc/bin:$PATH"
fi
protoc --version
pip3 install --user --break-system-packages 'protobuf>=5,<6'
command -v cmake >/dev/null 2>&1 || pip3 install --user --break-system-packages cmake
command -v ninja >/dev/null 2>&1 || pip3 install --user --break-system-packages ninja
export PATH="$(python3 -m site --user-base)/bin:$PATH"
step "CMake konfigurieren"
cd ios
if [ ! -f ios.toolchain.cmake ]; then
  curl -sL -o ios.toolchain.cmake https://raw.githubusercontent.com/leetal/ios-cmake/master/ios.toolchain.cmake
fi
cmake -S . -B build-iphoneos -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE=ios.toolchain.cmake -DPLATFORM=OS64 \
  -DPROTOC="$(command -v protoc)" \
  -DCMAKE_BUILD_TYPE=Release -DUSE_LIBIDN2=OFF -DCURL_USE_LIBPSL=OFF \
  -DUSE_NGHTTP2=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_C_FLAGS="-Wno-overriding-option" \
  -DCMAKE_CXX_FLAGS="-Wno-overriding-option"
step "CMake bauen"
cmake --build build-iphoneos --config Release --target chiaki-lib
find build-iphoneos -name "*.a" -print0 | xargs -0 libtool -static -o build-iphoneos/libchiaki_complete.a
cd ..
step "Xcode bauen"
xcodebuild -project ios/Pylux.xcodeproj -scheme Pylux -sdk iphoneos -configuration Release \
  -derivedDataPath ios/build-derived CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
  MARKETING_VERSION=1.0.0 CURRENT_PROJECT_VERSION="$BUILD_NUM" \
  PRODUCT_NAME=PlayNation PRODUCT_MODULE_NAME=PlayNation \
  OTHER_LDFLAGS='$(inherited) -L$(SRCROOT)/Vendor/placebo/lib -lplacebo -lshaderc_combined -L$(SRCROOT)/Vendor/moltenvk/lib -lMoltenVK -L$(SRCROOT)/Pylux/Vendor/MagicSR -lmagic_sr -lc++ -lm -framework Metal -framework MetalFX -framework MetalKit -framework MetalPerformanceShaders -framework QuartzCore -framework IOSurface -framework CoreGraphics -framework Foundation -framework UIKit' \
  OTHER_CFLAGS='$(inherited) -DPL_STATIC -DPL_HAVE_PTHREAD' \
  HEADER_SEARCH_PATHS='$(inherited) $(SRCROOT)/Vendor/placebo/include $(SRCROOT)/Vendor/moltenvk/include $(SRCROOT)/Pylux/Vendor/MagicSR' \
  build
step "IPA packen"
APP="ios/build-derived/Build/Products/Release-iphoneos/PlayNation.app"
test -d "$APP"
mkdir -p out/Payload
cp -R "$APP" out/Payload/
cd out
zip -qry PlayNation-unsigned.ipa Payload
ls -lh PlayNation-unsigned.ipa
