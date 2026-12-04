// PlayNation main screen built from the PXPlay FXML layouts.

import SwiftUI
import Combine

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
    d.set(0, forKey: "px.superRes")
    d.set(false, forKey: "px.forceHdr")
    d.set(1, forKey: "px.renderingPreset")
    d.set(0, forKey: "px.customShader")
    d.set(2, forKey: "px.fsr")
    d.set(2, forKey: "px.fsrSharpening")
    d.set(true, forKey: "px.vsync")
    d.set(1, forKey: "px.framePacing")
    d.set(0, forKey: "px.frameGeneration")
    d.set(0, forKey: "px.framePresentation")
    d.set(true, forKey: "px.errorConcealment")
    d.set(true, forKey: "px.bitstreamParsing")
    d.set(false, forKey: "px.softwareFallback")

    d.set(0.25, forKey: "px.sharpness")
    d.set(0.15, forKey: "px.texture")
    d.set(0.10, forKey: "px.denoise")

    d.set(false, forKey: "px.useKeyboardAsGamepad")
    d.set(false, forKey: "px.alwaysRequestKeyFrame")
    d.set(1, forKey: "px.gamepadRefreshRate")
    d.set(1, forKey: "px.bufferedFrames")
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
            Text("1080p, 60 FPS, 100 Mbit, HEVC + HDR, Schärfe 30 %, Texturtiefe 20 %, Entrauschung 12 %.")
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
    @AppStorage("px.fsr") private var fsr = 2
    @AppStorage("px.fsrSharpening") private var fsrSharpening = 2
    @AppStorage("px.vsync") private var vsync = true
    @AppStorage("px.framePacing") private var framePacing = 1
    @AppStorage("px.frameGeneration") private var frameGeneration = 0
    @AppStorage("px.framePresentation") private var framePresentation = 0
    @AppStorage("px.errorConcealment") private var errorConcealment = true
    @AppStorage("px.bitstreamParsing") private var bitstreamParsing = true
    @AppStorage("px.softwareFallback") private var softwareFallback = false
    @AppStorage("px.sharpness") private var sharpness = 0.25
    @AppStorage("px.texture") private var texture = 0.15
    @AppStorage("px.denoise") private var denoise = 0.10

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

                PXOption(title: "Superauflösung") {
                    Picker("Superauflösung", selection: $superRes) {
                        Text("Deaktiviert").tag(0)
                        Text("Auf 2K hochskalieren").tag(1)
                        Text("Auf 4K hochskalieren").tag(2)
                    }
                    .labelsHidden()
                }

                Toggle("HEVC Video Decoder", isOn: Binding(get: { hevc }, set: { hevc = $0 }))
                Toggle("HDR", isOn: Binding(get: { hdr }, set: { hdr = $0 }))
                Toggle("HDR erzwingen", isOn: $forceHdr)

                PXOption(title: "Videoqualität") {
                    Picker("Videoqualität", selection: $renderingPreset) {
                        Text("Standard").tag(0)
                        Text("Hohe Qualität").tag(1)
                        Text("Performance").tag(2)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Eigener Shader") {
                    Picker("Eigener Shader", selection: $customShader) {
                        Text("Kein Shader").tag(0)
                    }
                    .labelsHidden()
                }

                Button("Shader importieren") { }

                PXOption(title: "Superauflösung (AMD FSR 1.0)") {
                    Picker("FSR", selection: $fsr) {
                        Text("Aus").tag(0)
                        Text("Aktiviert").tag(1)
                        Text("Aktiviert (Erweitert)").tag(2)
                    }
                    .labelsHidden()
                }

                PXOption(title: "Schärfe") {
                    Picker("Schärfe", selection: $fsrSharpening) {
                        Text("Aus").tag(0)
                        Text("Niedrig").tag(1)
                        Text("Mittel").tag(2)
                        Text("Hoch").tag(3)
                    }
                    .labelsHidden()
                }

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
                Toggle("Bitstream-Parsing", isOn: $bitstreamParsing)
                Toggle("Software-Decoder-Fallback", isOn: $softwareFallback)
            }

            Section("Bildfilter (echte Post-Processing-Filter)") {
                PXOption(title: "Schärfe", summary: "Schärft das dekodierte Bild. Höhere Werte holen Details aus Texturen, zu viel erzeugt Halos.") {
                    HStack {
                        Slider(value: $sharpness, in: 0...1)
                        Text("\(Int(sharpness * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(PXTheme.secondaryText)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                PXOption(title: "Texturtiefe", summary: "Lokaler Kontrast für Oberflächen. Macht Stein, Stoff und Metall plastischer, ohne das ganze Bild härter.") {
                    HStack {
                        Slider(value: $texture, in: 0...1)
                        Text("\(Int(texture * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(PXTheme.secondaryText)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                PXOption(title: "Entrauschung", summary: "Entfernt Kompressionsrauschen, bevor geschärft wird. Zu viel glättet feine Texturen.") {
                    HStack {
                        Slider(value: $denoise, in: 0...1)
                        Text("\(Int(denoise * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(PXTheme.secondaryText)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                Button("Bildfilter zurücksetzen") {
                    sharpness = 0
                    texture = 0
                    denoise = 0
                }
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
                    fsrSharpening = 0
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
    @Environment(\.dismiss) private var dismiss
    @State private var autoDismissTask: Task<Void, Never>?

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
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            autoDismissTask?.cancel()
            autoDismissTask = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled {
                    dismiss()
                }
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
        }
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
