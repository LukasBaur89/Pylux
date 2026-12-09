// PlayNation main screen built from the PXPlay FXML layouts.

import SwiftUI
import Combine
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var hostStore = HostStore()
    @State private var showSettings = false
    @State private var showAccountView = false
    @State private var npsso = SecureStore.shared.npsso
    @State private var isLoggedIn = !SecureStore.shared.npsso.isEmpty

    var body: some View {
        NavigationStack {
            PXHomeView(
                hostStore: hostStore,
                isLoggedIn: isLoggedIn,
                onSignIn: { showAccountView = true },
                onSettings: { showSettings = true }
            )
            .navigationBarHidden(true)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            pxApplyHdr120Defaults()
            let storedNpsso = SecureStore.shared.npsso
            if !storedNpsso.isEmpty {
                isLoggedIn = true
                hostStore.exchangeNpssoAndDiscover(storedNpsso)
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            let freshNpsso = SecureStore.shared.npsso
            if freshNpsso != npsso {
                npsso = freshNpsso
                isLoggedIn = !freshNpsso.isEmpty
                if !freshNpsso.isEmpty {
                    hostStore.exchangeNpssoAndDiscover(freshNpsso)
                }
            }
        }) {
            NavigationStack {
                PXPlaySettingsView()
                    .environmentObject(hostStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Fertig") { showSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showAccountView, onDismiss: {
            let freshNpsso = SecureStore.shared.npsso
            if freshNpsso != npsso {
                npsso = freshNpsso
                isLoggedIn = !freshNpsso.isEmpty
                if !freshNpsso.isEmpty {
                    hostStore.exchangeNpssoAndDiscover(freshNpsso)
                }
            }
        }) {
            NavigationStack {
                AccountView(isLoggedIn: $isLoggedIn)
                    .environmentObject(hostStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Fertig") { showAccountView = false }
                        }
                    }
            }
        }
    }
}

#Preview {
    ContentView()
}

// MARK: - PXPlay UI (merged from PXPlayUI.swift)

// PXPlay-style UI for PlayNation.
// Structure and labels follow the original PXPlay FXML layouts:
// MenuView.fxml, HomeView.fxml, SettingView.fxml,
// StreamingSettingsView.fxml and VideoSettingsView.fxml.


enum PXTheme {
    static let backgroundTop = Color(red: 0.05, green: 0.20, blue: 0.55)
    static let backgroundBottom = Color(red: 0.02, green: 0.08, blue: 0.28)
    static let card = Color.white.opacity(0.08)
    static let cardBorder = Color.white.opacity(0.16)
    static let accent = Color(red: 0.0, green: 0.62, blue: 0.95)
    static let secondaryText = Color.white.opacity(0.62)
}

struct PXBackground: View {
    var body: some View {
        LinearGradient(
            colors: [PXTheme.backgroundTop, PXTheme.backgroundBottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - Home (MenuView + HomeView)

func pxApplyBestSettings() {
    var prefs = StreamPreferences.load()
    prefs.resolutionIndex = 3
    prefs.fps = 60
    prefs.bitrate = 100000
    prefs.codec = 2
    prefs.save()

    let d = UserDefaults.standard
    d.set(2, forKey: "px.bitrateMode")
    d.set(100000, forKey: "px.bitrateValue")
    d.set(false, forKey: "px.automaticRemote")
    d.set(0, forKey: "px.videoFormat")
    d.set(0, forKey: "px.ambient")
    d.set(1, forKey: "px.terminationAction")
    d.set(true, forKey: "px.hotkeyClose")
    d.set(false, forKey: "px.disableKeyboard")
    d.set(true, forKey: "px.gyroReset")
    d.set(0, forKey: "px.operatingMode")
    d.set(false, forKey: "px.performanceOverlay")
    d.set(false, forKey: "px.wifiLock")
    d.set(false, forKey: "px.disableAudio")
    d.set(false, forKey: "px.compatMode")

    d.set(1, forKey: "px.renderer")
    d.set(0, forKey: "px.decoder")
    d.set(2, forKey: "px.superRes")
    d.set(true, forKey: "px.metalFX")
    d.set(0, forKey: "px.mfxSplit")
    d.set(false, forKey: "px.forceHdr")
    d.set(1, forKey: "px.renderingPreset")
    d.set(0, forKey: "px.customShader")
    d.set(0, forKey: "px.fsr1")
    d.set(0.2, forKey: "px.fsr1Sharpness")
    d.set(true, forKey: "px.vsync")
    d.set(1, forKey: "px.framePacing")
    d.set(0, forKey: "px.frameGeneration")
    d.set(0, forKey: "px.framePresentation")
    d.set(true, forKey: "px.errorConcealment")
    d.set(true, forKey: "px.bitstreamParsing")
    d.set(false, forKey: "px.softwareFallback")

    d.set(0.0, forKey: "px.sharpness")
    d.set(0.0, forKey: "px.texture")
    d.set(0.0, forKey: "px.denoise")

    d.set(false, forKey: "px.useKeyboardAsGamepad")
    d.set(false, forKey: "px.alwaysRequestKeyFrame")
    d.set(1, forKey: "px.gamepadRefreshRate")
    d.set(1, forKey: "px.bufferedFrames")
    d.synchronize()
}

/// 6165: HDR + luminance roll-off + frame generation. The SDR path was too
/// expensive (HQ tone map ~13-17 ms) and its 8-bit intermediate broke the
/// frame-gen blit (fgWin=0). HDR passthrough is 7-8.5 ms, the 6154 roll-off
/// keeps the sky from clipping, and the 16-bit intermediate makes frame
/// generation work. One-time defaults; the UI can change them afterwards.
func pxApplyHdr120Defaults() {
    let d = UserDefaults.standard
    let key = "px.hdr120Defaults6210"
    guard !d.bool(forKey: key) else { return }

    d.set(true, forKey: "px.hdr10")           // HDR PQ passthrough + roll-off hook
    d.set(false, forKey: "px.forceHdr")
    d.set(true, forKey: "px.metalFX")
    d.set(true, forKey: "px.metalFXWanted")
    d.set(1, forKey: "px.mfx16")              // 16F intermediate: frame-gen blit needs it
    d.set(1, forKey: "px.frameGeneration")
    d.set(0, forKey: "px.mfxSplit")
    d.set(120, forKey: "px.displayHz")
    d.set(2, forKey: "px.bufferedFrames")     // queue 6
    // 6172: the install reset wiped these internal renderer keys, and the
    // previous migrations never wrote them. Without px.placebo the view leaves
    // the libplacebo CAMetalLayer hidden and shows the raw AVSampleBuffer layer:
    // soft, grey, no MetalFX, no frame generation. This is what happened.
    d.set(1, forKey: "px.placebo")
    d.set(2, forKey: "px.superRes")
    d.set(1, forKey: "px.renderer")
    d.set(0, forKey: "px.decoder")
    d.set(1, forKey: "px.renderingPreset")
    d.set(true, forKey: "px.vsync")
    d.set(1, forKey: "px.framePacing")
    // 6170: raw HDR passthrough. hdrPeak == hdrGamePeak disables the roll-off
    // hook; the neutral pr* values disable every colour/brightness term in the
    // photoreal shader (only CAS/detail sharpening remains). The renderer drops
    // color_map, peak-detect, dither, deband and sigmoidization, and MetalFX
    // runs linear on PQ instead of applying the perceptual SDR curve.
    d.set(800.0, forKey: "px.hdrPeak")
    d.set(800.0, forKey: "px.hdrGamePeak")
    d.set(1.0, forKey: "px.hdrLight")
    d.set(0, forKey: "px.srcPrim")
    d.set(true, forKey: "px.photoreal")
    // 6175: less sharpening on the 1080p stream; the new post-upscale CAS
    // (px.cas) does the detail work at panel resolution, where it belongs.
    d.set(0.15, forKey: "px.prCAS")
    d.set(1.0, forKey: "px.prSat")
    d.set(1.0, forKey: "px.prContrast")
    d.set(1.0, forKey: "px.prGamma")
    d.set(0.0, forKey: "px.prTemp")
    d.set(0.0, forKey: "px.prLift")
    d.set(0.0, forKey: "px.prTeal")
    d.set(0.0, forKey: "px.prGrain")
    d.set(0.30, forKey: "px.prDetail")
    d.set(false, forKey: "px.prLUT")
    d.set(0.0, forKey: "px.prDeband")
    d.set(0, forKey: "px.toneMode")
    d.set(0, forKey: "px.tone")
    d.set(0, forKey: "px.toneAuto")
    d.set(false, forKey: "px.deband")

    // 6175: sharpening on the upscaled image and a ghost-free frame-gen
    // fallback. Both are live over remote.json (cas / fgFallback).
    d.set(0.25, forKey: "px.cas")
    d.set(1, forKey: "px.fgFallback")
    // 6201: stick spike filter off by default - it added a poll of input latency
    d.set(0, forKey: "px.stickFilter")

    // 6176: quality first. EWA Lanczos instead of MetalFX Spatial, no
    // sharpening on the 1080p stream (it only made encoder noise visible),
    // and no interpolated frames - all three can be switched back live.
    d.set(1, forKey: "px.upscaler")
    d.set(0.0, forKey: "px.prCAS")
    d.set(0.0, forKey: "px.prDetail")
    d.set(0.2, forKey: "px.cas")
    d.set(0, forKey: "px.frameGeneration")

    // 6190: measured on the device, 2732x1536, HDR:
    //   EWA                  ~16 ms  -> never 120 Hz
    //   MetalFX              9.1 ms  -> just over the 8.3 ms budget
    //   MetalFX, no roll-off 7.7 ms  -> fits, 120 Hz is reachable
    // The HDR roll-off hook alone cost 1.4 ms (900->700 nits). With peak ==
    // game peak the renderer does no tone mapping, which is also the "raw HDR"
    // the picture was tuned for.
    // 6210: the configuration that was measured and accepted on the device
    // (60 fps, 1-3 ms, flat memory). The previous block - MetalFX + frame
    // generation + 120 Hz - was measured at 41 fps with hard edges, so a fresh
    // install must not land there again. Everything below is deliberate:
    d.set(1, forKey: "px.upscaler")        // EWA (libplacebo), not MetalFX
    d.set(0, forKey: "px.ewaSharp")        // lanczossharp; 4-lobe was ~10x slower
    d.set(false, forKey: "px.metalFXWanted")
    d.set(false, forKey: "px.metalFX")
    d.set(true, forKey: "px.photoreal")    // sharpening on the 1080p stage
    d.set(0.30, forKey: "px.prCAS")
    d.set(0.20, forKey: "px.prDetail")
    d.set(1.0, forKey: "px.prSat")         // neutral: no colour grading
    d.set(1.0, forKey: "px.prContrast")
    d.set(1.0, forKey: "px.prGamma")
    d.set(0, forKey: "px.fsr1")
    // px.cas sharpens on the panel resolution and cost 11-19 ms there. It stays
    // off; the sharpening above is the cheap equivalent.
    d.set(0.0, forKey: "px.cas")
    d.set(0, forKey: "px.frameGeneration") // no synthetic frames
    d.set(60, forKey: "px.displayHz")      // 120 Hz without frame gen only costs power
    d.set(800.0, forKey: "px.hdrPeak")     // gentle roll-off, blacks untouched
    d.set(900.0, forKey: "px.hdrGamePeak")
    d.set(1.0, forKey: "px.hdrLight")

    var prefs = StreamPreferences.load()
    prefs.motionSource = .off
    // 6173: the on-screen controls can leave a phantom stick/touch that pans
    // the camera while a physical controller is used. Off by default; the UI
    // can turn them back on.
    prefs.onScreenControlsEnabled = false
    prefs.touchpadOnlyEnabled = false
    prefs.save()

    d.set(true, forKey: key)
    d.synchronize()
}

struct PXBestSettingsButton: View {
    @State private var applied = false

    var body: some View {
        Button {
            pxApplyBestSettings()
            applied = true
        } label: {
            Label("Beste Qualität anwenden", systemImage: "wand.and.stars")
        }
        .alert("Beste Werte gesetzt", isPresented: $applied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("1080p, 60 FPS, 100 Mbit, HEVC + HDR, FSR1 aus (PXPlay-Standard).")
        }
    }
}

struct PXHomeView: View {
    @ObservedObject var hostStore: HostStore
    let isLoggedIn: Bool
    let onSignIn: () -> Void
    let onSettings: () -> Void

    var body: some View {
        ZStack {
            PXBackground().ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "play.tv.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                    Text("PlayNation")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .foregroundColor(.white)
                    Spacer()
                    Button(action: onSettings) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white.opacity(0.85))
                            .frame(width: 44, height: 40)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)

                VStack(spacing: 12) {
                    PXMenuButton(
                        title: "Lokal verbinden",
                        icon: "wifi",
                        action: { hostStore.setDiscoveryActive(true) }
                    )
                    PXMenuButton(
                        title: "Remote verbinden",
                        icon: "globe",
                        action: {
                            if isLoggedIn {
                                hostStore.setDiscoveryActive(true)
                            } else {
                                onSignIn()
                            }
                        }
                    )
                    PXMenuButton(
                        title: "Konsole aufwecken",
                        icon: "power",
                        action: { hostStore.setDiscoveryActive(true) }
                    )
                    if !isLoggedIn {
                        Button(action: onSignIn) {
                            Text("PSN anmelden")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .background(PXTheme.card)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)

                RemotePlayView(isLoggedIn: isLoggedIn, onSignInTapped: onSignIn)
                    .environmentObject(hostStore)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct PXMenuButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 38, height: 38)
                    .background(PXTheme.accent.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(PXTheme.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(PXTheme.card)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(PXTheme.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings (SettingView + StreamingSettingsView + VideoSettingsView)

struct PXPlaySettingsView: View {
    @EnvironmentObject var hostStore: HostStore

    var body: some View {
        List {
            Section {
                PXBestSettingsButton()
            } footer: {
                Text("Setzt 1080p, 60 FPS, 100 Mbit, HEVC+HDR und die Bildfilter auf die empfohlenen Werte.")
            }

            Section {
                NavigationLink("Streaming") { PXStreamingSettingsView() }
                NavigationLink("Video") { PXVideoSettingsView() }
                NavigationLink("Audio") { PXAudioSettingsView() }
                NavigationLink("Gamepad") { PXGamepadSettingsView() }
                NavigationLink("Tastatur") { PXKeyboardSettingsView() }
                NavigationLink("Oberfläche") { PXUISettingsView() }
                NavigationLink("Experimentell") { PXExperimentalSettingsView() }
                NavigationLink("Logging") { PXLoggingSettingsView() }
            } footer: {
                Text("Die Einstellungen entsprechen PXPlay. Nicht jede PXPlay-Option hat auf iOS eine eigene Hardware-Entsprechung; die Stream-Optionen werden direkt übernommen.")
            }

            Section {
                NavigationLink("Alle bisherigen Einstellungen") {
                    SettingsView().environmentObject(hostStore)
                }
            }
        }
        .navigationTitle("Einstellungen")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXOption<Content: View>: View {
    let title: String
    let summary: String?
    let content: Content

    init(title: String, summary: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.summary = summary
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
            content
            if let summary {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundColor(PXTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PXStreamingSettingsView: View {
    @State private var prefs = StreamPreferences.load()
    @AppStorage("px.bitrateMode") private var bitrateMode = 2
    @AppStorage("px.bitrateValue") private var bitrateValue = 100000
    @AppStorage("px.automaticRemote") private var automaticRemote = false
    @AppStorage("px.videoFormat") private var videoFormat = 0
    @AppStorage("px.ambient") private var ambient = 0
    @AppStorage("px.terminationAction") private var terminationAction = 0
    @AppStorage("px.hotkeyClose") private var hotkeyClose = true
    @AppStorage("px.disableKeyboard") private var disableKeyboard = false
    @AppStorage("px.gyroReset") private var gyroReset = true
    @AppStorage("px.operatingMode") private var operatingMode = 0
    @AppStorage("px.performanceOverlay") private var performanceOverlay = false
    @AppStorage("px.wifiLock") private var wifiLock = false
    @AppStorage("px.disableAudio") private var disableAudio = false
    @AppStorage("px.compatMode") private var compatMode = false

    var body: some View {
        Form {
            Section("Streaming") {
                PXOption(title: "Auflösung", summary: "Höhere Auflösung erfordert eine stabile und schnelle Verbindung.") {
                    Picker("Auflösung", selection: $prefs.resolutionIndex) {
                        Text("Beste (1080p)").tag(3)
                        Text("Hoch (720p)").tag(2)
                        Text("Standard (540p)").tag(1)
                        Text("Niedrig (360p)").tag(0)
                    }
                    .labelsHidden()
                    .onChange(of: prefs.resolutionIndex) { _ in prefs.save() }
                }

                PXOption(title: "Bildwiederholrate") {
                    Picker("FPS", selection: $prefs.fps) {
                        Text("60 FPS").tag(60)
                        Text("30 FPS").tag(30)
                    }
                    .labelsHidden()
                    .onChange(of: prefs.fps) { _ in prefs.save() }
                }

                PXOption(title: "Bitrate-Modus", summary: "Auto passt die Bitrate laufend an. Startwert beginnt mit dem Wert und passt weiter an. Manuell hält die Bitrate fest.") {
                    Picker("Bitrate-Modus", selection: $bitrateMode) {
                        Text("Auto").tag(0)
                        Text("Bitrate-Startwert").tag(1)
                        Text("Manuell").tag(2)
                    }
                    .labelsHidden()
                    .onChange(of: bitrateMode) { _ in applyBitrate() }
                }

                if bitrateMode != 0 {
                    PXOption(title: "Bitrate-Wert", summary: "Ein hoher Wert erfordert ein stabiles und schnelles Netzwerk.") {
                        HStack {
                            TextField("kbps", value: $bitrateValue, format: .number)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                            Text("kbps").foregroundColor(PXTheme.secondaryText)
                        }
                        .onChange(of: bitrateValue) { _ in applyBitrate() }
                    }
                }

                PXOption(title: "Automatische Remote-Verbindung", summary: "Experimentell: nutzt PSN-Anmeldedaten, um automatisch eine Internet-Verbindung aufzubauen.") {
                    Toggle("Automatische Remote-Verbindung", isOn: $automaticRemote).labelsHidden()
                }

                PXOption(title: "Videostream-Format", summary: "Legt fest, wie das Video den Bildschirm ausfüllt.") {
                    Picker("Videostream-Format", selection: $videoFormat) {
                        Text("An Bildschirm anpassen").tag(0)
                        Text("Vergrößert").tag(1)
                        Text("Gestreckt").tag(2)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Ambient-Hintergrund", summary: "Füllt den ungenutzten Bereich um das Video.") {
                    Picker("Ambient-Hintergrund", selection: $ambient) {
                        Text("Aus").tag(0)
                        Text("Ambient-Farben").tag(1)
                        Text("Unscharfes Video").tag(2)
                        Text("Ränder erweitern").tag(3)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Aktion bei Stream-Ende") {
                    Picker("Aktion bei Stream-Ende", selection: $terminationAction) {
                        Text("Nichts").tag(0)
                        Text("Menü anzeigen").tag(1)
                        Text("App beenden").tag(2)
                    }
                    .labelsHidden()
                }

                Toggle("Hotkey zum Schließen", isOn: $hotkeyClose)
                Toggle("Tastatur deaktivieren", isOn: $disableKeyboard)
                Toggle("Gyro-Reset aktivieren", isOn: $gyroReset)
                Toggle("Stream-Performance-Overlay", isOn: $performanceOverlay)
                Toggle("WLAN-Zugangspunkt fixieren", isOn: $wifiLock)
                Toggle("Audioverarbeitung deaktivieren", isOn: $disableAudio)
                Toggle("Stream-Kompatibilitätsmodus", isOn: $compatMode)

                PXOption(title: "Betriebsmodus") {
                    Picker("Betriebsmodus", selection: $operatingMode) {
                        Text("Normal").tag(0)
                        Text("Spielemodus").tag(1)
                    }
                    .labelsHidden()
                }
            }

            Section {
                Button("Einstellungen zurücksetzen", role: .destructive) {
                    prefs = StreamPreferences()
                    prefs.save()
                    bitrateMode = 1
                    bitrateValue = 50000
                    automaticRemote = false
                    videoFormat = 0
                    ambient = 0
                    terminationAction = 0
                    hotkeyClose = true
                    disableKeyboard = false
                    gyroReset = true
                    operatingMode = 0
                    performanceOverlay = false
                    wifiLock = false
                    disableAudio = false
                    compatMode = false
                }
            }
        }
        .navigationTitle("Streaming")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { applyBitrate() }
    }

    private func applyBitrate() {
        prefs.bitrate = bitrateMode == 0 ? 0 : min(200000, max(2000, bitrateValue))
        prefs.save()
    }
}

struct PXVideoSettingsView: View {
    @State private var prefs = StreamPreferences.load()
    @AppStorage("px.renderer") private var renderer = 1
    @AppStorage("px.decoder") private var decoder = 0
    @AppStorage("px.superRes") private var superRes = 0
    @AppStorage("px.forceHdr") private var forceHdr = false
    @AppStorage("px.renderingPreset") private var renderingPreset = 1
    @AppStorage("px.customShader") private var customShader = 0
    @AppStorage("px.customShaderName") private var customShaderName = ""
    @AppStorage("px.customShaderImportedText") private var importedShaderText = ""
    @State private var showShaderImporter = false
    @AppStorage("px.fsr1") private var fsr = 0
    @AppStorage("px.fsr1Sharpness") private var fsrSharpness = 0.2
    @AppStorage("px.hdr10") private var hdrOutput = false
    // 6143: absolute HDR brightness. PQ is absolute luminance and this stream
    // sits ~2x below the BT.2408 reference, so 1.0 is unchanged and 2.0 puts
    // sky/sun at panel level. Applied live by the renderer.
    @AppStorage("px.hdrLight") private var hdrLight = 1.0
    // 6144: the two knobs that decide the picture beyond HDR brightness:
    // which upscaler runs, and an on-screen A/B of it. px.metalFX is the
    // source of truth the renderer reads, so a UI change is not overwritten.
    @AppStorage("px.metalFX") private var metalFX = true
    @AppStorage("px.mfxSplit") private var mfxSplit = 0
    @AppStorage("px.srcPrim") private var srcPrim = 0
    @AppStorage("px.toneMode") private var toneMode = 1
    @AppStorage("px.hdrPeak") private var hdrPeak = 1000.0
    @AppStorage("px.hdrGamePeak") private var hdrGamePeak = 2000.0
    @AppStorage("px.hdrPaperWhite") private var hdrPaperWhite = 200.0
    @AppStorage("px.hdrBlack") private var hdrBlack = 0.0
    @AppStorage("px.deband") private var deband = true
    @AppStorage("px.debandStrength") private var debandStrength = 3.0
    @AppStorage("px.displayHz") private var displayHz = 60

    // Optional image-quality shaders (PXPlay custom-shader mechanism). All are
    // OFF by default; if one fails to parse the renderer falls back unchanged.
    private let pxCASShader = """
//!HOOK MAIN
//!BIND HOOKED
//!DESC PlayNation CAS (mild)

vec4 hook() {
    vec4 c = HOOKED_texOff(vec2( 0.0,  0.0));
    vec4 n = HOOKED_texOff(vec2( 0.0, -1.0));
    vec4 s = HOOKED_texOff(vec2( 0.0,  1.0));
    vec4 w = HOOKED_texOff(vec2(-1.0,  0.0));
    vec4 e = HOOKED_texOff(vec2( 1.0,  0.0));

    vec3 mn = min(min(n.rgb, s.rgb), min(w.rgb, e.rgb));
    vec3 mx = max(max(n.rgb, s.rgb), max(w.rgb, e.rgb));
    mn = min(mn, c.rgb);
    mx = max(mx, c.rgb);

    vec3 rcp = 1.0 / max(mx, vec3(1e-5));
    vec3 amp = clamp(min(mn, 1.0 - mx) * rcp, 0.0, 1.0);
    amp = sqrt(amp);

    vec3 wgt = amp * -0.12;
    vec3 res = (c.rgb + wgt * (n.rgb + s.rgb + w.rgb + e.rgb)) / (1.0 + 4.0 * wgt);
    return vec4(clamp(res, 0.0, 1.0), c.a);
}
"""

    private let pxFilmGrain = """
//!HOOK MAIN
//!BIND HOOKED
//!DESC PlayNation Filmkorn (dezent)

float px_hash(vec2 p) {
    vec3 p3 = fract(vec3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

vec4 hook() {
    vec4 c = HOOKED_tex(HOOKED_pos);
    float l = dot(c.rgb, vec3(0.2126, 0.7152, 0.0722));
    float g = px_hash(HOOKED_pos * HOOKED_size) - 0.5;
    float amp = 0.02 * (0.4 + 0.6 * l);
    return vec4(clamp(c.rgb + g * amp, 0.0, 1.0), c.a);
}
"""

    private let pxAdaptiveSharpen = """
// Adaptive sharpen - version 2021-10-17 (bacondither / igv), mild preset
//!HOOK OUTPUT
//!BIND HOOKED
//!DESC adaptive-sharpen

#define curve_height    0.5
#define overshoot_ctrl  false
#define curveslope      0.5
#define L_compr_low     0.167
#define L_compr_high    0.334
#define D_compr_low     0.250
#define D_compr_high    0.500
#define scale_lim       0.1
#define scale_cs        0.056
#define pm_p            1.0

#define max4(a,b,c,d)  ( max(max(a, b), max(c, d)) )
#define soft_if(a,b,c) ( sat((a + b + c + 0.056/2.5)/(maxedge + 0.03/2.5) - 0.85) )
#define soft_lim(v,s)  ( sat(abs(v/s)*(27.0 + pow(v/s, 2.0))/(27.0 + 9.0*pow(v/s, 2.0)))*s )
#define wpmean(a,b,w)  ( pow(w*pow(abs(a), pm_p) + abs(1.0-w)*pow(abs(b), pm_p), (1.0/pm_p)) )
#define get(x,y)       ( HOOKED_texOff(vec2(x, y)).rgb )
#define sat(x)         ( clamp(x, 0.0, 1.0) )
#define dxdy(val)      ( length(fwidth(val)) )
#define CtL(RGB)       ( sqrt(dot(sat(RGB)*sat(RGB), vec3(0.2126, 0.7152, 0.0722))) )
#define b_diff(pix)    ( (blur-luma[pix])*(blur-luma[pix]) )

vec4 hook() {
    vec3 c[25] = vec3[](get( 0, 0), get(-1,-1), get( 0,-1), get( 1,-1), get(-1, 0),
                        get( 1, 0), get(-1, 1), get( 0, 1), get( 1, 1), get( 0,-2),
                        get(-2, 0), get( 2, 0), get( 0, 2), get( 0, 3), get( 1, 2),
                        get(-1, 2), get( 3, 0), get( 2, 1), get( 2,-1), get(-3, 0),
                        get(-2, 1), get(-2,-1), get( 0,-3), get( 1,-2), get(-1,-2));
    float e[13] = float[](dxdy(c[0]),  dxdy(c[1]),  dxdy(c[2]),  dxdy(c[3]),  dxdy(c[4]),
                          dxdy(c[5]),  dxdy(c[6]),  dxdy(c[7]),  dxdy(c[8]),  dxdy(c[9]),
                          dxdy(c[10]), dxdy(c[11]), dxdy(c[12]));
    float luma[25] = float[](CtL(c[0]), CtL(c[1]), CtL(c[2]), CtL(c[3]), CtL(c[4]), CtL(c[5]), CtL(c[6]),
                             CtL(c[7]),  CtL(c[8]),  CtL(c[9]),  CtL(c[10]), CtL(c[11]), CtL(c[12]),
                             CtL(c[13]), CtL(c[14]), CtL(c[15]), CtL(c[16]), CtL(c[17]), CtL(c[18]),
                             CtL(c[19]), CtL(c[20]), CtL(c[21]), CtL(c[22]), CtL(c[23]), CtL(c[24]));
    float c0_Y = luma[0];
    float blur = (2.0 * (luma[2]+luma[4]+luma[5]+luma[7]) + (luma[1]+luma[3]+luma[6]+luma[8]) + 4.0 * luma[0]) / 16.0;
    float c_comp = sat(0.266666681f + 0.9*exp2(blur * blur * -7.4));
    float edge = ( 1.38*b_diff(0)
                 + 1.15*(b_diff(2) + b_diff(4) + b_diff(5) + b_diff(7))
                 + 0.92*(b_diff(1) + b_diff(3) + b_diff(6) + b_diff(8))
                 + 0.23*(b_diff(9) + b_diff(10) + b_diff(11) + b_diff(12)) ) * c_comp;
    vec2 cs = vec2(L_compr_low, D_compr_low);
    const vec3 w1 = vec3(0.5, 1.0, 1.41421356237);
    const vec3 w2 = vec3(0.86602540378, 1.0, 0.54772255751);
    vec3 dW = pow(mix( w1, w2, sat(2.4*edge - 0.82)), vec3(2.0));
    float modif_e0 = 3.0 * e[0] + 0.02/2.5;
    float weights[12] = float[](( min(modif_e0/e[1],  dW.y) ), ( dW.x ),
                                ( min(modif_e0/e[3],  dW.y) ), ( dW.x ), ( dW.x ),
                                ( min(modif_e0/e[6],  dW.y) ), ( dW.x ),
                                ( min(modif_e0/e[8],  dW.y) ), ( min(modif_e0/e[9],  dW.z) ),
                                ( min(modif_e0/e[10], dW.z) ), ( min(modif_e0/e[11], dW.z) ),
                                ( min(modif_e0/e[12], dW.z) ));
    weights[0] = (max(max((weights[8]  + weights[9])/4.0,  weights[0]), 0.25) + weights[0])/2.0;
    weights[2] = (max(max((weights[8]  + weights[10])/4.0, weights[2]), 0.25) + weights[2])/2.0;
    weights[5] = (max(max((weights[9]  + weights[11])/4.0, weights[5]), 0.25) + weights[5])/2.0;
    weights[7] = (max(max((weights[10] + weights[11])/4.0, weights[7]), 0.25) + weights[7])/2.0;
    float lowthrsum = 0.0;
    float weightsum = 0.0;
    float neg_laplace = 0.0;
    for (int pix = 0; pix < 12; ++pix) {
        float lowthr = sat((20.*4.5*c_comp*e[pix + 1] - 0.221));
        neg_laplace += luma[pix+1] * luma[pix+1] * weights[pix] * lowthr;
        weightsum += weights[pix] * lowthr;
        lowthrsum += lowthr / 12.0;
    }
    neg_laplace = sqrt(neg_laplace / weightsum);
    float sharpen_val = curve_height/(curve_height*curveslope*edge + 0.625);
    float sharpdiff = (c0_Y - neg_laplace)*(lowthrsum*sharpen_val + 0.01);
    float temp;
    for (int i1 = 0; i1 < 24; i1 += 2) {
        temp = luma[i1];
        luma[i1] = min(luma[i1], luma[i1+1]);
        luma[i1+1] = max(temp, luma[i1+1]);
    }
    for (int i2 = 24; i2 > 0; i2 -= 2) {
        temp = luma[0];
        luma[0] = min(luma[0], luma[i2]);
        luma[i2] = max(temp, luma[i2]);
        temp = luma[24];
        luma[24] = max(luma[24], luma[i2-1]);
        luma[i2-1] = min(temp, luma[i2-1]);
    }
    float min_dist = min(abs(luma[24] - c0_Y), abs(c0_Y - luma[0]));
    min_dist = min(min_dist, scale_lim*(1.0 - scale_cs) + min_dist*scale_cs);
    sharpdiff = wpmean(max(sharpdiff, 0.0), soft_lim( max(sharpdiff, 0.0), min_dist ), cs.x )
              - wpmean(min(sharpdiff, 0.0), soft_lim( min(sharpdiff, 0.0), min_dist ), cs.y );
    float sharpdiff_lim = sat(c0_Y + sharpdiff) - c0_Y;
    return vec4(sharpdiff_lim + c[0], HOOKED_texOff(0).a);
}
"""
    @AppStorage("px.vsync") private var vsync = true
    @AppStorage("px.framePacing") private var framePacing = 1
    @AppStorage("px.frameGeneration") private var frameGeneration = 0
    @AppStorage("px.framePresentation") private var framePresentation = 0
    @AppStorage("px.errorConcealment") private var errorConcealment = true
    @AppStorage("px.bitstreamParsing") private var bitstreamParsing = true
    @AppStorage("px.softwareFallback") private var softwareFallback = false
    @AppStorage("px.antiAliasing") private var antiAliasing = true
    @AppStorage("px.photoreal") private var photoreal = true
    @AppStorage("px.prCAS") private var prCAS = 0.30
    @AppStorage("px.prGrain") private var prGrain = 0.015
    @AppStorage("px.prSat") private var prSat = 1.06
    @AppStorage("px.prContrast") private var prContrast = 1.06
    @AppStorage("px.prGamma") private var prGamma = 0.90
    @AppStorage("px.cas") private var casSharp = 0.25
    @AppStorage("px.fgFallback") private var fgFallback = 1
    @AppStorage("px.upscaler") private var upscalerMode = 1

    private var hevc: Bool {
        get { prefs.codec == 1 || prefs.codec == 2 }
        nonmutating set {
            prefs.codec = newValue ? (hdr ? 2 : 1) : 0
            prefs.save()
        }
    }

    private var hdr: Bool {
        get { prefs.codec == 2 }
        nonmutating set {
            prefs.codec = newValue ? 2 : (hevc ? 1 : 0)
            prefs.save()
        }
    }

    private func applyShader(_ text: String) {
        UserDefaults.standard.set(text, forKey: "px.customShaderText")
    }

    private func applyGTAPreset() {
        // GTA 6 HDR calculator logic: Max Brightness ~= 2x display peak,
        // Paper White ~= 200 nits (slider ~35), Black ~= 20 (Mini-LED/OLED).
        // iPad Pro M1 (iPad13,8) is Mini-LED with ~1600 nits peak.
        hdrPeak = 1600
        hdrGamePeak = 3200
        hdrPaperWhite = 200
        hdrBlack = 20
        toneMode = 0 // HGIG: static, game-calibrated
        hdrOutput = true
    }

    /// 6084: one-tap reference presets. PXPlay only has the libplacebo HQ preset
    /// plus FSR, no color/tone sliders; the stream's HDR peak is ~1000 nits.
    /// Source == target avoids a second tone-mapping stage and reproduces the
    /// photoreal 6054 look. "Dunkler" = same without highlight headroom.
    private func applyHdrReference(source: Double, target: Double) {
        hdrPeak = target
        hdrGamePeak = source
        hdrPaperWhite = 0
        hdrBlack = 20
        fsrSharpness = 0.15
        toneMode = 0
        hdrOutput = true
    }

    var body: some View {
        Form {
            Section("Video") {
                PXOption(title: "Video Rendering-Engine", summary: "Auf iOS ist Metal die native Rendering-Engine.") {
                    Picker("Video Rendering-Engine", selection: $renderer) {
                        Text("Auto").tag(0)
                        Text("Metal").tag(1)
                        Text("OpenGL").tag(2)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Video-Decoder", summary: "Auto Hardware wählt den besten verfügbaren Decoder.") {
                    Picker("Video-Decoder", selection: $decoder) {
                        Text("Auto Hardware").tag(0)
                        Text("Software").tag(1)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Upscaling (Super Resolution)", summary: "MagicSR ist experimentell (Metal, 2x, ohne PXPlay-Libplacebo-Farbpipeline). Default: Keine Skalierung.") {
                    Picker("Upscaling", selection: $superRes) {
                        Text("Keine Skalierung").tag(0)
                        Text("1440p (2K)").tag(1)
                        Text("2160p (4K)").tag(2)
                        Text("MagicSR Speed (2x, experimentell)").tag(3)
                        Text("MagicSR Balanced (2x, experimentell)").tag(4)
                    }
                    .labelsHidden()
                }

                Toggle("HEVC Video Decoder", isOn: Binding(get: { hevc }, set: { hevc = $0 }))
                // 6174: ein HDR-Schalter statt zwei. Vorher gab es "HDR" (Codec)
                // und "HDR10-Ausgabe (Renderer)" getrennt; damit konnte der
                // Stream HDR sein, waehrend die Ausgabe SDR war (oder umgekehrt)
                // und das Bild wurde mit der falschen Kurve angezeigt. Jetzt
                // setzen beide Seiten denselben Zustand: Codec 2/HDR10 + PQ-Layer
                // an, oder Codec 1 + 8-bit-SDR + sRGB-Layer.
                Toggle("HDR (PS5)", isOn: Binding(
                    get: { hdrOutput },
                    set: { on in
                        hdrOutput = on
                        hdr = on
                    }))
                Toggle("HDR erzwingen", isOn: $forceHdr)
                PXOption(title: "Upscaler", summary: "MetalFX (Metal) ist der schärfere und schnellere Skalierer: 1920×1080 → 2732×1536, gemessen +107 % Detail gegenüber EWA bei gleicher Geometrie. Aus = libplacebo EWA.") {
                    Toggle("MetalFX verwenden", isOn: $metalFX)
                }
                // 6176: quality mode. MetalFX Spatial has no temporal part and
                // sharpens inside the scaler, which makes an 8-10 Mbit stream
                // sparkle; EWA Lanczos resamples cleanly at output resolution.
                PXOption(title: "Qualität oder 120 Hz", summary: "EWA = beste Bildqualität (echtes Lanczos, kein Schärfen im Skalierer, 60 Hz). MetalFX = flüssiger mit 120 Hz-Zwischenbildern, aber körniger auf Gras und Blättern. Wirkt sofort.") {
                    Picker("Upscaler-Modus", selection: $upscalerMode) {
                        Text("EWA (Qualität)").tag(1)
                        Text("MetalFX (120 Hz)").tag(0)
                    }
                    .pickerStyle(.segmented)
                }
                if metalFX {
                    Picker("Upscaler-Vergleich", selection: $mfxSplit) {
                        Text("Aus").tag(0)
                        Text("Links EWA · rechts MetalFX").tag(1)
                    }
                    .pickerStyle(.segmented)
                }
                // 6149: the HDR stream declares a BT.2020 container, but a game
                // render usually carries Rec.709 colour. Uncorrected that shows
                // as a grey, desaturated sky. Live switch, no reconnect.
                PXOption(title: "HDR-Farbraum der Quelle", summary: "BT.2020 = wie die PS5 den Container meldet. BT.709 = Farben werden in den BT.2020-Layer hochgerechnet (kräftigerer Himmel). Wirkt sofort.") {
                    Picker("HDR-Quellfarbraum", selection: $srcPrim) {
                        Text("BT.2020 (Container)").tag(0)
                        Text("BT.709 (Spiel-Render)").tag(1)
                    }
                    .pickerStyle(.segmented)
                }
                if hdrOutput {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("HDR-Licht")
                            Slider(value: $hdrLight, in: 0.5...1.6, step: 0.1)
                            Text(String(format: "%.1f×", hdrLight))
                                .monospacedDigit()
                                .frame(width: 46, alignment: .trailing)
                        }
                        Text("1,0× = unverändert. Die PS5 liefert ca. 2× unter der HDR-Referenz; 2,0× bringt Himmel und Sonne auf das Niveau des Panels. Wirkt sofort, ohne Reconnect.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // Alles live als Schalter (keine Dropdowns).
                Toggle("HGIG (statisch)", isOn: Binding(
                    get: { toneMode == 0 },
                    set: { toneMode = $0 ? 0 : 1 }))
                Toggle("PXPlay-Tonemapping", isOn: Binding(
                    get: { toneMode == 2 },
                    set: { toneMode = $0 ? 2 : 1 }))
                // Beide aus = DTM (dynamisch pro Szene).

                // 6182: this switch did nothing (read, but no AA stage exists in
                // the MetalFX or the EWA path). Hidden instead of pretending.
                // Toggle("Anti-Aliasing (weiches Upscaling)", isOn: $antiAliasing)

                // 6175: sharpening on the upscaled image (the stream itself is
                // never sharpened harder now) and the frame-gen fallback.
                // 6179: label above the slider - in an HStack the two labels
                // squeezed the slider down to a few pixels, so it could not be
                // dragged at all.
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Schärfe nach Upscaling")
                        Spacer()
                        Text("\(Int(casSharp * 100)) %")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $casSharp, in: 0...1)
                    Text("0 % = weich, 25 % = Standard, über 50 % beginnt es zu kanten. Wirkt in beiden Upscalern sofort.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Frame Generation ohne Doppelbilder", isOn: Binding(
                    get: { fgFallback != 0 },
                    set: { fgFallback = $0 ? 1 : 0 }))

                Toggle("Photoreal-Shader", isOn: $photoreal)
                if photoreal {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("CAS-Detail")
                            Slider(value: $prCAS, in: 0...1)
                            Text("\(Int(prCAS * 100))%")
                        }
                        HStack {
                            Text("Filmkorn")
                            Slider(value: $prGrain, in: 0...0.05)
                            Text(String(format: "%.3f", prGrain))
                        }
                        HStack {
                            Text("Sättigung")
                            Slider(value: $prSat, in: 0.8...1.3)
                            Text(String(format: "%.2f", prSat))
                        }
                        HStack {
                            Text("Kontrast")
                            Slider(value: $prContrast, in: 0.8...1.3)
                            Text(String(format: "%.2f", prContrast))
                        }
                        HStack {
                            Text("Schatten/Helligkeit")
                            Slider(value: $prGamma, in: 0.7...1.3)
                            Text(String(format: "%.2f", prGamma))
                        }
                    }
                }

                PXOption(title: "HDR-Kalibrierung (live)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Stepper("Display-Peak: \(Int(hdrPeak)) nits", value: $hdrPeak, in: 500...3000, step: 50)
                        Stepper("Game-Peak: \(Int(hdrGamePeak)) nits", value: $hdrGamePeak, in: 500...4000, step: 50)
                        Stepper("Paper White: \(Int(hdrPaperWhite)) nits", value: $hdrPaperWhite, in: 0...400, step: 5)
                        Stepper("Black (GTA): \(Int(hdrBlack))", value: $hdrBlack, in: 0...100, step: 1)
                        Button("GTA-6-Preset (Calculator)") { applyGTAPreset() }
                        Button("PXPlay-Referenz (1000/1000)") { applyHdrReference(source: 1000, target: 1000) }
                        Button("Dunkler (800/800)") { applyHdrReference(source: 800, target: 800) }
                    }
                }

                Toggle("Deband (PXPlay)", isOn: $deband)
                if deband {
                    Stepper("Deband-Stärke: \(String(format: "%.1f", debandStrength))",
                            value: $debandStrength, in: 0.5...8, step: 0.5)
                }

                Toggle("120 Hz (ProMotion)", isOn: Binding(
                    get: { displayHz == 120 },
                    set: { displayHz = $0 ? 120 : 60 }))

                // 6182: FSR1 lives in the renderer's "no photoreal" branch, so
                // with the Photoreal shader on it is ignored completely. Only
                // offer it when it can actually run.
                if !photoreal {
                    Toggle("FSR1 (EASU+RCAS)", isOn: Binding(
                        get: { fsr != 0 },
                        set: { fsr = $0 ? 1 : 0 }))

                    if fsr != 0 {
                        PXOption(title: "FSR Schärfe", summary: "PXPlay-Standard: 20 %.") {
                            HStack {
                                Slider(value: $fsrSharpness, in: 0...1)
                                Text("\(Int(fsrSharpness * 100))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(PXTheme.secondaryText)
                                    .frame(width: 42, alignment: .trailing)
                            }
                        }
                    }
                }

                PXOption(title: "Videoqualität (live)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Hohe Qualität (HQ)", isOn: Binding(
                            get: { renderingPreset == 1 || renderingPreset == 3 },
                            set: { renderingPreset = $0 ? 1 : 0 }))
                        Toggle("Sehr hohe Qualität", isOn: Binding(
                            get: { renderingPreset == 3 },
                            set: { renderingPreset = $0 ? 3 : 1 }))
                        Toggle("Performance", isOn: Binding(
                            get: { renderingPreset == 2 },
                            set: { renderingPreset = $0 ? 2 : 1 }))
                    }
                }

                PXOption(title: "Bildqualität-Shader", summary: "Optionaler Shader nach FSR (PXPlay-Custom-Shader). Default aus; bei Fehler bleibt das Bild unverändert.") {
                    Picker("Bildqualität-Shader", selection: $customShader) {
                        Text("Kein Shader").tag(0)
                        Text("CAS (mild)").tag(1)
                        Text("Adaptive Sharpen").tag(2)
                        Text("Filmkorn (dezent)").tag(3)
                        if !customShaderName.isEmpty {
                            Text(customShaderName).tag(4)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: customShader) { value in
                        switch value {
                        case 1: applyShader(pxCASShader)
                        case 2: applyShader(pxAdaptiveSharpen)
                        case 3: applyShader(pxFilmGrain)
                        case 4:
                            if !importedShaderText.isEmpty {
                                UserDefaults.standard.set(importedShaderText, forKey: "px.customShaderText")
                            }
                        default: break
                        }
                    }
                }

                Button("Shader importieren (.hook)") { showShaderImporter = true }

                Toggle("Vsync", isOn: $vsync)

                PXOption(title: "Frame Pacing") {
                    Picker("Frame Pacing", selection: $framePacing) {
                        Text("Aus").tag(0)
                        Text("Minimale Latenz").tag(1)
                        Text("Ausgeglichen").tag(2)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Frame Generation") {
                    Picker("Frame Generation", selection: $frameGeneration) {
                        Text("Aus").tag(0)
                        Text("Aktiviert").tag(1)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Frame-Präsentation") {
                    Picker("Frame-Präsentation", selection: $framePresentation) {
                        Text("VSync").tag(0)
                        Text("Sofort").tag(1)
                    }
                    .labelsHidden()
                }

                Toggle("Fehlerverdeckung", isOn: $errorConcealment)
                // 6182: Bitstream-Parsing was never read by the decoder - it did
                // nothing at all. Hidden instead of pretending.
                // Toggle("Bitstream-Parsing", isOn: $bitstreamParsing)
                Toggle("Software-Decoder-Fallback", isOn: $softwareFallback)
            }

            Section {
                Button("Einstellungen zurücksetzen", role: .destructive) {
                    prefs = StreamPreferences()
                    prefs.save()
                    renderer = 0
                    decoder = 0
                    superRes = 0
                    forceHdr = false
                    renderingPreset = 0
                    customShader = 0
                    fsr = 0
                    fsrSharpness = 0.2
                    vsync = true
                    framePacing = 1
                    frameGeneration = 0
                    framePresentation = 0
                    errorConcealment = true
                    bitstreamParsing = true
                    softwareFallback = false
                }
            }
        }
        .navigationTitle("Video")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showShaderImporter, allowedContentTypes: [.text, .data]) { result in
            if case .success(let url) = result {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    importedShaderText = text
                    UserDefaults.standard.set(text, forKey: "px.customShaderText")
                    customShaderName = url.lastPathComponent
                    customShader = 4
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

// MARK: - Smaller PXPlay categories

struct PXAudioSettingsView: View {
    @AppStorage("px.disableAudio") private var disableAudio = false
    @State private var prefs = StreamPreferences.load()

    var body: some View {
        Form {
            Section("Audio") {
                Toggle("Audioverarbeitung deaktivieren", isOn: $disableAudio)
                PXOption(title: "Lautstärke") {
                    Slider(value: Binding(
                        get: { Double(prefs.rumbleIntensity) / 100.0 },
                        set: { prefs.rumbleIntensity = Int($0 * 100); prefs.save() }
                    ), in: 0...1)
                }
            }
        }
        .navigationTitle("Audio")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXGamepadSettingsView: View {
    @State private var prefs = StreamPreferences.load()

    var body: some View {
        Form {
            Section("Gamepad") {
                Toggle("Vibration aktivieren", isOn: Binding(
                    get: { prefs.rumbleEnabled },
                    set: { prefs.rumbleEnabled = $0; prefs.save() }
                ))
                Toggle("Adaptive Trigger", isOn: Binding(
                    get: { prefs.adaptiveTriggersEnabled },
                    set: { prefs.adaptiveTriggersEnabled = $0; prefs.save() }
                ))
                Toggle("Touch-Haptik", isOn: Binding(
                    get: { prefs.touchHapticsEnabled },
                    set: { prefs.touchHapticsEnabled = $0; prefs.save() }
                ))
                PXOption(title: "Vibrationsstärke") {
                    Slider(value: Binding(
                        get: { Double(prefs.rumbleIntensity) / 300.0 },
                        set: { prefs.rumbleIntensity = Int($0 * 300); prefs.save() }
                    ), in: 0...1)
                }
            }
        }
        .navigationTitle("Gamepad")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXKeyboardSettingsView: View {
    @AppStorage("px.useKeyboardAsGamepad") private var useKeyboardAsGamepad = false

    var body: some View {
        Form {
            Section("Tastatur") {
                Toggle("Tastatur als Gamepad verwenden", isOn: $useKeyboardAsGamepad)
            }
        }
        .navigationTitle("Tastatur")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXUISettingsView: View {
    @State private var prefs = StreamPreferences.load()

    var body: some View {
        Form {
            Section("Oberfläche") {
                Toggle("On-Screen-Controller", isOn: Binding(
                    get: { prefs.onScreenControlsEnabled },
                    set: { prefs.onScreenControlsEnabled = $0; prefs.save() }
                ))
                Toggle("Nur Touchpad-Leiste", isOn: Binding(
                    get: { prefs.touchpadOnlyEnabled },
                    set: { prefs.touchpadOnlyEnabled = $0; prefs.save() }
                ))
                Toggle("Performance-Overlay", isOn: Binding(
                    get: { prefs.streamStatsOverlayEnabled },
                    set: { prefs.streamStatsOverlayEnabled = $0; prefs.save() }
                ))
                Toggle("Cross/Moon tauschen", isOn: Binding(
                    get: { prefs.swapCrossMoon },
                    set: { prefs.swapCrossMoon = $0; prefs.save() }
                ))
            }
        }
        .navigationTitle("Oberfläche")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXExperimentalSettingsView: View {
    @AppStorage("px.alwaysRequestKeyFrame") private var alwaysRequestKeyFrame = false
    @AppStorage("px.gamepadRefreshRate") private var gamepadRefreshRate = 1
    @AppStorage("px.bufferedFrames") private var bufferedFrames = 1

    var body: some View {
        Form {
            Section("Experimentell") {
                Toggle("Immer einen Keyframe anfordern", isOn: $alwaysRequestKeyFrame)
                PXOption(title: "Aktualisierungsrate des Gamepads") {
                    Picker("Gamepad-Refresh", selection: $gamepadRefreshRate) {
                        Text("Niedrig").tag(0)
                        Text("Mittel").tag(1)
                        Text("Hoch").tag(2)
                    }
                    .labelsHidden()
                }
                PXOption(title: "Gepufferte Videobilder") {
                    Picker("Gepufferte Videobilder", selection: $bufferedFrames) {
                        Text("Wenige").tag(0)
                        Text("Mittel").tag(1)
                        Text("Viele").tag(2)
                    }
                    .labelsHidden()
                }
            }
        }
        .navigationTitle("Experimentell")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct PXInGameSettingsView: View {
    var body: some View {
        List {
            Section {
                PXBestSettingsButton()
            }
            NavigationLink("Streaming") { PXStreamingSettingsView() }
            NavigationLink("Video & Bildfilter") { PXVideoSettingsView() }
            NavigationLink("Audio") { PXAudioSettingsView() }
            NavigationLink("Gamepad") { PXGamepadSettingsView() }
            NavigationLink("Tastatur") { PXKeyboardSettingsView() }
            NavigationLink("Oberfläche") { PXUISettingsView() }
            NavigationLink("Experimentell") { PXExperimentalSettingsView() }
            NavigationLink("Logging") { PXLoggingSettingsView() }
        }
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .navigationTitle("Einstellungen")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}

struct PXLoggingSettingsView: View {
    @State private var prefs = StreamPreferences.load()

    var body: some View {
        Form {
            Section("Logging") {
                Toggle("Ausführliches Logging", isOn: Binding(
                    get: { prefs.logVerbose },
                    set: { prefs.logVerbose = $0; prefs.save() }
                ))
            }
        }
        .navigationTitle("Logging")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(PXBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}
