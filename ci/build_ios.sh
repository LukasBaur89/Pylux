#!/usr/bin/env bash
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode_26.3.app}
set -euo pipefail
export BUILD_NUM="${BUILD_NUM:-$(date +%s)}"
# iOS verweigert Downgrades: immer ueber der installierten Version bleiben.
if [ "$BUILD_NUM" -lt 2070 ] 2>/dev/null; then BUILD_NUM=2070; fi
echo "=== PXSharp Build $BUILD_NUM ==="

echo "--- Submodules (sr.ht über GitHub-Mirror) ---"
git config --global url."https://github.com/thestr4ng3r/jerasure".insteadOf "https://git.sr.ht/~thestr4ng3r/jerasure"
git config --global url."https://github.com/thestr4ng3r/gf-complete".insteadOf "https://git.sr.ht/~thestr4ng3r/gf-complete"
git submodule update --init --recursive             third-party/jerasure third-party/gf-complete third-party/nanopb third-party/curl

echo "--- Branding und Renderer ---"
set -e

# --- Renderer -------------------------------------------------------------
cat > ios/Pylux/Views/StreamVideoView.swift <<'SWIFT_SOURCE_EOF'
// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// SwiftUI view for displaying decoded video stream
//
// PATCH: Metal/CoreImage render path with Lanczos scaling + sharpening.
//
// Only this file needs to be replaced. The decoder keeps feeding the
// AVSampleBufferDisplayLayer (Picture-in-Picture stays alive); the subclass
// below intercepts every enqueued sample and hands the CVPixelBuffer to the
// Metal view sitting on top.
//
// Tunables: see the constants at the top of StreamVideoUIView.

import SwiftUI
import AVFoundation
import CoreImage
import CoreVideo
import Metal
import MetalFX
import MetalKit
import Network
import VideoToolbox
import os.log

private let videoViewLog = OSLog(subsystem: "com.pylux.stream", category: "StreamVideoView")

struct StreamVideoView: UIViewRepresentable {
    let aspectRatio: CGFloat
    var displayMode: DisplayMode = .fit
    var onViewCreated: ((StreamVideoUIView) -> Void)?

    init(aspectRatio: CGFloat = 16.0 / 9.0, displayMode: DisplayMode = .fit, onViewCreated: ((StreamVideoUIView) -> Void)? = nil) {
        self.aspectRatio = aspectRatio
        self.displayMode = displayMode
        self.onViewCreated = onViewCreated
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(aspectRatio: aspectRatio)
    }

    func makeUIView(context: Context) -> StreamVideoUIView {
        let view = StreamVideoUIView()
        view.coordinator = context.coordinator
        view.setupDisplayLayer()
        view.updateVideoGravity(displayMode)
        onViewCreated?(view)
        return view
    }

    func updateUIView(_ uiView: StreamVideoUIView, context: Context) {
        context.coordinator.aspectRatio = aspectRatio
        uiView.updateVideoGravity(displayMode)
    }

    class Coordinator {
        var aspectRatio: CGFloat
        var lastLoggedBounds: CGRect?
        init(aspectRatio: CGFloat) { self.aspectRatio = aspectRatio }
    }
}

/// Intercepts sample buffers before they reach the display layer.
final class SharpeningDisplayLayer: AVSampleBufferDisplayLayer {
    weak var frameSink: StreamVideoUIView?
    /// true = unser Metal-Bild wird gezeigt. Dann braucht Apples eigener
    /// Anzeiger fast keine Bilder mehr.
    var metalDraws = false
    private(set) var sentToApple = 0
    private(set) var dropped = 0
    private(set) var skipped = 0
    private var flushCounter = 0

    override func enqueue(_ sampleBuffer: CMSampleBuffer) {
        // ZURUECKGENOMMEN: Der Versuch, hier Bilder wegzulassen, hat den
        // Dekoder angehalten -- das Bild wurde schwarz. Der Anzeiger bekommt
        // wieder jedes Bild, genau wie vorher. Speicher wird woanders
        // behandelt (Bremse im Renderer).
        if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameSink?.enqueueFrame(imageBuffer)
        }
        // ---- Schalter fuer den Speicher-Test (Standard: aus) -------------
        // pxSharpAvSkip: Anzeiger ganz ueberspringen, solange unser eigenes Bild
        // gezeichnet wird. Wenn der Anzeiger nicht sichtbar ist, haelt er
        // sonst Bilder fest.
        if metalDraws, UserDefaults.standard.bool(forKey: "pxSharpAvSkip") {
            skipped += 1
            if skipped % 60 == 0 { UserDefaults.standard.set(skipped, forKey: "pxSharpAvSkipped") }
            return
        }
        // pxSharpAvFlushEvery: Anzeiger alle N Bilder leeren (0 = aus). Gibt
        // festgehaltene Bilder frei, ohne den Dekoder anzuhalten.
        let every = UserDefaults.standard.integer(forKey: "pxSharpAvFlushEvery")
        if every > 0 {
            flushCounter += 1
            if flushCounter >= every {
                flushCounter = 0
                flush()
            }
        }
        if requiresFlushToResumeDecoding { flush() }
        super.enqueue(sampleBuffer)
    }
}

/// UIView that hosts the AVSampleBufferDisplayLayer (PiP) and a Metal view on top.
final class StreamVideoUIView: UIView, MTKViewDelegate {
    weak var coordinator: StreamVideoView.Coordinator?

    // ---- Tunables ----------------------------------------------------------
    /// 0.0 = nur skalieren, 0.7 = deutlich, 1.0 = aggressiv
    var sharpness: Float = 0.7
    /// true, falls das Bild kopfsteht
    private let mirrorVertical = false
    /// false = exakt altes Verhalten
    private let sharpeningEnabled = true
    // ------------------------------------------------------------------------

    override class var layerClass: AnyClass { SharpeningDisplayLayer.self }

    private var metalView: MTKView?
    private var ciContext: CIContext?
    private var hdrContext: CIContext?
    private var commandQueue: MTLCommandQueue?
    private let bufferLock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    // Build 2011: kleiner Bildpuffer gegen Ausreisser im Netz/Decode.
    // Bisher wurde immer nur das NEUESTE Bild gezeigt: kamen zwei Bilder
    // zwischen zwei Takten an, fiel das aeltere weg (gemessen: 60 an, 49
    // gezeigt). Die Warteschlange zeigt jedes Bild genau einmal.
    private var frameQueue: [CVPixelBuffer] = []
    private var queueDropped = 0
    private var currentMode: DisplayMode = .fit
    private var loggedFrame = false
    static func pxFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1048576.0
    }

    private var hdrActive = false
    private var hdrFlips = 0
    private var hdrLocked = false
    private var memGuardFrame = 0
    private var lastContextReset: CFTimeInterval = 0

    /// Baut den Core-Image-Kontext neu auf. GEMESSEN: der Speicher wuchs bis
    /// 3,2 GB, obwohl clearCaches() jedes Bild aufgerufen wurde -- CI haelt
    /// interne Caches (Thread-Speicher, Textur-Pools), die nur ein neuer
    /// Kontext freigibt. Kostet ein Bild, kein Trennen der Verbindung.
    private func rebuildCIContext() {
        guard let device = metalView?.device else { return }
        // Der Probe haelt sonst den ALTEN Kontext (und dessen Textur-Pools)
        // fest -- dann bringt der Neuaufbau nichts.
        PXProbe.shared.clear()
        ciContext = CIContext(mtlDevice: device, options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpaceCreateDeviceRGB()
        ])
        if let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            hdrContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .workingColorSpace: pq
            ])
        }
        lastContextReset = CACurrentMediaTime()
    }
    private var memGuardRuns = 0
    private var displayLink: CADisplayLink?
    private var needsPresent = false
    /// Zeitpunkt der letzten Anzeige -- fuer die Einrastung auf einen Teiler
    /// der Bildwiederholrate (gegen unregelmaessiges Verwerfen).
    private var lastPresentTick: CFTimeInterval = 0
    private var hdrStreak = 0
    private var mfxScaler: MTLFXSpatialScaler?
    private var mfxStateFlag: Bool? = nil
    private var lastDiagCheck: CFTimeInterval = 0
    // Build 2023: echte Stream-Groesse (was die Konsole liefert) fuer /state.
    private var lastStreamW = 0
    private var lastStreamH = 0
    private var decodeCount: Int = 0
    private var decodeWindowStart: CFTimeInterval = 0
    private var diagVisibleCache: Bool = false
    private var mfxIn: MTLTexture?
    private var mfxOut: MTLTexture?
    private var mfxKey = ""
    private var appliedPeak: Double = 0
    private var appliedPanelFactor: CGFloat = 1.0
    private var appliedPaceHz: Float = 60
    /// Zaehlt die Display-Takte fuer den 2:2-Rhythmus (Panel bleibt auf 120 Hz,
    /// gezeichnet wird auf jedem zweiten Takt).
    private var tickParity: Int = 0
    private var lastPacedDraw: CFTimeInterval = 0
    // Build 2011: Takt-Diagnose (wie oft der Display-Link tickt / leer bleibt).
    private var tickCount = 0
    private var idleTicks = 0
    private var tickWindowStart = CACurrentMediaTime()
    private var lutData: Data?
    private var lutKey: String = ""
    private var colorLUTData: Data?
    private var colorLUTKey: String = ""
    private var colorLUTDimension: Int = 33
    private var lutLastBuild: CFTimeInterval = 0
    /// Wie oft die Farb-LUT neu gebaut wurde (Diagnose: soll selten sein).
    private var lutBuildCount = 0
    /// Wiederverwendeter Puffer fuer die 3D-LUT (keine Allokation pro Neubau).
    private var lutScratch: [Float] = []
    /// Einmal angelegter Farbwuerfel-Filter (vermeidet Upload pro Bild).
    private var colorCubeFilter: CIFilter?
    // ---- Eingebauter Profiler (Ersatz fuer Instruments) --------------
    // Misst die GPU-Zeit jeder Kette einzeln: 1080p-Stufen, Skalieren,
    // Panel-Stufen. An: pxSharpProfile=true. Kostet dann ~4x Frame-Zeit.
    private var profPrefixes: [(String, CIImage)] = []
    private var profTexture: MTLTexture?
    private var profW = 0, profH = 0
    private var profMs: [String: Double] = [:]
    private var lutDirty = true
    /// Von der Bildautomatik gesetzte Daempfung der Detailstufe (1 = voll).
    private var autoDetailScale: Float = 1.0
    // Build 2039: milder Auto-Weissabgleich (Gray-World), 1x pro 30 Bilder gemessen.
    private var wbGainR: Float = 1.0
    private var wbGainG: Float = 1.0
    private var wbGainB: Float = 1.0
    private var wbCounter = 0
    // Build 2040: Standbild fuer echte A/B-Vergleiche (/freeze) und
    // die Rohfassung fuer den geteilten Bildschirm (links roh / rechts
    // verarbeitet).
    private var frozenBuffer: CVPixelBuffer?
    private var splitRaw: CIImage?
    private var adaptiveCurveOn = true
    private var lastCurveReported = true
    private var lastAutoExpo: Double = 1.0
    // Wolken-/Weisspunkt-Abgleich: nur die hellen Bereiche werden neutral
    // gezogen. Wolken sind in der Realitaet weiss -- das ist der einzige
    // physikalisch eindeutige Farbanker im Bild.
    private var hlGainR: Double = 1.0
    private var hlGainB: Double = 1.0
    private var hlCounter: Int = 0
    // Automatischer Bereich (Schwarz-/Weisspunkt). Echte Fotos nutzen den
    // vollen Wertebereich; unser Stream endet gemessen bei 237 statt 255 und
    // beginnt bei 0 statt ~24. Das ist der Hauptgrund fuer den flauen Look.
    private var lvlBlack: Double = 0.0
    private var lvlWhite: Double = 1.0
    // Mitten-Abgleich. Nur aktiv, wenn die Mitten AUSSERHALB des Korridors
    // liegen, den echte Miami-Aufnahmen zeigen (R/G 0,85-1,08, B/G 0,87-1,05).
    // Drei reale Ansichten derselben Strasse ergaben B/G 0,869 / 1,052 / 0,901 --
    // einen festen Zielwert gibt es also nicht, nur einen Bereich.
    private var midGainR: Double = 1.0
    private var midGainB: Double = 1.0
    private var hlNearWhiteShare: Double = 0.0
    private var lastClipShare: Double = 0.0
    private var lowRateAccum: Double = 0

    private var casKernel: CIKernel?
    private var casTried = false
    private var dbKernel: CIKernel?
    private var dbTried = false
    private var diffKernel: CIColorKernel?
    private var diffTried = false
    private var ldKernel: CIColorKernel?
    private var ldTried = false
    private var upKernel: CIKernel?
    private var upTried = false
    private var toneKernel: CIColorKernel?
    private var toneTried = false
    private let diagLabel = UILabel()
    private var frameCount = 0
    // CPU-Zeit pro draw() (Encoding/Upload), wird 1x pro Sekunde geschrieben.
    private var drawMsSum = 0.0
    private var drawMsCount = 0
    /// Startzeit der Sitzung + Merker: sobald 8 s stabil gerendert wurde, ist
    /// der Start "gesund" und der Absturz-Zaehler wird zurueckgesetzt.
    private var sessionStart: CFTimeInterval = 0
    private var markedHealthy = false
    private var fpsWindowStart = CACurrentMediaTime()

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        clipsToBounds = true
        backgroundColor = .black
        // Build 106: einmalige Migration auf den kalibrierten Referenzpfad.
        // Muss hier laufen, nicht in SharpnessRow.onAppear — die Einstellungen
        // werden meist gar nicht geöffnet, der Stream läuft aber sofort.
        if UserDefaults.standard.object(forKey: "pxSharpTunedV3") == nil {
            SharpnessRow.applyCalibratedPreset()
        }
        // ABSTURZ-SCHUTZ: zaehlt Starts, die keinen Stream zustande bringen.
        // Beim dritten Start werden die Einstellungen auf sicher zurueckgesetzt,
        // damit eine falsche Einstellung die App nicht dauerhaft blockiert.
        // HDR-Codec beim Start abschalten -- 10-Bit-Decode stuerzt ab.
        var prefsNow = StreamPreferences.load()
        let hdrAllow = (UserDefaults.standard.object(forKey: "pxSharpHdrEnable") as? NSNumber)?.boolValue ?? false
        if prefsNow.codec == 2 && !hdrAllow {
            prefsNow.codec = 1
            prefsNow.save()
            os_log(.error, log: videoViewLog, "[px] Codec 2 (HDR) auf H.265 zurueckgesetzt (HDR-Schalter aus)")
        }
        let launches = UserDefaults.standard.integer(forKey: "pxLaunchCount") + 1
        UserDefaults.standard.set(launches, forKey: "pxLaunchCount")
        sessionStart = CACurrentMediaTime()
        // GEMESSEN/BEHOBEN: Der Safe-Mode feuerte bei JEDEM dritten Start und
        // loeschte alle Bildeinstellungen -- das war der Grund, warum das Bild
        // nach manchen Starts ploetzlich flau und unscharf war. Er greift jetzt
        // nur noch, wenn drei Starts hintereinander keine 8 Sekunden ueberleben
        // (also wirklich eine Absturz-Schleife). noteFrameRendered() setzt den
        // Zaehler zurueck, sobald die Sitzung laeuft.
        if launches >= 3 {
            // WICHTIG: Hier werden NUR noch HDR/Codec zurueckgesetzt.
            // Frueher wurde applyCalibratedPreset() gerufen -- dadurch hat ein
            // normaler Neustart (ohne Stream) die getunte Schaerfe/Helligkeit
            // geloescht und das Bild wurde ploetzlich flau. Bildeinstellungen
            // bleiben jetzt unangetastet.
            UserDefaults.standard.set(false, forKey: "pxSharpHdrEnable")
            var safePrefs = StreamPreferences.load()
            if safePrefs.codec == 2 { safePrefs.codec = 1; safePrefs.save() }
            UserDefaults.standard.set(1, forKey: "pxLaunchCount")
            os_log(.error, log: videoViewLog, "[px] Safe-Mode: nur HDR/Codec zurueckgesetzt (Bild bleibt)")
        }
        diagLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        diagLabel.textColor = .white
        diagLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        diagLabel.numberOfLines = 0
        diagLabel.isUserInteractionEnabled = false
        diagLabel.text = "diag: warte auf Frames …"
        addSubview(diagLabel)
        setupMetal()
        // Ein-Tipp-Weisspunktabgleich aus dem Panel heraus.
        NotificationCenter.default.addObserver(self,
            selector: #selector(pxWhitePointRequested),
            name: Notification.Name("pxWhitePointMeasure"), object: nil)
    }

    private func setupMetal() {
        guard sharpeningEnabled, let device = MTLCreateSystemDefaultDevice() else { return }
        commandQueue = device.makeCommandQueue()
        ciContext = CIContext(mtlDevice: device, options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpaceCreateDeviceRGB()
        ])
        // HDR braucht einen eigenen Kontext: PQ ist eine ABSOLUTE Helligkeits-
        // kodierung. Rechnet Core Image sie in den SDR-Arbeitsraum (DeviceRGB)
        // und wieder zurueck, gehen rund sieben Blenden verloren (gemessen:
        // 0,2 statt 30 cd/m2). Mit PQ als Arbeitsfarbraum findet keine
        // Umrechnung statt - die Codes bleiben unveraendert.
        if let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            hdrContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .workingColorSpace: pq
            ])
        }

        let mv = MTKView(frame: bounds, device: device)
        mv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // WICHTIG: CIContext schreibt per Shader in das Drawable -> framebufferOnly MUSS false sein,
        // sonst bleibt die Textur uninitialisiert (lila/grüner Bildschirm).
        mv.framebufferOnly = false
        mv.isPaused = true
        mv.enableSetNeedsDisplay = true
        mv.isOpaque = true
        mv.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // SDR bleibt bei 8 Bit — exakt wie im Build, der sauber aussah.
        mv.colorPixelFormat = .bgra8Unorm
        // Drawable-Größe selbst bestimmen: sonst kann MTKView mit contentScaleFactor 1
        // arbeiten und das Bild wird vom Compositor hochskaliert (weich + blockig).
        mv.autoResizeDrawable = false
        mv.delegate = self
        mv.isUserInteractionEnabled = false
        if let caml = mv.layer as? CAMetalLayer {
            caml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            caml.wantsExtendedDynamicRangeContent = false
        }
        if mirrorVertical {
            mv.transform = CGAffineTransform(scaleX: 1, y: -1)
        }
        addSubview(mv)
        metalView = mv
        // Ab jetzt zeichnet Metal. Apples Anzeiger bekommt nur noch Restbilder.
        (layer as? SharpeningDisplayLayer)?.metalDraws = true
        bringSubviewToFront(diagLabel)
        PXTuner.shared.start()
        // Kernelstatus sichtbar machen (per Tuner /state abrufbar), damit ein
        // Compile-Fehler nicht unbemerkt im Fallback haengt.
        let casOK = casKernelInstance() != nil
        let dbOK = deblockKernelInstance() != nil
        let lcOK = diffKernelInstance() != nil
        let ldOK = localDimKernelInstance() != nil
        let ceOK = (UserDefaults.standard.object(forKey: "pxSharpColorEngine") as? NSNumber)?.boolValue ?? true
        let clOK = cleanKernelInstance() != nil
        let cdnOK = chromaDNKernelInstance() != nil
        let ldnOK = lumaDNKernelInstance() != nil
        let difOK = diffuseKernelInstance() != nil
        let shOK = shoulderKernelInstance() != nil
        UserDefaults.standard.set("cas=\(casOK ? 1 : 0) db=\(dbOK ? 1 : 0) lc=\(lcOK ? 1 : 0) ld=\(ldOK ? 1 : 0) ce=\(ceOK ? 1 : 0) cl=\(clOK ? 1 : 0) cdn=\(cdnOK ? 1 : 0) ldn=\(ldnOK ? 1 : 0) dif=\(difOK ? 1 : 0) sh=\(shOK ? 1 : 0)",
                                  forKey: "pxSharpKernels")
        os_log(.default, log: videoViewLog, "[StreamVideoUIView] Metal path active (sharpness=%.2f)", sharpness)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let mv = metalView else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        if mv.contentScaleFactor != scale { mv.contentScaleFactor = scale }
        // Panel-Aufloesung: 0,83 = 2266 statt 2732 px (31 % weniger Pixel).
        let factor: CGFloat = (UserDefaults.standard.object(forKey: "pxSharpPanel2x") as? Bool ?? false) ? 0.83 : 1.0
        appliedPanelFactor = factor
        let size = CGSize(width: (bounds.width * scale * factor).rounded(.down),
                          height: (bounds.height * scale * factor).rounded(.down))
        if size.width > 0, size.height > 0, mv.drawableSize != size {
            mv.drawableSize = size
            os_log(.default, log: videoViewLog, "[StreamVideoUIView] drawableSize=%.0fx%.0f (Faktor %.2f)",
                   size.width, size.height, Double(factor))
        }
        let showDiag = UserDefaults.standard.bool(forKey: "pxSharpShowDiag")
        diagLabel.isHidden = !showDiag
        if showDiag {
            diagLabel.frame = CGRect(x: 12, y: 12, width: max(200, bounds.width - 24), height: 48)
        }
    }

    func setupDisplayLayer() {
        guard let avLayer = layer as? SharpeningDisplayLayer else { return }
        avLayer.frameSink = self
        avLayer.videoGravity = .resizeAspect
        avLayer.backgroundColor = UIColor.black.cgColor
        os_log(.default, log: videoViewLog, "[StreamVideoUIView] setupDisplayLayer ok")
    }

    func updateVideoGravity(_ mode: DisplayMode) {
        currentMode = mode
        if let avLayer = layer as? AVSampleBufferDisplayLayer {
            let gravity: AVLayerVideoGravity
            switch mode {
            case .fit: gravity = .resizeAspect
            case .zoom: gravity = .resizeAspectFill
            case .stretch: gravity = .resize
            }
            if avLayer.videoGravity != gravity {
                avLayer.videoGravity = gravity
                avLayer.flush()
            }
        }
        metalView?.setNeedsDisplay()
    }

    /// Display layer for attaching to VideoDecoder (PiP).
    var videoDisplayLayer: AVSampleBufferDisplayLayer? {
        layer as? AVSampleBufferDisplayLayer
    }

    // MARK: - Frame input

    // JEDER Frame braucht einen eigenen Autorelease-Pool. Ohne ihn sammeln
    // sich Core-Video-/Core-Image-Objekte an, der Speicher waechst stetig
    // (gemessen: ~400 MB pro Minute) und iOS beendet die App.
    func enqueueFrame(_ pixelBuffer: CVPixelBuffer) {
        autoreleasepool { enqueueFrameInner(pixelBuffer) }
    }

    private func enqueueFrameInner(_ pixelBuffer: CVPixelBuffer) {
        guard sharpeningEnabled, metalView != nil else { return }
        // Dekodier-Rate getrennt erfassen: zeigt, ob die Konsole wirklich
        // 60 Bilder liefert oder ob der Verlust schon VOR dem Renderer liegt.
        decodeCount += 1
        let nowD = CACurrentMediaTime()
        if decodeWindowStart == 0 { decodeWindowStart = nowD }
        if nowD - decodeWindowStart >= 1.0 {
            let r = Double(decodeCount) / (nowD - decodeWindowStart)
            UserDefaults.standard.set(String(format: "%.0f", r), forKey: "pxSharpDecodeFPS")
            decodeCount = 0
            decodeWindowStart = nowD
        }
        // Neuronales Entrauschen: nur bei heller Szene (siehe PXNeuralDenoise).
        // Gemessen: Tag -34 % Korn, Nacht +19 % -- deshalb der Schwellwert.
        var frameToUse = pixelBuffer
        if thermalAllowsNeural(),
           let lum = PXNeuralDenoise.lumaMean(pixelBuffer),
           let den = PXNeuralDenoise.shared.process(pixelBuffer, brightness: lum) {
            frameToUse = den
        }
        bufferLock.lock()
        latestBuffer = frameToUse
        let depth = UserDefaults.standard.object(forKey: "pxSharpBuffer") as? Int ?? 2
        if depth > 0 {
            frameQueue.append(frameToUse)
            // Nie mehr als depth+1 halten (kein Aufstauen, max. ~33 ms).
            while frameQueue.count > depth + 1 {
                frameQueue.removeFirst()
                queueDropped += 1
            }
        } else if !frameQueue.isEmpty {
            frameQueue.removeAll(keepingCapacity: true)
        }
        bufferLock.unlock()
        let hdr = pixelBufferIsHDR(pixelBuffer)
        if !hdrLocked, hdr != hdrActive {            // Hysterese: erst nach 8 gleichen Frames umschalten, sonst flackert
            // das Bild bei einzelnen Ausreißern (hell/dunkel).
            hdrStreak += 1
            if hdrStreak >= 8 {
                hdrStreak = 0
                DispatchQueue.main.async { [weak self] in self?.applyHDR(hdr) }
            }
        } else {
            hdrStreak = 0
        }
        if !loggedFrame {
            loggedFrame = true
            var parts: [String] = []
            let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let chars = [UInt8((fmt >> 24) & 255), UInt8((fmt >> 16) & 255), UInt8((fmt >> 8) & 255), UInt8(fmt & 255)]
            let fmtStr = String(bytes: chars.filter { $0 >= 32 && $0 < 127 }, encoding: .ascii) ?? "?"
            parts.append("fmt=\(fmtStr)")
            parts.append("\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))")
            if let p = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) {
                parts.append("prim=\(String(describing: p))")
            }
            if let t = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) {
                parts.append("tf=\(String(describing: t))")
            }
            if let m = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                parts.append("mtx=\(String(describing: m))")
            }
            parts.append("hdr=\(hdr ? 1 : 0)")
            let line = parts.joined(separator: "  ·  ")
            UserDefaults.standard.set(line, forKey: "pxSharpDiag")
            DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let showDiag = UserDefaults.standard.bool(forKey: "pxSharpShowDiag")
            self.diagLabel.isHidden = !showDiag
            self.diagLabel.text = line
        }
            os_log(.default, log: videoViewLog, "[StreamVideoUIView] first frame %dx%d hdr=%d",
                   CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), hdr ? 1 : 0)
        }
        // Diagnose-Overlay: der Schalter muss sofort wirken, nicht erst
        // beim naechsten Layout (das war der Grund, warum er "klebte").
        let nowT = CACurrentMediaTime()
        // Echte Puffergroesse mitschreiben: zeigt, ob die Konsole 4K liefert
        // oder nur 1080p (unabhaengig von der angefragten Aufloesung).
        let fw = CVPixelBufferGetWidth(pixelBuffer)
        let fh = CVPixelBufferGetHeight(pixelBuffer)
        if fw != lastStreamW || fh != lastStreamH {
            lastStreamW = fw
            lastStreamH = fh
            UserDefaults.standard.set(fw, forKey: "pxStreamW")
            UserDefaults.standard.set(fh, forKey: "pxStreamH")
        }
        if nowT - lastDiagCheck > 0.25 {
            lastDiagCheck = nowT
            let vis = UserDefaults.standard.bool(forKey: "pxSharpShowDiag")
            if vis != diagVisibleCache {
                diagVisibleCache = vis
                self.diagLabel.isHidden = !vis
            }
        }
        if pacingEnabled {
            needsPresent = true
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.metalView?.setNeedsDisplay()
            }
        }
    }

    // MARK: - Frame Pacing

    private var pacingEnabled: Bool {
        UserDefaults.standard.object(forKey: "pxSharpPacing") as? Bool ?? true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startDisplayLink() } else { stopDisplayLink() }
    }

    private func startDisplayLink() {
        guard displayLink == nil, metalView != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        // 60 Hz statt 120: die Quelle (PS5 Remote Play) liefert 60 fps. Bei
        // preferred 120 tickt der Link doppelt so oft wie Frames ankommen, was
        // pro Frame ein zusaetzliches Present mit identischem Bild erzeugt —
        // sichtbar als Mikro-Ruckler und unnoetige GPU-Last. Mit 60 Hz liegt
        // Present und Frame im Verhaeltnis 1:1.
        let hzPref = UserDefaults.standard.object(forKey: "pxSharpPaceHz") as? Int ?? 60
        // Nie mehr anfordern, als das Panel kann -- sonst taktet der
    // Display-Link unregelmaessig (Eingaben wirken verspaetet).
    let deviceHz = Float(UIScreen.main.maximumFramesPerSecond)
    let hz = Float(min(hzPref == 0 ? 60 : hzPref, Int(deviceHz)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: max(60, hz), preferred: hz)
        appliedPaceHz = hz
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayTick() {
        tickCount += 1
        let tickNow = CACurrentMediaTime()
        if tickNow - tickWindowStart >= 1.0 {
            UserDefaults.standard.set(String(tickCount), forKey: "pxTick")
            UserDefaults.standard.set(String(idleTicks), forKey: "pxIdle")
            tickCount = 0
            idleTicks = 0
            tickWindowStart = tickNow
        }
        // ---- Ausgabe-Takt -------------------------------------------------
        // Zwei Betriebsarten:
        //  A) Panel auf 60 Hz zwingen (alt): das iPad schaltet ProMotion auf
        //     60 Hz um; auf OLED zittert 60-fps-Inhalt dann um den Takt,
        //     weil das Panel staendig zwischen 60/120 nachregelt.
        //  B) Panel bleibt auf 120 Hz, gezeichnet wird auf jedem zweiten Takt.
        //     Ergebnis: jedes Bild haelt exakt 2 Takte = 16,67 ms, kein
        //     Nachregeln. Das ist der stabile 2:2-Rhythmus, den auch der
        //     Monitor hat (nur dass der fest mit 60 Hz laeuft).
        if let link = displayLink {
            let deviceHz = Float(max(1, UIScreen.main.maximumFramesPerSecond))
            let stay120 = (UserDefaults.standard.object(forKey: "pxSharpPace120") as? NSNumber)?.boolValue ?? true
            let hzPref = Float(UserDefaults.standard.object(forKey: "pxSharpPaceHz") as? Int ?? 60)
            let lockPref = UserDefaults.standard.object(forKey: "pxSharpLockFps") as? Int ?? 0
            let gpuMs = max(1.0, PXScene.shared.renderMs)
            let adapt = (UserDefaults.standard.object(forKey: "pxSharpAdapt") as? NSNumber)?.boolValue ?? false
            var want: Float
            if lockPref > 0 {
                want = min(Float(lockPref), deviceHz)
            } else if !adapt {
                // Build 2010: Ziel bleibt fest beim Wunsch (60). Vorher hat die
                // (auf dem Geraet ungenaue) Renderzeit das Ziel selbst auf 40
                // gesenkt -- genau das war die 48/40-fps-Bremse.
                want = min(hzPref <= 0 ? 60 : hzPref, deviceHz)
            } else {
                var d: Float = 1
                while (d / deviceHz) < Float(gpuMs / 1000.0 * 1.06) && d < 8 { d += 1 }
                want = min(deviceHz / d, min(hzPref <= 0 ? 60 : hzPref, deviceHz))
            }
            let linkHz: Float = stay120 ? deviceHz : want
            if abs(appliedPaceHz - linkHz) > 0.5 {
                appliedPaceHz = linkHz
                UserDefaults.standard.set(String(format: "%.0f", linkHz), forKey: "pxLinkHzValue")
                link.preferredFrameRateRange = stay120
                    ? CAFrameRateRange(minimum: 60, maximum: deviceHz, preferred: deviceHz)
                    : CAFrameRateRange(minimum: want, maximum: want, preferred: want)
                os_log(.default, log: videoViewLog, "[px] Takt -> %.0f Hz (Ziel %.0f, GPU %.1f ms)", linkHz, want, gpuMs)
            }
            if stay120, needsPresent {
                // Zeitbasiert statt Paritaet: ein verspaeteter Takt darf nicht
                // dazu fuehren, dass der naechste ebenfalls uebersprungen wird
                // (das war die Ursache der 30-fps-Dips). Gezeichnet wird, sobald
                // seit dem letzten Bild fast ein Frame-Intervall vergangen ist;
                // ein spaeter Takt zeichnet sofort.
                let interval = 1.0 / Double(max(want, 1))
                let panel = 1.0 / Double(max(deviceHz, 1))
                if interval > panel * 1.5 {
                    let now = CACurrentMediaTime()
                    // Nur den Takt begrenzen (max. Zielrate). Das Bild wird
                    // NICHT verworfen: es bleibt im Puffer und kommt beim
                    // naechsten Takt (max. 8 ms spaeter).
                    if now - lastPacedDraw < interval * 0.90 { return }
                    lastPacedDraw = now
                }
            }
        }
        // Bild in den Schirm: 16:9 auf einem 4:3-Panel kann nicht ohne
        // Balken UND ohne Verzerrung passen. "Fuellen" schneidet links/rechts
        // ab (ca. 25 % der Breite), die Geometrie bleibt sonst unveraendert.
        let wantFill = UserDefaults.standard.bool(forKey: "pxSharpFill")
        if wantFill != (currentMode == .zoom) {
            updateVideoGravity(wantFill ? .zoom : .fit)
        }
        var anyFrame = needsPresent
        if !anyFrame {
            bufferLock.lock()
            anyFrame = !frameQueue.isEmpty
            bufferLock.unlock()
        }
        guard anyFrame else { idleTicks += 1; return }
        needsPresent = false
        metalView?.draw()
    }

    // MARK: - MetalFX

    /// Apple MetalFX Spatial Scaler: kantenbewusste Rekonstruktion statt Lanczos.
    /// Nur wenn per Schalter aktiviert und vom Gerät unterstützt.
    private func ensureMetalFX(device: MTLDevice, input: CGSize, output: CGSize) -> Bool {
        // Build 2035: HDR braucht 16-Bit-Texturen. Mit bgra8 wurde das PQ-Bild
        // doppelt gewandelt -> pinke Farben + schwarze Punkte.
        let pf: MTLPixelFormat = hdrActive ? .rgba16Float : .bgra8Unorm
        let key = "\(Int(input.width))x\(Int(input.height))->\(Int(output.width))x\(Int(output.height))-\(pf.rawValue)"
        if key == mfxKey, mfxScaler != nil, mfxIn != nil, mfxOut != nil { return true }
        guard input.width >= 2, input.height >= 2, output.width >= 2, output.height >= 2 else { return false }
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else { return false }

        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = Int(input.width)
        desc.inputHeight = Int(input.height)
        desc.outputWidth = Int(output.width)
        desc.outputHeight = Int(output.height)
        desc.colorTextureFormat = pf
        desc.outputTextureFormat = pf
        desc.colorProcessingMode = .perceptual

        guard let scaler = desc.makeSpatialScaler(device: device) else { return false }

        let inDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf,
                                                              width: Int(input.width),
                                                              height: Int(input.height),
                                                              mipmapped: false)
        inDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        inDesc.storageMode = .private

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf,
                                                               width: Int(output.width),
                                                               height: Int(output.height),
                                                               mipmapped: false)
        outDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        outDesc.storageMode = .private

        guard let it = device.makeTexture(descriptor: inDesc),
              let ot = device.makeTexture(descriptor: outDesc) else { return false }

        mfxIn = it
        mfxOut = ot
        mfxScaler = scaler
        mfxKey = key
        os_log(.default, log: videoViewLog, "[StreamVideoUIView] MetalFX %dx%d -> %dx%d",
               Int(input.width), Int(input.height), Int(output.width), Int(output.height))
        return true
    }

    // MARK: - HDR / EDR

    /// HDR nur, wenn der Buffer wirklich PQ/BT.2020 meldet.
    /// 10 Bit allein reicht NICHT — sonst wird SDR-Inhalt als PQ gerendert und wirkt dunkel.
    private func pixelBufferIsHDR(_ pb: CVPixelBuffer) -> Bool {
        if UserDefaults.standard.bool(forKey: "pxSharpHdrOff") { return false }
        if let prim = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) {
            if String(describing: prim).contains("2020") { return true }
        }
        if let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) {
            let s = String(describing: tf)
            if s.contains("2084") || s.contains("PQ") { return true }
        }
        return false
    }

    private func applyHDR(_ on: Bool) {
        guard on != hdrActive else { return }
        // Die Zeichenflaeche umzubauen leert sie kurz -> schwarzer Blitz.
        // Beim Start ist EIN Wechsel richtig (SDR -> HDR). Springt die
        // Erkennung aber hin und her, wird nach zwei Wechseln eingefroren.
        hdrFlips += 1
        if hdrFlips > 2 {
            hdrLocked = true
            pxNote("HDR-Wechsel eingefroren nach \(hdrFlips) Umbruechen")
            return
        }
        hdrActive = on
        guard let mv = metalView, let caml = mv.layer as? CAMetalLayer else { return }
        if on {
            mv.colorPixelFormat = .rgba16Float
            caml.wantsExtendedDynamicRangeContent = true
            caml.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            caml.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005,
                                                 maxLuminance: Float(UserDefaults.standard.object(forKey: "pxSharpHdrPeak") as? Double ?? 600),
                                                 opticalOutputScale: 100)
            appliedPeak = UserDefaults.standard.object(forKey: "pxSharpHdrPeak") as? Double ?? 600
            // Diagnose: welches Drawable-Format hat die HDR-Ausgabe wirklich?
            UserDefaults.standard.set(mv.colorPixelFormat == .rgba16Float ? "16F" : "8", forKey: "pxHdrFmt")
            UserDefaults.standard.set("1", forKey: "pxHdrOn")
            UserDefaults.standard.set("", forKey: "pxHdrErr")
            os_log(.default, log: videoViewLog, "[StreamVideoUIView] HDR/EDR an (fmt=%d)", Int(mv.colorPixelFormat.rawValue))
        } else {
            mv.colorPixelFormat = .bgra8Unorm
            caml.wantsExtendedDynamicRangeContent = false
            caml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            caml.edrMetadata = nil
            UserDefaults.standard.set("8", forKey: "pxHdrFmt")
            UserDefaults.standard.set("0", forKey: "pxHdrOn")
            os_log(.default, log: videoViewLog, "[StreamVideoUIView] HDR/EDR aus")
        }
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    deinit {
        displayLink?.invalidate()
    }

    // MARK: - Wolken-Abgleich

    /// Misst nur die hellen Bereiche (Wolken, Spitzlichter) und zieht sie
    /// soweit zur Neutralitaet, dass Weiss wieder Weiss ist. Dunkle und
    /// mittlere Toene bleiben unangetastet -- dort ist eine warme oder kuehle
    /// Note eine Stilfrage, hier nicht.
    private func measureHighlightBalance(from img: CIImage) {
        guard let ctx = ciContext else { return }
        let w = 64, h = 36
        let norm = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x,
                                                         y: -img.extent.origin.y))
        guard norm.extent.width > 1, norm.extent.height > 1 else { return }
        let small = norm.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / norm.extent.width,
                                                           y: CGFloat(h) / norm.extent.height))
        guard let cg = ctx.createCGImage(small, from: CGRect(x: 0, y: 0, width: w, height: h)),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let b2 = CGContext(data: raw.baseAddress, width: w, height: h,
                                     bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            b2.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return }
        var rs: [Double] = []; var gs: [Double] = []; var bs: [Double] = []
        var lumas: [Double] = []
        var clipCount = 0
        var hlSatSum = 0.0
        var hlSatCount = 0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let R = Double(buf[i]) / 255.0
            let G = Double(buf[i + 1]) / 255.0
            let B = Double(buf[i + 2]) / 255.0
            let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
            lumas.append(y)
            if y >= 0.995 { clipCount += 1 }
            if y > 0.72 {
                rs.append(R); gs.append(G); bs.append(B)
                let hmx = max(R, max(G, B)); let hmn = min(R, min(G, B))
                hlSatSum += hmx > 0.01 ? (hmx - hmn) / hmx : 0.0
                hlSatCount += 1
            }
        }
        // Bereich messen: 2- und 98-Perzentil der Helligkeit.
        let clipRaw = Double(clipCount) / Double(max(lumas.count, 1))
        let hlSat = hlSatCount > 0 ? hlSatSum / Double(hlSatCount) : 0.0
        // Spitzlichtschutz: wie viel Flaeche liegt fast auf Weiss?
        var nearWhite = 0
        for y in lumas where y >= 0.95 { nearWhite += 1 }
        let nwShare = Double(nearWhite) / Double(max(lumas.count, 1))
        lastClipShare = lastClipShare * 0.85 + clipRaw * 0.15
        hlNearWhiteShare = hlNearWhiteShare * 0.85 + nwShare * 0.15
        if lumas.count > 200 {
            lumas.sort()
            let p2 = lumas[Int(Double(lumas.count) * 0.02)]
            let p98 = lumas[Int(Double(lumas.count) * 0.98)]
            // Nur eingreifen, wenn wirklich Bereich fehlt.
            if p98 > 0.55 {
                // Weissziel hoechstens 0,93. Vorher stand hier 0,97 -- dadurch
                // wurde das Bild ueberzogen (gemessen: 2,39 % der Flaeche
                // ueber 95 % Helligkeit statt 0,22 % im Rohbild).
                var whiteT = min(max(p98, 0.82), 0.93)
                var blackT = p2 - 0.008
                if blackT < 0 { blackT = 0 }
                if blackT > 0.05 { blackT = 0.05 }
                // Wenn im Rohbild schon geclippt wird, NICHT weiter spreizen.
                if clipRaw < 0.0006 {
                    lvlWhite = lvlWhite * 0.85 + whiteT * 0.15
                    lvlBlack = lvlBlack * 0.85 + blackT * 0.15
                } else {
                    // Es clippt: Spreizung aktiv zuruecknehmen, nicht einfrieren.
                    lvlWhite = lvlWhite * 0.85 + 1.0 * 0.15
                    lvlBlack = lvlBlack * 0.85 + 0.0 * 0.15
                }
            }
        }
        // Mitten messen (0,35-0,60) -- nur bei ausreichend Bildhelligkeit,
        // damit Nachtaufnahmen unangetastet bleiben.
        var mR = 0.0; var mG = 0.0; var mB = 0.0; var mCount = 0
        var meanSum = 0.0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let R = Double(buf[i]) / 255.0
            let G = Double(buf[i + 1]) / 255.0
            let B = Double(buf[i + 2]) / 255.0
            let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
            meanSum += y
            if y >= 0.35 && y < 0.60 { mR += R; mG += G; mB += B; mCount += 1 }
        }
        let meanY = meanSum / Double(w * h)
        if meanY > 0.32 && mCount >= 60 && mG > 0.02 && hlSat < 0.22 {
            let rg = mR / mG
            let bg = mB / mG
            var tR = 1.0
            var tB = 1.0
            if rg > 1.08 { tR = max(0.93, 1.08 / rg) }
            if rg < 0.85 { tR = min(1.07, 0.85 / rg) }
            if bg > 1.05 { tB = max(0.93, 1.05 / bg) }
            if bg < 0.87 { tB = min(1.07, 0.87 / bg) }
            midGainR = midGainR * 0.85 + tR * 0.15
            midGainB = midGainB * 0.85 + tB * 0.15
        }

        // Zu wenige helle Pixel (Nacht, dunkler Raum): nichts tun.
        guard rs.count >= 40 else { return }
        // SONNENUNTERGANG-ERKENNUNG: Wolken sind nahezu farblos (Saettigung
        // unter ~0,20). Ist der helle Bereich stark gefaerbt, ist es ein
        // Himmel bei Sonnenuntergang -- den darf man NICHT neutralisieren,
        // sonst wird der Sonnenuntergang grau gerechnet.
        guard hlSat < 0.22 else {
            // Nur den Bereich nachziehen, Farbabgleich auslassen.
            if lumas.count > 200 {
                lumas.sort()
                let p2 = lumas[Int(Double(lumas.count) * 0.02)]
                let p98 = lumas[Int(Double(lumas.count) * 0.98)]
                if p98 > 0.55 && clipRaw < 0.0006 {
                    var whiteT = min(max(p98, 0.82), 0.93)
                    var blackT = p2 - 0.008
                    if blackT < 0 { blackT = 0 }
                    if blackT > 0.05 { blackT = 0.05 }
                    lvlWhite = lvlWhite * 0.85 + whiteT * 0.15
                    lvlBlack = lvlBlack * 0.85 + blackT * 0.15
                }
            }
            return
        }
        let mr = rs.reduce(0, +) / Double(rs.count)
        let mg = gs.reduce(0, +) / Double(gs.count)
        let mb = bs.reduce(0, +) / Double(bs.count)
        guard mr > 0.05, mg > 0.05, mb > 0.05 else { return }
        // Im Gamma-Raum messen und im Gamma-Raum korrigieren -- konsistent.
        var gr = mg / mr
        var gb = mg / mb
        gr = min(max(gr, 0.94), 1.06)
        gb = min(max(gb, 0.94), 1.06)
        // Sanft nachziehen, damit nichts springt.
        hlGainR = hlGainR * 0.85 + gr * 0.15
        hlGainB = hlGainB * 0.85 + gb * 0.15
    }

    // MARK: - Weisspunkt-Abgleich

    private var pendingWhitePoint = false

    @objc private func pxWhitePointRequested() {
        // Doppeltes Ausloesen ignorieren, solange eine Messung aussteht.
        if !pendingWhitePoint {
            pendingWhitePoint = true
        }
    }

    private func pxNote(_ text: String) {
        UserDefaults.standard.set(text, forKey: "pxSharpWBNote")
    }

    /// Misst den Farbstich in den hellen, nahezu neutralen Flaechen und
    /// schreibt die Kanalverstaerkung so, dass Weiss wieder weiss ist.
    /// Laeuft einmalig auf Tastendruck -- kein Dauerregler, kein Pumpen.
    private func measureWhitePoint(from img: CIImage) {
        guard let ctx = ciContext else { pxNote("Kein Bildspeicher verfuegbar"); return }
        let w = 96, h = 54
        let norm = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x,
                                                         y: -img.extent.origin.y))
        guard norm.extent.width > 1, norm.extent.height > 1 else { pxNote("Kein Bild"); return }
        let sx = CGFloat(w) / norm.extent.width
        let sy = CGFloat(h) / norm.extent.height
        let small = norm.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        guard let cg = ctx.createCGImage(small, from: rect),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else {
            pxNote("Messung fehlgeschlagen"); return
        }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let bctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                       bitsPerComponent: 8, bytesPerRow: w * 4,
                                       space: cs,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            bctx.draw(cg, in: rect)
            return true
        }
        guard drawn else { pxNote("Messung fehlgeschlagen"); return }

        var rs: [Double] = []; var gs: [Double] = []; var bs: [Double] = []
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let R = Double(buf[i]) / 255.0
            let G = Double(buf[i + 1]) / 255.0
            let B = Double(buf[i + 2]) / 255.0
            let mx = max(R, max(G, B)); let mn = min(R, min(G, B))
            let sat = mx > 0.01 ? (mx - mn) / mx : 0.0
            let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
            if sat < 0.12 && y > 0.45 { rs.append(R); gs.append(G); bs.append(B) }
        }
        guard rs.count >= 40 else {
            pxNote("Keine neutralen Flaechen im Bild — auf eine weisse oder graue Flaeche zielen")
            return
        }
        let mr = rs.reduce(0, +) / Double(rs.count)
        let mg = gs.reduce(0, +) / Double(gs.count)
        let mb = bs.reduce(0, +) / Double(bs.count)
        guard mr > 0.02, mg > 0.02, mb > 0.02 else { pxNote("Bild zu dunkel fuer eine Messung"); return }

        // WICHTIG: Die Messung liest Gamma-kodierte Werte, die Farb-LUT
        // multipliziert aber im LINEAREN Licht. Ein Verhaeltnis k im
        // Gamma-Raum entspricht k^2.2 linear -- ohne diese Umrechnung kam
        // die Korrektur nur zu 45 % an (gemessen: 6 % Reglerweg ergaben
        // 1,6 % Bildwirkung).
        let kR = mr / mg
        let kB = mb / mg
        if abs(kR - 1.0) < 0.004 && abs(kB - 1.0) < 0.004 {
            pxNote("Weiss ist bereits neutral — nichts zu korrigieren")
            return
        }
        var gr = pow(kR, 2.2); var gg = 1.0; var gb = pow(kB, 2.2)
        let kn = 0.2126 * gr + 0.7152 * gg + 0.0722 * gb
        if kn > 0.0001 { gr /= kn; gg /= kn; gb /= kn }
        // Begrenzen: linear entspricht 0.85..1.18 etwa +-7 % im Bild.
        gr = min(max(gr, 0.85), 1.18)
        gg = min(max(gg, 0.85), 1.18)
        gb = min(max(gb, 0.85), 1.18)
        let dbg = UserDefaults.standard
        let oldR = (dbg.object(forKey: "pxSharpWB_R") as? Double) ?? 1.0
        let oldG = (dbg.object(forKey: "pxSharpWB_G") as? Double) ?? 1.0
        let oldB = (dbg.object(forKey: "pxSharpWB_B") as? Double) ?? 1.0
        let combined = (gr * oldR, gg * oldG, gb * oldB)
        // Doppel-Korrektur verhindern: wenn schon stark korrigiert wurde, erst zurueck auf 1.
        let alreadyShifted = abs(oldR - 1) > 0.005 || abs(oldB - 1) > 0.005
        let newR = alreadyShifted ? gr : combined.0
        let newG = alreadyShifted ? gg : combined.1
        let newB = alreadyShifted ? gb : combined.2
        dbg.set(Double(newR), forKey: "pxSharpWB_R")
        dbg.set(Double(newG), forKey: "pxSharpWB_G")
        dbg.set(Double(newB), forKey: "pxSharpWB_B")
        dbg.set(0, forKey: "pxSharpCastFix")
        let pct = (newR - 1) * 100
        let pctB = (newB - 1) * 100
        pxNote(String(format: "Weisspunkt gesetzt: Rot %+.1f %%, Blau %+.1f %% (aus %d Messpunkten)",
                      pct, pctB, rs.count))
        os_log(.default, log: videoViewLog, "[px] whitepoint R=%.4f G=%.4f B=%.4f n=%d",
               newR, newG, newB, rs.count)
    }

    /// Stufe 2 "Cinema": filmische Tonkurve + Vibrance + warmes Licht.
    /// Bewusst OHNE Bloom/Vignette (die haben das Bild gewaschen und die
    /// Schatten zerdrueckt). Nur SDR, am Ende der 1080p-Stufe.
    private func applyCinema(_ input: CIImage, amount: Float) -> CIImage {
        let a = CGFloat(min(max(amount, 0.0), 1.0))
        if a < 0.01 { return input }
        var img = input

        // Filmische Tonkurve: Schatten leicht anheben, Lichter sanft rollen.
        let lift = 0.020 * a
        let roll = 0.140 * a
        img = img.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0.00, y: 0.00),
            "inputPoint1": CIVector(x: 0.25, y: 0.25 + lift * 0.5),
            "inputPoint2": CIVector(x: 0.50, y: 0.50 - 0.01 * a),
            "inputPoint3": CIVector(x: 0.75, y: 0.75 - roll * 0.45),
            "inputPoint4": CIVector(x: 1.00, y: 1.00 - roll)
        ])

        // Etwas weichere Lichter, kein harter Kontrast.
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1.0 - 0.06 * a,
            kCIInputBrightnessKey: -0.005 * a,
            kCIInputSaturationKey: 1.0
        ])

        // Vibrance: Gras/Himmel bleiben farbig, statt global zu saettigen.
        img = img.applyingFilter("CIVibrance", parameters: [
            "inputAmount": 0.30 * a
        ])

        // Warmes Sonnenlicht, luma-neutral.
        img = img.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500, y: 0),
            "inputTargetNeutral": CIVector(x: 6500 - 450 * a, y: 0)
        ])
        return img
    }

    /// Kalibrierungs-LUT: Gamma pro Kanal (R/G/B). Das ist der Teil, den ein
    /// kalibrierter Fernseher über seine CMS-Ebene macht. Wird nur gebaut, wenn
    /// mindestens ein Kanal von 1.00 abweicht, und dann gecacht.
    private func applyCalibration(_ input: CIImage) -> CIImage {
        let gr = Float(UserDefaults.standard.object(forKey: "pxSharpGammaR") as? Double ?? 1.0)
        let gg = Float(UserDefaults.standard.object(forKey: "pxSharpGammaG") as? Double ?? 1.0)
        let gb = Float(UserDefaults.standard.object(forKey: "pxSharpGammaB") as? Double ?? 1.0)
        if abs(gr - 1) < 0.002 && abs(gg - 1) < 0.002 && abs(gb - 1) < 0.002 { return input }

        let key = String(format: "%.3f/%.3f/%.3f", gr, gg, gb)
        if key != lutKey || lutData == nil {
            let n = 32
            var data = [Float](repeating: 0, count: n * n * n * 4)
            var i = 0
            for b in 0..<n {
                for g in 0..<n {
                    for r in 0..<n {
                        let cr = pow(Float(r) / Float(n - 1), gr)
                        let cg = pow(Float(g) / Float(n - 1), gg)
                        let cb = pow(Float(b) / Float(n - 1), gb)
                        data[i + 0] = min(max(cr, 0), 1)
                        data[i + 1] = min(max(cg, 0), 1)
                        data[i + 2] = min(max(cb, 0), 1)
                        data[i + 3] = 1
                        i += 4
                    }
                }
            }
            lutData = data.withUnsafeBufferPointer { Data(buffer: $0) }
            lutKey = key
        }
        guard let lut = lutData else { return input }
        return input.applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": 32,
            "inputCubeData": lut
        ])
    }

    /// CAS = Contrast Adaptive Sharpening (nach AMD FidelityFX). Der Unterschied zu
    /// CIUnsharpMask: die Verstärkung wird pro Pixel an den lokalen Kontrast angepasst
    /// und das Ergebnis hart auf den lokalen Wertebereich begrenzt. Dadurch entstehen
    /// keine hellen/dunklen Säume (Halos) an Kanten — das ist der Grund, warum
    /// UnsharpMask künstlich aussieht.
    private func casKernelInstance() -> CIKernel? {
        if casTried { return casKernel }
        casTried = true
        let src = """
        kernel vec4 pxCAS(sampler src, float r1, float r2, float r3, float s1, float s2, float s3, float clampK, float lumaOnly, float chromaS, float coring) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec2 d1 = vec2(r1, r1);
            vec4 a1 = sample(src, samplerTransform(src, p + vec2(-d1.x, -d1.y)));
            vec4 b1 = sample(src, samplerTransform(src, p + vec2( 0.0, -d1.y)));
            vec4 c1 = sample(src, samplerTransform(src, p + vec2( d1.x, -d1.y)));
            vec4 d1s = sample(src, samplerTransform(src, p + vec2(-d1.x,  0.0)));
            vec4 e1 = sample(src, samplerTransform(src, p + vec2( d1.x,  0.0)));
            vec4 f1 = sample(src, samplerTransform(src, p + vec2(-d1.x,  d1.y)));
            vec4 g1 = sample(src, samplerTransform(src, p + vec2( 0.0,  d1.y)));
            vec4 h1 = sample(src, samplerTransform(src, p + vec2( d1.x,  d1.y)));
            vec2 d2 = vec2(r2, r2);
            vec4 a2 = sample(src, samplerTransform(src, p + vec2(-d2.x, -d2.y)));
            vec4 b2 = sample(src, samplerTransform(src, p + vec2( 0.0, -d2.y)));
            vec4 c2 = sample(src, samplerTransform(src, p + vec2( d2.x, -d2.y)));
            vec4 d2s = sample(src, samplerTransform(src, p + vec2(-d2.x,  0.0)));
            vec4 e2 = sample(src, samplerTransform(src, p + vec2( d2.x,  0.0)));
            vec4 f2 = sample(src, samplerTransform(src, p + vec2(-d2.x,  d2.y)));
            vec4 g2 = sample(src, samplerTransform(src, p + vec2( 0.0,  d2.y)));
            vec4 h2 = sample(src, samplerTransform(src, p + vec2( d2.x,  d2.y)));

            vec4 a3, b3, c3, d3s, e3, f3, g3, h3;
            vec3 avg3 = vec3(0.0);
            if (s3 > 0.001) {
                a3 = sample(src, samplerTransform(src, p + vec2(-r3, -r3)));
                b3 = sample(src, samplerTransform(src, p + vec2( 0.0, -r3)));
                c3 = sample(src, samplerTransform(src, p + vec2( r3, -r3)));
                d3s = sample(src, samplerTransform(src, p + vec2(-r3,  0.0)));
                e3 = sample(src, samplerTransform(src, p + vec2( r3,  0.0)));
                f3 = sample(src, samplerTransform(src, p + vec2(-r3,  r3)));
                g3 = sample(src, samplerTransform(src, p + vec2( 0.0,  r3)));
                h3 = sample(src, samplerTransform(src, p + vec2( r3,  r3)));
                avg3 = (b3.rgb + d3s.rgb + e3.rgb + g3.rgb
                      + a3.rgb + c3.rgb + f3.rgb + h3.rgb) * 0.125;
            }

            vec3 mn = min(min(min(b1.rgb, d1s.rgb), min(e1.rgb, g1.rgb)),
                          min(min(a1.rgb, c1.rgb), min(f1.rgb, h1.rgb)));
            vec3 mx = max(max(max(b1.rgb, d1s.rgb), max(e1.rgb, g1.rgb)),
                          max(max(a1.rgb, c1.rgb), max(f1.rgb, h1.rgb)));

            vec3 avg1 = (b1.rgb + d1s.rgb + e1.rgb + g1.rgb
                       + a1.rgb + c1.rgb + f1.rgb + h1.rgb) * 0.125;
            vec3 avg2 = (b2.rgb + d2s.rgb + e2.rgb + g2.rgb
                       + a2.rgb + c2.rgb + f2.rgb + h2.rgb) * 0.125;

            vec3 range = mx - mn;
            // Echte Kante (hoher Kontrast) -> kaum Verstärkung, Textur -> volle.
            vec3 adapt = vec3(1.0) - clamp(range * 4.0, vec3(0.0), vec3(1.0));
            vec3 edge;
            vec3 tex;
            if (lumaOnly > 0.5) {
                // Nur die Helligkeit schaerfen, Farbe unangetastet. Verhindert
                // farbige Saeume an Kanten (das machen Fernseher genauso).
                vec3 L = vec3(0.299, 0.587, 0.114);
                float lc2 = dot(c.rgb, L);
                float la1 = dot(avg1, L);
                float la2 = dot(avg2, L);
                float a = dot(adapt, vec3(0.333333));
                float q1 = lc2 - la1;
                float q2 = lc2 - la2;
                float q3 = lc2 - dot(avg3, L);
                q1 = sign(q1) * max(0.0, abs(q1) - coring);
                q2 = sign(q2) * max(0.0, abs(q2) - coring);
                q3 = sign(q3) * max(0.0, abs(q3) - coring);
                float de = q1 * (s1 * (0.45 + 0.55 * a));
                float dt = q2 * s2;
                float dc = q3 * s3;
                edge = vec3(de);
                tex = vec3(dt + dc);
                if (chromaS > 0.001) {
                    vec3 cc = c.rgb - vec3(lc2);
                    vec3 ca = avg2 - vec3(la2);
                    tex += (cc - ca) * chromaS;
                }
            } else {
                edge = (c.rgb - avg1) * (s1 * (0.45 + 0.55 * adapt));
                tex  = (c.rgb - avg2) * s2 + (c.rgb - avg3) * s3;
            }
            // Banding-Schutz: Treppenstufen sind Kanten mit 1-4 Stufen Amplitude.
            // smoothstep blendet die Schaerfung dort aus, laesst Textur stehen.
            float bandC = dot(range, vec3(0.299, 0.587, 0.114));
            float bandGuard = smoothstep(0.0025, 0.020, bandC);
            // STRUKTUR-GATTER: Nur dort verstaerken, wo wirklich Struktur ist.
            // Vorher wurde in leeren Flaechen (Himmel, Wand, Haut) genauso
            // geschaerft wie an Kanten -- dadurch bekamen 11 Prozentpunkte
            // vorher glatter Flaeche Rauschen. Gemessen: Rauschen x1.29.
            float structure = smoothstep(0.004, 0.028, bandC);
            float edgeGain = mix(0.35, 1.0, structure);
            vec3 outv = c.rgb + (edge * edgeGain + tex * structure) * bandGuard;
            vec3 lim  = range * clampK + 0.003;
            // In hellen Bereichen weniger Ueberschwinger erlauben. Vorher
            // schob die Schaerfung die Fahrbahn auf Kreideweiss (gemessen:
            // p99 +23 Stufen, Flaechen ueber 95 % x23).
            float lumaHi = dot(c.rgb, vec3(0.2126, 0.7152, 0.0722));
            float hiGate = 1.0 - smoothstep(0.68, 0.94, lumaHi);
            lim *= (0.25 + 0.75 * hiGate);
            outv = clamp(outv, mn - lim, mx + lim);
            return vec4(clamp(outv, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        casKernel = CIKernel(source: src)
        if casKernel == nil { os_log(.error, log: videoViewLog, "[px] CAS kernel compile failed") }
        return casKernel
    }

    /// Kantenerhaltendes Deblocking: mittelt nur Nachbarn, die innerhalb einer
    /// Schwelle liegen. Blockkanten (kleine Sprünge) werden geglättet, echte Kanten
    /// (große Sprünge) bleiben stehen. CIMedianFilter hat vorher 19 % Schärfe gekostet.
    private func deblockKernelInstance() -> CIKernel? {
        if dbTried { return dbKernel }
        dbTried = true
        let src = """
        kernel vec4 pxDeblock(sampler src, float r, float thr, float amount) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            float lc = dot(c.rgb, vec3(0.299, 0.587, 0.114));
            vec4 s0 = sample(src, samplerTransform(src, p + vec2(-r, -r)));
            vec4 s1 = sample(src, samplerTransform(src, p + vec2( 0.0, -r)));
            vec4 s2 = sample(src, samplerTransform(src, p + vec2( r, -r)));
            vec4 s3 = sample(src, samplerTransform(src, p + vec2(-r,  0.0)));
            vec4 s4 = sample(src, samplerTransform(src, p + vec2( r,  0.0)));
            vec4 s5 = sample(src, samplerTransform(src, p + vec2(-r,  r)));
            vec4 s6 = sample(src, samplerTransform(src, p + vec2( 0.0, r)));
            vec4 s7 = sample(src, samplerTransform(src, p + vec2( r,  r)));
            float w0 = clamp(1.0 - abs(dot(s0.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w1 = clamp(1.0 - abs(dot(s1.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w2 = clamp(1.0 - abs(dot(s2.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w3 = clamp(1.0 - abs(dot(s3.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w4 = clamp(1.0 - abs(dot(s4.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w5 = clamp(1.0 - abs(dot(s5.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w6 = clamp(1.0 - abs(dot(s6.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            float w7 = clamp(1.0 - abs(dot(s7.rgb, vec3(0.299,0.587,0.114)) - lc) / thr, 0.0, 1.0);
            vec3 sum = s0.rgb * w0 + s1.rgb * w1 + s2.rgb * w2 + s3.rgb * w3
                     + s4.rgb * w4 + s5.rgb * w5 + s6.rgb * w6 + s7.rgb * w7;
            float wsum = w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7;
            vec3 avg = wsum > 0.0001 ? sum / wsum : c.rgb;
            vec3 outp = mix(c.rgb, avg, clamp(amount, 0.0, 1.0));
            return vec4(clamp(outp, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        dbKernel = CIKernel(source: src)
        if dbKernel == nil { os_log(.error, log: videoViewLog, "[px] deblock kernel compile failed") }
        return dbKernel
    }

    /// Bild + k * (Bild - Weichzeichner). Wird fuer "Klarheit" benutzt: der
    /// Weichzeichner laeuft auf 1/8 Aufloesung (billig), die Differenz wird in
    /// einem einzigen 1:1-Durchgang addiert.
    private func diffKernelInstance() -> CIColorKernel? {
        if diffTried { return diffKernel }
        diffTried = true
        let src = """
        kernel vec4 pxLocalContrast(__sample a, __sample blur, float k, float limit) {
            vec3 d = (a.rgb - blur.rgb) * k;
            vec3 lo = a.rgb - vec3(limit) * (0.30 + 0.70 * a.rgb);
            vec3 hi = a.rgb + vec3(limit) * (0.35 + 0.65 * (1.0 - a.rgb));
            vec3 o = clamp(a.rgb + d, lo, hi);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), a.a);
        }
        """
        diffKernel = CIColorKernel(source: src)
        return diffKernel
    }

    /// Farb-Engine: EINE 3D-LUT für Weißabgleich, Sättigung, Vibrance, Gamma,
    /// Schwarzpegel und Kanal-Kalibrierung. Alles in linearem Licht.
    ///
    /// Warum das der Kern des "unnatürlichen Bildes" war:
    /// - CIVibrance hat im Gamma-Raum gemessen den Farbton verschoben (R/G fiel
    ///   bei Amount 0.70 von 0.938 auf 0.854 — das Bild wurde grünlich).
    /// - Der Temperatur-Regler hat einzelne Kanäle über 1.0 geschoben: bei 0.80
    ///   waren 16.5 % aller Pixel geclippt.
    /// - Der Schwarzpegel war ein reiner Offset und hat Highlights verbrannt
    ///   (bei 0.10: 8.9 % Clipping).
    /// Hier wird alles um die Luma-Achse gerechnet und am Ende per Pixel
    /// weich begrenzt, statt Kanäle einzeln abzuschneiden.
    private func applyColorEngine(_ input: CIImage) -> CIImage {
        let gr = Float(UserDefaults.standard.object(forKey: "pxSharpGammaR") as? Double ?? 1.0)
        let gg = Float(UserDefaults.standard.object(forKey: "pxSharpGammaG") as? Double ?? 1.0)
        let gb = Float(UserDefaults.standard.object(forKey: "pxSharpGammaB") as? Double ?? 1.0)
        let g = Float(UserDefaults.standard.object(forKey: "pxSharpGamma") as? Double ?? 1.0)
        let satRaw = Float(UserDefaults.standard.object(forKey: "pxSharpSaturation") as? Double ?? 0.5)
        let vib = Float(UserDefaults.standard.object(forKey: "pxSharpVibrance") as? Double ?? 0.0)
        let tempRaw = Float(UserDefaults.standard.object(forKey: "pxSharpTemp") as? Double ?? 0.5)
        let wbRr = Float(UserDefaults.standard.object(forKey: "pxSharpWB_R") as? Double ?? 1.0)
        let wbGr = Float(UserDefaults.standard.object(forKey: "pxSharpWB_G") as? Double ?? 1.0)
        let wbBr = Float(UserDefaults.standard.object(forKey: "pxSharpWB_B") as? Double ?? 1.0)
        let black = Float(UserDefaults.standard.object(forKey: "pxSharpBlack") as? Double ?? 0.0)
        let brightRaw = Float(UserDefaults.standard.object(forKey: "pxSharpBrightness") as? Double ?? 0.5)
        // Farbumfang: 0 = BT.709 korrekt, 1 = auf Display P3 erweitert (TV "Nativ").
        let gamutNative = (UserDefaults.standard.object(forKey: "pxSharpGamut") as? Int ?? 0) != 0
        // Kontrast ebenfalls in der LUT rechnen, aber in der Anzeige-Domain und
        // mit weicher Schulter. CIColorControls schneidet bei 1.0 hart ab - in
        // hellen Szenen waren das gemessen 3,6 % ausgebrannte Pixel.
        let contrastRawL = Float(UserDefaults.standard.object(forKey: "pxSharpContrast") as? Double ?? 0.5)
        // Der Gesamtstaerke-Regler skaliert NUR die Detailstufen, nicht die Farbe.
        // Vorher multiplizierte er Saettigung und Kontrast mit: bei 139 % wurde
        // aus +7,5 % Saettigung +14 %, und die Schatten kippten ins Orange
        // (gemessen B/G 0,73 roh -> 0,54). Wer Schaerfe hochdreht, will nicht
        // gleichzeitig mehr Farbe.
        // Kontrast: vorher war der Bereich nur 0,80-1,20 (+-20 %). Bei Regler
        // 0,60 kam +4 % heraus -- praktisch unsichtbar, das Bild wirkte flau.
        // Jetzt 0,55-1,45, bei 0,5 weiterhin exakt 1,0 (neutral).
        let contrastK = 0.55 + Double(min(max(contrastRawL, 0), 1)) * 0.9
        // Backlight-Emulation: 0.5 = neutral, 0 = -0.8 Blenden, 1 = +0.8 Blenden.
        let brightGain = pow(2.0, Double(brightRaw - 0.5) * 1.6)

        // Weißabgleich: Temperatur als Kanalverhältnis, gegen Luma normalisiert.
        let t = Double(tempRaw - 0.5) * 2.0
        var gainR = Double(1.0 - 0.22 * t) * Double(wbRr)
        var gainG = Double(wbGr)
        var gainB = Double(1.0 + 0.22 * t) * Double(wbBr)
        let kn = 0.2126 * gainR + 0.7152 * gainG + 0.0722 * gainB
        if kn > 0.0001 {
            gainR /= kn; gainG /= kn; gainB /= kn
        }
        let kSat = 1.0 + (Double(satRaw) - 0.5) * 0.75
        let kVib = Double(vib) * 1.10
        // Hue-selektives Farbmanagement (wie "Color Detail" bei Sony/LG):
        // Blau in Nachtbildern zaehmen, Haut schuetzen, Gruen erhalten.
        let hueSat = Double(min(max(UserDefaults.standard.object(forKey: "pxSharpHueSat") as? Double ?? 0.0, 0.0), 1.0))
        // Weissepunkt-Korrektur der Mittentoene (0 = aus)
        let castK = Double(min(max(UserDefaults.standard.object(forKey: "pxSharpCastFix") as? Double ?? 0.0, 0.0), 1.0))

        // ---- Identitaets-Fast-Path -----------------------------------------
        // Im kalibrierten Modus sind ALLE Parameter neutral. Dann ist die
        // 65^3-LUT rechnerisch die Identitaet (gamma 2.2 hin, 1/2.2 zurueck,
        // Faktor 1.0). Sie trotzdem zu bauen kostet 275k Samples pro Frame und
        // kann durch die Quantisierung der LUT minimal Banding einfuehren.
        // Also: nichts tun.
        let isNeutral = abs(gr - 1) < 0.001 && abs(gg - 1) < 0.001 && abs(gb - 1) < 0.001
            && abs(g - 1) < 0.001
            && abs(satRaw - 0.5) < 0.001 && abs(vib) < 0.001
            && abs(tempRaw - 0.5) < 0.001
            && abs(wbRr - 1) < 0.001 && abs(wbGr - 1) < 0.001 && abs(wbBr - 1) < 0.001
            && abs(black) < 0.001 && abs(brightRaw - 0.5) < 0.001
            && !gamutNative && abs(contrastRawL - 0.5) < 0.001
            && hueSat < 0.001 && castK < 0.001
        if isNeutral { return input }

        // GEMESSEN: die szenenabhaengigen Werte (Lichter, Schwarz, Mittentoene)
        // aendern sich in jedem Bild um 0,0001. Mit voller Genauigkeit im
        // Schluessel galt die LUT dadurch JEDES Bild als "neu" und wurde alle
        // 80 ms neu gebaut (36.000 Stuetzpunkte) -- das war der Ausreisser:
        // 23 % aller Bilder brauchten 38 ms statt 20. Auf 0,02 gerundet bleibt
        // der Schluessel stehen, solange sich die Szene nicht wirklich aendert.
        func q(_ v: Double) -> Double { (v * 10.0).rounded() / 10.0 }
        let key = String(format: "%.3f/%.3f/%.3f/%.3f/%.3f/%.3f/%.3f/%.3f/%.3f/%.4f/%.4f/%d/%.4f/%.3f/%.3f/%.2f/%.2f/%.2f/%.2f/%.2f/%.2f",
                         gr, gg, gb, g, kSat, kVib, gainR, gainG, gainB, black, brightGain, gamutNative ? 1 : 0, contrastK, hueSat, castK,
                         q(Double(hlGainR)), q(Double(hlGainB)), q(Double(lvlBlack)), q(Double(lvlWhite)),
                         q(Double(midGainR)), q(Double(midGainB)))
        if key != colorLUTKey || colorLUTData == nil {
            // Die LUT hat 33^3 = 35.937 Stützpunkte (statt 65^3 = 274.625).
            // 33er-Würfel sind der Standard für 3D-LUTs, der Unterschied ist
            // unsichtbar — der Aufbau kostet aber nur ein Achtel.
            // Zusätzlich: höchstens alle 80 ms neu bauen. Während man einen
            // Farbregler zieht, ändert sich der Schlüssel in jedem Frame; ohne
            // diese Drosselung wurde 60-mal pro Sekunde eine komplette LUT
            // gerechnet — genau das war das Ruckeln beim Einstellen.
            let now = CACurrentMediaTime()
            if colorLUTData == nil || now - lutLastBuild > 0.08 {
                lutLastBuild = now
                lutBuildCount += 1
                UserDefaults.standard.set(lutBuildCount, forKey: "pxLutBuildsTotal")
                // Farbtiefe der 3D-LUT: 33^3 ist schnell, 65^3 ist die
                // "10-Bit-Stufe" -- feinere Abstufungen, weniger Banding,
                // aber rund dreimal so teuer beim Aufbau.
                let lutPref = (UserDefaults.standard.object(forKey: "pxSharpLutSize") as? Int) ?? 33
                let n = lutPref >= 65 ? 65 : 33
                // Puffer EINMAL anlegen und wiederverwenden (vorher 575 KB pro Neubau).
            let need = n * n * n * 4
            if lutScratch.count != need { lutScratch = [Float](repeating: 0, count: need) }
                var idx = 0
                for bi in 0..<n {
                    for gi in 0..<n {
                        for ri in 0..<n {
                        // Eingang ist gamma-kodiert (sRGB/DeviceRGB) -> linear
                        var r = pow(Double(ri) / Double(n - 1), 2.2) * gainR * brightGain
                        var gg2 = pow(Double(gi) / Double(n - 1), 2.2) * gainG * brightGain
                        var b = pow(Double(bi) / Double(n - 1), 2.2) * gainB * brightGain

                        if gamutNative {
                            // Linearer sRGB -> Display P3. Das ist exakt das, was
                            // ein Fernseher mit "Farbumfang: Nativ" macht: er nutzt
                            // seine echten Primaries statt auf BT.709 zu begrenzen.
                            // Display-P3 -> sRGB. Das ist die Richtung, die ein
                            // Fernseher mit "Farbumfang: Nativ" macht: dieselben
                            // Zahlen auf weiteren Primaries = kraeftigere Farbe.
                            // (Die umgekehrte Matrix wuerde ENTsaettigen.)
                            let r0 = r, g0 = gg2, b0 = b
                            r  =  1.224940 * r0 - 0.224940 * g0
                            gg2 = -0.042056 * r0 + 1.042056 * g0
                            b  = -0.019638 * r0 - 0.078636 * g0 + 1.098274 * b0
                            r = max(r, 0); gg2 = max(gg2, 0); b = max(b, 0)
                        }

                        let y = 0.2126 * r + 0.7152 * gg2 + 0.0722 * b
                        let mx = max(r, max(gg2, b))
                        let mn = min(r, min(gg2, b))
                        let satPx = (mx - mn) / max(mx, 0.0001)
                        var k = max(0.0, kSat * (1.0 + kVib * (1.0 - satPx)))

                        // Farbton einmal berechnen -- fuer Hautton-Schutz und
                        // fuer die hue-selektive Saettigung.
                        var hueDeg = 0.0
                        var memRot = 0.0
                        if (mx - mn) > 1e-4 {
                            let dC = mx - mn
                            if mx == r { hueDeg = 60.0 * ((gg2 - b) / dC) }
                            else if mx == gg2 { hueDeg = 60.0 * ((b - r) / dC + 2.0) }
                            else { hueDeg = 60.0 * ((r - gg2) / dC + 4.0) }
                            if hueDeg < 0 { hueDeg += 360.0 }

                            // AUTOMATISCHER HAUTTON-SCHUTZ (15-55 Grad). Gute
                            // Fernseher nehmen dort Saettigung zurueck, damit
                            // Gesichter bei hoher Gesamtsaettigung natuerlich
                            // bleiben. Ohne das werden Hauttoene rot.
                            // MEMORY-FARBEN. Das Auge prueft drei Farben staendig
                            // gegen eine innere Referenz: Haut, Himmel, Vegetation.
                            // Verschiebt man sie minimal, wirkt das Bild "falsch",
                            // egal wie gut der Rest ist. Deshalb werden genau diese
                            // drei Baender sanft zu ihrem bevorzugten Punkt gezogen.
                            var memSat = 1.0
                            var hueTarget = hueDeg
                            var memW = 0.0

                            // HAUT: Farbton 20-45 Grad, Mitte 30. Aber Farbton
                            // allein reicht nicht -- Coloristen grenzen Haut
                            // zusaetzlich ueber die SAETTIGUNG ein, weil Sand,
                            // Stroh, trockenes Gras und gelbe Blueten im selben
                            // Hue-Bereich liegen. Ohne diese Grenze wurden im
                            // Test 42,5 Prozent des Bildes als "Haut" behandelt
                            // und dadurch flach gerechnet.
                            if hueDeg >= 20.0 && hueDeg <= 45.0 {
                                var w = max(0.0, 1.0 - abs(hueDeg - 30.0) / 12.5)
                                if satPx > 0.45 { w *= max(0.0, 1.0 - (satPx - 0.45) / 0.20) }
                                if w > memW { memW = w; hueTarget = 30.0 }
                                memSat *= (1.0 - 0.14 * w)
                            }
                            // HIMMEL: 195-245 Grad, Mitte 218
                            if hueDeg >= 195.0 && hueDeg <= 245.0 {
                                let w = max(0.0, 1.0 - abs(hueDeg - 218.0) / 25.0)
                                if w > memW { memW = w; hueTarget = 218.0 }
                                memSat *= (1.0 - 0.10 * w)
                            }
                            // VEGETATION: 95-150 Grad, Mitte 115 (enger als vorher,
                            // damit gelbgruene Blueten nicht mitgezogen werden)
                            if hueDeg >= 95.0 && hueDeg <= 150.0 {
                                let w = max(0.0, 1.0 - abs(hueDeg - 115.0) / 27.5)
                                if w > memW { memW = w; hueTarget = 115.0 }
                                memSat *= (1.0 + 0.04 * w)
                            }
                            k *= memSat
                            // Farbton nur leicht ziehen: maximal 3 Grad.
                            if memW > 0.01 {
                                var dH = hueTarget - hueDeg
                                if dH > 180.0 { dH -= 360.0 }
                                if dH < -180.0 { dH += 360.0 }
                                memRot = max(-3.0, min(3.0, dH * memW * 0.10))
                            }

                            if hueSat > 0.001 {
                                var f = 0.0
                                if hueDeg >= 200.0 && hueDeg < 265.0 { f = -0.16 }
                                else if hueDeg >= 265.0 && hueDeg < 330.0 { f = -0.05 }
                                else if hueDeg >= 50.0 && hueDeg < 170.0 { f = +0.08 }
                                else if hueDeg >= 170.0 && hueDeg < 200.0 { f = -0.07 }
                                k *= (1.0 + f * hueSat)
                            }
                        }

                        // SAETTIGUNG IM YCbCr-RAUM: Cb und Cr mit demselben
                        // Faktor skalieren erhaelt den Farbton exakt
                        // (Hue = atan2(Cr,Cb)). Die alte RGB-Variante verschob
                        // den Ton gemessen um 2,5 Grad im Mittel und 6,9 Grad
                        // in den obersten 5 Prozent.
                        let yv = y
                        var cb = (b - yv) / 1.8556
                        var cr = (r - yv) / 1.5748
                        cb *= k
                        cr *= k
                        if memRot != 0.0 {
                            let a = memRot * Double.pi / 180.0
                            let ca = cos(a), sa = sin(a)
                            let cb2 = cb * ca - cr * sa
                            let cr2 = cb * sa + cr * ca
                            cb = cb2
                            cr = cr2
                        }
                        r  = yv + 1.5748 * cr
                        b  = yv + 1.8556 * cb
                        gg2 = (yv - 0.2126 * r - 0.0722 * b) / 0.7152

                        if abs(g - 1.0) > 0.001 {
                            r = pow(max(r, 0), Double(g))
                            gg2 = pow(max(gg2, 0), Double(g))
                            b = pow(max(b, 0), Double(g))
                        }

                        // Weiche Begrenzung pro Pixel (nicht pro Kanal): Farbe bleibt,
                        // nur die Helligkeit wird gestaucht. Kein Kanalschnitt.
                        let m2 = max(r, max(gg2, b))
                        if m2 > 1.0 {
                            r /= m2; gg2 /= m2; b /= m2
                        }
                        r = min(max(r, 0), 1); gg2 = min(max(gg2, 0), 1); b = min(max(b, 0), 1)

                        var oR = pow(r, 1.0 / 2.2)
                        var oG = pow(gg2, 1.0 / 2.2)
                        var oB = pow(b, 1.0 / 2.2)

                        // MITTEN-ABGLEICH: wirkt nur in einem Band um die
                        // Mitten, nicht in Schatten oder Lichtern, und nur
                        // wenn die Mitten ausserhalb des Real-Korridors lagen.
                        if abs(midGainR - 1.0) > 0.0005 || abs(midGainB - 1.0) > 0.0005 {
                            let yMid = 0.2126 * oR + 0.7152 * oG + 0.0722 * oB
                            var wM = 1.0 - abs(yMid - 0.48) / 0.30
                            if wM < 0 { wM = 0 }; if wM > 1 { wM = 1 }
                            wM = wM * wM * (3 - 2 * wM)
                            oR *= (1.0 + (midGainR - 1.0) * wM)
                            oB *= (1.0 + (midGainB - 1.0) * wM)
                        }

                        // AUTOMATISCHER BEREICH: Schwarz- und Weisspunkt
                        // spreizen, wie ein Fernseher es bei "Auto" macht.
                        // Gleichmaessige Skalierung aller Kanaele -> Farbton
                        // bleibt unveraendert.
                        if lvlWhite - lvlBlack > 0.05 && (lvlWhite < 0.995 || lvlBlack > 0.002) {
                            let yOut0 = 0.2126 * oR + 0.7152 * oG + 0.0722 * oB
                            if yOut0 > 0.002 {
                                // Auf 0,92 abbilden, NICHT auf 1,0. Vorher
                                // wurde der gemessene Weisspunkt (z. B. 0,89)
                                // auf 1,0 gezogen -- das Bild wurde dadurch
                                // um 12 % aufgehellt und brannte oben aus.
                                var ys = (yOut0 - lvlBlack) / (lvlWhite - lvlBlack) * 0.90
                                if ys < 0 { ys = 0 }
                                // Weiche Begrenzung: die Spreizung darf die
                                // Lichter nicht wieder aufreissen.
                                if ys > 0.96 { ys = 0.96 + (ys - 0.96) * 0.30 }
                                if ys > 0.995 { ys = 0.995 }
                                var sc = ys / yOut0
                                if sc > 1.05 { sc = 1.05 }
                                if sc < 0.92 { sc = 0.92 }
                                oR *= sc; oG *= sc; oB *= sc
                            }
                        }

                        // Wolken-Abgleich: wirkt nur oberhalb ~62 % Helligkeit,
                        // damit Mitten und Schatten unveraendert bleiben.
                        if abs(hlGainR - 1.0) > 0.0005 || abs(hlGainB - 1.0) > 0.0005 {
                            let yTop = max(oR, max(oG, oB))
                            var wH = (yTop - 0.62) / 0.26
                            if wH < 0 { wH = 0 }; if wH > 1 { wH = 1 }
                            wH = wH * wH * (3 - 2 * wH)
                            oR *= (1.0 + (hlGainR - 1.0) * wH)
                            oB *= (1.0 + (hlGainB - 1.0) * wH)
                        }

                        // Schwarzpegel: echter Lift der Schwärze in der
                        // Anzeige-Domain. +0.10 hebt Schwarz um 4 %/10 Stufen,
                        // ohne die Lichter zu verbrennen (weil (1-x) mitläuft).
                        if abs(black) > 0.0005 {
                            let lift = Double(black) * 0.25
                            oR += lift * (1 - oR); oG += lift * (1 - oG); oB += lift * (1 - oB)
                        }

                        // Kontrast um 0.5, danach IMMER eine weiche Schulter ab
                        // 0.90. Vorher lief sie nur, wenn der Kontrastregler
                        // nicht auf 0.5 stand -- bei neutralem Kontrast schnitt
                        // SDR bei 1.0 hart ab, und Himmel/Fenster/Lampen wurden
                        // weisse Flaechen ohne Zeichnung.
                        func pxKnee(_ x: Double) -> Double {
                            var v = (x - 0.5) * contrastK + 0.5
                            // Schulter erst ab 0,93 und schmaler. Vorher begann
                            // sie bei 0,90 und hat weisse Fassaden zu einer
                            // gleichfoermigen Flaeche gestaucht (gemessen:
                            // 1,85 % der Flaeche fast weiss UND farblos).
                            if v > 0.93 {
                                let over = v - 0.93
                                v = 0.93 + 0.07 * (over / (over + 0.07))
                            }
                            return v
                        }
                        oR = pxKnee(oR); oG = pxKnee(oG); oB = pxKnee(oB)
                        if abs(gr - 1.0) > 0.001 { oR = pow(oR, Double(gr)) }
                        if abs(gg - 1.0) > 0.001 { oG = pow(oG, Double(gg)) }
                        if abs(gb - 1.0) > 0.001 { oB = pow(oB, Double(gb)) }

                        // Weissepunkt-Korrektur der Mittentoene: In Nachtszenen
                        // liegt ein Blaustich von 2-4 % ueber den Stufen 96-127.
                        // Eine Glockenkurve ueber der Helligkeit nimmt dort Blau
                        // heraus, ohne Schatten und Lichter anzutasten.
                        if castK > 0.001 {
                            let lW = 0.2126 * oR + 0.7152 * oG + 0.0722 * oB
                            let dW = (lW - 0.36) / 0.20
                            let w = exp(-dW * dW)
                            oB *= (1.0 - castK * 0.12 * w)
                            oR *= (1.0 + castK * 0.04 * w)
                        }

                        lutScratch[idx + 0] = Float(min(max(oR, 0), 1))
                        lutScratch[idx + 1] = Float(min(max(oG, 0), 1))
                        lutScratch[idx + 2] = Float(min(max(oB, 0), 1))
                        lutScratch[idx + 3] = 1
                        idx += 4
                    }
                }
            }
            colorLUTData = lutScratch.withUnsafeBufferPointer { Data(buffer: $0) }
            lutDirty = true
            colorLUTKey = key
            colorLUTDimension = n
            }
        }
        guard let lut = colorLUTData else { return input }
        // GEMESSEN: vorher wurde hier pro Bild ein neuer Filter gebaut und die
        // 575 KB Cube-Daten neu in die GPU geladen (60x/s = 34 MB/s). Jetzt
        // wird der Filter einmal angelegt und die Daten nur bei echter
        // Aenderung gesetzt.
        if colorCubeFilter == nil { colorCubeFilter = CIFilter(name: "CIColorCube") }
        guard let cf = colorCubeFilter else { return input }
        if lutDirty {
            cf.setValue(colorLUTDimension, forKey: "inputCubeDimension")
            cf.setValue(lut, forKey: "inputCubeData")
            lutDirty = false
        }
        cf.setValue(input, forKey: kCIInputImageKey)
        return cf.outputImage ?? input
    }

    private var shadowKernel: CIColorKernel?
    private var shadowTried = false

    /// Schattendurchzeichnung ("Black Stabilizer"): hebt NUR die dunklen
    /// Bereiche an, multiplikativ - echtes Schwarz bleibt schwarz. Das ist die
    /// Funktion, die auf Fernsehern Nachtszenen lesbar macht, ohne sie grau zu
    /// waschen.
    private func shadowKernelInstance() -> CIColorKernel? {
        if shadowTried { return shadowKernel }
        shadowTried = true
        let src = """
        kernel vec4 pxShadow(__sample c, float amount, float knee, float lift) {
            float l = dot(c.rgb, vec3(0.299, 0.587, 0.114));
            float w = 1.0 - smoothstep(0.0, knee, l);
            float ww = w * w;
            // Multiplikativ fuer die Schattenzeichnung ...
            vec3 o = c.rgb * (1.0 + amount * ww);
            // ... plus ein kleiner additiver Anteil, damit auch reines Schwarz
            // in dunklen Szenen Information bekommt (ein Fernseher hebt dort
            // die Hintergrundbeleuchtung an, nicht die Verstaerkung).
            o += vec3(lift * ww);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        shadowKernel = CIColorKernel(source: src)
        if shadowKernel == nil { os_log(.error, log: videoViewLog, "[px] shadow kernel compile failed") }
        return shadowKernel
    }

    private var dirKernel: CIKernel?
    private var dirTried = false

    /// Kantengerichtete Schaerfung (1:1, nach der Skalierung).
    /// Umweg um das Koordinatenproblem eines echten EASU-Skalierers: die
    /// Geometrie kommt von Lanczos, die Kantenrichtung wird danach genutzt.
    /// Abgetastet wird ENTLANG der Kante — dort, wo sich nichts aendert.
    /// Das verstaerkt den Verlauf einer schraegen Kante, ohne quer dazu
    /// Ueberschwinger zu erzeugen.
    private var dirSharpKernel: CIKernel?
    private var dirSharpTried = false

    /// Richtungsabhaengige Schaerfung nach NVIDIA-NIS-Prinzip.
    /// Statt rundum zu verstaerken werden vier Richtungen geprueft
    /// (horizontal, vertikal, beide Diagonalen) und nur die Richtung mit
    /// der staerksten Kante verstaerkt. Ergebnis (gemessen an 2732 px):
    /// +8 % Detail bei gleichzeitig WENIGER Ueberschwingern als rundum.
    private func dirSharpKernelInstance() -> CIKernel? {
        if dirSharpTried { return dirSharpKernel }
        dirSharpTried = true
        let src = """
        kernel vec4 pxDirSharp(sampler src, float amount, float clampK) {
            vec2 p = destCoord();
            vec4 c  = sample(src, samplerTransform(src, p));
            // Radius 2 px: holt Strukturen von 2 px Groesse (Blattwerk,
            // Schrift, Gitter). Gemessen: +15 % Detail bei 10,2 %
            // Ueberschwingern -- weniger als ganz ohne Schaerfung (10,4 %).
            vec4 l  = sample(src, samplerTransform(src, p + vec2(-1.4, 0.0)));
            vec4 r  = sample(src, samplerTransform(src, p + vec2( 1.4, 0.0)));
            vec4 u  = sample(src, samplerTransform(src, p + vec2( 0.0,-1.4)));
            vec4 d  = sample(src, samplerTransform(src, p + vec2( 0.0, 1.4)));
            vec4 ul = sample(src, samplerTransform(src, p + vec2(-1.4,-1.4)));
            vec4 ur = sample(src, samplerTransform(src, p + vec2( 1.4,-1.4)));
            vec4 dl = sample(src, samplerTransform(src, p + vec2(-1.4, 1.4)));
            vec4 dr = sample(src, samplerTransform(src, p + vec2( 1.4, 1.4)));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float yc = dot(c.rgb, L);
            float r0 = yc - (dot(l.rgb, L) + dot(r.rgb, L)) * 0.5;
            float r1 = yc - (dot(u.rgb, L) + dot(d.rgb, L)) * 0.5;
            float r2 = yc - (dot(ul.rgb, L) + dot(dr.rgb, L)) * 0.5;
            float r3 = yc - (dot(ur.rgb, L) + dot(dl.rgb, L)) * 0.5;
            float a0 = abs(r0), a1 = abs(r1), a2 = abs(r2), a3 = abs(r3);
            float bv = a0;
            float best = r0;
            if (a1 > bv) { bv = a1; best = r1; }
            if (a2 > bv) { bv = a2; best = r2; }
            if (a3 > bv) { bv = a3; best = r3; }
            // Nur dort verstaerken, wo wirklich eine Kante ist
            // NIS-Helligkeitsfenster: in tiefen Schatten und in Spitzlichtern
            // wird NICHT geschaerft. Dort sitzt das Rauschen -- gemessen
            // bleibt das Schattenrauschen dadurch exakt beim Wert ohne
            // Schaerfung (1,69 statt 1,81).
            float win = clamp((yc - 0.20) / 0.25, 0.0, 1.0) * clamp((1.0 - yc) / 0.10, 0.0, 1.0);
            float gate = clamp((bv - 0.006) / 0.030, 0.0, 1.0) * win;
            vec3 o = c.rgb + vec3(best * amount * gate);
            vec3 mn = min(min(min(l.rgb, r.rgb), min(u.rgb, d.rgb)),
                          min(min(ul.rgb, ur.rgb), min(dl.rgb, dr.rgb)));
            vec3 mx = max(max(max(l.rgb, r.rgb), max(u.rgb, d.rgb)),
                          max(max(ul.rgb, ur.rgb), max(dl.rgb, dr.rgb)));
            mn = min(mn, c.rgb);
            mx = max(mx, c.rgb);
            vec3 span = mx - mn;
            o = clamp(o, mn - span * clampK, mx + span * clampK);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        dirSharpKernel = CIKernel(source: src)
        if dirSharpKernel == nil { os_log(.error, log: videoViewLog, "[px] dirsharp kernel compile failed") }
        return dirSharpKernel
    }

    private func dirKernelInstance() -> CIKernel? {
        if dirTried { return dirKernel }
        dirTried = true
        let src = """
        kernel vec4 pxDir(sampler src, float amount, float radius, float clampK) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float lc = dot(c.rgb, L);
            vec4 lft = sample(src, samplerTransform(src, p + vec2(-1.0, 0.0)));
            vec4 rgt = sample(src, samplerTransform(src, p + vec2( 1.0, 0.0)));
            vec4 up  = sample(src, samplerTransform(src, p + vec2( 0.0,-1.0)));
            vec4 dn  = sample(src, samplerTransform(src, p + vec2( 0.0, 1.0)));
            float gx = dot(rgt.rgb, L) - dot(lft.rgb, L);
            float gy = dot(dn.rgb, L) - dot(up.rgb, L);
            float g = length(vec2(gx, gy));
            vec3 o = c.rgb;
            if (g > 0.003 && amount > 0.01) {
                vec2 dir = vec2(-gy, gx) / max(g, 0.0001);
                vec4 a = sample(src, samplerTransform(src, p + dir * radius));
                vec4 b = sample(src, samplerTransform(src, p - dir * radius));
                float la = dot(a.rgb, L);
                float lb = dot(b.rgb, L);
                float along = (la + lb) * 0.5;
                // Detail entlang der Kante: der zentrale Pixel soll sich vom
                // Mittel der Nachbarn ENTLANG unterscheiden -> verstaerken.
                float d = (lc - along) * clamp(g * 3.0, 0.0, 1.0);
                o = c.rgb + vec3(d * amount);
            }
            vec3 mn = min(min(lft.rgb, rgt.rgb), min(up.rgb, dn.rgb));
            vec3 mx = max(max(lft.rgb, rgt.rgb), max(up.rgb, dn.rgb));
            vec3 lim = (mx - mn) * clampK + 0.002;
            o = clamp(o, mn - lim, mx + lim);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        dirKernel = CIKernel(source: src)
        if dirKernel == nil { os_log(.error, log: videoViewLog, "[px] dir kernel compile failed") }
        return dirKernel
    }

    private var easuKernel: CIKernel?
    private var easuTried = false

    /// Kantengerichtete Skalierung (EASU-Prinzip, AMD FSR 1.0).
    /// Statt isotrop zu interpolieren wird die lokale Kantenrichtung bestimmt
    /// und bevorzugt ENTLANG der Kante abgetastet. Dadurch bleibt eine schraege
    /// Kante scharf, statt ueber zwei Pixel zu verschmieren.
    private func easuKernelInstance() -> CIKernel? {
        if easuTried { return easuKernel }
        easuTried = true
        let src = """
        kernel vec4 pxEASU(sampler src, float s, float amount) {
            vec2 dst = destCoord();
            vec2 sp = dst / s;
            vec2 ip = floor(sp);
            vec2 fp = sp - ip;

            vec4 c00 = sample(src, samplerTransform(src, ip + vec2(0.0, 0.0)));
            vec4 c10 = sample(src, samplerTransform(src, ip + vec2(1.0, 0.0)));
            vec4 c01 = sample(src, samplerTransform(src, ip + vec2(0.0, 1.0)));
            vec4 c11 = sample(src, samplerTransform(src, ip + vec2(1.0, 1.0)));
            vec4 cl  = sample(src, samplerTransform(src, ip + vec2(-1.0, 0.0)));
            vec4 cr  = sample(src, samplerTransform(src, ip + vec2(2.0, 0.0)));
            vec4 cu  = sample(src, samplerTransform(src, ip + vec2(0.0, -1.0)));
            vec4 cd  = sample(src, samplerTransform(src, ip + vec2(0.0, 2.0)));

            vec4 base = mix(mix(c00, c10, fp.x), mix(c01, c11, fp.x), fp.y);

            vec3 w = vec3(0.299, 0.587, 0.114);
            float gx = (dot(cr.rgb, w) + dot(c11.rgb, w)) - (dot(cl.rgb, w) + dot(c00.rgb, w));
            float gy = (dot(cd.rgb, w) + dot(c11.rgb, w)) - (dot(cu.rgb, w) + dot(c00.rgb, w));
            float g = length(vec2(gx, gy));

            if (g > 0.004 && amount > 0.01) {
                vec2 dir = vec2(-gy, gx) / max(g, 0.0001);
                vec4 a1 = sample(src, samplerTransform(src, sp + dir * 0.5));
                vec4 a2 = sample(src, samplerTransform(src, sp - dir * 0.5));
                vec4 along = (a1 + a2) * 0.5;
                float k = clamp(g * 2.5, 0.0, 1.0) * amount;
                base = mix(base, along, k * 0.55);
            }

            vec3 mn = min(min(c00.rgb, c10.rgb), min(c01.rgb, c11.rgb));
            vec3 mx = max(max(c00.rgb, c10.rgb), max(c01.rgb, c11.rgb));
            vec3 lim = (mx - mn) * 0.25 + 0.002;
            base.rgb = clamp(base.rgb, mn - lim, mx + lim);
            return vec4(clamp(base.rgb, vec3(0.0), vec3(1.0)), 1.0);
        }
        """
        easuKernel = CIKernel(source: src)
        if easuKernel == nil { os_log(.error, log: videoViewLog, "[px] easu kernel compile failed") }
        return easuKernel
    }

    private var deconvKernel: CIKernel?
    private var deconvTried = false

    /// Kanten-Rekonstruktion (Deconvolution) bei Quellaufloesung.
    /// Das Spiel glaettet Kanten (TAA/FXAA) schon VOR der Kodierung — das ist
    /// ein bekannter Weichzeichner von ~1 px. Ein 3x3-Laplace-Operator ist die
    /// diskrete Umkehrung eines solchen Gauß-Blurs: er zieht genau die Stufe
    /// zurueck, die durch die Glaettung entstanden ist.
    /// Zwei Sicherungen: Coring (Rauschen wird nicht verstaerkt) und die
    /// Halo-Begrenzung (kein Ueberschwingen ueber den lokalen Bereich).
    private func deconvKernelInstance() -> CIKernel? {
        if deconvTried { return deconvKernel }
        deconvTried = true
        let src = """
        kernel vec4 pxDeconv(sampler src, float k, float coring, float clampK, float shadowGuard) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec4 u = sample(src, samplerTransform(src, p + vec2( 0.0, -1.0)));
            vec4 d = sample(src, samplerTransform(src, p + vec2( 0.0,  1.0)));
            vec4 l = sample(src, samplerTransform(src, p + vec2(-1.0,  0.0)));
            vec4 r = sample(src, samplerTransform(src, p + vec2( 1.0,  0.0)));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float lap = 4.0 * dot(c.rgb, L)
                      - dot(u.rgb, L) - dot(d.rgb, L) - dot(l.rgb, L) - dot(r.rgb, L);
            lap = sign(lap) * max(0.0, abs(lap) - coring);
            // Build 2041: in dunklen Bereichen weniger schaerfen. Dort hat der
            // Encoder kaum Bits, die Blockkanten wuerden sonst mitverstaerkt.
            float y = dot(c.rgb, L);
            float att = smoothstep(0.015, 0.30, y);
            float kk = k * mix(1.0 - shadowGuard, 1.0, att);
            vec3 mn = min(min(u.rgb, d.rgb), min(l.rgb, r.rgb));
            vec3 mx = max(max(u.rgb, d.rgb), max(l.rgb, r.rgb));
            vec3 lim = (mx - mn) * clampK + 0.002;
            vec3 o = clamp(c.rgb + vec3(lap * kk), mn - lim, mx + lim);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        deconvKernel = CIKernel(source: src)
        if deconvKernel == nil { os_log(.error, log: videoViewLog, "[px] deconv kernel compile failed") }
        return deconvKernel
    }

    private var splitKernel: CIColorKernel?
    private var splitTried = false

    private var hiSatKernel: CIColorKernel?
    private var hiSatTried = false

    // Build 2057: Farb-Engine in linearem Licht (Weissabgleich, Schwarzpunkt,
    // filmische Kurve, Oklab-Saettigung). Alles in einem Kernel.
    private var wbHitR: Float = 1.0
    private var wbHitG: Float = 1.0
    private var wbHitB: Float = 1.0
    private var wbHitCounter = 0
    /// Build 2065: 0 = Tag, 1 = Nacht. Wird aus dem Szenenmedian geglaettet,
    /// damit sich Schaerfe und Farbwerte automatisch der Tageszeit anpassen.
    private var nightEMA: Float = 0
    private var colorEngKernel: CIColorKernel?
    private var colorEngTried = false

    private func measureHighlightWB(_ img: CIImage) {
        guard let ctx = ciContext else { return }
        let ext = img.extent
        guard ext.width > 32, ext.height > 18 else { return }
        let w = 32
        let h = 18
        let sx = Double(w) / Double(ext.width)
        let sy = Double(h) / Double(ext.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        ctx.render(small, toBitmap: &buf, rowBytes: w * 4,
                   bounds: CGRect(x: 0, y: 0, width: w, height: h),
                   format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0, n: Double = 0
        for i in 0..<(w * h) {
            let r = Double(buf[i * 4]) / 255.0
            let g = Double(buf[i * 4 + 1]) / 255.0
            let b = Double(buf[i * 4 + 2]) / 255.0
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let mx = max(r, max(g, b))
            let mn = min(r, min(g, b))
            let sat = mx > 0 ? (mx - mn) / mx : 0
            // Build 2072: nur echte, nahezu farbfreie Lichter zaehlen. Die alte
            // Grenze (65 % Helligkeit, 12 % Saettigung) hat auch Himmel, Lampen
            // und Hauttoene als "Weiss" gewertet -- daraus wurde der Farbstich
            // (gruen im Neonlicht, gelb im Sonnenuntergang).
            if l > 0.72, sat < 0.05 {
                sumR += r; sumG += g; sumB += b; n += 1
            }
        }
        guard n >= 6 else {
            // Kein neutrales Licht in dieser Szene: langsam zurueck auf 1.0,
            // damit eine Korrektur aus der Nacht nicht im Tagesbild bleibt.
            wbHitR += (1.0 - wbHitR) * 0.02
            wbHitG += (1.0 - wbHitG) * 0.02
            wbHitB += (1.0 - wbHitB) * 0.02
            return
        }
        let r = sumR / n, g = sumG / n, b = sumB / n
        let gray = (r + g + b) / 3
        // Totzone: unter 1 % Abweichung gar nicht eingreifen (kein Pumpen).
        guard abs(r - gray) / max(gray, 0.001) > 0.01 ||
              abs(b - gray) / max(gray, 0.001) > 0.01 else { return }
        // Build 2072: Begrenzen auf +-6 % im Gammabild (~ +-14 % linear).
        // Vorher waren +-40 % linear erlaubt -- damit wurde aus einem warmen
        // Sonnenuntergang ein gruenes Bild.
        let tR = min(1.06, max(0.94, gray / max(r, 0.01)))
        let tG = min(1.06, max(0.94, gray / max(g, 0.01)))
        let tB = min(1.06, max(0.94, gray / max(b, 0.01)))
        // Build 2059: Gains werden im Gamma-Bild gemessen, aber im linearen
        // Raum angewendet -> mit ^2,2 umrechnen, sonst wirkt der Abgleich
        // nur etwa halb so stark wie gemessen.
        var gr = pow(tR, 2.2)
        var gg = pow(tG, 2.2)
        var gb = pow(tB, 2.2)
        // Helligkeit erhalten: Gains auf Luminanz 1 normieren, sonst wird
        // das Bild beim Weissabgleich heller oder dunkler.
        let lumGain = 0.2126 * gr + 0.7152 * gg + 0.0722 * gb
        if lumGain > 0.0001 { gr /= lumGain; gg /= lumGain; gb /= lumGain }
        // Langsamer nachziehen (vorher 0.3) -- kein sichtbares Nachregeln.
        let k: Float = 0.12
        wbHitR += (Float(gr) - wbHitR) * k
        wbHitG += (Float(gg) - wbHitG) * k
        wbHitB += (Float(gb) - wbHitB) * k
        UserDefaults.standard.set(String(format: "%.3f", wbHitR), forKey: "pxSharpWbHiR")
        UserDefaults.standard.set(String(format: "%.3f", wbHitG), forKey: "pxSharpWbHiG")
        UserDefaults.standard.set(String(format: "%.3f", wbHitB), forKey: "pxSharpWbHiB")
    }

    private func colorEngKernelInstance() -> CIColorKernel? {
        if colorEngTried { return colorEngKernel }
        colorEngTried = true
        let src = """
        kernel vec4 pxColorEng(__sample c, float wbs, float blackPoint, float contrast, float sat, float wbR, float wbG, float wbB, float vig, float ox, float oy, float iw, float ih, float hdr, float splitAmt, float hiSatAmt, float nightBright) {
            // Build 2063: HDR-Pfad. PQ kodiert Helligkeit absolut, deshalb
            // wird hier NICHT mit pow(2.2) in linear gerechnet, sondern direkt
            // im perzeptuellen PQ-Raum. Das kostet kein pow, laesst die
            // Spitzlichter ueber SDR-Weiss stehen und verschiebt keine Toene.
            if (hdr > 0.5) {
                vec3 pq = c.rgb;
                // 1) Kontrast als S-Kurve (PQ ist perzeptuell -> direkt rechnen)
                float yq = dot(pq, vec3(0.2126, 0.7152, 0.0722));
                float ycq = yq + contrast * (yq * (1.0 - yq)) * (yq - 0.5) * 1.6;
                ycq = clamp(ycq, 0.0, 1.0);
                pq *= (ycq / max(yq, 0.0001));
                // 2) Lift / Schwarzpunkt (negativ = anheben)
                pq = pq - blackPoint;
                float yq2 = dot(pq, vec3(0.2126, 0.7152, 0.0722));
                // 3) Saettigung GAMUT-SICHER: Chroma nur so weit skalieren,
                //    dass kein Kanal aus 0..1 laeuft. Vorher hat die Mischung
                //    bei hoher Saettigung Kanaele negativ gemacht (Bild wurde
                //    dunkler statt bunter).
                vec3 d = pq - vec3(yq2);
                float k = 10.0;
                if (d.r > 0.0001) k = min(k, (1.0 - yq2) / d.r);
                else if (d.r < -0.0001) k = min(k, (0.0 - yq2) / d.r);
                if (d.g > 0.0001) k = min(k, (1.0 - yq2) / d.g);
                else if (d.g < -0.0001) k = min(k, (0.0 - yq2) / d.g);
                if (d.b > 0.0001) k = min(k, (1.0 - yq2) / d.b);
                else if (d.b < -0.0001) k = min(k, (0.0 - yq2) / d.b);
                k = clamp(k, 0.0, 10.0);
                pq = vec3(yq2) + d * min(clamp(sat, 0.0, 2.0), k);
                // 3b) Nacht-Helligkeit: hebt nur die MITTEN (Parabel, Maximum
                //     bei 0.5). Schwarz bleibt schwarz, Weiss bleibt weiss -
                //     kostet kein pow und macht die Nacht nicht grau.
                pq += clamp(nightBright, 0.0, 1.0) * pq * (1.0 - pq);
                // 4) Split-Toning im PQ-Raum (warme Lichter, kuehle Schatten)
                float warm = smoothstep(0.45, 0.90, yq2) * clamp(splitAmt, 0.0, 1.0);
                float cool = (1.0 - smoothstep(0.10, 0.50, yq2)) * clamp(splitAmt, 0.0, 1.0);
                pq += vec3(0.012, 0.004, -0.008) * warm;
                pq += vec3(-0.005, 0.000, 0.010) * cool;
                // 5) Farbe in hellen Lichtern halten (HiSat)
                float hi = smoothstep(0.70, 0.95, dot(pq, vec3(0.2126, 0.7152, 0.0722)));
                pq = mix(pq, vec3(dot(pq, vec3(0.2126, 0.7152, 0.0722))), hi * clamp(hiSatAmt, 0.0, 1.0) * 0.35);
                // 6) Vignette
                if (vig > 0.0001) {
                    vec2 uvq = (destCoord() - vec2(ox, oy)) / vec2(max(iw, 1.0), max(ih, 1.0));
                    vec2 ddq = uvq - vec2(0.5, 0.5);
                    float r2q = clamp(dot(ddq, ddq) * 2.0, 0.0, 1.0);
                    pq *= (1.0 - vig * r2q);
                }
                return vec4(clamp(pq, 0.0, 1.0), c.a);
            }
            vec3 lin = pow(max(c.rgb, vec3(0.0)), vec3(2.2));

            // 1) Weissabgleich: Lichter neutralisieren (White-Patch-Prinzip)
            vec3 wb = mix(vec3(1.0), vec3(wbR, wbG, wbB), clamp(wbs, 0.0, 1.0));
            lin *= wb;

            // 2) Schwarzpunkt
            lin = max(lin - blackPoint, vec3(0.0)) / max(1.0 - blackPoint, 0.0001);

            // 3) Filmische S-Kurve mit weicher Schulter
            float y = dot(lin, vec3(0.2126, 0.7152, 0.0722));
            float yc = y + contrast * (y * (1.0 - y)) * (y - 0.5) * 1.6;
            float over = max(0.0, yc - 0.75);
            yc = yc - 0.35 * over * over;
            lin *= (yc / max(y, 0.0001));

            // 4) Oklab: Saettigung ohne Farbtonverschiebung
            float ll = 0.4122214708 * lin.r + 0.5363325363 * lin.g + 0.0514459929 * lin.b;
            float mm = 0.2119034982 * lin.r + 0.6806995451 * lin.g + 0.1073969566 * lin.b;
            float ss = 0.0883024619 * lin.r + 0.2817188376 * lin.g + 0.6299787005 * lin.b;
            float l_ = sign(ll) * pow(abs(ll), 1.0 / 3.0);
            float m_ = sign(mm) * pow(abs(mm), 1.0 / 3.0);
            float s_ = sign(ss) * pow(abs(ss), 1.0 / 3.0);
            float L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
            float A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
            float B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;
            A *= sat;
            B *= sat;
            l_ = L + 0.3963377774 * A + 0.2158037573 * B;
            m_ = L - 0.1055613458 * A - 0.0638541728 * B;
            s_ = L - 0.0894841775 * A - 1.2914855480 * B;
            float l3 = l_ * l_ * l_;
            float m3 = m_ * m_ * m_;
            float s3 = s_ * s_ * s_;
            lin = vec3( 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
                       -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
                       -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3);

            // Build 2062: Vignette (natuerliche Randabdunklung einer Optik).
            // Symmetrisch um die Bildmitte, linear im linearen Raum. Kostet
            // nichts extra, weil sie im selben Durchlauf wie die Farb-Engine
            // laeuft. Auf deinem Bild gemessen: 0,08 = Ecken ~7 % dunkler.
            if (vig > 0.0001) {
                vec2 uv = (destCoord() - vec2(ox, oy)) / vec2(max(iw, 1.0), max(ih, 1.0));
                vec2 dd = uv - vec2(0.5, 0.5);
                float r2 = clamp(dot(dd, dd) * 2.0, 0.0, 1.0);
                lin *= (1.0 - vig * r2);
            }

            return vec4(pow(clamp(lin, 0.0, 1.0), vec3(1.0 / 2.2)), c.a);
        }
        """
        colorEngKernel = CIColorKernel(source: src)
        if colorEngKernel == nil { os_log(.error, log: videoViewLog, "[px] color engine kernel failed") }
        return colorEngKernel
    }

    // Build 2055: Schaerfung NACH dem Hochskalieren, auf Panel-Aufloesung.
    private var postPipe: MTLRenderPipelineState?
    private var postTried = false
    private var postLib: MTLLibrary?

    private func ensurePostPipeline(_ device: MTLDevice) -> Bool {
        if postTried { return postPipe != nil }
        postTried = true
        let src = """
        #include <metal_stdlib>
        using namespace metal;

        struct VSOut { float4 pos [[position]]; float2 uv; };
        struct PostParams { float2 ts; float k; float pad; };

        vertex VSOut pxPostVS(uint vid [[vertex_id]]) {
            float2 p[3] = { float2(-1.0, -3.0), float2(-1.0, 1.0), float2(3.0, 1.0) };
            VSOut o;
            o.pos = float4(p[vid], 0.0, 1.0);
            o.uv = float2((p[vid].x + 1.0) * 0.5, (1.0 - p[vid].y) * 0.5);
            return o;
        }

        fragment float4 pxPostFS(VSOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant PostParams& P [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 uv = in.uv;
            float3 c = src.sample(s, uv).rgb;
            float3 n = src.sample(s, uv + float2(0.0, -P.ts.y)).rgb;
            float3 so = src.sample(s, uv + float2(0.0,  P.ts.y)).rgb;
            float3 e = src.sample(s, uv + float2( P.ts.x, 0.0)).rgb;
            float3 w = src.sample(s, uv + float2(-P.ts.x, 0.0)).rgb;
            float3 mn = min(min(n, so), min(e, w));
            float3 mx = max(max(n, so), max(e, w));
            float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, 0.0001), 0.0, 1.0);
            float3 wgt = -amp * P.k;
            float3 o = (c + wgt * (n + so + e + w)) / (1.0 + 4.0 * wgt);
            return float4(clamp(o, 0.0, 1.0), 1.0);
        }
        """
        guard let lib = try? device.makeLibrary(source: src, options: nil),
              let vf = lib.makeFunction(name: "pxPostVS"),
              let ff = lib.makeFunction(name: "pxPostFS") else {
            os_log(.error, log: videoViewLog, "[px] post pipeline: library failed")
            return false
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vf
        d.fragmentFunction = ff
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        postPipe = try? device.makeRenderPipelineState(descriptor: d)
        if postPipe == nil { os_log(.error, log: videoViewLog, "[px] post pipeline: state failed") }
        return postPipe != nil
    }

    private struct PostParams {
        var ts: SIMD2<Float>
        var k: Float
        var pad: Float = 0
    }

    /// Build 2054: Farbe in hellen Lichtern erhalten. Ohne das laufen
    /// Ruectlichter/Sonnen zu Weiss aus; hier wird die Farbe dort
    /// zurueckgeholt, wo die Helligkeit hoch ist.
    private func hiSatKernelInstance() -> CIColorKernel? {
        if hiSatTried { return hiSatKernel }
        hiSatTried = true
        let src = """
        kernel vec4 pxHiSat(__sample c, float start, float amount) {
            vec3 L = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(c.rgb, L);
            float t = smoothstep(start, 1.0, y);
            vec3 o = vec3(y) + (c.rgb - vec3(y)) * (1.0 + amount * t);
            return vec4(clamp(o, 0.0, 1.0), c.a);
        }
        """
        hiSatKernel = CIColorKernel(source: src)
        if hiSatKernel == nil { os_log(.error, log: videoViewLog, "[px] hisat kernel compile failed") }
        return hiSatKernel
    }

    /// Build 2050: Split-Toning -- kuehle Schatten, warme Lichter.
    /// Der klassische Film-Look: Schatten leicht blau, Lichter leicht warm.
    private func splitKernelInstance() -> CIColorKernel? {
        if splitTried { return splitKernel }
        splitTried = true
        let src = """
        kernel vec4 pxSplitTone(__sample c, float amount) {
            vec3 L = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(c.rgb, L);
            vec3 sh = vec3(-0.45, 0.05, 1.00);
            vec3 hi = vec3(1.00, 0.58, 0.18);
            float ws = 1.0 - smoothstep(0.02, 0.45, y);
            float wh = smoothstep(0.55, 0.98, y);
            // Nur neutrale Flaechen toenen -- farbiges Licht bleibt unberuehrt.
            float spread = max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b);
            float neutral = clamp(1.0 - spread * 2.5, 0.0, 1.0);
            vec3 o = c.rgb + (sh * ws * 0.030 + hi * wh * 0.030) * amount * neutral;
            return vec4(clamp(o, 0.0, 1.0), c.a);
        }
        """
        splitKernel = CIColorKernel(source: src)
        if splitKernel == nil { os_log(.error, log: videoViewLog, "[px] split kernel compile failed") }
        return splitKernel
    }

    private var ditherKernel: CIColorKernel?
    private var ditherTried = false

    /// Dithering vor der 8-Bit-Ausgabe. Ein Panel mit 10 Bit braucht das nicht;
    /// unser Ausgang hat 8 Bit — ohne Dither entstehen in langen Verlaeufen
    /// sichtbare Stufen. Weisses Rauschen mit ±0,6 Stufen ist unsichtbar,
    /// zerstoert aber die Stufenkanten (klassische Fernseher-Technik).
    private func ditherKernelInstance() -> CIColorKernel? {
        if ditherTried { return ditherKernel }
        ditherTried = true
        let src = """
        kernel vec4 pxDither(__sample c, float amp) {
            vec2 p = destCoord();
            float h = fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
            float h2 = fract(sin(dot(p + vec2(37.0, 17.0), vec2(12.9898, 78.233))) * 43758.5453);
            float d = (h + h2 - 1.0) * amp;
            return vec4(clamp(c.rgb + vec3(d), vec3(0.0), vec3(1.0)), c.a);
        }
        """
        ditherKernel = CIColorKernel(source: src)
        if ditherKernel == nil { os_log(.error, log: videoViewLog, "[px] dither kernel compile failed") }
        return ditherKernel
    }

    // Build 2033: Kantenglaettung (luma, kantenrichtungsabhaengig).
    // Nimmt das Treppen/Flimmern von 1080p-Kanten nach dem Upscaling zurueck,
    // ohne Flaechen zu verwischen: glaettet nur entlang der Kante.
    private var aaKernel: CIKernel?
    private var aaTried = false

    private func aaKernelInstance() -> CIKernel? {
        if aaTried { return aaKernel }
        aaTried = true
        let src = """
        kernel vec4 pxAA(sampler src, float amt) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec4 u = sample(src, samplerTransform(src, p + vec2( 0.0, -1.0)));
            vec4 d = sample(src, samplerTransform(src, p + vec2( 0.0,  1.0)));
            vec4 l = sample(src, samplerTransform(src, p + vec2(-1.0,  0.0)));
            vec4 r = sample(src, samplerTransform(src, p + vec2( 1.0,  0.0)));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float gx = abs(dot(l.rgb, L) - dot(r.rgb, L));
            float gy = abs(dot(u.rgb, L) - dot(d.rgb, L));
            vec4 blur = (gx < gy) ? (u + d) * 0.5 : (l + r) * 0.5;
            float edge = smoothstep(0.015, 0.12, max(gx, gy));
            float w = edge * clamp(amt, 0.0, 1.0);
            vec3 o = mix(c.rgb, blur.rgb, w);
            return vec4(o, c.a);
        }
        """
        aaKernel = CIKernel(source: src)
        if aaKernel == nil { os_log(.error, log: videoViewLog, "[px] aa kernel compile failed") }
        return aaKernel
    }

    private var cleanKernel: CIKernel?
    private var cleanTried = false

    /// Rauschfilter + Deblocking + Deband in EINEM Durchgang.
    /// Drei getrennte Paesse kosteten drei Vollbild-Zwischenbilder (je 8,3 MB
    /// bei 1080p). Ein Durchgang mit drei Ringen spart zwei davon.
    private func cleanKernelInstance() -> CIKernel? {
        if cleanTried { return cleanKernel }
        cleanTried = true
        let src = """
        kernel vec4 pxClean(sampler src,
                            float r1, float t1, float a1,
                            float r2, float t2, float a2,
                            float r3, float t3, float a3) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float lc = dot(c.rgb, L);
            vec3 o = c.rgb;
            if (a1 > 0.001) {
                vec4 s0 = sample(src, samplerTransform(src, p + vec2(r1*-1.0, r1*-1.0)));
                vec4 s1 = sample(src, samplerTransform(src, p + vec2(r1*0.0, r1*-1.0)));
                vec4 s2 = sample(src, samplerTransform(src, p + vec2(r1*1.0, r1*-1.0)));
                vec4 s3 = sample(src, samplerTransform(src, p + vec2(r1*-1.0, r1*0.0)));
                vec4 s4 = sample(src, samplerTransform(src, p + vec2(r1*1.0, r1*0.0)));
                vec4 s5 = sample(src, samplerTransform(src, p + vec2(r1*-1.0, r1*1.0)));
                vec4 s6 = sample(src, samplerTransform(src, p + vec2(r1*0.0, r1*1.0)));
                vec4 s7 = sample(src, samplerTransform(src, p + vec2(r1*1.0, r1*1.0)));
                float w0 = clamp(1.0 - abs(dot(s0.rgb, L) - lc) / t1, 0.0, 1.0);
                float w1 = clamp(1.0 - abs(dot(s1.rgb, L) - lc) / t1, 0.0, 1.0);
                float w2 = clamp(1.0 - abs(dot(s2.rgb, L) - lc) / t1, 0.0, 1.0);
                float w3 = clamp(1.0 - abs(dot(s3.rgb, L) - lc) / t1, 0.0, 1.0);
                float w4 = clamp(1.0 - abs(dot(s4.rgb, L) - lc) / t1, 0.0, 1.0);
                float w5 = clamp(1.0 - abs(dot(s5.rgb, L) - lc) / t1, 0.0, 1.0);
                float w6 = clamp(1.0 - abs(dot(s6.rgb, L) - lc) / t1, 0.0, 1.0);
                float w7 = clamp(1.0 - abs(dot(s7.rgb, L) - lc) / t1, 0.0, 1.0);
                float ws = w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7;
                vec3 sum = s0.rgb * w0 + s1.rgb * w1 + s2.rgb * w2 + s3.rgb * w3 + s4.rgb * w4 + s5.rgb * w5 + s6.rgb * w6 + s7.rgb * w7;
                vec3 avg = ws > 0.0001 ? sum / ws : c.rgb;
                o = mix(o, avg, clamp(a1, 0.0, 1.0));
            }
            if (a2 > 0.001) {
                vec4 s0 = sample(src, samplerTransform(src, p + vec2(r2*-1.0, r2*-1.0)));
                vec4 s1 = sample(src, samplerTransform(src, p + vec2(r2*0.0, r2*-1.0)));
                vec4 s2 = sample(src, samplerTransform(src, p + vec2(r2*1.0, r2*-1.0)));
                vec4 s3 = sample(src, samplerTransform(src, p + vec2(r2*-1.0, r2*0.0)));
                vec4 s4 = sample(src, samplerTransform(src, p + vec2(r2*1.0, r2*0.0)));
                vec4 s5 = sample(src, samplerTransform(src, p + vec2(r2*-1.0, r2*1.0)));
                vec4 s6 = sample(src, samplerTransform(src, p + vec2(r2*0.0, r2*1.0)));
                vec4 s7 = sample(src, samplerTransform(src, p + vec2(r2*1.0, r2*1.0)));
                float w0 = clamp(1.0 - abs(dot(s0.rgb, L) - lc) / t2, 0.0, 1.0);
                float w1 = clamp(1.0 - abs(dot(s1.rgb, L) - lc) / t2, 0.0, 1.0);
                float w2 = clamp(1.0 - abs(dot(s2.rgb, L) - lc) / t2, 0.0, 1.0);
                float w3 = clamp(1.0 - abs(dot(s3.rgb, L) - lc) / t2, 0.0, 1.0);
                float w4 = clamp(1.0 - abs(dot(s4.rgb, L) - lc) / t2, 0.0, 1.0);
                float w5 = clamp(1.0 - abs(dot(s5.rgb, L) - lc) / t2, 0.0, 1.0);
                float w6 = clamp(1.0 - abs(dot(s6.rgb, L) - lc) / t2, 0.0, 1.0);
                float w7 = clamp(1.0 - abs(dot(s7.rgb, L) - lc) / t2, 0.0, 1.0);
                float ws = w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7;
                vec3 sum = s0.rgb * w0 + s1.rgb * w1 + s2.rgb * w2 + s3.rgb * w3 + s4.rgb * w4 + s5.rgb * w5 + s6.rgb * w6 + s7.rgb * w7;
                vec3 avg = ws > 0.0001 ? sum / ws : c.rgb;
                o = mix(o, avg, clamp(a2, 0.0, 1.0));
            }
            if (a3 > 0.001) {
                vec4 s0 = sample(src, samplerTransform(src, p + vec2(r3*-1.0, r3*-1.0)));
                vec4 s1 = sample(src, samplerTransform(src, p + vec2(r3*0.0, r3*-1.0)));
                vec4 s2 = sample(src, samplerTransform(src, p + vec2(r3*1.0, r3*-1.0)));
                vec4 s3 = sample(src, samplerTransform(src, p + vec2(r3*-1.0, r3*0.0)));
                vec4 s4 = sample(src, samplerTransform(src, p + vec2(r3*1.0, r3*0.0)));
                vec4 s5 = sample(src, samplerTransform(src, p + vec2(r3*-1.0, r3*1.0)));
                vec4 s6 = sample(src, samplerTransform(src, p + vec2(r3*0.0, r3*1.0)));
                vec4 s7 = sample(src, samplerTransform(src, p + vec2(r3*1.0, r3*1.0)));
                float w0 = clamp(1.0 - abs(dot(s0.rgb, L) - lc) / t3, 0.0, 1.0);
                float w1 = clamp(1.0 - abs(dot(s1.rgb, L) - lc) / t3, 0.0, 1.0);
                float w2 = clamp(1.0 - abs(dot(s2.rgb, L) - lc) / t3, 0.0, 1.0);
                float w3 = clamp(1.0 - abs(dot(s3.rgb, L) - lc) / t3, 0.0, 1.0);
                float w4 = clamp(1.0 - abs(dot(s4.rgb, L) - lc) / t3, 0.0, 1.0);
                float w5 = clamp(1.0 - abs(dot(s5.rgb, L) - lc) / t3, 0.0, 1.0);
                float w6 = clamp(1.0 - abs(dot(s6.rgb, L) - lc) / t3, 0.0, 1.0);
                float w7 = clamp(1.0 - abs(dot(s7.rgb, L) - lc) / t3, 0.0, 1.0);
                float ws = w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7;
                vec3 sum = s0.rgb * w0 + s1.rgb * w1 + s2.rgb * w2 + s3.rgb * w3 + s4.rgb * w4 + s5.rgb * w5 + s6.rgb * w6 + s7.rgb * w7;
                vec3 avg = ws > 0.0001 ? sum / ws : c.rgb;
                o = mix(o, avg, clamp(a3, 0.0, 1.0));
            }
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        cleanKernel = CIKernel(source: src)
        if cleanKernel == nil { os_log(.error, log: videoViewLog, "[px] clean kernel compile failed") }
        return cleanKernel
    }

    private var cas2Kernel: CIKernel?
    private var cas2Tried = false
    // Zeitliche Akkumulation: Kernel + vorheriges Quellbild.
    private var accumKernel: CIKernel?
    private var accumTried = false
    private var prevAccumBuffer: CVPixelBuffer?

    /// Fuehrt mehrere ausgerichtete Bilder zusammen. Nur in Flaechen, die sich
    /// kaum unterscheiden; das Ergebnis wird auf die 3x3-Nachbarschaft des
    /// aktuellen Bildes geklemmt, damit bei Bewegung nichts nachzieht.
    private func accumKernelInstance() -> CIKernel? {
        if accumTried { return accumKernel }
        accumTried = true
        let src = """
        kernel vec4 pxAccum(sampler cur, sampler prev, float dx, float dy, float amt, float thr) {
            vec2 p = destCoord();
            vec4 c = sample(cur, samplerTransform(cur, p));
            vec4 q = sample(prev, samplerTransform(prev, p + vec2(dx, dy)));
            vec4 mn = c, mx = c;
            vec4 s1 = sample(cur, samplerTransform(cur, p + vec2(-1.0, 0.0)));
            mn = min(mn, s1); mx = max(mx, s1);
            vec4 s2 = sample(cur, samplerTransform(cur, p + vec2( 1.0, 0.0)));
            mn = min(mn, s2); mx = max(mx, s2);
            vec4 s3 = sample(cur, samplerTransform(cur, p + vec2(0.0, -1.0)));
            mn = min(mn, s3); mx = max(mx, s3);
            vec4 s4 = sample(cur, samplerTransform(cur, p + vec2(0.0,  1.0)));
            mn = min(mn, s4); mx = max(mx, s4);
            vec4 qc = clamp(q, mn, mx);
            vec3 d = abs(c.rgb - qc.rgb);
            float diff = max(max(d.r, d.g), d.b);
            float w = amt * (1.0 - clamp(diff / max(thr, 0.001), 0.0, 1.0));
            return vec4(mix(c.rgb, qc.rgb, w), c.a);
        }
        """
        accumKernel = CIKernel(source: src)
        return accumKernel
    }
    // Zeitliches Entrauschen: Kernel + letztes Quellbild.
    private var temporalKernel: CIKernel?
    private var temporalTried = false
    private var prevTemporalBuffer: CVPixelBuffer?

    /// Mischt das aktuelle Bild mit dem vorherigen -- nur in Flaechen, die sich
    /// nicht veraendert haben. Genau dort flackern die Kompressionsbloecke.
    private func temporalKernelInstance() -> CIKernel? {
        if temporalTried { return temporalKernel }
        temporalTried = true
        let src = """
        kernel vec4 pxTemporal(sampler cur, sampler prev, float amt, float thr) {
            vec2 p = destCoord();
            vec4 c = sample(cur, samplerTransform(cur, p));
            vec4 q = sample(prev, samplerTransform(prev, p));
            vec3 d = abs(c.rgb - q.rgb);
            float diff = max(max(d.r, d.g), d.b);
            float w = amt * (1.0 - clamp(diff / max(thr, 0.001), 0.0, 1.0));
            w = w * w;
            return vec4(mix(c.rgb, q.rgb, w), c.a);
        }
        """
        temporalKernel = CIKernel(source: src)
        return temporalKernel
    }

    /// Wie pxCAS, aber nur zwei Radien (1,35 px und 2,7 px). Die Panel-Stufe
    /// braucht den dritten Radius nicht — ein eigener Kernel garantiert, dass
    /// die acht zusaetzlichen Samples auch wirklich nicht ausgefuehrt werden.
    // MARK: - Chroma-Rekonstruktion (4:2:0)

    private var chromaKernel: CIKernel?
    private var chromaTried = false

    /// Der Stream liefert Farbe nur mit halber Aufloesung (4:2:0): Farbkanten
    /// sind gemessen dreimal breiter als Helligkeitskanten. Dieser Durchgang
    /// schaerft NUR den Farbanteil nach, in einem eigenen Band, ohne die
    /// Luma-Kante anzufassen. Der Chroma-Zweig im CAS-Kernel konnte das nicht,
    /// weil der anschliessende Clamp den Farbueberschuss wieder entfernt hat.
    private var shoulderKernel: CIKernel?
    private var shoulderTried = false

    /// Weiche Spitzlicht-Schulter. Die Schaerfung hebt den lokalen Kontrast,
    /// dadurch schiessen helle Pixel ueber 1,0 und werden hart abgeschnitten
    /// (gemessen: 0,55 % der Flaeche, in der Quelle 0,00 %). Die Schulter
    /// rollt Werte ueber 0,92 asymptotisch gegen 1,0 -- kein Abschneiden mehr,
    /// ohne sichtbare Aufhellung (p98 bleibt 0,90).
    private func shoulderKernelInstance() -> CIKernel? {
        if shoulderTried { return shoulderKernel }
        shoulderTried = true
        let src = """
        kernel vec4 pxShoulder(sampler src, float knee) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            float span = 1.0 - knee;
            vec3 t = max(c.rgb - vec3(knee), vec3(0.0));
            vec3 soft = vec3(knee) + span * (vec3(1.0) - exp(-t / span));
            vec3 o = mix(c.rgb, soft, step(vec3(knee), c.rgb));
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        shoulderKernel = CIKernel(source: src)
        if shoulderKernel == nil { os_log(.error, log: videoViewLog, "[px] shoulder kernel compile failed") }
        return shoulderKernel
    }

    private var diffuseKernel: CIKernel?
    private var diffuseTried = false

    /// Anisotrope Diffusion (Perona-Malik) -- das Prinzip, das NVIDIA in
    /// seinen Denoisern benutzt: geglaettet wird nur dort, wo der Gradient
    /// klein ist; an Kanten stoppt die Diffusion.
    /// Gemessen: Korn -12 % bei Detail -6 % (8 Iterationen, 240 px Testfeld).
    private func diffuseKernelInstance() -> CIKernel? {
        if diffuseTried { return diffuseKernel }
        diffuseTried = true
        let src = """
        kernel vec4 pxDiffuse(sampler src, float lambda, float kappa) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec4 u = sample(src, samplerTransform(src, p + vec2( 0.0, -1.0)));
            vec4 d = sample(src, samplerTransform(src, p + vec2( 0.0,  1.0)));
            vec4 l = sample(src, samplerTransform(src, p + vec2(-1.0,  0.0)));
            vec4 r = sample(src, samplerTransform(src, p + vec2( 1.0,  0.0)));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float yc = dot(c.rgb, L);
            vec3 acc = c.rgb;
            float yn, k, dn;
            yn = dot(u.rgb, L); dn = yn - yc; k = exp(-(dn*dn)/(kappa*kappa)); acc += (u.rgb - c.rgb) * (lambda * k);
            yn = dot(d.rgb, L); dn = yn - yc; k = exp(-(dn*dn)/(kappa*kappa)); acc += (d.rgb - c.rgb) * (lambda * k);
            yn = dot(l.rgb, L); dn = yn - yc; k = exp(-(dn*dn)/(kappa*kappa)); acc += (l.rgb - c.rgb) * (lambda * k);
            yn = dot(r.rgb, L); dn = yn - yc; k = exp(-(dn*dn)/(kappa*kappa)); acc += (r.rgb - c.rgb) * (lambda * k);
            return vec4(clamp(acc, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        diffuseKernel = CIKernel(source: src)
        if diffuseKernel == nil { os_log(.error, log: videoViewLog, "[px] diffuse kernel compile failed") }
        return diffuseKernel
    }

    private var lumaDNKernel: CIKernel?
    private var lumaDNTried = false

    /// Helligkeits-Entrauscher: kantengefuehrter Mittelwert der acht Nachbarn.
    /// Ersetzt den alten "clean"-Pfad, der messbar wirkungslos war
    /// (Regler 0,45 -> 852 Korn, Regler 2,0 -> 843 Korn).
    private func lumaDNKernelInstance() -> CIKernel? {
        if lumaDNTried { return lumaDNKernel }
        lumaDNTried = true
        let src = """
        kernel vec4 pxLumaDN(sampler src, float amt, float thr, float r) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float y = dot(c.rgb, L);
            vec3 acc = c.rgb;
            float wsum = 1.0;
            vec3 s0 = sample(src, samplerTransform(src, p + vec2(-1.0, -1.0) * r)).rgb;
            float y0 = dot(s0, L); float w0 = clamp(1.0 - abs(y0 - y) / thr, 0.0, 1.0); acc += s0 * w0; wsum += w0;
            vec3 s1 = sample(src, samplerTransform(src, p + vec2( 0.0, -1.0) * r)).rgb;
            float y1 = dot(s1, L); float w1 = clamp(1.0 - abs(y1 - y) / thr, 0.0, 1.0); acc += s1 * w1; wsum += w1;
            vec3 s2 = sample(src, samplerTransform(src, p + vec2( 1.0, -1.0) * r)).rgb;
            float y2 = dot(s2, L); float w2 = clamp(1.0 - abs(y2 - y) / thr, 0.0, 1.0); acc += s2 * w2; wsum += w2;
            vec3 s3 = sample(src, samplerTransform(src, p + vec2(-1.0,  0.0) * r)).rgb;
            float y3 = dot(s3, L); float w3 = clamp(1.0 - abs(y3 - y) / thr, 0.0, 1.0); acc += s3 * w3; wsum += w3;
            vec3 s4 = sample(src, samplerTransform(src, p + vec2( 1.0,  0.0) * r)).rgb;
            float y4 = dot(s4, L); float w4 = clamp(1.0 - abs(y4 - y) / thr, 0.0, 1.0); acc += s4 * w4; wsum += w4;
            vec3 s5 = sample(src, samplerTransform(src, p + vec2(-1.0,  1.0) * r)).rgb;
            float y5 = dot(s5, L); float w5 = clamp(1.0 - abs(y5 - y) / thr, 0.0, 1.0); acc += s5 * w5; wsum += w5;
            vec3 s6 = sample(src, samplerTransform(src, p + vec2( 0.0,  1.0) * r)).rgb;
            float y6 = dot(s6, L); float w6 = clamp(1.0 - abs(y6 - y) / thr, 0.0, 1.0); acc += s6 * w6; wsum += w6;
            vec3 s7 = sample(src, samplerTransform(src, p + vec2( 1.0,  1.0) * r)).rgb;
            float y7 = dot(s7, L); float w7 = clamp(1.0 - abs(y7 - y) / thr, 0.0, 1.0); acc += s7 * w7; wsum += w7;
            vec3 avg = acc / max(wsum, 1e-5);
            return vec4(clamp(mix(c.rgb, avg, clamp(amt, 0.0, 1.0)), vec3(0.0), vec3(1.0)), c.a);
        }
        """
        lumaDNKernel = CIKernel(source: src)
        if lumaDNKernel == nil { os_log(.error, log: videoViewLog, "[px] lumaDN kernel compile failed") }
        return lumaDNKernel
    }

    private var chromaDNKernel: CIKernel?
    private var chromaDNTried = false

    /// Farb-Entrauscher: glaettet NUR die Farbe (Cb/Cr), die Helligkeit
    /// bleibt bitgenau. Gemessen an einer 5-Mbit-Szene: Cb 401 -> 186,
    /// Cr 470 -> 243, Farbkante unveraendert bei 2,00 px.
    private func chromaDNKernelInstance() -> CIKernel? {
        if chromaDNTried { return chromaDNKernel }
        chromaDNTried = true
        let src = """
        kernel vec4 pxChromaDN(sampler src, float amt, float thr, float r) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec3 L = vec3(0.299, 0.587, 0.114);
            float y = dot(c.rgb, L);
            vec3 cc = c.rgb - vec3(y);
            vec3 acc = vec3(0.0);
            float wsum = 1.0;
            vec3 s0 = sample(src, samplerTransform(src, p + vec2(-1.0, -1.0) * r)).rgb;
            float y0 = dot(s0, L);
            vec3 c0 = s0 - vec3(y0);
            float w0 = clamp(1.0 - abs(y0 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c0 - cc) / thr, 0.0, 1.0);
            acc += s0 * w0; wsum += w0;
            vec3 s1 = sample(src, samplerTransform(src, p + vec2(0.0, -1.0) * r)).rgb;
            float y1 = dot(s1, L);
            vec3 c1 = s1 - vec3(y1);
            float w1 = clamp(1.0 - abs(y1 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c1 - cc) / thr, 0.0, 1.0);
            acc += s1 * w1; wsum += w1;
            vec3 s2 = sample(src, samplerTransform(src, p + vec2(1.0, -1.0) * r)).rgb;
            float y2 = dot(s2, L);
            vec3 c2 = s2 - vec3(y2);
            float w2 = clamp(1.0 - abs(y2 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c2 - cc) / thr, 0.0, 1.0);
            acc += s2 * w2; wsum += w2;
            vec3 s3 = sample(src, samplerTransform(src, p + vec2(-1.0, 0.0) * r)).rgb;
            float y3 = dot(s3, L);
            vec3 c3 = s3 - vec3(y3);
            float w3 = clamp(1.0 - abs(y3 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c3 - cc) / thr, 0.0, 1.0);
            acc += s3 * w3; wsum += w3;
            vec3 s4 = sample(src, samplerTransform(src, p + vec2(1.0, 0.0) * r)).rgb;
            float y4 = dot(s4, L);
            vec3 c4 = s4 - vec3(y4);
            float w4 = clamp(1.0 - abs(y4 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c4 - cc) / thr, 0.0, 1.0);
            acc += s4 * w4; wsum += w4;
            vec3 s5 = sample(src, samplerTransform(src, p + vec2(-1.0, 1.0) * r)).rgb;
            float y5 = dot(s5, L);
            vec3 c5 = s5 - vec3(y5);
            float w5 = clamp(1.0 - abs(y5 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c5 - cc) / thr, 0.0, 1.0);
            acc += s5 * w5; wsum += w5;
            vec3 s6 = sample(src, samplerTransform(src, p + vec2(0.0, 1.0) * r)).rgb;
            float y6 = dot(s6, L);
            vec3 c6 = s6 - vec3(y6);
            float w6 = clamp(1.0 - abs(y6 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c6 - cc) / thr, 0.0, 1.0);
            acc += s6 * w6; wsum += w6;
            vec3 s7 = sample(src, samplerTransform(src, p + vec2(1.0, 1.0) * r)).rgb;
            float y7 = dot(s7, L);
            vec3 c7 = s7 - vec3(y7);
            float w7 = clamp(1.0 - abs(y7 - y) / 0.09, 0.0, 1.0) * clamp(1.0 - length(c7 - cc) / thr, 0.0, 1.0);
            acc += s7 * w7; wsum += w7;
            vec3 avg = acc / max(wsum, 1e-5);
            float ya = dot(avg, L);
            vec3 ca = avg - vec3(ya);
            vec3 mixed = mix(cc, ca, clamp(amt, 0.0, 1.0));
            return vec4(clamp(vec3(y) + mixed, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        chromaDNKernel = CIKernel(source: src)
        if chromaDNKernel == nil { os_log(.error, log: videoViewLog, "[px] chromaDN kernel compile failed") }
        return chromaDNKernel
    }

    private func chromaKernelInstance() -> CIKernel? {
        if chromaTried { return chromaKernel }
        chromaTried = true
        let src = """
        kernel vec4 pxChroma(sampler src, float r, float amount, float coring) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec2 d = vec2(r, r);
            vec3 a = sample(src, samplerTransform(src, p + vec2(-d.x, -d.y))).rgb;
            vec3 b = sample(src, samplerTransform(src, p + vec2( 0.0, -d.y))).rgb;
            vec3 e = sample(src, samplerTransform(src, p + vec2( d.x, -d.y))).rgb;
            vec3 f = sample(src, samplerTransform(src, p + vec2(-d.x,  0.0))).rgb;
            vec3 g = sample(src, samplerTransform(src, p + vec2( d.x,  0.0))).rgb;
            vec3 h = sample(src, samplerTransform(src, p + vec2(-d.x,  d.y))).rgb;
            vec3 i = sample(src, samplerTransform(src, p + vec2( 0.0,  d.y))).rgb;
            vec3 j = sample(src, samplerTransform(src, p + vec2( d.x,  d.y))).rgb;
            vec3 avg = (a + b + e + f + g + h + i + j) * 0.125;
            vec3 L = vec3(0.2126, 0.7152, 0.0722);
            float y  = dot(c.rgb, L);
            float ya = dot(avg, L);
            vec3 cc = c.rgb - vec3(y);
            vec3 ca = avg  - vec3(ya);
            vec3 delta = cc - ca;
            float m = length(delta);
            float k = max(0.0, m - coring) / max(m, 1e-5);
            // In dunklen Bereichen KEINE Farbschaerfung: dort verstaerkt sie
            // nur Farbstiche und Kompressionsrauschen (gemessen: Schatten
            // wurden dadurch deutlich waermer). Erst ab 3 % Helligkeit
            // einblenden, ab 15 % volle Wirkung.
            float lumaC = dot(c.rgb, vec3(0.2126, 0.7152, 0.0722));
            float lumaGate = smoothstep(0.03, 0.15, lumaC);
            vec3 outv = c.rgb + delta * (amount * k * lumaGate);
            // Halo-Begrenzung wie bei NVIDIA NIS/CAS: die Farbe darf den
            // lokalen Nachbarschaftsbereich nicht verlassen. Ohne das
            // entstehen farbige Raender an weisser Schrift (gemessen:
            // rote Saeume um UI-Text, orange Ringe um Buttons).
            vec3 mn = min(min(min(a, b), min(e, f)), min(min(g, h), min(i, j)));
            vec3 mx = max(max(max(a, b), max(e, f)), max(max(g, h), max(i, j)));
            vec3 span = mx - mn;
            outv = clamp(outv, mn - span * 0.02, mx + span * 0.02);
            return vec4(clamp(outv, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        chromaKernel = CIKernel(source: src)
        if chromaKernel == nil { os_log(.error, log: videoViewLog, "[px] chroma kernel compile failed") }
        return chromaKernel
    }

    private func cas2KernelInstance() -> CIKernel? {
        if cas2Tried { return cas2Kernel }
        cas2Tried = true
        let src = """
        kernel vec4 pxCAS2(sampler src, float r1, float r2, float s1, float s2, float clampK, float lumaOnly, float chromaS, float coring) {
            vec2 p = destCoord();
            vec4 c = sample(src, samplerTransform(src, p));
            vec2 d1 = vec2(r1, r1);
            vec4 a1 = sample(src, samplerTransform(src, p + vec2(-d1.x, -d1.y)));
            vec4 b1 = sample(src, samplerTransform(src, p + vec2( 0.0, -d1.y)));
            vec4 c1 = sample(src, samplerTransform(src, p + vec2( d1.x, -d1.y)));
            vec4 d1s = sample(src, samplerTransform(src, p + vec2(-d1.x,  0.0)));
            vec4 e1 = sample(src, samplerTransform(src, p + vec2( d1.x,  0.0)));
            vec4 f1 = sample(src, samplerTransform(src, p + vec2(-d1.x,  d1.y)));
            vec4 g1 = sample(src, samplerTransform(src, p + vec2( 0.0,  d1.y)));
            vec4 h1 = sample(src, samplerTransform(src, p + vec2( d1.x,  d1.y)));
            vec2 d2 = vec2(r2, r2);
            vec4 a2 = sample(src, samplerTransform(src, p + vec2(-d2.x, -d2.y)));
            vec4 b2 = sample(src, samplerTransform(src, p + vec2( 0.0, -d2.y)));
            vec4 c2 = sample(src, samplerTransform(src, p + vec2( d2.x, -d2.y)));
            vec4 d2s = sample(src, samplerTransform(src, p + vec2(-d2.x,  0.0)));
            vec4 e2 = sample(src, samplerTransform(src, p + vec2( d2.x,  0.0)));
            vec4 f2 = sample(src, samplerTransform(src, p + vec2(-d2.x,  d2.y)));
            vec4 g2 = sample(src, samplerTransform(src, p + vec2( 0.0,  d2.y)));
            vec4 h2 = sample(src, samplerTransform(src, p + vec2( d2.x,  d2.y)));

            vec3 mn = min(min(min(b1.rgb, d1s.rgb), min(e1.rgb, g1.rgb)),
                          min(min(a1.rgb, c1.rgb), min(f1.rgb, h1.rgb)));
            vec3 mx = max(max(max(b1.rgb, d1s.rgb), max(e1.rgb, g1.rgb)),
                          max(max(a1.rgb, c1.rgb), max(f1.rgb, h1.rgb)));
            vec3 avg1 = (b1.rgb + d1s.rgb + e1.rgb + g1.rgb
                       + a1.rgb + c1.rgb + f1.rgb + h1.rgb) * 0.125;
            vec3 avg2 = (b2.rgb + d2s.rgb + e2.rgb + g2.rgb
                       + a2.rgb + c2.rgb + f2.rgb + h2.rgb) * 0.125;
            vec3 range = mx - mn;
            vec3 adapt = vec3(1.0) - clamp(range * 4.0, vec3(0.0), vec3(1.0));
            vec3 edge;
            vec3 tex;
            if (lumaOnly > 0.5) {
                vec3 L = vec3(0.299, 0.587, 0.114);
                float lc2 = dot(c.rgb, L);
                float a = dot(adapt, vec3(0.333333));
                // CORING: alles unter dem Rauschpegel wird auf Null gesetzt,
                // echte Textur bleibt — Schaerfe ohne Rauschverstaerkung.
                float v1 = lc2 - dot(avg1, L);
                float v2 = lc2 - dot(avg2, L);
                v1 = sign(v1) * max(0.0, abs(v1) - coring);
                v2 = sign(v2) * max(0.0, abs(v2) - coring);
                edge = vec3(v1 * (s1 * (0.45 + 0.55 * a)));
                tex  = vec3(v2 * s2);
                if (chromaS > 0.001) {
                    vec3 cc = c.rgb - vec3(lc2);
                    vec3 ca = avg2 - vec3(dot(avg2, L));
                    tex += (cc - ca) * chromaS;
                }
            } else {
                vec3 w1 = c.rgb - avg1;
                vec3 w2 = c.rgb - avg2;
                w1 = sign(w1) * max(vec3(0.0), abs(w1) - coring);
                w2 = sign(w2) * max(vec3(0.0), abs(w2) - coring);
                edge = w1 * (s1 * (0.45 + 0.55 * adapt));
                tex  = w2 * s2;
            }
            // Banding-Schutz: Treppenstufen sind Kanten mit 1-4 Stufen Amplitude.
            // smoothstep blendet die Schaerfung dort aus, laesst Textur stehen.
            float bandC = dot(range, vec3(0.299, 0.587, 0.114));
            float bandGuard = smoothstep(0.0025, 0.020, bandC);
            vec3 outv = c.rgb + (edge + tex) * bandGuard;
            vec3 lim  = range * clampK + 0.003;
            outv = clamp(outv, mn - lim, mx + lim);
            return vec4(clamp(outv, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        cas2Kernel = CIKernel(source: src)
        if cas2Kernel == nil { os_log(.error, log: videoViewLog, "[px] cas2 kernel compile failed") }
        return cas2Kernel
    }

    /// Lokales Dimming (Mini-LED-Emulation). Ein echter Mini-LED-Fernseher dimmt
    /// die Hintergrundbeleuchtung zonenweise: dunkle Bildbereiche bekommen weniger
    /// Licht, helle bleiben stehen. Ergebnis sind tiefe Schwärzen und ein deutlich
    /// höherer Eindruck von Kontrast, ohne dass die Mitteltöne flach werden.
    /// Hier wird dafür eine stark verkleinerte Luma-Karte weichgezeichnet und als
    /// Verstärkungsfaktor auf das Bild gelegt — der Radius entspricht einer
    /// Dimming-Zone, nicht einem Pixel.
    private func localDimKernelInstance() -> CIColorKernel? {
        if ldTried { return ldKernel }
        ldTried = true
        let src = """
        kernel vec4 pxLocalDim(__sample c, __sample map, float strength, float knee, float lift) {
            float l = dot(map.rgb, vec3(0.2126, 0.7152, 0.0722));
            float t = smoothstep(0.0, knee, l);
            float gain = 1.0 - strength * (1.0 - t);
            vec3 o = c.rgb * gain + vec3(lift * (1.0 - t));
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        ldKernel = CIColorKernel(source: src)
        return ldKernel
    }

    // MARK: - Kanten-Upscaler (Core Image, ohne MetalFX)

    /// Kantenbewusstes Hochskalieren als CIKernel. Basis ist bewusst die
    /// bilineare Abtastung (immer gueltig), darauf kommt ein Detailzuschlag,
    /// der auf die lokale Min/Max-Spanne begrenzt wird. Dadurch sind Halos
    /// konstruktiv ausgeschlossen — anders als bei Lanczos, das ueber Kanten
    /// hinausschwingt.
    private func upscaleKernelInstance() -> CIKernel? {
        if upTried { return upKernel }
        upTried = true
        let src = """
        kernel vec4 pxUpscale(sampler src, float invScale, float sharp, float clampK) {
            vec2 p = destCoord() * invScale;
            vec2 b = floor(p) + 0.5;
            vec4 c = sample(src, p);
            vec4 s0 = sample(src, b + vec2(-0.5, -0.5));
            vec4 s1 = sample(src, b + vec2( 0.5, -0.5));
            vec4 s2 = sample(src, b + vec2(-0.5,  0.5));
            vec4 s3 = sample(src, b + vec2( 0.5,  0.5));
            vec4 mn = min(min(s0, s1), min(s2, s3));
            vec4 mx = max(max(s0, s1), max(s2, s3));
            vec4 avg = (s0 + s1 + s2 + s3) * 0.25;
            vec4 detail = c - avg;
            vec4 lim = (mx - mn) * clampK;
            detail = clamp(detail, -lim, lim);
            vec3 o = c.rgb + detail.rgb * sharp;
            o = clamp(o, mn.rgb, mx.rgb);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        upKernel = CIKernel(source: src)
        return upKernel
    }

    // MARK: - Lokale Tonwertspreizung (Object-Based HDR Remaster)

    /// Ein Spitzenfernseher hellt das Bild nicht global auf, sondern RAEUMLICH:
    /// Partien unter der Szenenmitte werden tiefer, Partien darueber bleiben
    /// hell. Dadurch entsteht Tiefenwirkung, ohne dass das Bild flau oder
    /// ausgewaschen wirkt. Die Karte ist stark unscharf (1/16 Aufloesung,
    /// grosser Radius), damit keine Kantenhoefe entstehen.
    private func toneKernelInstance() -> CIColorKernel? {
        if toneTried { return toneKernel }
        toneTried = true
        let src = """
        kernel vec4 pxLocalTone(__sample c, __sample map, float strength, float ref) {
            float l = dot(map.rgb, vec3(0.2126, 0.7152, 0.0722));
            float ratio = clamp(l / max(ref, 0.05), 0.30, 2.5);
            float g = pow(ratio, strength);
            g = clamp(g, 0.78, 1.30);
            vec3 o = c.rgb * g;
            float m = max(max(o.r, o.g), o.b);
            float hi = clamp((m - 0.84) * 5.0, 0.0, 0.65);
            o = mix(o, min(o, vec3(0.995)), hi);
            return vec4(clamp(o, vec3(0.0), vec3(1.0)), c.a);
        }
        """
        toneKernel = CIColorKernel(source: src)
        return toneKernel
    }

    private func applyLocalTone(_ input: CIImage, strength: Float, ref: Float) -> CIImage {
        guard strength > 0.01, let k = toneKernelInstance() else { return input }
        let ext = input.extent
        let s: CGFloat = 1.0 / 16.0
        let small = input.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let blurred = small.applyingFilter("CIGaussianBlur", parameters: [
            kCIInputRadiusKey: 3.0
        ]).cropped(to: small.extent)
        let up = blurred.transformed(by: CGAffineTransform(scaleX: 1.0 / s, y: 1.0 / s))
        if let out = k.apply(extent: ext, arguments: [
            input, up, NSNumber(value: strength), NSNumber(value: ref)
        ]) {
            return out
        }
        return input
    }

    private func applyLocalDimming(_ input: CIImage, strength: Float, zone: CGFloat) -> CIImage {
        guard strength > 0.02, let lc = localDimKernelInstance() else { return input }
        let ext = input.extent
        let s = 1.0 / max(zone, 2.0)
        // Wichtig: echtes Herunterskalieren mit Tiefpass. Ein bilineares
        // transformed(by:) wuerde bei Faktor 36 nur jedes 36. Pixel abtasten und
        // eine verrauschte Zonenkarte erzeugen (fleckiges Dimming).
        let small = input.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: s,
            kCIInputAspectRatioKey: 1.0
        ])
        let blurred = small.applyingFilter("CIGaussianBlur", parameters: [
            kCIInputRadiusKey: 3.0
        ]).cropped(to: small.extent)
        // Hochskalieren bewusst bilinear: die Karte ist bereits weichgezeichnet,
        // Lanczos wuerde pro Panelpixel 36 Taps lesen und die Bildrate kosten.
        let up = blurred.transformed(by: CGAffineTransform(scaleX: 1.0 / s, y: 1.0 / s))
        if let out = lc.apply(extent: ext, arguments: [
            input, up, NSNumber(value: strength), NSNumber(value: 0.30), NSNumber(value: 0.008)
        ]) {
            return out
        }
        return input
    }

    /// Kanten (luma-only), Textur und Klarheit — immer auf der finalen
    /// Panel-Auflösung, nie auf dem 1080p-Signal.
    /// Hitze-Schutz: bei "serious" wird die Klarheit halbiert und das neuronale
    /// Netz abgeschaltet, bei "critical" zusaetzlich die Schaerfe gedaempft.
    /// Das iPad drosselt sonst weiter, bis die Bildrate einbricht.
    private var cachedThermal: ProcessInfo.ThermalState = .nominal
    private var thermalCheckAt: CFTimeInterval = 0

    private func thermalScale() -> Float {
        let now = CACurrentMediaTime()
        if now - thermalCheckAt > 2.0 {
            thermalCheckAt = now
            cachedThermal = ProcessInfo.processInfo.thermalState
        }
        // Schaerfe bleibt IMMER voll. Nur bei kritischer Hitze wird leicht
        // gedaempft, damit die App nicht abgeschaltet wird.
        switch cachedThermal {
        case .critical: return 0.6
        default: return 1.0
        }
    }

    private func thermalAllowsNeural() -> Bool {
        let now = CACurrentMediaTime()
        if now - thermalCheckAt > 2.0 {
            thermalCheckAt = now
            cachedThermal = ProcessInfo.processInfo.thermalState
        }
        // Das iPad schafft das Netz auch bei Waerme -- nur im Notfall aus.
        return cachedThermal != .critical
    }

    /// Zaehlt gerenderte Bilder und schreibt die Rate nach /state.
    /// WICHTIG: muss in BEIDEN Pfaden laufen -- der MetalFX-Zweig verlaesst
    /// draw() vorher, dadurch standen fps und Renderzeit still (gemessen:
    /// 51 blieb konstant, auch bei eingefrorenem Bild).
    private func noteFrameRendered() {
        frameCount += 1
        let now = CACurrentMediaTime()
        // Sitzung laeuft stabil -> kein Absturz, Zaehler loeschen. Nur so
        // greift der Safe-Mode ausschliesslich bei echten Absturz-Schleifen.
        if !markedHealthy, sessionStart > 0, now - sessionStart > 8.0 {
            markedHealthy = true
            UserDefaults.standard.set(0, forKey: "pxLaunchCount")
        }
        if now - fpsWindowStart >= 1.0 {
            let fps = Double(frameCount) / (now - fpsWindowStart)
            UserDefaults.standard.set(String(format: "%.0f", fps), forKey: "pxSharpFPS")
            if drawMsCount > 0 {
                UserDefaults.standard.set(String(format: "%.2f", drawMsSum / Double(drawMsCount)),
                                          forKey: "pxDrawMs")
            }
            UserDefaults.standard.set(String(queueDropped), forKey: "pxQueueDrop")
            drawMsSum = 0
            drawMsCount = 0
            frameCount = 0
            fpsWindowStart = now
        }
    }

    /// Rendert jede gespeicherte Kette einzeln und misst die GPU-Zeit.
    /// Das ist der Ersatz fuer Instruments: dieselben Zahlen, von innen.
    private func measureWhiteBalance(_ image: CIImage, amount: Float) {
        guard let ctx = ciContext else { return }
        let ext = image.extent
        guard ext.width > 16, ext.height > 16 else { return }
        let s = min(64.0 / Double(ext.width), 64.0 / Double(ext.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let f = CIFilter(name: "CIAreaAverage",
                               parameters: [kCIInputImageKey: small,
                                            kCIInputExtentKey: CIVector(cgRect: small.extent)]),
              let out = f.outputImage else { return }
        var px = [UInt8](repeating: 0, count: 4)
        ctx.render(out, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let r = Float(px[0]) / 255, g = Float(px[1]) / 255, b = Float(px[2]) / 255
        let gray = max(0.02, (r + g + b) / 3)
        // Build 2072: Totzone + enge Grenzen. Gray-World auf dem ganzen Bild
        // ist nur dann richtig, wenn die Szene tatsaechlich neutral ist. Mit
        // +-12 % wurde aus einem warmen Sonnenuntergang ein blau-gruenes Bild.
        guard abs(r - gray) / gray > 0.015 || abs(b - gray) / gray > 0.015 else { return }
        let tR = min(1.04, max(0.96, gray / max(r, 0.02)))
        let tG = min(1.04, max(0.96, gray / max(g, 0.02)))
        let tB = min(1.04, max(0.96, gray / max(b, 0.02)))
        var gr = pow(tR, 2.2), gg = pow(tG, 2.2), gb = pow(tB, 2.2)
        let lumGain = 0.2126 * gr + 0.7152 * gg + 0.0722 * gb
        if lumGain > 0.0001 { gr /= lumGain; gg /= lumGain; gb /= lumGain }
        // Langsam und gedaempft: der Regler bleibt ein Feinschliff, kein
        // dauerhaftes Nachregeln.
        let k = min(1, amount) * 0.35
        wbGainR += (Float(gr) - wbGainR) * k
        wbGainG += (Float(gg) - wbGainG) * k
        wbGainB += (Float(gb) - wbGainB) * k
        UserDefaults.standard.set(String(format: "%.3f", wbGainR), forKey: "pxSharpWbR")
        UserDefaults.standard.set(String(format: "%.3f", wbGainG), forKey: "pxSharpWbG")
        UserDefaults.standard.set(String(format: "%.3f", wbGainB), forKey: "pxSharpWbB")
    }

    private func pxProfMark(_ name: String, _ img: CIImage) {
        guard UserDefaults.standard.bool(forKey: "pxSharpProfile") else { return }
        profPrefixes.append((name, img))
    }

    private func measureProfile(space: CGColorSpace) {
        guard let ctx = ciContext, let q = commandQueue, let device = metalView?.device else { return }
        var ergebnis: [String: Double] = [:]
        var vorher = 0.0
        for (name, img) in profPrefixes {
            let ext = img.extent
            let w = Int(ext.width), h = Int(ext.height)
            guard w > 8, h > 8 else { continue }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                             width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let tex = device.makeTexture(descriptor: d),
                  let cb = q.makeCommandBuffer() else { continue }
            let rect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
            // Bild auf Nullpunkt legen: nach Skalierung/Verschiebung liegt der
            // Ursprung nicht mehr bei (0,0) -- sonst wurde ein leerer Bereich
            // gerendert und alle Stufen meldeten 0,0 ms.
            let norm = img.transformed(by: CGAffineTransform(translationX: -ext.origin.x,
                                                             y: -ext.origin.y))
            let t0 = CACurrentMediaTime()
            ctx.render(norm.cropped(to: rect), to: tex, commandBuffer: cb,
                       bounds: rect, colorSpace: space)
            cb.commit()
            cb.waitUntilCompleted()
            var ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
            if ms <= 0.001 { ms = (CACurrentMediaTime() - t0) * 1000.0 }
            ergebnis[name] = ms
            ergebnis["+" + name] = ms - vorher
            vorher = ms
        }
        profPrefixes.removeAll()
        let txt = ergebnis.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(String(format: "%.1f", $0.value))" }.joined(separator: " ")
        UserDefaults.standard.set(txt, forKey: "pxProfileText")
    }

    private func applyDetailStage(_ input: CIImage, radiusScale: Float = 1.0) -> CIImage {
        if UserDefaults.standard.bool(forKey: "pxSharpBypass") { return input }
        var image = input
        let level = Float(UserDefaults.standard.object(forKey: "pxSharpLevel") as? Double ?? 0.50)
        let detail = Float(UserDefaults.standard.object(forKey: "pxSharpDetail") as? Double ?? 0.0)

        let engineNew = (UserDefaults.standard.object(forKey: "pxSharpEngine") as? Int ?? 1) != 0
        // In verrauschten Szenen weniger Schaerfe: sonst verstaerkt der CAS das
        // Rauschen staerker, als es der Filter entfernen kann.
        let autoFlag = (UserDefaults.standard.object(forKey: "pxSharpAuto") as? NSNumber)?.boolValue ?? false
        let autoStr = Float(UserDefaults.standard.object(forKey: "pxSharpAutoStrength") as? Double ?? 0.65)
        let autoNoise: Float = autoFlag ? Float(PXScene.shared.noise) * autoStr : 0
        // Zusaetzlich: bei niedriger Bitrate weniger Schaerfe (Blockkanten).
        // Die Bitrate wird hier separat gelesen (die Funktion hat keinen Zugriff
        // auf die lokale Variable aus draw()).
        let mbpsD = Double(UserDefaults.standard.string(forKey: "pxSharpStreamMbps") ?? "") ?? 0.0
        var bfD: Float = 1.0
        if mbpsD > 0.1 {
            bfD = Float(min(max((mbpsD - 7.0) / 15.0, 0.0), 1.0))
        }
        // Schärfe-Dämpfung bei niedriger Bitrate: vorher wurden bei 8 Mbit nur
        // 58 % der eingestellten Schärfe angewendet — das Bild war dadurch weich,
        // obwohl der Regler auf 0,95 stand. Jetzt bleiben mindestens 75 %.
        // Schaerfe haengt an der Bitrate: ab 12 Mbit volle Staerke (vorher erst
        // ab 22 Mbit), darunter linear weniger. Nur unter 8 Mbit wird deutlich
        // gedaempft -- dort besteht die Quelle aus Kompressionsbloecken.
        let bfD2 = Float(min(max((mbpsD - 3.0) / 9.0, 0.0), 1.0))
        // Untergrenze 35 % statt 55 %: bei 4-7 Mbit war die Schaerfe messbar zu
        // stark (BRISQUE schlechter als die Quelle, Schaerfe-Index doppelt so
        // hoch). Ab 12 Mbit unveraendert volle Staerke.
        let sharpDamp = (1.0 - min(autoNoise * 0.30, 0.25)) * (0.35 + 0.65 * bfD2)
        // Coring-Schwelle: Regler + gemessenes Rauschen der Szene.
        // Coring-Schwelle: fast ausschliesslich vom GEMESSENEN Rauschen
        // bestimmt. In einer sauberen Szene bleibt Textur voll erhalten, in
        // einer verrauschten wird nur der Rauschteppich weggeschnitten.
        let coringBase = (UserDefaults.standard.object(forKey: "pxSharpCoring") as? Double ?? 0.04)
        let coringVal = Float(min(0.080, coringBase * 0.040 + Double(min(autoNoise, 1.0)) * 0.024))
        var haloLimitD = Float(UserDefaults.standard.object(forKey: "pxSharpHalo") as? Double ?? 0.12)
        let master = Float(min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0))
        let s1 = min(max(level, 0), 1) * 2.10 * sharpDamp * autoDetailScale * master
        let s2 = min(max(detail, 0), 1) * 1.70 * sharpDamp * autoDetailScale * master
        // Texturtiefe: vergroessert den zweiten Radius (2,7 -> 5,0 px auf dem
        // Panel). Kleine Radien = Feinststruktur, grosse Radien = Texturtiefe
        // (Gras, Stoff, Mauerwerk). Kostet keine zusaetzlichen Samples.
        let texDepth = Float(min(max(UserDefaults.standard.object(forKey: "pxSharpTexDepth") as? Double ?? 0.0, 0.0), 1.0))
        let r2v = 2.2 + 3.2 * texDepth
        let s2v = s2 * (1.0 - 0.25 * texDepth)
        // Je haerter geschaerft wird, desto enger wird der Ueberschwinger
        // begrenzt. Gemessen: bei level 1.0 + detail 0.8 entstanden an Haaren
        // vor hellem Himmel dunkle Saeume (1,05 % Unterschwinger).
        let strengthNorm = min(1.0, (s1 + s2v) / 2.5)
        haloLimitD *= (1.0 - 0.55 * strengthNorm)
        if s1 > 0.02 || s2 > 0.02 {
            if engineNew, let k = cas2KernelInstance() {
                let halo: CGFloat = CGFloat(-8.0 * radiusScale)
                let roi: CIKernelROICallback = { _, rect in rect.insetBy(dx: halo, dy: halo) }
                if let out = k.apply(extent: image.extent, roiCallback: roi,
                                     arguments: [image, NSNumber(value: 1.35 * radiusScale), NSNumber(value: r2v * radiusScale),
                                                 NSNumber(value: s1), NSNumber(value: s2v), NSNumber(value: haloLimitD),
                                                 NSNumber(value: (UserDefaults.standard.object(forKey: "pxSharpLumaSharpen") as? NSNumber)?.boolValue ?? true),
                                                 NSNumber(value: (UserDefaults.standard.object(forKey: "pxSharpChroma") as? Double ?? 0.0)),
                                                 NSNumber(value: coringVal)]) {
                    image = out
                } else {
                    // Fallback: falls der Kernel zur Laufzeit nicht durchlaeuft
                    image = image.applyingFilter("CIUnsharpMask", parameters: [
                        kCIInputRadiusKey: CGFloat(1.4 * radiusScale),
                        kCIInputIntensityKey: min(level, 1.0) * 1.25
                    ])
                }
            } else {
                // Altpfad (pxSharpEngine=0): exakt die Kette aus Build 39.
                if level > 0.02 {
                    image = image.applyingFilter("CIUnsharpMask", parameters: [
                        kCIInputRadiusKey: 1.4,
                        kCIInputIntensityKey: min(level, 1.0) * 1.25
                    ])
                }
                if detail > 0.02 {
                    image = image.applyingFilter("CIUnsharpMask", parameters: [
                        kCIInputRadiusKey: 3.2,
                        kCIInputIntensityKey: min(detail, 1.0) * 0.58
                    ])
                }
            }

            // Richtungsabhaengige Nachschaerfung (NVIDIA-NIS-Prinzip).
            // Gemessen an 2732 px: +8 % Detail bei WENIGER Ueberschwingern
            // als die rundum wirkende Schaerfung. Ueber den Schalter
            // "Richtungsschaerfe" abschaltbar.
            let dirOn = (UserDefaults.standard.object(forKey: "pxSharpDirSharp") as? Bool) ?? true
            let dirAmt = dirOn ? Float(0.60) * s1 : 0
            if dirAmt > 0.02, let dk = dirSharpKernelInstance(),
               let out = dk.apply(extent: image.extent,
                                  roiCallback: { _, rect in rect.insetBy(dx: -3, dy: -3) },
                                  arguments: [image, NSNumber(value: dirAmt), NSNumber(value: haloLimitD)]) {
                image = out
            }
        }

        return image
    }

    func draw(in view: MTKView) {
        let t0 = CACurrentMediaTime()
        autoreleasepool { drawInner(in: view) }
        drawMsSum += (CACurrentMediaTime() - t0) * 1000.0
        drawMsCount += 1
    }

    private func drawInner(in view: MTKView) {
    // Build 2040: der gemessene, bewaehrte Stand wird einmalig als
    // Standard gesetzt. Ohne das waeren die Werte nach einer
    // Neuinstallation wieder auf den alten Vorgaben.
    if !UserDefaults.standard.bool(forKey: "pxSharpDefaults2040") {
        let d = UserDefaults.standard
        d.set(0.03, forKey: "pxSharpDenoise")
        d.set(0.25, forKey: "pxSharpDeconv")
        d.set(0.30, forKey: "pxSharpChroma")
        d.set(0.15, forKey: "pxSharpDeband")
        d.set(0.07, forKey: "pxSharpDeblock")
        d.set(0.60, forKey: "pxSharpDetail")
        d.set(0.30, forKey: "pxSharpClearImage")
        d.set(0.80, forKey: "pxSharpEasu")
        d.set(0.47, forKey: "pxSharpSaturation")
        d.set(true, forKey: "pxSharpDefaults2040")
    }

    // Build 2060: die am 02.12. gemessenen Farbwerte als Standard
    // einbrennen. Einmalig, damit ein Datenreset nicht auf die alten
    // Vorgaben (Schwarzpunkt 0,006 / Saettigung 1,05) zurueckfaellt.
    if !UserDefaults.standard.bool(forKey: "pxSharpDefaults2060") {
        let d = UserDefaults.standard
        d.set(true, forKey: "pxSharpCE")
        d.set(1.0, forKey: "pxSharpCEwb")
        d.set(0.002, forKey: "pxSharpCEblack")
        d.set(0.10, forKey: "pxSharpCEcontrast")
        d.set(1.0, forKey: "pxSharpCEsat")
        d.set(0.50, forKey: "pxSharpSaturation")
        d.set(0.0, forKey: "pxSharpVibrance")
        d.set(0.0, forKey: "pxSharpSplit")
        d.set(0.14, forKey: "pxSharpClarity")
        d.set(0.36, forKey: "pxSharpDeconv")
        d.set(0.36, forKey: "pxSharpChroma")
        d.set(0.02, forKey: "pxSharpDenoise")
        d.set(0.15, forKey: "pxSharpDeband")
        d.set(0.07, forKey: "pxSharpDeblock")
        d.set(0, forKey: "pxSharpAvSkip")
        d.set(0, forKey: "pxSharpPostSharpen")
        d.set(true, forKey: "pxSharpDefaults2060")
    }

    // Build 2061: fotografische S-Kurve fest ein.
    // Gemessen (gleiches Standbild): Tiefen p05 21 -> 15, Lichter p95 122 -> 133,
    // Clipping 0,000 %. Oben komprimierend (0,985), brennt auch mittags nicht aus
    // (p95 217 -> 215). Deshalb ohne adaptive Abschaltung.
    if !UserDefaults.standard.bool(forKey: "pxSharpDefaults2061") {
        let d = UserDefaults.standard
        // Build 2072: Kurve aus. Sie hat in hellen Szenen milchig gewirkt;
        // "Natuerlich" soll die Quellkurve unveraendert lassen.
        d.set(0, forKey: "pxSharpToneMap")
        d.set(false, forKey: "pxSharpToneAdapt")
        d.set(true, forKey: "pxSharpDefaults2061")
    }

    // Build 2062: Vignette als Standard (0,07 = Ecken ~6 % dunkler).
    if !UserDefaults.standard.bool(forKey: "pxSharpDefaults2062") {
        let d = UserDefaults.standard
        // Build 2072: keine Vignette mehr als Standard -- eine Optik-Rand-
        // abdunklung ist eine Stilentscheidung, kein natuerliches Bild.
        d.set(0.0, forKey: "pxSharpCEvig")
        d.set(true, forKey: "pxSharpDefaults2062")
    }

    // Build 2072: Bestehende Installationen von der eingebrannten Grading-
    // Schicht befreien (Split-Toning, Vignette, HiSat, S-Kurve, Cinema).
    // Nur diese Werte -- bereits vom Nutzer eingestellte Regler bleiben.
    if !UserDefaults.standard.bool(forKey: "pxSharpDefaults2072") {
        let d = UserDefaults.standard
        d.set(0.0, forKey: "pxSharpSplit")
        d.set(0.0, forKey: "pxSharpHiSat")
        d.set(0.0, forKey: "pxSharpCEvig")
        d.set(0, forKey: "pxSharpToneMap")
        d.set(false, forKey: "pxSharpCinema")
        // Nur die eingebrannten Farbwerte anfassen, nicht eigene Einstellungen.
        if abs((UserDefaults.standard.object(forKey: "pxSharpCEcontrast") as? Double ?? 0.06) - 0.10) < 0.0001 {
            d.set(0.06, forKey: "pxSharpCEcontrast")
        }
        if abs((UserDefaults.standard.object(forKey: "pxSharpCEsat") as? Double ?? 1.0) - 0.92) < 0.0001 {
            d.set(1.0, forKey: "pxSharpCEsat")
        }
        d.set(true, forKey: "pxSharpDefaults2072")
    }

        // ---- Panel-Aufloesung (Leistung) -----------------------------------
        // 0,83 = 2266 px statt 2732 px: 31 % weniger Pixel zu rechnen. Bei Hitze
        // haelt das die 60 fps, kostet rund 6 % Schaerfe. Der Layer skaliert die
        // Textur bilinear auf die volle Flaeche — bei 2266 px nicht zu sehen.
        let panelFactor: CGFloat = (UserDefaults.standard.object(forKey: "pxSharpPanel2x") as? Bool ?? false) ? 0.83 : 1.0
        if abs(panelFactor - appliedPanelFactor) > 0.0001 {
            appliedPanelFactor = panelFactor
            let scale = window?.screen.scale ?? UIScreen.main.scale
            let w = (bounds.width * scale * panelFactor).rounded(.down)
            let h = (bounds.height * scale * panelFactor).rounded(.down)
            if w > 0, h > 0 { view.drawableSize = CGSize(width: w, height: h) }
        }

        // HDR-Peak live nachziehen (Panel-Headroom ändert sich mit der Display-Helligkeit)
        if hdrActive {
            let peak = UserDefaults.standard.object(forKey: "pxSharpHdrPeak") as? Double ?? 600
            if abs(peak - appliedPeak) > 0.5, let caml = view.layer as? CAMetalLayer {
                caml.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005,
                                                       maxLuminance: Float(peak),
                                                       opticalOutputScale: 100)
                appliedPeak = peak
            }
        }

        guard let drawable = view.currentDrawable,
              let cb = commandQueue?.makeCommandBuffer() else { return }

        bufferLock.lock()
        let depth = UserDefaults.standard.object(forKey: "pxSharpBuffer") as? Int ?? 2
        let pb: CVPixelBuffer?
        if depth > 0 {
            pb = frameQueue.isEmpty ? nil : frameQueue.removeFirst()
        } else {
            pb = latestBuffer
        }
        // Build 2013: liegt noch ein Bild im Puffer, ist der naechste Takt
        // SOFORT faellig. Vorher wurde nur bei einem NEUEN Bild gezeichnet --
        // dadurch lief der Puffer nie leer und warf staendig Bilder weg.
        let moreQueued = depth > 0 && !frameQueue.isEmpty
        bufferLock.unlock()
        if moreQueued { needsPresent = true }
        guard let pixelBuffer0 = pb else { return }
        // PXProbe-Debugpfad entfernt (Build 2008): kein per-Frame-Probe mehr.
        // Stream laeuft -> Startzaehler zuruecksetzen (kein Safe-Mode noetig).
        if UserDefaults.standard.integer(forKey: "pxLaunchCount") > 0 {
            UserDefaults.standard.set(0, forKey: "pxLaunchCount")
        }
        // Szenenanalyse fuer die Automatik (Belichtung, Rauschen).
        PXScene.shared.analyze(pixelBuffer0)
        // Build 2065: Tageszeit-Faktor. Median 0,45 = Tag, 0,25 = Nacht.
        // Traege Glaettung (5 %/Bild), damit nichts pumpt.
        let smNow = Float(PXScene.shared.mean)
        // Schwellen (Build 2068): Nacht erst unter Median 0,22, Tag ab 0,38.
        // Vorher lag ein morgenliches Bild (0,31) bei 63 % Nacht - zu dunkel.
        let nightTarget = min(max((0.38 - smNow) / 0.16, 0.0), 1.0)
        nightEMA += (nightTarget - nightEMA) * 0.05
        var pixelBuffer = pixelBuffer0
        // Build 2046: KI-Upscaling ueber den Neural Engine (Apple, iOS 26).
        // Liefert einen groesseren Frame; die restliche Kette laeuft darauf.
        if #available(iOS 26.0, *), let up = PXAiSR.shared.process(pixelBuffer0) {
            pixelBuffer = up
        }

        let target = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        guard target.width > 0, target.height > 0 else { return }

        var image: CIImage
        // KI-Upscaler (Option): 1080p -> 2160p, danach nur noch der kleine
        // Schritt auf die Panelbreite. Standard: aus. Wenn das Netz nicht
        // laedt oder zu langsam ist, bleibt der normale Weg.
        var sourceBuffer = pixelBuffer
        // Bitraten-Steuerung: das Netz hilft nur, wo die Quelle wirklich weich
        // ist (unter ~18 Mbit). Darueber ist die Quelle besser als alles, was
        // das Netz im Training gesehen hat -- gemessen: Textur -8 % bei 36 Mbit.
        let mbpsGate = Double(UserDefaults.standard.string(forKey: "pxSharpStreamMbps") ?? "") ?? 0.0
        let autoGate = (UserDefaults.standard.object(forKey: "pxSharpAiAutoBitrate") as? NSNumber)?.boolValue ?? true
        let gateLimit = (UserDefaults.standard.object(forKey: "pxSharpAiGateMbit") as? Double) ?? 18.0
        let netAllowed = !autoGate || mbpsGate <= 0.1 || mbpsGate < gateLimit
        if !hdrActive, UserDefaults.standard.bool(forKey: "pxSharpAiUpscale"), netAllowed {
            if UserDefaults.standard.integer(forKey: "pxSharpAiMode") == 3 {
                // Luma-Netz: arbeitet direkt auf der Helligkeitsebene, ohne
                // Farbumwandlung. Die Farbe wird unveraendert uebernommen.
                if let l = PXLumaDetail.shared.process(pixelBuffer) { sourceBuffer = l }
            } else if let up = PXAiUpscale.shared.upscale(pixelBuffer) {
                sourceBuffer = up
            }
        }
        if hdrActive, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            // 10-Bit-Buffer sind PQ-kodiert — explizit taggen, sonst nimmt CoreImage sRGB an
            // und die PQ-Ausgabe wirkt weiß/ausgewaschen.
            image = CIImage(cvPixelBuffer: sourceBuffer, options: [.colorSpace: pq])
        } else {
            // WICHTIG: SDR NICHT selbst taggen. VideoToolbox legt Matrix, Primaries und
            // Range (16-235 vs 0-255) als Attachments an den Buffer. Ein hartes BT.709-Tag
            // überschreibt die Range und drückt das Bild zusammen -> Schatten laufen zu.
            image = CIImage(cvPixelBuffer: sourceBuffer)
        }
        // Build 2040: /freeze friert das Bild ein (fuer A/B-Vergleiche).
        // Der Puffer wird kopiert, damit ihn die Dekodierung nicht
        // ueberschreiben kann.
        // Build 2069: Standbild jetzt AUCH im HDR. Vorher war der Freeze
        // dort abgeschaltet - dadurch waren alle HDR-A/B-Vergleiche
        // eigentlich Live-Bilder (der Fehler ist damit behoben).
        if UserDefaults.standard.bool(forKey: "pxSharpFreeze") {
            if frozenBuffer == nil { frozenBuffer = PXProbe.copyBuffer(sourceBuffer) ?? sourceBuffer }
            if let fb = frozenBuffer { image = CIImage(cvPixelBuffer: fb) }
        } else if frozenBuffer != nil {
            frozenBuffer = nil
        }
        if UserDefaults.standard.bool(forKey: "pxSharpProfile") {
            profPrefixes = [("quelle", image)]
        }
        // Build 2039: milder Auto-Weissabgleich (Gray-World). Wird 1x pro
        // 30 Bilder auf einem 64-px-Bild gemessen, dann als Farbmatrix
        // angewendet. pxSharpAutoWB = 0..1 (0 = aus).
        let wbAmt = Float(UserDefaults.standard.object(forKey: "pxSharpAutoWB") as? Double ?? 0.0)
        if wbAmt > 0.01, !hdrActive {
            wbCounter += 1
            if wbCounter % 30 == 0 { measureWhiteBalance(image, amount: wbAmt) }
            if abs(wbGainR - 1) + abs(wbGainG - 1) + abs(wbGainB - 1) > 0.003 {
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: CGFloat(wbGainR), y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: CGFloat(wbGainG), z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(wbGainB), w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                ])
            }
        }
        // 4K-Quelle (Build 2022): erst per Lanczos auf 1080p herunterrechnen.
        // Sonst liefe die komplette Kernel-Kette bei 8,3 MP (4x GPU-Kosten).
        // Das Downscale ist zugleich Supersampling: mehr Detail, weniger
        // Aliasing als ein nativer 1080p-Stream. Abschaltbar mit pxSharpDown4K=false.
        let down4K = (UserDefaults.standard.object(forKey: "pxSharpDown4K") as? NSNumber)?.boolValue ?? true
        if down4K, image.extent.width > 2200 {
            let s = 1920.0 / Double(image.extent.width)
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: s,
                kCIInputAspectRatioKey: 1.0
            ])
        }

        // ---- Zeitliches Entrauschen (Nacht / niedrige Bitrate) --------------
        // Bei 5-10 Mbit wirft der Encoder Bloecke weg und holt sie im naechsten
        // Bild neu. Raeumlich sieht man das nicht -- es flackert zeitlich.
        // Deshalb: aktuelles Bild mit dem vorherigen mischen, aber NUR dort,
        // wo sich nichts bewegt hat (kleine Differenz). Bewegung bleibt scharf.
        let tempAmt = (UserDefaults.standard.object(forKey: "pxSharpTemporal") as? Double) ?? 0.0
        if tempAmt > 0.02,
           let tk = temporalKernelInstance(),
           let prev = prevTemporalBuffer,
           CVPixelBufferGetWidth(prev) == CVPixelBufferGetWidth(sourceBuffer),
           CVPixelBufferGetHeight(prev) == CVPixelBufferGetHeight(sourceBuffer) {
            let thr = CGFloat((UserDefaults.standard.object(forKey: "pxSharpTemporalThr") as? Double) ?? 0.10)
            if let out = tk.apply(extent: image.extent,
                                  roiCallback: { _, rect in rect },
                                  arguments: [image, hdrActive ? CIImage(cvPixelBuffer: prev, options: [.colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!]) : CIImage(cvPixelBuffer: prev),
                                              NSNumber(value: tempAmt), NSNumber(value: thr)]) {
                image = out
            }
        }
        if tempAmt > 0.02 {
            prevTemporalBuffer = PXProbe.copyBuffer(sourceBuffer)
        } else if prevTemporalBuffer != nil {
            prevTemporalBuffer = nil
        }

        // ---- Zeitliche Akkumulation (Mehrbild) -----------------------------
        // Echte zusaetzliche Abtastpunkte aus 2-4 Bildern: die Kamera bewegt
        // sich zwischen zwei Bildern um Bruchteile eines Pixels, dieselbe Kante
        // liegt also jedes Mal anders. Ausgerichtet + geklemmt zusammengelegt
        // ergibt das mehr Aufloesung, ohne Ueberschaerfung und ohne Halos.
        let accumAmt = (UserDefaults.standard.object(forKey: "pxSharpAccum") as? Double) ?? 0.0
        if accumAmt > 0.02 {
            PXAccumulate.shared.estimate(sourceBuffer)
            if let ak = accumKernelInstance(), let prevA = prevAccumBuffer,
               CVPixelBufferGetWidth(prevA) == CVPixelBufferGetWidth(sourceBuffer) {
                let thr = (UserDefaults.standard.object(forKey: "pxSharpAccumThr") as? Double) ?? 0.08
                if let out = ak.apply(extent: image.extent,
                                      roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) },
                                      arguments: [image, hdrActive ? CIImage(cvPixelBuffer: prevA, options: [.colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!]) : CIImage(cvPixelBuffer: prevA),
                                                  NSNumber(value: PXAccumulate.shared.shiftX),
                                                  NSNumber(value: PXAccumulate.shared.shiftY),
                                                  NSNumber(value: accumAmt), NSNumber(value: thr)]) {
                    image = out
                }
            }
            prevAccumBuffer = PXProbe.copyBuffer(sourceBuffer)
        } else if prevAccumBuffer != nil {
            prevAccumBuffer = nil
        }
        let src = image.extent.size
        guard src.width > 0, src.height > 0 else { return }
        // A/B-Vergleich: schaltet JEDE Nachbearbeitung ab, damit man den
        // Unterschied zwischen "verarbeitet" und "roh" direkt sieht.
        let bypassNow = UserDefaults.standard.bool(forKey: "pxSharpBypass")

        // Keyframe-Watchdog entfernt: Ein haengengebliebener Testwert (2,5 Mbit)
        // hat alle 6 s Keyframes angefordert und damit den Encoder/Bitrate
        // destabilisiert ("stream ended"). Ohne ihn bleibt der Stream ruhig.

        // ---- Bildautomatik ------------------------------------------------
        // Misst jede Szene und korrigiert nur das, was messbar danebenliegt:
        // ausgebrannte Lichter zuruecknehmen, abgesoffene Schwazen leicht
        // anheben, Schaerfe bei Rauschen zuruecknehmen. Bewusst kleine
        // Korridore (+-8 %), damit nichts pumpt.
        let autoEngine = (UserDefaults.standard.object(forKey: "pxSharpAutoEngine") as? NSNumber)?.boolValue ?? true
        var autoExpo: Double = 1.0
        var autoLift: Double = 0.0
        autoDetailScale = 1.0
        if autoEngine && !bypassNow {
            let sceneNow = PXScene.shared
            let m = Double(sceneNow.mean)
            let hi = Double(sceneNow.p90)
            let nz = Double(sceneNow.noise)
            if hi > 0.94 { autoExpo -= min(0.08, (hi - 0.94) * 1.1) }
            // Spitzlichtschutz nach FLaeCHE, nicht nach p90: p90 bleibt bei
            // weissen Fassaden niedrig, waehrend 2 % der Flaeche ausbrennen.
            if hlNearWhiteShare > 0.008 {
                autoExpo -= min(0.10, (hlNearWhiteShare - 0.008) * 6.0)
            }
            // Build 2038: szenenabhaengige Belichtung. Nacht deutlich heller
            // (bis +22 %), Tag neutral. Die Traegheit unten (1,5 %/Bild)
            // verhindert Pumpen bei harten Schnitten.
            if m < 0.30 { autoExpo += min(0.22, (0.30 - m) * 1.0) }
            // Lift nur in dunklen Szenen, sonst hellt er Lichter mit auf.
            if m < 0.30 { autoLift = min(0.045, (0.30 - m) * 0.22) }
            // Traegheit: hoechstens 1,5 % pro Bild. Ohne das pumpt die
            // Belichtung bei harten Schnitten zwischen zwei Szenen.
            let step: Double = 0.015
            autoExpo = min(max(autoExpo, lastAutoExpo - step), lastAutoExpo + step)
            lastAutoExpo = autoExpo
            autoDetailScale = Float(1.0 - min(0.40, nz * 0.50))
            // Hitzeschutz: meldet die Lastregel Stufe 2, Schaerfe zuruecknehmen,
            // bevor Bilder ausfallen.
            // Hitzeschutz erst bei .critical. Bei .serious stehen viele Geraete
            // im Dauerbetrieb -- dort dauerhaft 15 % Schaerfe wegzunehmen sah
            // aus wie "das Bild wird unscharf", ohne einen Bildausfall zu verhindern.
            let th = ProcessInfo.processInfo.thermalState
            if th == .critical { autoDetailScale *= 0.70 }
        }
        if autoExpo < 0.999 || autoExpo > 1.001 {
            let f = CGFloat(pow(autoExpo, 1.0 / 2.2))
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: f, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: f, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: f, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
        }
        if autoLift > 0.0005 {
            let l = CGFloat(autoLift)
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: l, y: l, z: l, w: 0)
            ])
        }

        // Range: PS5 liefert Limited (16-235). Wenn die Kette das nicht macht, wird
        // das Bild zu dunkel und die Schatten laufen zu.
        let rangeMode = UserDefaults.standard.integer(forKey: "pxSharpRange") // 0 auto, 1 expand, 2 compress
        if rangeMode == 1 {
            let s: CGFloat = 255.0 / 219.0
            let b: CGFloat = -16.0 / 219.0
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0)
            ])
        } else if rangeMode == 2 {
            let s: CGFloat = 219.0 / 255.0
            let b: CGFloat = 16.0 / 255.0
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0)
            ])
        }

        // Gamma: hebt oder senkt die Mitteltöne (dunkle Szenen durchzeichnen)
        let colorEngine = (UserDefaults.standard.object(forKey: "pxSharpColorEngine") as? NSNumber)?.boolValue ?? true
        // 1 = nur Luma schaerfen (keine Farbsaeume), 0 = pro Kanal (alt)
        let lumaSharpen = (UserDefaults.standard.object(forKey: "pxSharpLumaSharpen") as? NSNumber)?.boolValue ?? true
        let chromaSharpen = Float(UserDefaults.standard.object(forKey: "pxSharpChroma") as? Double ?? 0.0)
        // Halo-Grenze: wie viel Ueberschwinger an Kanten erlaubt ist, in
        // Anteilen des lokalen Kontrasts. 0,30 = keine sichtbaren Halos,
        // 0,45 = mehr Textur, sichtbare Hoefe.
        let haloLimit = Float(UserDefaults.standard.object(forKey: "pxSharpHalo") as? Double ?? 0.12)
        let gamma = Float(UserDefaults.standard.object(forKey: "pxSharpGamma") as? Double ?? 1.0)
        if !colorEngine && abs(gamma - 1.0) > 0.01 {
            image = image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": gamma])
        }
        // Schwarzwert: Offset auf alle Kanäle
        let black = Float(UserDefaults.standard.object(forKey: "pxSharpBlack") as? Double ?? 0.0)
        if !colorEngine && abs(black) > 0.001 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: black
            ])
        }

        // Tone Mapping: echter Verarbeitungsblock, nicht nur ein Reglerwert.
        // Sony "XR Contrast Booster" und LG "Precision Dimming" arbeiten beide mit
        // Highlight-Rolloff + Shadow-Lift, aber mit anderer Kurve und anderem Radius.
        // ---- Automatik (Szenenanalyse) ------------------------------------
        // Belichtung: linear in der Helligkeit gerechnet, in der Gamma-Domain
        // angewendet (Faktor^(1/2.2)). Das ist physikalisch eine Belichtung,
        // keine Gamma-Verschiebung.
        let autoOn = (UserDefaults.standard.object(forKey: "pxSharpAuto") as? NSNumber)?.boolValue ?? false
        // ---- TV-Helligkeit --------------------------------------------------
        // Der eigentliche Grund fuer "zu hell": das iPad zeigt SDR mit bis zu
        // ~600 cd/m2, ein Fernseher mit 100-200. Derselbe Code (z. B. 230/255)
        // ist auf dem iPad also drei- bis sechsmal so hell. Ein TV regelt das
        // ueber die Hintergrundbeleuchtung - hier wird die Ausgabe entsprechend
        // skaliert, damit die absolute Leinhelle stimmt.
        let tvBrightOn = (UserDefaults.standard.object(forKey: "pxSharpTvBrightness") as? NSNumber)?.boolValue ?? false
        var tvComp = 1.0
        if tvBrightOn {
            let sb = min(max(Double(UIScreen.main.brightness), 0.0), 1.0)
            // 100 % Bildschirm -> 0.55, 50 % -> 0.775, 20 % -> 0.91
            tvComp = 0.55 + 0.45 * (1.0 - sb)
        }
        let autoStrength = Float(UserDefaults.standard.object(forKey: "pxSharpAutoStrength") as? Double ?? 0.65)
        let scene = PXScene.shared
        // Lastregel: 0 = alles an, 1 = Klarheit aus, 2 = zusaetzlich Deconvolution aus
        let perfLevelNow = scene.perfLevel
        // TV-Leuchtdichte und Szenen-Automatik in EINEM Durchgang (spart eine
        // komplette Vollbild-Stufe).
        var expo = tvComp
        if lastClipShare > 0.006 && expo > 1.0 { expo = 1.0 }
        if autoOn && autoStrength > 0.01 {
            // Deckel bei +10 %: die Szenen-Automatik hat dunkle Szenen vorher um
            // bis zu +23 % aufgehellt. Zusammen mit der Schatten-Anhebung wurde
            // das Bild dadurch flau. Nachtszenen DUERFEN dunkel sein.
            // Vorher: min(1.30, 1.0 + gain*strength*2.0) -- bei 75 % Staerke waren
            // das bis zu +30 % Helligkeit. Genau das hat das Bild ueberzogen
            // (gemessen: p90 205 -> 235, 4,9 % der Flaeche ueber 95 %).
            expo *= min(1.06, max(0.90, 1.0 + (scene.gain - 1.0) * Double(autoStrength)))
        }
        // Wenn im Bild schon geclippt wird, darf die Automatik NICHT aufhellen.
        // Gemessen: bei 75 % Staerke stieg das Clipping von 0,42 auf 4,67 %.
        // Im HDR-Pfad keine SDR-Belichtung: PQ kodiert Helligkeit absolut.
        if hdrActive { expo = 1.0 }
        if abs(expo - 1.0) > 0.002 {
            let f = CGFloat(pow(expo, 1.0 / 2.2))
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: f, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: f, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: f, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
        }

        // Tone Mapping als echte S-Kurve (CIToneCurve): kontrollierter Kontrast in
        // den Mitten, Rolloff in den Lichtern, leichte Anhebung der Schatten.
        // CIHighlightShadowAdjust (vorher) war ein lokaler Operator und hat
        // Helligkeitskanten um helle Objekte erzeugt — genau das wirkt künstlich.
        let toneMap = (hdrActive || bypassNow) ? 0 : UserDefaults.standard.integer(forKey: "pxSharpToneMap")
        // Build 2050: Kurve nur in dunklen Szenen. In hellem Tageslicht wirkt
        // sie milchig; Hysterese verhindert Flackern an der Schwelle.
        let adaptCurve = (UserDefaults.standard.object(forKey: "pxSharpToneAdapt") as? NSNumber)?.boolValue ?? true
        var curveOn = true
        if adaptCurve {
            let sm = Float(PXScene.shared.mean)
            if sm < 0.34 { adaptiveCurveOn = true }
            else if sm > 0.42 { adaptiveCurveOn = false }
            curveOn = adaptiveCurveOn
        }
        if adaptCurve, adaptiveCurveOn != lastCurveReported {
            lastCurveReported = adaptiveCurveOn
            UserDefaults.standard.set(adaptiveCurveOn ? 1 : 0, forKey: "pxSharpCurveOn")
        }
        if curveOn, toneMap == 1 {
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0.00, y: 0.000),
                "inputPoint1": CIVector(x: 0.25, y: 0.220),
                "inputPoint2": CIVector(x: 0.50, y: 0.500),
                "inputPoint3": CIVector(x: 0.75, y: 0.775),
                "inputPoint4": CIVector(x: 1.00, y: 0.985)
            ])
        } else if curveOn, toneMap == 2 {
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0.00, y: 0.003),
                "inputPoint1": CIVector(x: 0.25, y: 0.230),
                "inputPoint2": CIVector(x: 0.50, y: 0.520),
                "inputPoint3": CIVector(x: 0.75, y: 0.808),
                "inputPoint4": CIVector(x: 1.00, y: 0.985)
            ])
        }

        // ---- Lokale Tonwertspreizung (TV-Technologie) ----------------------
        // Wirkt nur auf die Verteilung, nicht auf die Gesamthelligkeit.
        let localTone = Float(bypassNow ? 0 : (UserDefaults.standard.object(forKey: "pxSharpLocalTone") as? Double ?? 0.0))
        if localTone > 0.01 && !hdrActive {
            // In bereits hellen Szenen darf die Spreizung nicht weiter aufblasen.
            // p90 ist der Spitzlichtpegel: ab 0,72 wird zurueckgenommen, ab 0,95 aus.
            let headroom = Float(1.0 - min(max((scene.p90 - 0.72) / 0.23, 0.0), 1.0))
            image = applyLocalTone(image, strength: localTone * 0.35 * headroom,
                                   ref: Float(min(max(scene.mean, 0.12), 0.65)))
        }

        // ---- Schattendurchzeichnung (Black Stabilizer) --------------------
        // Manueller Regler + Automatik. Die Automatik greift umso staerker,
        // je dunkler die Szene ist (Szenenmedian), und nie bei Tageslicht.
        let shadowManual = Float(UserDefaults.standard.object(forKey: "pxSharpShadow") as? Double ?? 0.0)
        // Black Stabilizer wirkt NUR in dunklen Szenen. In einer hellen Szene
        // wuerde er nur den Kontrast flachdruecken (gemessen: std -3 %).
        let darkFactor = min(max((0.34 - scene.mean) / 0.24, 0.0), 1.0)
        var shadowAmt = Double(bypassNow ? 0 : shadowManual) * (0.15 + 0.85 * darkFactor)
        if autoOn && autoStrength > 0.01 {
            // Die Automatik darf die Schatten nur MODERAT anheben. Vorher kam sie
            // in Nachtszenen auf 0,95 und hat das Schwarz auf 10/255 gehoben —
            // das Bild wirkte flau und die Farben "ausgewaschen". Der Regler
            // selbst bleibt voll nutzbar, die Automatik gibt hoechstens 0,22 dazu.
            shadowAmt = min(0.85, shadowAmt + min(darkFactor * Double(autoStrength) * 0.85, 0.22))
        }
        if !hdrActive, shadowAmt > 0.02, let sk = shadowKernelInstance(),
           let out = sk.apply(extent: image.extent,
                              roiCallback: { _, rect in rect },
                              arguments: [image, NSNumber(value: shadowAmt), NSNumber(value: 0.45),
                                          NSNumber(value: shadowAmt * 0.035)]) {
            image = out
        }
        pxProfMark("schatten", image)

        var denoise = Float(UserDefaults.standard.object(forKey: "pxSharpDenoise") as? Double ?? 0.06)
        if autoOn {
            let darkBoost = 1.0 + Float(scene.darkFrac) * 0.45
            denoise = min(1.0, denoise * (1.0 + Float(scene.noise) * autoStrength * 1.2) * darkBoost)
        }
        // Build 2065: nachts etwas mehr Rauschfilter (Kompressionskorn im Dunkeln).
        denoise = min(1.0, denoise + 0.05 * nightEMA)
        let deblock = Float(UserDefaults.standard.object(forKey: "pxSharpDeblock") as? Double ?? 0.14)
        let dbnBase = Float(UserDefaults.standard.object(forKey: "pxSharpDeband") as? Double ?? 0.30)
        let dbn = min(1.6, dbnBase * (1.0 + Float(scene.darkFrac) * 1.4))

        // ---- Bitraten-Adaption -------------------------------------------
        // Bei 8 Mbit ist ein 1080p60-Bild stark komprimiert (Blockkanten,
        // ausgewaschene Textur), bei 22 Mbit kaum. Ein Fernseher regelt seine
        // MPEG-Rauschunterdrueckung genauso: mehr Filter, weniger Schaerfe,
        // wenn die Leitung schwach ist. Sonst verstaerkt die Schaerfe Bloecke.
        let mbps = scene.streamMbps
        var bitrateFactor: Float = 1.0
        if mbps > 0.1 {
            bitrateFactor = Float(min(max((mbps - 7.0) / 15.0, 0.0), 1.0))
        }
        // KEIN automatisches Weichzeichnen mehr. Der Test hat gezeigt: der
        // Filter-Boost brachte kaum etwas, kostete aber Schaerfe. Die Bitrate
        // wird nur noch angezeigt, nicht zur Filterdaempfung benutzt.
        let filterBoost: Float = 1.0
        denoise = min(1.0, denoise * filterBoost)

        let aD = denoise > 0.02 ? min(min(denoise, 1.0) * 2.0, 1.0) : 0.0
        let aB = deblock > 0.02 ? min(max(deblock, 0), 1) * 0.90 * filterBoost : 0.0
        // Deband laeuft IMMER. Der Sparmodus hatte sie abgeschaltet — dadurch
        // kamen die Treppenstufen in dunklen Verlaeufen zurueck (im 100-%-Bild
        // als diagonale Streifen sichtbar). Sie kostet im zusammengefassten
        // Kernel nur einen Ring, nicht einen eigenen Durchgang.
        let aG = dbn > 0.02 ? min(dbn, 1.6) * 0.65 * filterBoost : 0.0

        if (aD + aB + aG) > 0.02, let k = cleanKernelInstance(),
           let out = k.apply(extent: image.extent,
                             roiCallback: { _, rect in rect.insetBy(dx: -9, dy: -9) },
                             arguments: [image,
                                         NSNumber(value: 2.4), NSNumber(value: 0.055), NSNumber(value: aD),
                                         NSNumber(value: 1.7), NSNumber(value: 0.042), NSNumber(value: aB),
                                         NSNumber(value: 3.0), NSNumber(value: 0.012), NSNumber(value: aG)]) {
            image = out
        } else {
            // Rueckfall, falls der Kernel nicht kompiliert: die drei Einzelstufen.
            if aD > 0.02, let k = deblockKernelInstance(),
               let out = k.apply(extent: image.extent,
                                 roiCallback: { _, rect in rect.insetBy(dx: -6, dy: -6) },
                                 arguments: [image, NSNumber(value: 2.4), NSNumber(value: 0.075), NSNumber(value: aD)]) {
                image = out
            }
            if aB > 0.02, let k = deblockKernelInstance(),
               let out = k.apply(extent: image.extent,
                                 roiCallback: { _, rect in rect.insetBy(dx: -6, dy: -6) },
                                 arguments: [image, NSNumber(value: 1.7), NSNumber(value: 0.042), NSNumber(value: aB)]) {
                image = out
            }
            if aG > 0.02, let k = deblockKernelInstance(),
               let out = k.apply(extent: image.extent,
                                 roiCallback: { _, rect in rect.insetBy(dx: -8, dy: -8) },
                                 arguments: [image, NSNumber(value: 3.0), NSNumber(value: 0.012), NSNumber(value: aG)]) {
                image = out
            }
        }

        // ---- Anisotrope Diffusion (NVIDIA-Denoiser-Prinzip) ---------------
        pxProfMark("clean", image)
        let diffAmt = Float(min(max((UserDefaults.standard.object(forKey: "pxSharpDenoise") as? Double ?? 0.0) * 2.0, 0.0), 1.0))
        if !bypassNow, diffAmt > 0.05, (UserDefaults.standard.object(forKey: "pxSharpDiffuse") as? Bool ?? true),
           let dk = diffuseKernelInstance() {
            let iters = Int(round(diffAmt * 8.0))
            for _ in 0..<max(0, iters) {
                if let out = dk.apply(extent: image.extent,
                                      roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) },
                                      arguments: [image, NSNumber(value: 0.20), NSNumber(value: 0.05)]) {
                    image = out
                }
            }
        }

        // ---- Helligkeits-Entrauschung (eigener Durchgang) ------------------
        pxProfMark("diffusion", image)
        let lumaDN = Float(min(max((UserDefaults.standard.object(forKey: "pxSharpDenoise") as? Double ?? 0.0) * 2.0, 0.0), 1.0))
        if !bypassNow, lumaDN > 0.05, let lk = lumaDNKernelInstance(),
           let out = lk.apply(extent: image.extent,
                              roiCallback: { _, rect in rect.insetBy(dx: -4, dy: -4) },
                              arguments: [image, NSNumber(value: lumaDN),
                                          NSNumber(value: 0.055), NSNumber(value: 2.4)]) {
            image = out
        }

        // ---- Farb-Entrauschung (eigener Durchgang) -------------------------
        // Nur die Farbe wird geglaettet, die Helligkeit bleibt unberuehrt.
        pxProfMark("lumaDN", image)
        let chromaDN = Float(min(max((UserDefaults.standard.object(forKey: "pxSharpDenoise") as? Double ?? 0.0) * 1.6, 0.0), 1.0))
        if !bypassNow, chromaDN > 0.05, let dnk = chromaDNKernelInstance(),
           let out = dnk.apply(extent: image.extent,
                               roiCallback: { _, rect in rect.insetBy(dx: -5, dy: -5) },
                               arguments: [image, NSNumber(value: chromaDN),
                                           NSNumber(value: 0.05), NSNumber(value: 2.0)]) {
            image = out
        }

        // ---- Chroma-Rekonstruktion -----------------------------------------
        pxProfMark("chromaDN", image)
        let chromaAmt = Float((UserDefaults.standard.object(forKey: "pxSharpChroma") as? Double ?? 0.0)
                              * min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0))
        if !bypassNow, chromaAmt > 0.01, let ck = chromaKernelInstance(),
           let out = ck.apply(extent: image.extent,
                              roiCallback: { _, rect in rect.insetBy(dx: -4, dy: -4) },
                              arguments: [image, NSNumber(value: 1.8),
                                          NSNumber(value: chromaAmt * 1.8), NSNumber(value: 0.010)]) {
            image = out
        }

        // Clear Image: Kantenvorverstärkung bei Quellauflösung, damit der Upscaler
        // echte Kanten statt weicher Pixel bekommt — ebenfalls CAS, damit die
        // Vorverstärkung keine Halos in die Skalierung schickt.
        let clearImage = Float(bypassNow ? 0 : ((UserDefaults.standard.object(forKey: "pxSharpClearImage") as? Double ?? 0.0) * min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0)))
        if clearImage > 0.05 {
            // Build 2044: Mit MetalFX laeuft die spaetere Detail-Stufe nicht --
            // "Texturdichte" und "Bildschaerfe" waren dadurch wirkungslos.
            // Hier skalieren sie jetzt die Clear-Stufe, also die Stufe, die
            // tatsaechlich schaerft (Standardwerte = Faktor 1,0, unveraendert).
            let mfxOn = (UserDefaults.standard.object(forKey: "pxSharpMetalFX") as? NSNumber)?.boolValue ?? false
            var edgeScale: Float = 1.0
            var texScale: Float = 1.0
            // Build 2056: Schaerfung an die Quellqualitaet koppeln.
            // Bei hoher Bitrate ist das Bild schon detailreich -> weniger
            // schaerfen (keine Halos). Bei niedriger Bitrate mehr.
            let mbpsB = Double(UserDefaults.standard.string(forKey: "pxSharpStreamMbps") ?? "") ?? 0.0
            let bitrateScale = Float(min(max(1.0 + (20.0 - mbpsB) * 0.008, 0.85), 1.15))
            if mfxOn {
                let lvl = Float(UserDefaults.standard.object(forKey: "pxSharpLevel") as? Double ?? 0.80)
                let det = Float(UserDefaults.standard.object(forKey: "pxSharpDetail") as? Double ?? 0.60)
                edgeScale = min(max(lvl / 0.80, 0.25), 2.0) * bitrateScale
                texScale = min(max(det / 0.60, 0.25), 2.0) * bitrateScale
            }
            if let k = casKernelInstance(),
               let out = k.apply(extent: image.extent,
                                 roiCallback: { _, rect in rect.insetBy(dx: -4, dy: -4) },
                                 arguments: [image, NSNumber(value: 0.85), NSNumber(value: 1.7), NSNumber(value: 3.0),
                                             NSNumber(value: min(clearImage, 1.0) * 0.95 * edgeScale),
                                             NSNumber(value: min(clearImage, 1.0) * 0.55 * texScale),
                                             NSNumber(value: min(clearImage, 1.0) * 0.45 * texScale),
                                             NSNumber(value: haloLimit * 0.85), NSNumber(value: lumaSharpen),
                                             NSNumber(value: chromaSharpen),
                                             NSNumber(value: (UserDefaults.standard.object(forKey: "pxSharpCoring") as? Double ?? 0.04) * 0.020)]) {
                image = out
            } else {
                image = image.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: 1.2,
                    kCIInputIntensityKey: min(clearImage, 1.0) * 0.55
                ])
            }
        }

        // Kanten-Rekonstruktion (Deconvolution) bei 1080p, vor der Skalierung.
        pxProfMark("clear", image)
        var deconvAmt = Float(bypassNow ? 0 : ((UserDefaults.standard.object(forKey: "pxSharpDeconv") as? Double ?? 0.0) * min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0)))
        // Build 2065: nachts weniger Deconvolution (sie verstaerkt sonst das
        // Kompressionsrauschen im Dunkeln) und etwas mehr Rauschfilter.
        deconvAmt *= (1.0 - 0.35 * nightEMA)
        // Deconvolution läuft IMMER — sie ist die Stufe mit dem größten
        // Texturgewinn (+44 % gemessen). Sie wird von keiner Lastregel
        // abgeschaltet, auch nicht bei Hitze.
        if deconvAmt > 0.02, let k = deconvKernelInstance(),
           let out = k.apply(extent: image.extent,
                             roiCallback: { _, rect in rect.insetBy(dx: -3, dy: -3) },
                             arguments: [image,
                                         NSNumber(value: min(deconvAmt, 1.0) * 0.45),
                                         NSNumber(value: 0.006 + Double(min(Float(scene.noise), 1.0)) * 0.016),
                                         NSNumber(value: Float(UserDefaults.standard.object(forKey: "pxSharpHalo") as? Double ?? 0.12)),
                                         NSNumber(value: Float(min(max(UserDefaults.standard.object(forKey: "pxSharpShadowGuard") as? Double ?? 0.55, 0.0), 1.0)))]) {
            image = out
        }

        // Klarheit (lokaler Kontrast) bei Quellauflösung: eine 8-px-Wirkung auf
        // dem Panel ist bei 1080p eine 12-px-Wirkung — sichtbar identisch, aber
        // ein Drittel der Pixel.
        pxProfMark("deconv", image)
        let clarityAmt = Float(bypassNow ? 0 : ((UserDefaults.standard.object(forKey: "pxSharpClarity") as? Double ?? 0.0) * min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0) * Double(thermalScale())))
        if clarityAmt > 0.02, let lc = diffKernelInstance() {
            let small = image.transformed(by: CGAffineTransform(scaleX: 0.125, y: 0.125))
            let blurred = small.applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: 3.2
            ]).cropped(to: small.extent)
            let up = blurred.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
            // Die Begrenzung waechst mit dem Regler: bei 0,28 sind es 0,062,
            // bei 1,0 sind es 0,105. Gemessen erzeugt das bis 0,105 noch
            // KEINE Halos (0,0 % Ueberschuss), also ist der Spielraum da.
            let clarLimit = 0.055 + Double(min(clarityAmt, 1.0)) * 0.075
            if let out = lc.apply(extent: image.extent, arguments: [
                image, up, NSNumber(value: min(clarityAmt, 1.0) * 1.50), NSNumber(value: clarLimit)
            ]) {
                image = out
            }
        }

        // Mini-LED-Dimming und Farb-LUT wirken bei QUELLAUFLÖSUNG (1080p) statt
        // auf dem Panel. Beides sind niederfrequente bzw. punktweise Operationen —
        // das Ergebnis ist identisch, kostet aber nur 2,1 statt 5,6 Mio Pixel.
        let localDim = Float(bypassNow ? 0 : (UserDefaults.standard.object(forKey: "pxSharpLocalDim") as? Double ?? 0.0))
        if localDim > 0.02 && !hdrActive {
            let dimScale = 0.60 + 0.40 * Float(min(max(scene.mean / 0.40, 0.0), 1.0))
            // Bei Stufe 2 nur noch halbes Dimming: es ist die teuerste Stufe
            // nach der Deconvolution, und der Unterschied ist im Bild klein.
            let pd: Float = perfLevelNow >= 2 ? 0.5 : 1.0
            image = applyLocalDimming(image, strength: min(localDim, 1.0) * dimScale * pd, zone: 36)
        }
        if pendingWhitePoint {
            pendingWhitePoint = false
            if !hdrActive { measureWhitePoint(from: image) }
            else { pxNote("HDR aktiv — Weisspunktabgleich nur fuer SDR") }
        }
        if colorEngine && !hdrActive && !bypassNow {
            image = applyColorEngine(image)
        }
        pxProfMark("color", image)
        // Messung NACH der Farb-LUT: sonst sieht der Spitzlichtschutz die
        // Aufhellung durch LUT und Bereichsspreizung nicht -- und genau die
        // hat das Bild ueberzogen.
        let hlBalance = (UserDefaults.standard.object(forKey: "pxSharpHlBalance") as? NSNumber)?.boolValue ?? true
        if hlBalance {
            hlCounter += 1
            if hlCounter >= 30 {
                hlCounter = 0
                if !hdrActive { measureHighlightBalance(from: image) }
            }
        } else {
            // Ohne Messung darf ein alter Clip-Wert die Automatik nicht
            // dauerhaft blockieren.
            lastClipShare *= 0.90
        }

        // Build 2033: Kantenglaettung + sanfte Tonkurve, live schaltbar.
        // Beides bei Quellaufloesung (2,1 MP) -- kostet kaum GPU.
        let aaAmt = Float(UserDefaults.standard.object(forKey: "pxSharpAA") as? Double ?? 0.0)
        if aaAmt > 0.01, let ak = aaKernelInstance(),
           let out = ak.apply(extent: image.extent,
                              roiCallback: { _, r in r.insetBy(dx: -2, dy: -2) },
                              arguments: [image, NSNumber(value: min(aaAmt, 1.0))]) {
            image = out
        }
        let toneAmt = Float(UserDefaults.standard.object(forKey: "pxSharpTone") as? Double ?? 0.0)
        if toneAmt > 0.01 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.0 + CGFloat(min(toneAmt, 1.0)) * 0.12
            ])
        }
        pxProfMark("1080p", image)
        let sx = target.width / src.width
        let sy = target.height / src.height
        let pixelPerfect = UserDefaults.standard.object(forKey: "pxSharpPixelPerfect") as? Bool ?? false
        // MetalFX-Spatial-Scaler (kantenbewusstes Hochskalieren). Ueber den
        // Schalter, Standard aus. Der Ausgang wird fuer die Messung in PXProbe
        // gespiegelt — nur so laesst sich per /shot pruefen, ob der Pfad
        // korrekt rechnet.
        let useMFX = (UserDefaults.standard.object(forKey: "pxSharpMetalFX") as? NSNumber)?.boolValue ?? false

        // ---- Frueh schaerfen (Option) -------------------------------------
        // Statt nach dem Hochskalieren bei 2732 (4,2 Mio. Pixel) wird schon bei
        // 1920 geschaerft (2,1 Mio.) -- halbe Rechenzeit. Der Schalter misst,
        // ob das im Bild sichtbar wird; die spaetere Stufe faellt dann aus.
        let earlyDetail = UserDefaults.standard.bool(forKey: "pxSharpDetailEarly")
        if earlyDetail && !useMFX {
            image = applyDetailStage(image)
        }

        if useMFX {
            // Skalierung übernimmt MetalFX am Ende.
        } else if pixelPerfect {
            // 1:1: keine Skalierung, jeder Stream-Pixel sitzt auf genau einem Panel-Pixel.
            image = image.transformed(by: CGAffineTransform(scaleX: 1, y: 1))
        } else {
        switch currentMode {
        case .fit:
            let s = min(sx, sy)
            let useKernelUp = false   // siehe Kommentar unten: wird vom Panel-Kernel abgedeckt
            if useKernelUp, let uk = upscaleKernelInstance() {
                let outExt = CGRect(x: 0, y: 0,
                                    width: (src.width * s).rounded(.down),
                                    height: (src.height * s).rounded(.down))
                let upStrength = Float(UserDefaults.standard.object(forKey: "pxSharpUpScale") as? Double ?? 0.60)
                let inv = 1.0 / s
                if let out = uk.apply(extent: outExt,
                                      // WICHTIG: der ROI-Rueckruf bekommt Ziel-Koordinaten und
                                      // muss in QUELL-Koordinaten zurueckgeben (Faktor invScale).
                                      roiCallback: { _, rect in
                                          rect.applying(CGAffineTransform(scaleX: inv, y: inv)).insetBy(dx: -2, dy: -2)
                                      },
                                      arguments: [image, NSNumber(value: inv),
                                                  NSNumber(value: upStrength), NSNumber(value: 0.55)]) {
                    image = out
                } else {
                    image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                        kCIInputScaleKey: s,
                        kCIInputAspectRatioKey: 1.0
                    ])
                }
            } else {
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: s,
                    kCIInputAspectRatioKey: 1.0
                ])
            }
        case .zoom:
            let s = max(sx, sy)
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: s,
                kCIInputAspectRatioKey: 1.0
            ])
        case .stretch:
            image = image.applyingFilter("CIBicubicScaleTransform", parameters: [
                kCIInputScaleKey: sy,
                kCIInputAspectRatioKey: sx / sy
            ])
        }
        }

        let placed = image.extent
        let dx = (target.width - placed.width) / 2 - placed.origin.x
        let dy = (target.height - placed.height) / 2 - placed.origin.y
        image = image.transformed(by: CGAffineTransform(translationX: dx, y: dy))
        if UserDefaults.standard.bool(forKey: "pxSharpProfile") { profPrefixes.append(("skaliert", image)) }
        // Build 2040: Rohfassung fuer den geteilten Bildschirm merken
        // (links roh / rechts verarbeitet).
        splitRaw = image


        // Kantengerichtete Schärfung (Option): 1:1 nach der Skalierung.
        if (UserDefaults.standard.object(forKey: "pxSharpScaler") as? Int ?? 0) == 1,
           let dk = dirKernelInstance() {
            let amt = Float(UserDefaults.standard.object(forKey: "pxSharpEasu") as? Double ?? 1.0)
            let haloK = Float(UserDefaults.standard.object(forKey: "pxSharpHalo") as? Double ?? 0.12)
            if let out = dk.apply(extent: image.extent,
                                  roiCallback: { _, rect in rect.insetBy(dx: -4, dy: -4) },
                                  arguments: [image, NSNumber(value: amt * 0.55),
                                              NSNumber(value: 1.6), NSNumber(value: haloK)]) {
                image = out
            }
        }

        // Schaerfung auf PANEL-Aufloesung: beim Hineinzoomen bleiben die
        // Kanten crisper als bei Quellaufloesung.
        // Schalter "Frueh schaerfen": laeuft stattdessen bei 1080p VOR dem
        // Hochskalieren -- halbe Pixelzahl (2,1 statt 4,2 Mio.), also rund
        // halbe Rechenzeit. Wird gemessen, nicht behauptet.
        let detailEarly = UserDefaults.standard.bool(forKey: "pxSharpDetailEarly")
        if !useMFX && !detailEarly {
            image = applyDetailStage(image)
        }

        // ---- Chroma-Nachschaerfung auf PANEL-Aufloesung --------------------
        // Build 2040: laeuft nur noch, wenn pxSharpChromaPost > 0. Die
        // Quelle bekommt die Rekonstruktion schon bei 1080p (oben), dort
        // kostet sie ein Viertel. Gemessen: Panel-Stufe = 4,5 ms,
        // Quell-Stufe = 0,9 ms bei gleicher Wirkung.
        let chromaPost = Float((UserDefaults.standard.object(forKey: "pxSharpChromaPost") as? Double ?? 0.0)
                               * min(max((UserDefaults.standard.object(forKey: "pxSharpMaster") as? Double) ?? 1.0, 0.0), 1.0))
        if !bypassNow, chromaPost > 0.01, let ck = chromaKernelInstance(),
           let out = ck.apply(extent: image.extent,
                              roiCallback: { _, rect in rect.insetBy(dx: -5, dy: -5) },
                              arguments: [image, NSNumber(value: 2.2),
                                          NSNumber(value: chromaPost * 1.1), NSNumber(value: 0.006)]) {
            image = out
        }

        // Kontrast: 50 % = neutral
        let contrastRaw = Float(UserDefaults.standard.object(forKey: "pxSharpContrast") as? Double ?? 0.5)
        if !colorEngine && abs(contrastRaw - 0.5) > 0.01 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 0.8 + min(max(contrastRaw, 0), 1) * 0.4
            ])
        }

        // Farbtemperatur als NORMALISIERTE Matrix. CITemperatureAndTint hat die
        // Kanäle ungefiltert verstärkt: bei 5500 K und 9500 K waren je über 8 %
        // aller Pixel geclippt. Hier wird gegen die Luma-Gewichtung geteilt,
        // dadurch bleibt die Helligkeit gleich und es entsteht kein Clipping.
        let tempRaw = Float(UserDefaults.standard.object(forKey: "pxSharpTemp") as? Double ?? 0.5)
        if !colorEngine && abs(tempRaw - 0.5) > 0.005 {
            let t = Double(tempRaw - 0.5) * 2.0          // -1 = warm, +1 = kühl
            let kR = 1.0 - 0.22 * t
            let kG = 1.0
            let kB = 1.0 + 0.22 * t
            let kn = 0.2126 * kR + 0.7152 * kG + 0.0722 * kB
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(kR / kn), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(kG / kn), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(kB / kn), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
        }

        // Weißabgleich RGB (Feinschliff): 1.00 = neutral. Damit lässt sich der letzte
        // Farbstich rausnehmen, den ein einzelner Kelvin-Regler nicht trifft.
        let wbR = Float(UserDefaults.standard.object(forKey: "pxSharpWB_R") as? Double ?? 1.0)
        let wbG = Float(UserDefaults.standard.object(forKey: "pxSharpWB_G") as? Double ?? 1.0)
        let wbB = Float(UserDefaults.standard.object(forKey: "pxSharpWB_B") as? Double ?? 1.0)
        if !colorEngine && (abs(wbR - 1.0) > 0.002 || abs(wbG - 1.0) > 0.002 || abs(wbB - 1.0) > 0.002) {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(wbR), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(wbG), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(wbB), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
        }

        let satRaw = Float(UserDefaults.standard.object(forKey: "pxSharpSaturation") as? Double ?? 0.5)
        let sat = 0.7 + min(max(satRaw, 0), 1) * 0.6
        if !colorEngine && abs(sat - 1.0) > 0.01 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: sat
            ])
        }

        let vib = Float(UserDefaults.standard.object(forKey: "pxSharpVibrance") as? Double ?? 0.0)
        if !colorEngine && vib > 0.01 {
            image = image.applyingFilter("CIVibrance", parameters: [
                "inputAmount": min(vib, 1.0)
            ])
        }

        // Build 2050: Split-Toning (kuehle Schatten, warme Lichter).
        let splitAmt = Float(UserDefaults.standard.object(forKey: "pxSharpSplit") as? Double ?? 0.5)
        if !bypassNow, !hdrActive, splitAmt > 0.01, let sk = splitKernelInstance(),
           let so = sk.apply(extent: image.extent,
                             arguments: [image, NSNumber(value: min(max(splitAmt, 0.0), 1.0))]) {
            image = so
        }

        // Build 2054: Farbe in hellen Lichtern halten (Ruecklichter, Sonne).
        let hiSat = Float(UserDefaults.standard.object(forKey: "pxSharpHiSat") as? Double ?? 0.8)
        if !bypassNow, !hdrActive, hiSat > 0.01, let hk = hiSatKernelInstance(),
           let ho = hk.apply(extent: image.extent,
                             arguments: [image, NSNumber(value: 0.72),
                                         NSNumber(value: min(max(hiSat, 0.0), 2.0))]) {
            image = ho
        }

        if !colorEngine {
            image = applyCalibration(image)
        }

        // Build 2057: Farb-Engine (linear, WB, Schwarzpunkt, Kurve, Oklab).
        let ceOn = (UserDefaults.standard.object(forKey: "pxSharpCE") as? NSNumber)?.boolValue ?? false
        if ceOn, !bypassNow, let ck = colorEngKernelInstance() {
            wbHitCounter += 1
            if wbHitCounter % 30 == 0 {
                UserDefaults.standard.set(String(format: "%.2f", nightEMA), forKey: "pxSharpNight")
            }
            if wbHitCounter % 30 == 0, !hdrActive { measureHighlightWB(image) }
            let wbs = Float(UserDefaults.standard.object(forKey: "pxSharpCEwb") as? Double ?? 0.8)
            let bpBase = Float(UserDefaults.standard.object(forKey: "pxSharpCEblack") as? Double ?? 0.006)
            let ctBase = Float(UserDefaults.standard.object(forKey: "pxSharpCEcontrast") as? Double ?? 0.12)
            let stBase = Float(UserDefaults.standard.object(forKey: "pxSharpCEsat") as? Double ?? 1.05)
            // Build 2065: Tageszeit-Anpassung. Nachts keine Anhebung (echte
            // Schwärzen wie in einem Nachtfoto), mehr Kontrast, etwas weniger
            // Saettigung, damit Neon und Laternen nicht ausbrennen.
            let nf = nightEMA
            // Nacht-Zielwerte live einstellbar (Build 2067).
            let ctNight = Float(UserDefaults.standard.object(forKey: "pxSharpCEnightContrast") as? Double ?? 0.22)
            let bpNight = Float(UserDefaults.standard.object(forKey: "pxSharpCEnightLift") as? Double ?? -0.012)
            let stNight = Float(UserDefaults.standard.object(forKey: "pxSharpCEnightSat") as? Double ?? 0.98)
            let ct = ctBase + (ctNight - ctBase) * nf
            let bp = bpBase + (bpNight - bpBase) * nf
            let st = stBase + (stNight - stBase) * nf
            let vg = Float(UserDefaults.standard.object(forKey: "pxSharpCEvig") as? Double ?? 0.07)
            // Build 2064: Split-Toning und HiSat laufen im HDR im Farb-Kernel mit
            // (eigener PQ-Zweig). So brauchen sie keinen zusaetzlichen Durchlauf.
            let splitAmtNow = Float(UserDefaults.standard.object(forKey: "pxSharpSplit") as? Double ?? 0.5)
            let nightBrightNow = Float(UserDefaults.standard.object(forKey: "pxSharpCEnightBright") as? Double ?? 0.0)
            let hiSatAmtNow = Float(UserDefaults.standard.object(forKey: "pxSharpHiSat") as? Double ?? 0.8)
            let ex = image.extent
            if let co = ck.apply(extent: image.extent,
                                 arguments: [image, NSNumber(value: wbs), NSNumber(value: bp),
                                             NSNumber(value: ct), NSNumber(value: st),
                                             NSNumber(value: wbHitR), NSNumber(value: wbHitG),
                                             NSNumber(value: wbHitB), NSNumber(value: vg),
                                             NSNumber(value: Float(ex.origin.x)), NSNumber(value: Float(ex.origin.y)),
                                             NSNumber(value: Float(ex.size.width)), NSNumber(value: Float(ex.size.height)),
                                             NSNumber(value: hdrActive ? 1 : 0),
                                             NSNumber(value: splitAmtNow), NSNumber(value: hiSatAmtNow),
                                             NSNumber(value: nightBrightNow)]) {
                image = co
            }
        }

        // ---- Stufe 2: Cinema (SDR) ----------------------------------------
        // Bewusst NACH Farb-Kernel/Calibration: so bleibt die filmische
        // Wirkung stehen und wird nicht von der Auto-Kurve aufgehellt.
        let cinemaOn = (UserDefaults.standard.object(forKey: "pxSharpCinema") as? NSNumber)?.boolValue ?? false
        if cinemaOn, !hdrActive, !bypassNow {
            let cinAmt = Float((UserDefaults.standard.object(forKey: "pxSharpCinemaAmt") as? Double) ?? 0.7)
            image = applyCinema(image, amount: cinAmt)
        }

        // Dithering zuletzt (nur SDR/8 Bit; HDR laeuft mit 16 Bit)
        if !hdrActive, let dk = ditherKernelInstance(),
           let out = dk.apply(extent: image.extent,
                              roiCallback: { _, rect in rect },
                              arguments: [image, NSNumber(value: 0.0024)]) {
            image = out
        }
        pxProfMark("dither", image)

        let outSpace: CGColorSpace
        if hdrActive, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            outSpace = pq
        } else {
            outSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }

        // Build 2040: geteilter Bildschirm fuer den direkten Vergleich.
        // Links die skalierte Rohfassung, rechts das fertige Bild.
        if UserDefaults.standard.bool(forKey: "pxSharpSplitAB"), let rawSide = splitRaw {
            let ext = image.extent
            let half = (ext.width / 2).rounded()
            let leftRect = CGRect(x: ext.minX, y: ext.minY, width: half, height: ext.height)
            let rightRect = CGRect(x: ext.minX + half, y: ext.minY,
                                   width: ext.width - half, height: ext.height)
            let left = rawSide.cropped(to: leftRect)
            let right = image.cropped(to: rightRect)
            image = right.composited(over: left)
        }

        let renderStartMFX = CACurrentMediaTime()
        if useMFX, let device = metalView?.device {
            let fit = min(target.width / src.width, target.height / src.height)
            let outW = max(2, Int((src.width * fit).rounded(.down)))
            let outH = max(2, Int((src.height * fit).rounded(.down)))
            let ox = (Int(target.width) - outW) / 2
            let oy = (Int(target.height) - outH) / 2

            if ensureMetalFX(device: device,
                             input: src,
                             output: CGSize(width: outW, height: outH)),
               let inTex = mfxIn, let outTex = mfxOut, let scaler = mfxScaler {

                // Drawable leeren, damit die Balken schwarz sind
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = drawable.texture
                rp.colorAttachments[0].loadAction = .clear
                rp.colorAttachments[0].storeAction = .store
                rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()

                // WICHTIG: bounds müssen den tatsächlichen Bildbereich abdecken.
                // Das Bild wurde vorher auf die Drawable-Mitte verschoben (extent
                // beginnt z.B. bei x=406,y=255). Mit bounds=(0,0,1920,1080) wurde
                // nur eine Ecke gerendert; der Rest der Textur blieb undefinierter
                // Speicher — genau das war das lila Bild bei MetalFX.
                var norm = image.transformed(by: CGAffineTransform(
                    translationX: -image.extent.origin.x,
                    y: -image.extent.origin.y))
                // Metal-Texturen und Core Image zaehlen die Y-Achse
                // unterschiedlich. Ergebnis: das Bild stand kopf.
                // Die Lage ist deshalb einstellbar (0=aus, 1=Y, 2=X, 3=beide).
                let flip = (UserDefaults.standard.object(forKey: "pxSharpMfxFlip") as? Int) ?? 0
                if flip == 1 || flip == 3 {
                    norm = norm.transformed(by: CGAffineTransform(translationX: 0, y: norm.extent.height)
                        .scaledBy(x: 1, y: -1))
                }
                if flip == 2 || flip == 3 {
                    norm = norm.transformed(by: CGAffineTransform(translationX: norm.extent.width, y: 0)
                        .scaledBy(x: -1, y: 1))
                }
                // Schulter auch im MetalFX-Pfad: dieser Zweig verlaesst draw()
                // vorher, deshalb fehlte sie hier (gemessen: 0,65 % ueber 0,99
                // mit MetalFX, 0,00 % ohne).
                if !bypassNow, !hdrActive, (UserDefaults.standard.object(forKey: "pxSharpShoulder") as? Bool ?? true),
                   let sk = shoulderKernelInstance(),
                   let sho = sk.apply(extent: norm.extent,
                                      roiCallback: { _, rect in rect },
                                      arguments: [norm, NSNumber(value: 0.88)]) {
                    norm = sho
                }

                ciContext?.render(norm, to: inTex, commandBuffer: cb,
                                  bounds: CGRect(x: 0, y: 0,
                                                 width: CGFloat(Int(src.width)),
                                                 height: CGFloat(Int(src.height))),
                                  colorSpace: outSpace)

                scaler.colorTexture = inTex
                scaler.outputTexture = outTex
                scaler.inputContentWidth = Int(src.width)
                scaler.inputContentHeight = Int(src.height)
                scaler.encode(commandBuffer: cb)

                // Build 2055: Schaerfung NACH MetalFX, auf Panel-Aufloesung.
        // Ohne das bleiben die letzten 2,1 Mio. Pixel ungeschaerft.
        let postK = Float(UserDefaults.standard.object(forKey: "pxSharpPostSharpen") as? Double ?? 0.0)
        var didPost = false
        if postK > 0.005, !bypassNow, ensurePostPipeline(device) {
            let rp2 = MTLRenderPassDescriptor()
            rp2.colorAttachments[0].texture = drawable.texture
            rp2.colorAttachments[0].loadAction = .clear
            rp2.colorAttachments[0].storeAction = .store
            rp2.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            if let enc = cb.makeRenderCommandEncoder(descriptor: rp2), let pipe = postPipe {
                enc.setViewport(MTLViewport(originX: Double(ox), originY: Double(oy),
                                            width: Double(outW), height: Double(outH),
                                            znear: 0, zfar: 1))
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(outTex, index: 0)
                var prm = PostParams(ts: SIMD2<Float>(1.0 / Float(outW), 1.0 / Float(outH)),
                                     k: min(max(postK, 0.0), 1.0))
                enc.setFragmentBytes(&prm, length: MemoryLayout<PostParams>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                didPost = true
            }
        }
        if !didPost, let blit = cb.makeBlitCommandEncoder() {
                    blit.copy(from: outTex, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: outW, height: outH, depth: 1),
                              to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                              destinationOrigin: MTLOrigin(x: ox, y: oy, z: 0))
                    blit.endEncoding()
                }

                if mfxStateFlag != true {
                    mfxStateFlag = true
                    UserDefaults.standard.set("1", forKey: "pxSharpMfxActive")
                }
                cb.present(drawable)
                cb.addCompletedHandler { [weak self] _ in
                    // Build 2010: echte GPU-Zeit (gpuStart/gpuEnd) statt Wanduhr.
                    // Wanduhr enthielt das Warten auf den Bildschirm-Takt und
                    // liess die Lastregel das Ziel selbst herunterregeln.
                    let g0 = cb.gpuStartTime, g1 = cb.gpuEndTime
                    let ms = g1 > g0 ? (g1 - g0) * 1000.0
                                      : (CACurrentMediaTime() - renderStartMFX) * 1000.0
                    PXScene.shared.noteRenderMs(ms)
                    // Probe asynchron im Completed-Handler: kein waitUntilCompleted()
                    // mehr, damit die CPU nicht nach jedem Frame auf die GPU wartet.
                    // /shot bekommt das Bild, sobald die GPU fertig ist.
                    guard (UserDefaults.standard.object(forKey: "pxSharpProbeLive") as? NSNumber)?.boolValue ?? false,
                          let c = self?.ciContext,
                          var outCI = CIImage(mtlTexture: outTex, options: [.colorSpace: outSpace]) else { return }
                    let r = CGRect(x: 0, y: 0, width: CGFloat(outW), height: CGFloat(outH))
                    let fl = (UserDefaults.standard.object(forKey: "pxSharpMfxFlip") as? Int) ?? 0
                    if fl == 1 || fl == 3 {
                        outCI = outCI.transformed(by: CGAffineTransform(translationX: 0, y: outCI.extent.height)
                            .scaledBy(x: 1, y: -1))
                    }
                    if fl == 2 || fl == 3 {
                        outCI = outCI.transformed(by: CGAffineTransform(translationX: outCI.extent.width, y: 0)
                            .scaledBy(x: -1, y: 1))
                    }
                    // Build 2013: Bild fuer /shot ablegen (nur wenn Probe an).
                    PXProbe.shared.set(outCI, context: c, space: outSpace,
                                       width: outW, height: outH)
                }
                cb.commit()
                noteFrameRendered()
                runMemGuard()
                if UserDefaults.standard.bool(forKey: "pxSharpProfile") {
                    measureProfile(space: outSpace)
                }
                return
            }
        }

        // ---- Randsaum entfernen -------------------------------------------
        // Die Kernel-Kette (CAS, Deconvolution, Clean, Dither) tastet am Rand
        // Nachbarpixel ab. Ausserhalb des Bildes liefert Core Image
        // transparentes Schwarz; dadurch rechnet der Kernel dort einen extremen
        // Kontrast und schreibt einen 1-3 px breiten hellen Saum an alle vier
        // Kanten (gemessen: Rand 61 statt 31 innen, also 2x). Auf dem Panel
        // sieht das wie ein leuchtender Rahmen um das Bild aus.
        // 4 px beschneiden entfernt den Saum vollstaendig; bei 2732 px Breite
        // sind das 0,15 % — unsichtbar.
        let saum = image.extent.insetBy(dx: 4, dy: 4)
        if saum.width > 16, saum.height > 16 {
            image = image.cropped(to: saum)
        }

        // ---- Weiche Spitzlicht-Schulter (letzter Schritt) -------------------
        if !bypassNow, !hdrActive, (UserDefaults.standard.object(forKey: "pxSharpShoulder") as? Bool ?? true),
           let sk = shoulderKernelInstance(),
           let out = sk.apply(extent: image.extent,
                              roiCallback: { _, rect in rect },
                              arguments: [image, NSNumber(value: 0.88)]) {
            image = out
        }

        let canvasRect = CGRect(origin: .zero, size: target)
        let canvas = CIImage(color: CIColor.black).cropped(to: canvasRect)
        let composited = image.composited(over: canvas)
        if (UserDefaults.standard.object(forKey: "pxSharpProbeLive") as? NSNumber)?.boolValue ?? false,
           let c = ciContext {
            PXProbe.shared.set(composited, context: c, space: outSpace,
                               width: Int(target.width), height: Int(target.height))
        }
        if UserDefaults.standard.bool(forKey: "pxSharpProfile") {
            profPrefixes.append(("fertig", composited))
            measureProfile(space: outSpace)
        }
        if mfxStateFlag != false {
            mfxStateFlag = false
            UserDefaults.standard.set("0", forKey: "pxSharpMfxActive")
        }
        let ctx = hdrActive ? (hdrContext ?? ciContext) : ciContext
        ctx?.render(composited,
                    to: drawable.texture,
                    commandBuffer: cb,
                    bounds: canvasRect,
                    colorSpace: outSpace)

        let renderStart = CACurrentMediaTime()
        cb.addCompletedHandler { _ in
            let g0 = cb.gpuStartTime, g1 = cb.gpuEndTime
            let ms = g1 > g0 ? (g1 - g0) * 1000.0
                              : (CACurrentMediaTime() - renderStart) * 1000.0
            PXScene.shared.noteRenderMs(ms)
        }
        cb.present(drawable)
        cb.commit()

        // Renderrate messen: /state liefert pxSharpFPS.
        noteFrameRendered()

        // Speicher-Bremse (laeuft jetzt in beiden Pfaden: MetalFX und Core Image)
        runMemGuard()
    }

    /// Core Image und Metal halten Puffer, die iOS erst unter Druck freigibt.
    /// Gemessen wuchs der Speicher 300-500 MB/min bis zum Absturz. Diese Bremse
    /// lief bisher nur im Nicht-MetalFX-Pfad -- mit MetalFX an stieg der
    /// Speicher ungebremst. Jetzt laeuft sie nach jedem Frame in beiden Pfaden.
    private func runMemGuard() {
        memGuardFrame += 1
        let guardEvery = max(1, UserDefaults.standard.integer(forKey: "pxSharpMemBrakeEvery") == 0
                             ? 30 : UserDefaults.standard.integer(forKey: "pxSharpMemBrakeEvery"))
        let guardAbove = UserDefaults.standard.object(forKey: "pxSharpMemBrakeMB") as? Int ?? 900
        guard memGuardFrame >= guardEvery else { return }
        memGuardFrame = 0
        let mb = Self.pxFootprintMB()
        guard mb > Double(guardAbove) else { return }
        ciContext?.clearCaches()
        hdrContext?.clearCaches()
        memGuardRuns += 1
        UserDefaults.standard.set(Int(mb), forKey: "pxMemGuardLast")
        // Ab 1,2 GB reicht clearCaches() nicht: den Kontext neu bauen.
        // Das gibt die internen Pools frei, ohne die Verbindung zu
        // unterbrechen (kostet ein Bild).
        if mb > 900, CACurrentMediaTime() - lastContextReset > 15.0 {
            rebuildCIContext()
            UserDefaults.standard.set(Int(Self.pxFootprintMB()), forKey: "pxMemAfterReset")
        }
    }
}

// MARK: - PXScene: Szenenanalyse (das "Auge" des Fernsehers)

/// Ein Fernseher regelt nicht mit festen Werten, sondern analysiert jedes Bild:
/// wie hell ist die Szene, wie viel Spitzlicht gibt es, wie stark rauscht sie.
/// Genau das macht diese Klasse. Sie liest eine Stichprobe der Y-Ebene des
/// Quellbildes (kein GPU-Readback, kostet < 1 ms) und leitet daraus drei
/// Werte ab, die der Renderer pro Frame benutzt:
///
///   gain   Belichtungskorrektur (dunkle Szene heller, helle Szene dunkler)
///   noise  Rauschmass (0 = sauber, 1 = verrauscht) -> mehr Filter, weniger Schärfe
///   p90    Spitzlichtpegel -> fuer den Highlight-Rolloff
///
/// Das entspricht "AI Brightness Control" + "Dynamic Tone Mapping" eines TVs.
final class PXScene {
    static let shared = PXScene()

    private let lock = NSLock()
    private var lastAnalysis: CFTimeInterval = 0

    // Glaettung (langsam, damit es nicht pumpt)
    private var gainEma: Double = 1.0
    private var noiseEma: Double = 0.0
    private var renderMsEma: Double = 0
    private var perfLevelStore: Int = 0
    private var perfCooldown: CFTimeInterval = 0

    var perfLevel: Int {
        lock.lock()
        defer { lock.unlock() }
        return perfLevelStore
    }

    // Vom Renderer gelesen
    private(set) var gain: Double = 1.0
    private(set) var noise: Double = 0.0
    private(set) var mean: Double = 0.5
    private(set) var p90: Double = 0.85
    private(set) var darkFrac: Double = 0.0
    /// Gemessene Stream-Bitrate in Mbit/s (0 = unbekannt). Wird von StreamView
    /// einmal pro Sekunde geschrieben.
    private(set) var streamMbps: Double = 0.0

    /// Gemessene GPU-Zeit pro Bild in Millisekunden (gleitender Mittelwert).
    /// 16,6 ms = 60 fps. Alles darunter ist Reserve, alles darueber kostet Bilder.
    var renderMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return renderMsEma
    }

    func noteRenderMs(_ ms: Double) {
        lock.lock()
        renderMsEma += (ms - renderMsEma) * 0.08
        // Lastregel in zwei Stufen. WICHTIG: Die Stufe muss im Renderer auch
        // gelesen werden (draw() fragt scene.perfLevel ab). Vorher war sie nur
        // eine Anzeige und hat nichts abgeschaltet.
        //   Stufe 1 (ueber 21 ms): Klarheit aus  — kaum sichtbar
        //   Stufe 2 (ueber 26 ms): zusaetzlich Deconvolution aus, Dimming halb
        // Rueckweg mit 8 s Sperre, damit es nicht flattert.
        let now = CACurrentMediaTime()
        // Die Lastregel ist standardmaessig AUS. Sie hat in Build 95 die
        // Deconvolution abgeschaltet, sobald das iPad warm wurde — das Bild
        // verlor dadurch 25-27 % Textur. Bildqualitaet geht vor Bildrate.
        let autoPerf = (UserDefaults.standard.object(forKey: "pxSharpPerfAuto") as? NSNumber)?.boolValue ?? false
        if !autoPerf {
            perfLevelStore = 0
            lock.unlock()
            return
        }
        if perfLevelStore == 0 && renderMsEma > 24.0 {
            perfLevelStore = 1
            perfCooldown = now + 8.0
        } else if perfLevelStore == 1 && renderMsEma > 30.0 {
            perfLevelStore = 2
            perfCooldown = now + 8.0
        } else if perfLevelStore == 2 && now > perfCooldown && renderMsEma < 24.0 {
            perfLevelStore = 1
            perfCooldown = now + 8.0
        } else if perfLevelStore == 1 && now > perfCooldown && renderMsEma < 18.0 {
            perfLevelStore = 0
        }
        lock.unlock()
    }

    private init() {}

    func reset() {
        lock.lock()
        gainEma = 1.0; noiseEma = 0.0; gain = 1.0; noise = 0.0
        lock.unlock()
    }

    /// Analysiert hoechstens 10x pro Sekunde. Das reicht fuer Belichtung und
    /// Rauschen und kostet praktisch keine Bildrate.
    func analyze(_ pb: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        lock.lock()
        if now - lastAnalysis < 0.10 { lock.unlock(); return }
        lastAnalysis = now
        lock.unlock()

        guard CVPixelBufferGetPlaneCount(pb) >= 1 else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }

        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 32, h > 32 else { return }
        // 10-Bit-Streams liefern 16-Bit-Worte (0..1023). Der Analysator muss
        // das erkennen, sonst waeren alle Szenenwerte um Faktor 4 falsch.
        let fmtType = CVPixelBufferGetPixelFormatType(pb)
        let isTenBit = (fmtType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                        || fmtType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let maxVal = isTenBit ? 1023.0 : 255.0
        let p = base.assumingMemoryBound(to: UInt8.self)
        let p16 = base.assumingMemoryBound(to: UInt16.self)
        func luma(_ x: Int, _ y: Int) -> Double {
            // P010: die 10 Bit liegen in den oberen Bits des 16-Bit-Worts.
            // Ohne >>6 wurde der Histogramm-Index riesig -> Absturz.
            if isTenBit { return Double(p16[y * (bpr / 2) + x] >> 6) / maxVal * 255.0 }
            return Double(p[y * bpr + x]) / maxVal * 255.0
        }

        var hist = [Int](repeating: 0, count: 256)
        var n = 0
        var flatSum = 0.0
        var flatN = 0
        var darkSum = 0.0
        var darkN = 0
        var y = 4
        while y < h - 4 {
            let row = y * bpr
            var x = 4
            while x < w - 6 {
                let v = min(max(Int(luma(x, y)), 0), 255)
                hist[v] += 1
                n += 1
                // Rauschen nur in FLACHEN Stellen messen: nur wenn auch der
                // Pixel 2 Stellen weiter fast gleich ist. Sonst misst man
                // Textur statt Rauschen.
                let v1 = min(max(Int(luma(x + 1, y)), 0), 255)
                let v2 = min(max(Int(luma(x + 2, y)), 0), 255)
                let d = abs(v1 - v)
                if abs(v2 - v) <= 6 && d <= 24 {
                    flatSum += Double(d)
                    flatN += 1
                }
                if v < 90 { darkSum += Double(v); darkN += 1 }
                x += 6
            }
            y += 6
        }
        guard n > 200 else { return }

        func pct(_ q: Double) -> Double {
            let target = Int(Double(n) * q)
            var acc = 0
            for i in 0..<256 {
                acc += hist[i]
                if acc >= target { return Double(i) / 255.0 }
            }
            return 1.0
        }

        let p10 = pct(0.10)
        let p50 = pct(0.50)
        let p90 = pct(0.90)

        // Belichtungsziel: Median ~0.46, Spitzlicht ~0.86.
        // min() sorgt dafuer, dass niemals Highlights fuer die Mitten geopfert werden.
        let gMid = 0.40 / max(p50, 0.06)
        let gHigh = 0.78 / max(p90, 0.12)
        // Bewusst enger Regelbereich: eine Nacht bleibt Nacht. Die Automatik
        // korrigiert Belichtungsfehler, sie erfindet keine Helligkeit.
        // Grenze nach oben szenenabhaengig: eine sehr dunkle Szene (Median < 0,18)
        // darf bis +30 % aufgehellt werden, eine normale nur bis +12 %.
        let capHigh = min(1.32, 1.12 + max(0.0, 0.18 - p50) * 1.6)
        var g = min(gMid, gHigh, capHigh)
        g = max(g, 0.64)

        // Rauschen: mittlerer Gradient in flachen Stellen. Sauber ~0.3-1.0,
        // verrauscht 2-6 (Stufen/255).
        let grad = flatN > 0 ? flatSum / Double(flatN) : 0.0
        let nz = min(max((grad - 0.7) / 3.5, 0.0), 1.0)
        // Wie dunkel ist die Szene wirklich? (Anteil unter 90/255)
        let darkFrac = n > 0 ? Double(darkN) / Double(n) : 0.0
        _ = darkSum

        // Bitrate der Leitung mitlesen: bestimmt, wie stark komprimiert das
        // Bild ist — und damit, wie viel Filter bzw. Schaerfe sinnvoll ist.
        let mb = UserDefaults.standard.string(forKey: "pxSharpStreamMbps").flatMap { Double($0) } ?? 0.0

        lock.lock()
        streamMbps = mb
        // Asymmetrische Glaettung: schnell runter (nicht ueberbelichten),
        // langsam hoch. Verhindert Pumpen bei Szenenwechseln.
        let a = g < gainEma ? 0.18 : 0.07
        gainEma += (g - gainEma) * a
        noiseEma += (nz - noiseEma) * 0.15
        gain = gainEma
        noise = noiseEma
        mean = p50
        self.p90 = p90
        self.darkFrac = darkFrac
        lock.unlock()
    }
}

// MARK: - PXProbe: Messung direkt in der App
/// Rendert das zuletzt angezeigte Bild und berechnet Bildkennzahlen auf dem
/// Gerät. Damit ist eine Messung in ~100 ms möglich, exakt auf demselben Bild,
/// ohne Screenshot-Umweg. Zusätzlich wird die Bewegung zwischen zwei Probes
/// gemeldet, damit man weiß, ob ein Vergleich überhaupt gültig ist.
final class PXProbe {
    static let shared = PXProbe()
    private let lock = NSLock()
    private var image: CIImage?
    private var ctx: CIContext?
    private var space: CGColorSpace?
    private var w = 0
    private var h = 0
    private var prevLuma: [Float]?
    private var lastBuffer: CVPixelBuffer?
    private(set) var frozenBuffer: CVPixelBuffer?

    func note(_ pb: CVPixelBuffer) {
        lock.lock()
        lastBuffer = pb
        lock.unlock()
    }

    /// Gibt Bild und Kontext frei. Wird beim Kontext-Neuaufbau gerufen --
    /// sonst haelt der Probe den alten CIContext samt Textur-Pools am Leben
    /// und der Speicher sinkt nie.
    func clear() {
        lock.lock()
        image = nil
        ctx = nil
        space = nil
        w = 0
        h = 0
        prevLuma = nil
        lastBuffer = nil
        frozenBuffer = nil
        lock.unlock()
    }

    /// Friert das Quellbild ein, damit alle folgenden Messungen exakt dasselbe
    /// Bild verarbeiten. Ohne das misst man bei laufendem Spiel Szenenwechsel
    /// statt Einstellungsunterschiede.
    func freeze(_ on: Bool) {
        lock.lock()
        if on {
            if let src = lastBuffer { frozenBuffer = PXProbe.copyBuffer(src) }
        } else {
            frozenBuffer = nil
        }
        lock.unlock()
    }

    static func copyBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        var dst: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, attrs as CFDictionary, &dst)
        guard let d = dst else { return nil }
        CVBufferPropagateAttachments(src, d)
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(d, [])
        let planes = CVPixelBufferIsPlanar(src) ? CVPixelBufferGetPlaneCount(src) : 1
        for i in 0..<max(1, planes) {
            if CVPixelBufferIsPlanar(src) {
                guard let sb = CVPixelBufferGetBaseAddressOfPlane(src, i),
                      let db = CVPixelBufferGetBaseAddressOfPlane(d, i) else { continue }
                let bh = CVPixelBufferGetHeightOfPlane(src, i)
                let brs = CVPixelBufferGetBytesPerRowOfPlane(src, i)
                let brd = CVPixelBufferGetBytesPerRowOfPlane(d, i)
                let n = min(brs, brd)
                for y in 0..<bh {
                    memcpy(db.advanced(by: y * brd), sb.advanced(by: y * brs), n)
                }
            } else {
                guard let sb = CVPixelBufferGetBaseAddress(src),
                      let db = CVPixelBufferGetBaseAddress(d) else { continue }
                memcpy(db, sb, CVPixelBufferGetBytesPerRow(src) * h)
            }
        }
        CVPixelBufferUnlockBaseAddress(d, [])
        CVPixelBufferUnlockBaseAddress(src, .readOnly)
        return d
    }

    func set(_ img: CIImage, context: CIContext, space: CGColorSpace, width: Int, height: Int) {
        lock.lock()
        image = img
        ctx = context
        self.space = space
        w = width
        h = height
        lock.unlock()
    }

    /// Rendert das aktuelle Bild als JPEG (max. 1200 px breit) und gibt es
    /// base64-kodiert zurück. Fuer die visuelle Kontrolle von Farbe/Schaerfe
    /// ohne USB-Verbindung.
    func shotJPEG(maxW: Int = 1200) -> String {
        shotImage(maxW: maxW, png: false)
    }

    /// Verlustfreie Aufnahme (PNG). Wichtig fuer Messungen: JPEG rechnet in
    /// 4:2:0 herunter und halbiert damit die Farbaufloesung — Farbkanten und
    /// Banding lassen sich damit nicht ehrlich beurteilen.
    func shotPNG(maxW: Int = 1920) -> String {
        shotImage(maxW: maxW, png: true)
    }

    private func shotImage(maxW: Int, png: Bool) -> String {
        lock.lock()
        guard let img = image, let ctx = ctx, let sp = space, w > 8, h > 8 else {
            lock.unlock()
            return "{\"ok\":false}"
        }
        let W = w, H = h
        lock.unlock()

        let scale = min(1.0, Double(maxW) / Double(W))
        let ow = max(8, Int(Double(W) * scale))
        let oh = max(8, Int(Double(H) * scale))
        let small = img.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        guard let cg = ctx.createCGImage(small, from: CGRect(x: 0, y: 0, width: ow, height: oh),
                                         format: .RGBA8, colorSpace: sp) else {
            return "{\"ok\":false}"
        }
        let ui = UIImage(cgImage: cg)
        let data: Data?
        if png {
            data = ui.pngData()
        } else {
            data = ui.jpegData(compressionQuality: 0.88)
        }
        guard let d = data else { return "{\"ok\":false}" }
        let b64 = d.base64EncodedString()
        let fmt = png ? "png" : "jpeg"
        return "{\"ok\":true,\"w\":\(ow),\"h\":\(oh),\"\(fmt)\":\"\(b64)\"}"
    }

    func probe() -> String {
        lock.lock()
        guard let img = image, let ctx = ctx, let sp = space, w > 8, h > 8 else {
            lock.unlock()
            return "{\"ok\":false}"
        }
        let W = w, H = h
        lock.unlock()

        var buf = [UInt8](repeating: 0, count: W * H * 4)
        let rect = CGRect(x: 0, y: 0, width: W, height: H)
        buf.withUnsafeMutableBytes { raw in
            ctx.render(img, toBitmap: raw.baseAddress!, rowBytes: W * 4,
                       bounds: rect, format: .RGBA8, colorSpace: sp)
        }

        // Luma + Zeilensummen in einem Durchgang
        var luma = [Float](repeating: 0, count: W * H)
        var rowSum = [Double](repeating: 0, count: H)
        buf.withUnsafeBufferPointer { p in
            let b = p.baseAddress!
            for y in 0..<H {
                var rs: Double = 0
                let row = y * W * 4
                for x in 0..<W {
                    let i = row + x * 4
                    let l = 0.299 * Float(b[i]) + 0.587 * Float(b[i + 1]) + 0.114 * Float(b[i + 2])
                    luma[y * W + x] = l
                    rs += Double(l)
                }
                rowSum[y] = rs / Double(W)
            }
        }

        var r0 = 0, r1 = H - 1
        while r0 < H && rowSum[r0] <= 6 { r0 += 1 }
        while r1 > r0 && rowSum[r1] <= 6 { r1 -= 1 }
        if r1 - r0 < 16 { r0 = 0; r1 = H - 1 }

        var sR = 0.0, sG = 0.0, sB = 0.0, sL = 0.0, sL2 = 0.0
        var chromaSum = 0.0, satSum = 0.0, satN = 0
        var clip = 0, black = 0, n = 0
        var lapSum = 0.0, lapSq = 0.0, lapN = 0
        var flatSum = 0.0, flatN = 0

        buf.withUnsafeBufferPointer { p in
            let b = p.baseAddress!
            for y in r0...r1 {
                let row = y * W * 4
                for x in 0..<W {
                    let i = row + x * 4
                    let r = Double(b[i]), g = Double(b[i + 1]), bl = Double(b[i + 2])
                    sR += r; sG += g; sB += bl
                    let l = 0.299 * r + 0.587 * g + 0.114 * bl
                    sL += l; sL2 += l * l
                    let mx = max(r, max(g, bl))
                    let mn = min(r, min(g, bl))
                    chromaSum += mx - mn
                    if mx > 4 { satSum += (mx - mn) / mx; satN += 1 }
                    if mx >= 254 { clip += 1 }
                    if mx <= 1 { black += 1 }
                    n += 1
                    if x > 0 && x < W - 1 && y > r0 && y < r1 {
                        let li = y * W + x
                        let lp = luma[li]
                        let lap = abs(4 * lp - luma[li - 1] - luma[li + 1] - luma[li - W] - luma[li + W])
                        lapSum += Double(lap); lapSq += Double(lap * lap); lapN += 1
                        let grad = abs(luma[li - 1] - luma[li + 1]) + abs(luma[li - W] - luma[li + W])
                        if grad < 12 {
                            flatSum += Double(lap); flatN += 1
                        }
                    }
                }
            }
        }
        if n == 0 { return "{\"ok\":false}" }
        let mean = sL / Double(n)
        let std = max(0, sL2 / Double(n) - mean * mean).squareRoot()
        let lapVar = lapN > 0 ? (lapSq / Double(lapN) - (lapSum / Double(lapN)) * (lapSum / Double(lapN))) : 0
        let flatNoise = flatN > 0 ? flatSum / Double(flatN) : 0

        // Bewegung gegenüber der letzten Messung: nur gültig, wenn Bild steht
        var motion = -1.0
        lock.lock()
        if let prev = prevLuma, prev.count == luma.count {
            var d: Double = 0
            var cn = 0
            var i = 0
            let step = 7
            while i < luma.count {
                d += Double(abs(luma[i] - prev[i])); cn += 1
                i += step
            }
            motion = cn > 0 ? d / Double(cn) : 0
        }
        prevLuma = luma
        lock.unlock()

        let o: [String: Any] = [
            "ok": true,
            "w": W, "h": H, "rows": r1 - r0 + 1,
            "r": sR / Double(n), "g": sG / Double(n), "b": sB / Double(n),
            "mean": mean, "std": std,
            "lap": lapVar, "acu": lapVar / max(std * std, 0.0001),
            "clip": Double(clip) / Double(n) * 100.0,
            "black": Double(black) / Double(n) * 100.0,
            "noise": flatNoise,
            "chroma": chromaSum / Double(n),
            "sat": satN > 0 ? satSum / Double(satN) : 0,
            "motion": motion
        ]
        if let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
            return String(data: data, encoding: .utf8) ?? "{\"ok\":false}"
        }
        return "{\"ok\":false}"
    }
}

// MARK: - PXTuner: Debug-Bruecke fuer automatisierte Bildtests
/// Kleiner HTTP-Server auf Port 8766. Erlaubt das Lesen und Setzen aller
/// pxSharp-*-Werte, waehrend der Stream laeuft. Der Renderer liest
/// UserDefaults in jedem Frame, Aenderungen wirken daher sofort.
final class PXTuner {
    static let shared = PXTuner()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "px.tuner")

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: 8766),
              let l = try? NWListener(using: params, on: port) else { return }
        l.newConnectionHandler = { conn in
            conn.start(queue: self.queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let body = PXTuner.handle(req)
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                conn.send(content: (head + body).data(using: .utf8),
                          completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        l.start(queue: queue)
        listener = l
        os_log(.default, log: videoViewLog, "[PXTuner] listening on 8766")
    }

    private static func handle(_ req: String) -> String {
        let line = req.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "{\"error\":\"bad request\"}" }
        let path = String(parts[1])
        let comps = URLComponents(string: "http://x" + path)
        let items = comps?.queryItems ?? []
        func val(_ n: String) -> String? { items.first(where: { $0.name == n })?.value }
        let d = UserDefaults.standard

        if path.hasPrefix("/set"), let k = val("key"), let v = val("value"),
           k.hasPrefix("pxSharp") || k.hasPrefix("pxAudio") || k == "bitrate" || k == "res" {
            if k == "bitrate" {
                // Stream-Bitrate in kbit/s (0 = automatisch). Wirkt beim naechsten
                // Verbinden. Die PS5 nimmt auch deutlich mehr als 50 Mbit an.
                var p = StreamPreferences.load()
                p.bitrate = max(0, min(200000, Int(v) ?? 0))
                p.save()
                return "{\"ok\":true,\"bitrate\":\(p.effectiveBitrate),\"pref\":\(p.bitrate)}"
            }
            if k == "res" {
                // Aufloesung: 0=360p 1=540p 2=720p 3=1080p 4=4K. Wirkt beim
                // naechsten Verbinden (Session-Handshake).
                var p = StreamPreferences.load()
                p.resolutionIndex = max(0, min(4, Int(v) ?? 3))
                p.save()
                return "{\"ok\":true,\"res\":\(p.resolutionIndex)}"
            }
            if v == "true" || v == "false" { d.set(v == "true", forKey: k) }
            else if let i = Int(v) { d.set(i, forKey: k) }
            else if let f = Double(v) { d.set(f, forKey: k) }
            else { d.set(v, forKey: k) }
            return "{\"ok\":true,\"key\":\"\(k)\"}"
        }
        if path.hasPrefix("/log") {
            return UserDefaults.standard.string(forKey: "pxLogTail") ?? ""
        }
        if path.hasPrefix("/shot") {
            let maxW = Int(val("w") ?? "") ?? 1920
            return PXProbe.shared.shotPNG(maxW: max(320, min(2732, maxW)))
        }
        if path.hasPrefix("/bwlog") {
            return UserDefaults.standard.string(forKey: "pxBwLog") ?? ""
        }
        if path.hasPrefix("/state") {
            var o: [String: Any] = [:]
            for (k, v) in d.dictionaryRepresentation() where k.hasPrefix("pxSharp") { o[k] = "\(v)" }
            o["_bundle"] = Bundle.main.bundleIdentifier ?? "?"
            o["_version"] = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            // Szenenanalyse sichtbar machen (Automatik nachvollziehen)
            o["pxAutoGain"] = String(format: "%.3f", PXScene.shared.gain)
            o["pxAutoNoise"] = String(format: "%.3f", PXScene.shared.noise)
            o["pxSceneMedian"] = String(format: "%.3f", PXScene.shared.mean)
            o["pxNight"] = d.string(forKey: "pxSharpNight") ?? "-"
            o["pxSceneP90"] = String(format: "%.3f", PXScene.shared.p90)
            o["pxRenderMs"] = String(format: "%.2f", PXScene.shared.renderMs)
            o["pxScreenBrightness"] = String(format: "%.2f", Double(UIScreen.main.brightness))
            o["pxPerfLevel"] = String(PXScene.shared.perfLevel)
            // Angeforderte Bitrate sichtbar machen: 0 = automatisch (1080p H.265
            // = 12000 kbit/s). Genau dieser Automatikwert war der Deckel.
            // Speicher im Blick behalten: sporadische Abstuerze sind meist
            // Speicherdruck. phys_footprint ist das, was iOS wirklich zaehlt.
            var vmInfo = task_vm_info_data_t()
            var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let vmKr = withUnsafeMutablePointer(to: &vmInfo) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
                }
            }
            if vmKr == KERN_SUCCESS {
                let mb = Double(vmInfo.phys_footprint) / 1_048_576.0
                o["pxMemMB"] = String(format: "%.0f", mb)
                let peak = UserDefaults.standard.double(forKey: "pxMemPeak")
                if mb > peak { UserDefaults.standard.set(mb, forKey: "pxMemPeak") }
                o["pxMemPeakMB"] = String(format: "%.0f", max(peak, mb))
            }
            o["pxLastBeat"] = String(format: "%.0f", Date().timeIntervalSince1970)
            o["pxNeuralRun"] = String(PXNeuralDenoise.shared.ranCount)
            o["pxNeuralMs"] = String(format: "%.2f", PXNeuralDenoise.shared.avgMs)
        o["pxNeuralMsg"] = UserDefaults.standard.string(forKey: "pxNeuralMsg") ?? ""
        for i in 0..<5 {
            o["pxAudioEQ\(i)"] = UserDefaults.standard.double(forKey: "pxAudioEQ\(i)")
        }
        o["pxAudio3D"] = UserDefaults.standard.double(forKey: "pxAudio3D")
        o["pxSharpHdrEnable"] = (UserDefaults.standard.object(forKey: "pxSharpHdrEnable") as? NSNumber)?.boolValue ?? false
        o["pxRttMs"] = String(format: "%.0f", UserDefaults.standard.double(forKey: "pxRttMs"))
        o["pxLoss"] = String(format: "%.4f", UserDefaults.standard.double(forKey: "pxLoss"))
        o["pxAvSent"] = String(UserDefaults.standard.integer(forKey: "pxAvSent"))
        o["pxAvDrop"] = String(UserDefaults.standard.integer(forKey: "pxAvDrop"))
        o["pxSharpAvSkip"] = UserDefaults.standard.bool(forKey: "pxSharpAvSkip") ? "1" : "0"
        o["pxSharpAvSkipped"] = String(UserDefaults.standard.integer(forKey: "pxSharpAvSkipped"))
        o["pxSharpAvFlushEvery"] = String(UserDefaults.standard.integer(forKey: "pxSharpAvFlushEvery"))
        o["pxAiUpRun"] = String(PXAiUpscale.shared.ranCount)
        o["pxAiUpMs"] = String(format: "%.2f", PXAiUpscale.shared.avgMs)
        o["pxAiUpConv"] = String(format: "%.2f", PXAiUpscale.shared.convMs)
        o["pxAiUpNet"] = String(format: "%.2f", PXAiUpscale.shared.netMs)
        o["pxAiUpMsg"] = PXAiUpscale.shared.msg
        o["pxLumaMs"] = String(format: "%.2f", PXLumaDetail.shared.avgMs)
        o["pxLumaRun"] = String(PXLumaDetail.shared.ranCount)
        o["pxLumaMsg"] = PXLumaDetail.shared.msg
        o["pxLinkHz"] = UserDefaults.standard.string(forKey: "pxLinkHzValue") ?? "-"
        o["pxPace120"] = ((UserDefaults.standard.object(forKey: "pxSharpPace120") as? NSNumber)?.boolValue ?? true) ? "an" : "aus"
        o["pxAccumShift"] = PXAccumulate.shared.msg
        o["pxAccumMs"] = String(format: "%.2f", PXAccumulate.shared.costMs)
        o["pxLutBuilds"] = String(UserDefaults.standard.integer(forKey: "pxLutBuildsTotal"))
        o["pxFill"] = UserDefaults.standard.bool(forKey: "pxSharpFill") ? "an" : "aus"
        o["pxProfile"] = UserDefaults.standard.string(forKey: "pxProfileText") ?? "-"
        // Build 2010: echte GPU-Zeit (ohne Bildschirm-Warten) und CPU-Zeit pro Bild.
        o["pxGpuMs"] = String(format: "%.2f", PXScene.shared.renderMs)
        o["pxDrawMs"] = UserDefaults.standard.string(forKey: "pxDrawMs") ?? "-"
        o["pxTick"] = UserDefaults.standard.string(forKey: "pxTick") ?? "-"
        o["pxIdle"] = UserDefaults.standard.string(forKey: "pxIdle") ?? "-"
        o["pxBuf"] = String(UserDefaults.standard.object(forKey: "pxSharpBuffer") as? Int ?? 1)
        o["pxQueueDrop"] = UserDefaults.standard.string(forKey: "pxQueueDrop") ?? "-"
        let mbpsNow = Double(UserDefaults.standard.string(forKey: "pxSharpStreamMbps") ?? "") ?? 0.0
        let gateOn = (UserDefaults.standard.object(forKey: "pxSharpAiAutoBitrate") as? NSNumber)?.boolValue ?? true
        let gateLimit = (UserDefaults.standard.object(forKey: "pxSharpAiGateMbit") as? Double) ?? 18.0
        if !gateOn { o["pxNetGate"] = "aus" }
        else if mbpsNow <= 0.1 { o["pxNetGate"] = "offen (unbekannt)" }
        else { o["pxNetGate"] = mbpsNow < gateLimit ? "offen" : "zu" }
        // Fuer die Einstellungen: Tempo und Klartext direkt unter dem Schalter.
        UserDefaults.standard.set(PXAiUpscale.shared.msg, forKey: "pxAiUpMsgUI")
        UserDefaults.standard.set(String(format: "%.0f", PXAiUpscale.shared.convMs), forKey: "pxAiUpConvUI")
        UserDefaults.standard.set(String(format: "%.0f", PXAiUpscale.shared.netMs), forKey: "pxAiUpNetUI")
        o["pxNeuralPause"] = String(format: "%.1f", PXNeuralDenoise.shared.pauseLeft())
            let prefs = StreamPreferences.load()
            o["pxBitratePref"] = String(prefs.bitrate)
            o["pxRequestedBitrate"] = String(prefs.effectiveBitrate)
            o["pxReqRes"] = "\(prefs.resolution.width)x\(prefs.resolution.height)"
            // Build 2028: zur Laufzeit gesetzte LaunchSpec-Felder anzeigen.
            o["pxLaunchEnc"] = d.string(forKey: "pxLaunchEnc") ?? "-"
            o["pxLaunchModel"] = d.string(forKey: "pxLaunchModel") ?? "-"
            o["pxLaunchPlatform"] = d.string(forKey: "pxLaunchPlatform") ?? "-"
            o["pxLaunchMode"] = d.string(forKey: "pxLaunchMode") ?? "-"
            // Build 2023: angefragt vs. tatsaechlich geliefert + Codec/FPS.
            o["pxReqCodec"] = prefs.codec == 1 ? "h265" : "h264"
            o["pxReqFps"] = String(prefs.fps)
            let aw = d.integer(forKey: "pxStreamW")
            let ah = d.integer(forKey: "pxStreamH")
            if aw > 0 {
                o["pxStreamRes"] = "\(aw)x\(ah)"
                o["pxStreamHdr"] = (d.object(forKey: "pxSharpDiag") as? String)?.contains("hdr=1") == true ? "1" : "0"
                o["pxHdrFmt"] = d.string(forKey: "pxHdrFmt") ?? "-"
                o["pxHdrOn"] = d.string(forKey: "pxHdrOn") ?? "-"
                if prefs.resolution.width > aw {
                    o["px4K"] = "4K angefragt, \(aw)x\(ah) geliefert - Konsole lehnt ab"
                    o["px4KHint"] = "2160p mit 30 fps testen; danach H.264 und H.265 - jeweils neu verbinden."
                } else {
                    o["px4K"] = "geliefert \(aw)x\(ah)"
                }
            }
            let hz = UIScreen.main.maximumFramesPerSecond
            d.set(String(hz), forKey: "pxSharpHz")
            o["pxSharpHz"] = String(hz)
            o["pxSharpDecodeFPS"] = d.string(forKey: "pxSharpDecodeFPS") ?? "-"
            // Thermischer Zustand des iPads: nominal / fair / serious / critical.
            // Damit laesst sich belegen, ob Einbrueche von der Waerme kommen.
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: o["pxThermal"] = "nominal"
            case .fair: o["pxThermal"] = "fair"
            case .serious: o["pxThermal"] = "serious"
            case .critical: o["pxThermal"] = "critical"
            @unknown default: o["pxThermal"] = "?"
            }
            o["pxLowPower"] = ProcessInfo.processInfo.isLowPowerModeEnabled ? "1" : "0"
            o["pxBitrateFactor"] = String(format: "%.2f", min(max((PXScene.shared.streamMbps - 7.0) / 15.0, 0.0), 1.0))
            o["pxSceneDark"] = String(format: "%.3f", PXScene.shared.darkFrac)
            if let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
                return String(data: data, encoding: .utf8) ?? "{}"
            }
        }
        return "{\"ok\":false}"
    }
}

// Build 2046: KI-Upscaling ueber Apples Low-Latency-Super-Resolution (iOS 26).
// Laeuft auf dem Neural Engine; die GPU bleibt frei fuer die Schaerfung.
@available(iOS 26.0, *)
final class PXAiSR {
    static let shared = PXAiSR()
    private var processor: VTFrameProcessor?
    private var config: VTLowLatencySuperResolutionScalerConfiguration?
    private var pool: CVPixelBufferPool?
    private var pool720: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var scale: Float = 1.5
    private var inW = 0
    private var inH = 0
    private var started = false
    private var dead = false
    private var okFrames = 0
    private var badFrames = 0
    private(set) var lastMs: Double = 0

    var enabled: Bool {
        guard !dead else { return false }
        return (UserDefaults.standard.object(forKey: "pxSharpAiSR") as? NSNumber)?.boolValue ?? false
    }

    private func ensure(_ w: Int, _ h: Int) -> Bool {
        if started, inW == w, inH == h { return true }
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
            dead = true
            UserDefaults.standard.set("notSupported", forKey: "pxSharpSrErr")
            return false
        }
        // Build 2048: 1080p wird von Apple nicht unterstuetzt (noScale).
        // Fallback: auf 720p herunterskalieren und 2x hochrechnen.
        var procW = w
        var procH = h
        var use720 = false
        var factors = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: w, frameHeight: h)
        if factors.isEmpty {
            let f720 = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: 1280, frameHeight: 720)
            if !f720.isEmpty {
                factors = f720
                procW = 1280
                procH = 720
                use720 = true
            }
        }
        guard let best = factors.contains(1.5) ? Float(1.5) : factors.max() else {
            dead = true
            UserDefaults.standard.set("noScale", forKey: "pxSharpSrErr")
            return false
        }
        if use720 {
            var sess: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &sess)
            transfer = sess
            var pl720: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: procW,
                kCVPixelBufferHeightKey as String: procH,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pl720)
            pool720 = pl720
        }
        let cfg = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: procW, frameHeight: procH, scaleFactor: best)
        let p = VTFrameProcessor()
        do {
            try p.startSession(configuration: cfg)
        } catch {
            dead = true
            UserDefaults.standard.set("start:\(error)", forKey: "pxSharpSrErr")
            return false
        }
        var pl: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, cfg.destinationPixelBufferAttributes as CFDictionary, &pl)
        processor = p
        config = cfg
        pool = pl
        scale = best
        inW = w
        inH = h
        started = true
        UserDefaults.standard.set("ok", forKey: "pxSharpSrErr")
        UserDefaults.standard.set(String(format: "%.2f", best), forKey: "pxSharpSrScale")
        UserDefaults.standard.set(use720 ? "720p" : "native", forKey: "pxSharpSrMode")
        return true
    }

    func process(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard enabled else { return nil }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        guard ensure(w, h), let p = processor, let pl = pool else { return nil }
        var input = src
        if let t = transfer, let pl720 = pool720 {
            var scaledBuf: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(nil, pl720, &scaledBuf) == kCVReturnSuccess,
               let sb = scaledBuf,
               VTPixelTransferSessionTransferImage(t, from: src, to: sb) == kCVReturnSuccess {
                input = sb
            }
        }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pl, &dst) == kCVReturnSuccess, let out = dst else { return nil }
        guard let srcF = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: .invalid),
              let dstF = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: .invalid) else { return nil }
        let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: srcF, destinationFrame: dstF)
        let t0 = CACurrentMediaTime()
        // Swift bietet keinen synchronen Aufruf; wir warten auf den Callback
        // mit Zeitlimit, damit der Renderer nie haengen bleibt.
        let sem = DispatchSemaphore(value: 0)
        var procErr: Error?
        p.process(parameters: params) { _, err in
            procErr = err
            sem.signal()
        }
        if sem.wait(timeout: .now() + 0.12) == .timedOut {
            badFrames += 1
            UserDefaults.standard.set("timeout", forKey: "pxSharpSrErr")
            if badFrames > 30 { dead = true }
            return nil
        }
        if let e = procErr {
            badFrames += 1
            UserDefaults.standard.set("\(e)", forKey: "pxSharpSrErr")
            if badFrames > 30 { dead = true }
            return nil
        }
        lastMs = (CACurrentMediaTime() - t0) * 1000.0
        okFrames += 1
        if okFrames % 30 == 0 {
            UserDefaults.standard.set(String(format: "%.1f", lastMs), forKey: "pxSharpSrMs")
            UserDefaults.standard.set("\(okFrames)/\(badFrames)", forKey: "pxSharpSrOk")
        }
        return out
    }
}

// PXNeuralDenoise.swift
// Neuronales Entrauschen im Spiel.
// Das Netz (4 Faltungen, 20.259 Gewichte) wurde auf den eigenen Aufnahmen
// trainiert: 3/5/8 Mbit rein, 12 Mbit als Ziel.
// Gemessen: Tag -34 % Korn bei +2 % Detail, Abend -15 %, Nacht +19 %.
// Deshalb laeuft es nur bei Szenenhelligkeit ueber 0.20.

import Foundation
import CoreML
import Vision
import CoreImage

final class PXNeuralDenoise {

    static let shared = PXNeuralDenoise()

    private var model: MLModel?
    private var vnModel: VNCoreMLModel?
    private var tried = false
    private var request: VNCoreMLRequest?

    /// Gemessene Inferenzzeit (gleitender Mittelwert)
    private(set) var avgMs: Double = 0
    /// Zuletzt gemessene Zeit
    private(set) var lastMs: Double = 0
    /// Wenn das Netz zu langsam ist, pausiert es kurz (kein Ruckeln)
    private var pauseUntil: CFTimeInterval = 0
    /// Zaehlt, wie oft das Netz wirklich gerechnet hat
    private(set) var ranCount: Int = 0

    private let lock = NSLock()

    // MARK: - Laden

    func ensureLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if tried { return vnModel != nil }
        tried = true
        guard let url = Bundle.main.url(forResource: "pxdenoise", withExtension: "mlmodelc") else {
            os_log(.error, log: videoViewLog, "[PXNeural] pxdenoise.mlmodelc fehlt im Bundle")
            return false
        }
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            let ml = try MLModel(contentsOf: url, configuration: cfg)
            let vn = try VNCoreMLModel(for: ml)
            let req = VNCoreMLRequest(model: vn)
            req.imageCropAndScaleOption = .scaleFill
            self.model = ml
            self.vnModel = vn
            self.request = req
            os_log(.default, log: videoViewLog, "[PXNeural] Modell geladen")
            return true
        } catch {
            os_log(.error, log: videoViewLog, "[PXNeural] Laden fehlgeschlagen: %{public}s", "\(error)")
            return false
        }
    }

    // MARK: - Umwandlung fuer Core ML

    private var convContext: CIContext?
    private var convBuffer: CVPixelBuffer?

    /// Wandelt ein YUV-Bild in 32BGRA um: das einzige Format, das Core ML
    /// als Bildeingang akzeptiert. Der Puffer wird wiederverwendet, damit pro
    /// Bild keine neue Flaeche angefordert werden muss.
    private func bgraBuffer(from pb: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if convContext == nil {
            convContext = CIContext(options: [.cacheIntermediates: false])
        }
        if convBuffer == nil || CVPixelBufferGetWidth(convBuffer!) != w || CVPixelBufferGetHeight(convBuffer!) != h {
            var out: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                attrs as CFDictionary, &out)
            convBuffer = out
        }
        guard let dst = convBuffer, let ctx = convContext else { return nil }
        ctx.render(CIImage(cvPixelBuffer: pb), to: dst)
        return dst
    }

    /// Sehr schnelle Helligkeitsprobe: liest nur ein Raster von Punkten aus.
    /// Erkennt ein schwarzes Ergebnis, ohne das ganze Bild zu durchsuchen.
    private func meanLuma(_ pb: CVPixelBuffer) -> Double {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard fmt == kCVPixelFormatType_32BGRA || fmt == kCVPixelFormatType_32ARGB else { return 128.0 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 128.0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, n = 0.0
        let stepX = max(1, w / 16), stepY = max(1, h / 16)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let p = bytes + y * bpr + x * 4
                sum += 0.114 * Double(p[0]) + 0.587 * Double(p[1]) + 0.299 * Double(p[2])
                n += 1
                x += stepX
            }
            y += stepY
        }
        return n > 0 ? sum / n : 128.0
    }

    // MARK: - Anwenden

    /// Gibt ein entrauschtes Pixelbuffer zurueck, oder nil wenn nicht angewendet.
    /// `brightness` ist die gemessene Szenenhelligkeit (0...1).
    func process(_ pixelBuffer: CVPixelBuffer, brightness: Double) -> CVPixelBuffer? {
        let d = UserDefaults.standard
        guard (d.object(forKey: "pxSharpNeural") as? Bool) ?? true else { return nil }
        let minBright = (d.object(forKey: "pxSharpNeuralMinBright") as? Double) ?? 0.20
        guard brightness >= minBright else { return nil }
        let now = CACurrentMediaTime()
        if now < pauseUntil { return nil }
        guard ensureLoaded(), let req = request else { return nil }

        let t0 = CACurrentMediaTime()
        // GEMESSEN: der direkte Core-ML-Weg liefert ein SCHWARZES Bild.
        // Mit Netz an waren 24 von 24 Aufnahmen schwarz, mit Netz aus 0 von 24.
        // Deshalb geht es wieder ueber Vision -- das hat in 196 nachweislich
        // funktioniert und wandelt beide Richtungen richtig um.
        // Der schnelle Weg bleibt als Schalter pxNeuralFast erhalten.
        var outBuf: CVPixelBuffer?
        let fast = UserDefaults.standard.bool(forKey: "pxNeuralFast")
        if fast {
            let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let src = (fmt == kCVPixelFormatType_32BGRA) ? pixelBuffer : (bgraBuffer(from: pixelBuffer) ?? pixelBuffer)
            if let model = self.model,
               let provider = try? MLDictionaryFeatureProvider(dictionary: [
                   "input": MLFeatureValue(pixelBuffer: src)
               ]),
               let result = try? model.prediction(from: provider) {
                outBuf = result.featureValue(for: "output")?.imageBufferValue
                UserDefaults.standard.set("direkt", forKey: "pxNeuralMsg")
            } else {
                UserDefaults.standard.set("direkt fehlgeschlagen", forKey: "pxNeuralMsg")
            }
        }
        if outBuf == nil, let req = request {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first as? VNPixelBufferObservation {
                outBuf = obs.pixelBuffer
                UserDefaults.standard.set("Vision", forKey: "pxNeuralMsg")
            }
        }
        guard let outBuf = outBuf else { return nil }
        // Sicherung gegen schwarze Bilder: das Ergebnis muss dieselbe Groesse
        // haben wie die Eingabe. Sonst verwerfen und das Original behalten.
        let inW = CVPixelBufferGetWidth(pixelBuffer), inH = CVPixelBufferGetHeight(pixelBuffer)
        let outW = CVPixelBufferGetWidth(outBuf), outH = CVPixelBufferGetHeight(outBuf)
        if inW != outW || inH != outH {
            os_log(.error, log: videoViewLog, "[PXNeural] Groesse passt nicht: %dx%d -> %dx%d", inW, inH, outW, outH)
            return nil
        }
        // Sicherung gegen schwarze Bilder: wenn das Netz ein (fast) schwarzes
        // Bild liefert, wird es verworfen und das Original gezeigt. Kostet nur
        // ein paar Mikrosekunden (Stichprobe von Punkten, kein Vollbild).
        let outLuma = meanLuma(outBuf)
        if outLuma < 3.0 {
            UserDefaults.standard.set("Ausgabe schwarz - verworfen", forKey: "pxNeuralMsg")
            return nil
        }
        let ms = (CACurrentMediaTime() - t0) * 1000.0
        lastMs = ms
        avgMs = avgMs == 0 ? ms : (avgMs * 0.9 + ms * 0.1)
        ranCount += 1
        // Schutz gegen Ruckeln: wenn es dauerhaft ueber 13 ms liegt, kurz pausieren.
        if avgMs > 40.0 {
            pauseUntil = now + 2.0
            os_log(.default, log: videoViewLog, "[PXNeural] zu langsam (%.1f ms) - pausiert", avgMs)
        }
        return outBuf
    }

    /// Restzeit der Schonpause in Sekunden (fuer /state).
    func pauseLeft() -> Double {
        max(0, pauseUntil - CACurrentMediaTime())
    }

    // MARK: - Szenenhelligkeit

    /// Mittlere Helligkeit direkt aus dem dekodierten Bild (Y-Ebene),
    /// ohne Umweg ueber Core Image. Wird fuer den Schwellwert gebraucht.
    static func lumaMean(_ pb: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let p = base.assumingMemoryBound(to: UInt8.self)
            var sum = 0.0; var n = 0
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    sum += Double(p[y * bpr + x]); n += 1; x += 16
                }
                y += 16
            }
            guard n > 0 else { return nil }
            let full = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let v = sum / Double(n) / 255.0
            return full ? v : max(0.0, min(1.0, (v - 16.0/255.0) / (219.0/255.0)))
        }
        if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let p = base.assumingMemoryBound(to: UInt8.self)
            var sum = 0.0; var n = 0
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    let i = y * bpr + x * 4
                    sum += 0.114 * Double(p[i]) + 0.587 * Double(p[i+1]) + 0.299 * Double(p[i+2])
                    n += 1; x += 16
                }
                y += 16
            }
            return n > 0 ? sum / Double(n) / 255.0 : nil
        }
        return nil
    }
}

// MARK: - KI-Upscaler (Option, Standard: aus)
/// Rechnet 1920x1080 auf 3840x2160 hoch. Kleines Netz (8.796 Gewichte),
/// auf den eigenen Aufnahmen trainiert. Danach skaliert der normale Weg
/// von 2160p auf die Panelbreite -- das ist nur noch ein kleiner Schritt,
/// deshalb bleiben die Kanten scharf.
final class PXAiUpscale {

    static let shared = PXAiUpscale()

    private var model: MLModel?
    private var vnModel: VNCoreMLModel?
    private var request: VNCoreMLRequest?
    private var tried = false
    private var loadedUnits = -1
    private var loadedMode = -1
    private let lock = NSLock()

    private(set) var avgMs: Double = 0
    private(set) var convMs: Double = 0
    private(set) var netMs: Double = 0
    private(set) var ranCount: Int = 0
    private(set) var msg: String = ""

    /// 0 = alles (ANE/GPU/CPU), 1 = nur GPU+CPU, 2 = nur CPU.
    /// Das Netz kann auf dem einen oder anderen Weg deutlich schneller sein --
    /// welcher, sagt die Messung, nicht die Annahme.
    private var unitsName: String {
        switch UserDefaults.standard.integer(forKey: "pxSharpAiUnits") {
        case 1: return "GPU"
        case 2: return "CPU"
        default: return "ANE"
        }
    }

    /// 0 = 2x-Netz (1080p -> 2160p), 1 = Detail-Netz 1:1 (1080p -> 1080p),
    /// 2 = Detail-Netz 1:1 schlank (Tiefenfaltung, 2,7x weniger Rechnung).
    private var mode: Int { UserDefaults.standard.integer(forKey: "pxSharpAiMode") }
    private var modelName: String {
        switch mode {
        case 1: return "pxup1x"
        case 2: return "pxup1xdw"
        default: return "pxup"
        }
    }
    private var outW: Int { mode == 0 ? 3840 : 1920 }
    private var outH: Int { mode == 0 ? 2160 : 1080 }

    func ensureLoaded() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let want = UserDefaults.standard.integer(forKey: "pxSharpAiUnits")
        let wantMode = UserDefaults.standard.integer(forKey: "pxSharpAiMode")
        if tried && loadedUnits == want && loadedMode == wantMode { return request != nil }
        if tried {
            model = nil; vnModel = nil; request = nil
            loadedUnits = -1; loadedMode = -1
            outBuffers = []
            msg = "lade neu"
        }
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc") else {
            tried = true
            msg = "\(modelName) fehlt im Bundle"
            return false
        }
        tried = true
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = want == 1 ? .cpuAndGPU : (want == 2 ? .cpuOnly : .all)
            let ml = try MLModel(contentsOf: url, configuration: cfg)
            let vn = try VNCoreMLModel(for: ml)
            let req = VNCoreMLRequest(model: vn)
            req.imageCropAndScaleOption = .scaleFill
            model = ml
            vnModel = vn
            request = req
            loadedUnits = want
            loadedMode = wantMode
            avgMs = 0; netMs = 0; convMs = 0; ranCount = 0
            msg = "\(modelName) geladen (\(unitsName))"
            return true
        } catch {
            msg = "Laden fehlgeschlagen"
            os_log(.error, log: videoViewLog, "[PXUp] Laden fehlgeschlagen: %{public}s", "\(error)")
            return false
        }
    }

    /// Sehr schnelle Helligkeitsprobe (Raster). Erkennt ein schwarzes Ergebnis.
    private func meanLuma(_ pb: CVPixelBuffer) -> Double {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard fmt == kCVPixelFormatType_32BGRA || fmt == kCVPixelFormatType_32ARGB else { return 128.0 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 128.0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, n = 0.0
        let stepX = max(1, w / 32), stepY = max(1, h / 32)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let p = bytes + y * bpr + x * 4
                sum += 0.114 * Double(p[0]) + 0.587 * Double(p[1]) + 0.299 * Double(p[2])
                n += 1
                x += stepX
            }
            y += stepY
        }
        return n > 0 ? sum / n : 128.0
    }

    /// YUV -> 32BGRA (das Format, das Core ML als Bildeingang nimmt).
    private var convContext: CIContext?
    private var convBuffer: CVPixelBuffer?
    private func bgra(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if convContext == nil {
            convContext = CIContext(options: [.cacheIntermediates: false])
        }
        if convBuffer == nil || CVPixelBufferGetWidth(convBuffer!) != w || CVPixelBufferGetHeight(convBuffer!) != h {
            var out: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                attrs as CFDictionary, &out)
            convBuffer = out
        }
        guard let dst = convBuffer, let ctx = convContext else { return nil }
        ctx.render(CIImage(cvPixelBuffer: pb), to: dst)
        return dst
    }

    /// Notbremse ueber ein Zeitfenster: zaehlt nur die letzten zwei Sekunden.
    /// Dadurch laesst sich der Schalter danach wieder einschalten -- vorher
    /// blockierte der Zaehler jede weitere Aktivierung.
    private var winStart: CFTimeInterval = 0
    private var winCount = 0
    private var winSum = 0.0

    private func brakeIfSlow(_ ms: Double) -> Bool {
        let now = CACurrentMediaTime()
        if now - winStart > 2.0 {
            winStart = now
            winCount = 0
            winSum = 0
        }
        winCount += 1
        winSum += ms
        guard winCount >= 20 else { return false }
        let avg = winSum / Double(winCount)
        // Grenze einstellbar: 45 ms sind bei 30-fps-Spielen noch brauchbar,
        // 34 ms war zu streng (der Schalter sprang sofort zurueck).
        let limit = (UserDefaults.standard.object(forKey: "pxSharpAiBrakeMs") as? Double) ?? 45.0
        guard avg > limit else { return false }
        winStart = now
        winCount = 0
        winSum = 0
        avgMs = avg
        UserDefaults.standard.set(false, forKey: "pxSharpAiUpscale")
        msg = String(format: "zu langsam (%.0f ms), aus", avg)
        return true
    }

    /// Zwei fertige Zielpuffer (33 MB), die immer wiederverwendet werden.
    /// Vorher bekam JEDES Bild einen neuen Puffer vom System -- 60-mal pro
    /// Sekunde 33 MB anfordern und wegwerfen ist reine Verschwendung.
    private var outBuffers: [CVPixelBuffer] = []
    private var outIndex = 0
    private func outputBuffer() -> CVPixelBuffer? {
        if outBuffers.isEmpty || CVPixelBufferGetWidth(outBuffers[0]) != outW {
            outBuffers = []
            for _ in 0..<2 {
                var pb: CVPixelBuffer?
                let attrs: [String: Any] = [
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
                ]
                CVPixelBufferCreate(kCFAllocatorDefault, outW, outH, kCVPixelFormatType_32BGRA,
                                    attrs as CFDictionary, &pb)
                if let pb = pb { outBuffers.append(pb) }
            }
        }
        guard !outBuffers.isEmpty else { return nil }
        outIndex = (outIndex + 1) % outBuffers.count
        return outBuffers[outIndex]
    }

    /// Gibt das hochgerechnete Bild zurueck, oder nil (dann bleibt der alte Weg).
    func upscale(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        guard ensureLoaded() else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w == 1920, h == 1080 else { return nil }
        let t0 = CACurrentMediaTime()
        var out: CVPixelBuffer?
        var path = "-"
        // 1. Direkter Weg: schneller, weil Vision nichts umpacken muss.
        if let model = model {
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            let src = (fmt == kCVPixelFormatType_32BGRA) ? pb : (bgra(pb) ?? pb)
            if fmt != kCVPixelFormatType_32BGRA {
                let c = (CACurrentMediaTime() - t0) * 1000.0
                convMs = convMs == 0 ? c : (convMs * 0.8 + c * 0.2)
            }
            let tp = CACurrentMediaTime()
            if CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA,
               let provider = try? MLDictionaryFeatureProvider(dictionary: [
                   "input": MLFeatureValue(pixelBuffer: src)
               ]) {
                // Erst in unseren eigenen Puffer schreiben lassen (keine Allokation).
                if let dst = outputBuffer() {
                    let opts = MLPredictionOptions()
                    opts.outputBackings = ["output": dst]
                    if (try? model.prediction(from: provider, options: opts)) != nil {
                        out = dst
                        path = "direkt/puffer"
                    }
                }
                if out == nil, let result = try? model.prediction(from: provider) {
                    out = result.featureValue(for: "output")?.imageBufferValue
                    path = "direkt"
                }
            }
            let n = (CACurrentMediaTime() - tp) * 1000.0
            netMs = netMs == 0 ? n : (netMs * 0.8 + n * 0.2)
        }
        // 2. Vision als Rueckfall.
        if out == nil, let req = request {
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first as? VNPixelBufferObservation {
                out = obs.pixelBuffer
                path = "Vision"
            }
        }
        let ms = (CACurrentMediaTime() - t0) * 1000.0
        avgMs = avgMs == 0 ? ms : (avgMs * 0.9 + ms * 0.1)
        guard let out = out else {
            msg = "kein Ergebnis (\(path))"
            return nil
        }
        let ow = CVPixelBufferGetWidth(out), oh = CVPixelBufferGetHeight(out)
        guard ow == outW, oh == outH else {
            msg = "falsche Groesse \(ow)x\(oh) (erwartet \(outW)x\(outH))"
            return nil
        }
        ranCount += 1
        // Sicherung: ein schwarzes oder weisses Ergebnis wird verworfen.
        let luma = meanLuma(out)
        if luma < 4.0 || luma > 251.0 {
            msg = String(format: "%@ verworfen (%.1f, %.0f ms)", path, luma, ms)
            _ = brakeIfSlow(ms)
            return nil
        }
        msg = String(format: "%@ %@/%@ ok (%.1f)", modelName, unitsName, path, luma)
        if brakeIfSlow(ms) { return nil }
        return out
    }
}
// MARK: - Luma-Detailnetz (nur Helligkeit, ohne Farbumwandlung)
/// Das Netz rechnet NUR auf der Y-Ebene des Videobuffers. Damit entfaellt die
/// Umwandlung YUV -> BGRA (gemessen 3-4 ms) komplett: wir kopieren die
/// Helligkeitsebene heraus, rechnen sie durch das Netz und schreiben sie in
/// einen neuen 4:2:0-Puffer, dessen Farbebenen unveraendert uebernommen werden.
/// Ergebnis: +3 dB Detail bei 1 Kanal statt 3 -- rund ein Drittel der Rechnung.
final class PXLumaDetail {

    static let shared = PXLumaDetail()

    private var model: MLModel?
    private var tried = false
    private let lock = NSLock()

    private var yIn: CVPixelBuffer?
    private var yOut: CVPixelBuffer?
    private var out420: CVPixelBuffer?
    private var outW = 0
    private var outH = 0

    private(set) var avgMs: Double = 0
    private(set) var ranCount: Int = 0
    private(set) var msg: String = ""

    func ensureLoaded() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if tried { return model != nil }
        tried = true
        guard let url = Bundle.main.url(forResource: "pxluma", withExtension: "mlmodelc") else {
            msg = "pxluma fehlt"
            return false
        }
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            model = try MLModel(contentsOf: url, configuration: cfg)
            msg = "geladen"
            return true
        } catch {
            msg = "Laden fehlgeschlagen"
            return false
        }
    }

    private func makeBuffer(_ w: Int, _ h: Int, _ fmt: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, attrs as CFDictionary, &pb)
        return pb
    }

    private func copyPlane(_ src: CVPixelBuffer, _ sPlane: Int, _ dst: CVPixelBuffer, _ dPlane: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let s = CVPixelBufferGetBaseAddressOfPlane(src, sPlane),
              let d = CVPixelBufferGetBaseAddressOfPlane(dst, dPlane) else { return }
        let sh = CVPixelBufferGetHeightOfPlane(src, sPlane)
        let sbpr = CVPixelBufferGetBytesPerRowOfPlane(src, sPlane)
        let dbpr = CVPixelBufferGetBytesPerRowOfPlane(dst, dPlane)
        let row = min(sbpr, dbpr)
        for yy in 0..<sh {
            memcpy(d.advanced(by: yy * dbpr), s.advanced(by: yy * sbpr), row)
        }
    }

    /// Gibt einen neuen 4:2:0-Puffer mit entrauschter/geschaerfter Helligkeit zurueck.
    func process(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        guard ensureLoaded(), let model = model else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w == 1920, h == 1080 else { return nil }

        if yIn == nil || outW != w || outH != h {
            yIn = makeBuffer(w, h, kCVPixelFormatType_OneComponent8)
            yOut = makeBuffer(w, h, kCVPixelFormatType_OneComponent8)
            out420 = makeBuffer(w, h, fmt)
            outW = w; outH = h
        }
        guard let src8 = yIn, let dst8 = yOut, let full = out420 else { return nil }

        let t0 = CACurrentMediaTime()
        copyPlane(pb, 0, src8, 0)
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
                  "input": MLFeatureValue(pixelBuffer: src8)
              ]),
              let res = try? model.prediction(from: provider),
              let out = res.featureValue(for: "output")?.imageBufferValue else {
            msg = "kein Ergebnis"
            return nil
        }
        // Helligkeit zurueckschreiben, Farbe unveraendert uebernehmen.
        copyPlane(out, 0, dst8, 0)
        copyPlane(dst8, 0, full, 0)
        copyPlane(pb, 1, full, 1)
        // Farbmetadaten (Matrix, Range) mitnehmen, sonst kippen die Farben.
        if let atts = CVBufferCopyAttachments(pb, .shouldPropagate) {
            CVBufferSetAttachments(full, atts, .shouldPropagate)
        }
        let ms = (CACurrentMediaTime() - t0) * 1000.0
        avgMs = avgMs == 0 ? ms : (avgMs * 0.9 + ms * 0.1)
        ranCount += 1
        msg = "ok"
        return full
    }
}
// MARK: - Temporale Akkumulation (Mehrbild-Schaerfung)
/// Nutzt, dass sich die Kamera zwischen zwei Bildern um Bruchteile eines
/// Pixels bewegt: dieselbe Kante liegt in jedem Bild auf einer anderen
/// Subpixel-Position. Mehrere ausgerichtete Bilder ergeben echte zusaetzliche
/// Abtastpunkte -- kein Raten, keine Halos.
///
/// Ohne Motion-Vektoren (die haben wir nicht) wird die Verschiebung global
/// geschaetzt: Projektionen der Helligkeit (Spalten-/Zeilensummen) auf 1/8
/// Aufloesung, dann Kreuzkorrelation. Kostet ~0,3 ms.
///
/// Gegen Ghosting: das Ergebnis wird auf den Wertebereich der 3x3-Nachbarschaft
/// des aktuellen Bildes geklemmt (Neighbourhood Clamping, Standard bei TAAU).
final class PXAccumulate {

    static let shared = PXAccumulate()

    private(set) var shiftX: Double = 0
    private(set) var shiftY: Double = 0
    private(set) var costMs: Double = 0
    private(set) var msg: String = ""

    private var prevCols: [Double] = []
    private var prevRows: [Double] = []

    /// Schaetzt die globale Verschiebung zum vorherigen Bild (in Quellpixeln).
    func estimate(_ pb: CVPixelBuffer) {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        // Build 2070: 10-Bit (P010) fuer HDR unterstuetzen - sonst bleibt die
        // Verschiebung 0 und die Akkumulation zieht Geisterbilder.
        let is10 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                   fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard is10 || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }
        let t0 = CACurrentMediaTime()
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        guard w > 64, h > 64 else { return }
        let step = 8
        let gw = w / step, gh = h / step
        var cols = [Double](repeating: 0, count: gw)
        var rows = [Double](repeating: 0, count: gh)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let p16 = base.assumingMemoryBound(to: UInt16.self)
        var y = 0
        while y < h {
            let row = y * bpr
            var x = 0
            while x < w {
                let v = is10 ? Double(p16[(row / 2) + x] >> 6) : Double(p[row + x])
                cols[x / step] += v
                rows[y / step] += v
                x += step
            }
            y += step
        }
        if prevCols.count == gw && prevRows.count == gh {
            shiftX = Double(bestShift(cols, prevCols)) * Double(step)
            shiftY = Double(bestShift(rows, prevRows)) * Double(step)
        }
        prevCols = cols; prevRows = rows
        costMs = (CACurrentMediaTime() - t0) * 1000.0
        msg = String(format: "dx %.0f dy %.0f", shiftX, shiftY)
    }

    /// Sucht die Verschiebung mit der kleinsten Summe absoluter Differenzen.
    private func bestShift(_ a: [Double], _ b: [Double]) -> Int {
        let maxS = 6
        var best = 0
        var bestCost = Double.greatestFiniteMagnitude
        for s in -maxS...maxS {
            var cost = 0.0, n = 0
            var i = max(0, -s)
            let end = min(a.count, b.count - s)
            while i < end {
                cost += abs(a[i] - b[i + s]); n += 1; i += 1
            }
            if n > 16 {
                cost /= Double(n)
                if cost < bestCost { bestCost = cost; best = s }
            }
        }
        return best
    }
}
SWIFT_SOURCE_EOF

# --- Icon -----------------------------------------------------------------
python3 - <<'ICON_EOF'
import base64
data = "iVBORw0KGgoAAAANSUhEUgAABAAAAAQACAIAAADwf7zUAAAopElEQVR42u3c669lZWHH8ed51lr73DlzYVBUFAUVpEEh2oAXpLRpUgbaprXv2tgKxJrYS6J/hImhMTWpWiQpfVGjYagmtKl9U2raCh2kDb3ERlBIQLHjXM6cfc7Z++y1nqcvZjBeABmka68zfj7xpSSTZ++z1u+7b3FheT0AAAA/G5IjAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAEAAAAIAAAAIC9r3YEnFFKcQh7RYwhhOgcALcPzvH24d6BAOAHnwp14xD2yPU75JxLzk4CGMKgrCpbYs/IuRNsCABCCKGUUtfN5Ve9ta4b14U98WB996knv/PUE3Xj8QLmOf27tl1b3//6N/9czq23JYd/A0mp/tb//Ofmxsmqrt0+BACcfQdAAOyNAGiamCpHAQwkA+q6yTkKgD0RAD4ChADgR5flGY5i+A9TCB4mYGjXJfbAA+UUCH4FCAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAAAgAAADi/1Y6An1IpxSH0edqllBCcOTC06xK9ijE6BAQA85FSSqkq9miPN9qmGaVUOQpgIDO0aUZdjiHYo32deYi55Nx1jgIBwHzW/+bGqc2Nk6lKEqCnAAglpWq8cTIln98D5r1EU5pOJ08/+VgpWQD0Nv9LzguLS/svfGUp2XkgAOj7peiY0ubGyaee+EbTjLz/23MDpJScOTDnu0CM08nOU08+Fq3/Ht9yadvZvv0XHjh0cSlFdyEACHN5E6BpRnXTGKP93neDrwEAw/kIkHPo88BjjFVtvyEAGMDXvwQAgJ+CwLeuCX4GFAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAM6qHQFnlGed0/8/hOLoAGAud+1z/S+cGwKAH34qNE1dj0rJL/5C0jSjlCpHBwB9ijE2zajLMYT44gOgSk2M0ekhADh7HSklP/PUkymlF/+CfgklpWq8cTIlHyQDgL7u2ilNp5Onn3yslHxOARBjmk4n0V2bEOLC8rpTIITQtW0I5VwuJWcbQAAAQOj38z9d18Zwbi/nl1CqqvYmAME7APzgR4Be0jUo+BoAAITePwL00srB6SEAcFEAAHdtgp8BBQAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAAAAgAAABAAAADAnlI7As5rMVQqd666bk/8M1NKMUYP17zknEspe+Oa4nkyP3vlSQICAOZ5ow5dm7fH3umaX37FuLJ25r498H/qznjD4zXPW9HCctM0OefBh0pXSolBA8xj/YeQUkypkgHwMtygF5bXnQLn5/pv27S+f/SO68t4HFIK7tl936xDyHn64FdCiiHVoeTBvqZYVdUNN9yQc5dz8fpu/+dfV+nhrz1y8sT3FpdWugG/ZVRKWV5dq+sm504D9H9BiSnuTnYm29tVXWsACN4BgOdWVXnr9PLh31q74335WAiVBOhXDnEpbN51z4mP3hZXVkNMw2yAqqp2J9tXXHHFJ+782Nmd4bHrediF8NWHHr71lltPnjq1uLQ81AaIoeQU06VvuqqqqpyzBuj5mRJjnM1m3/z6o+PNjbpuNAB4BwCe+02A0nVlMj748bvXbv+97tg01o1T6fkDE+lQvfnZe0585La4shrCQBsgpbQzPvmBOz5012f+bGtnWkpMybYLPX5PJK+vLjx49JHDNx8+NeAGiDG2s9nK2gWXXfnWsw0QYyhFCPRz/KWUVFVd22oAEADwwk/wFEIuW+MDd969dvv787E21N716lfb7okGqOt66/Tx2z/44bs+/cmtyayEmHwWqEeztl1fWXjo6CM3D78B2tnq6vobrry6qqvcZZ8ZC/1+CksDwMuiqptFp8D5/PmCmOKo2bn/3urQ6xbfc20ZtyH5TnDo89X1Mm4X33Ntdeh1O/ffG0dNiOnsNwTCsH6FZnFp9aF/+cennzn+m79+y6zt/N5Lr7eilLans8suveTGX7jpyJH7xuPN0WhhmNuuqqrJZHtrc2PfgYuqui5ZA/QaYCXnqq73HTi0tbkxmWxXVeVYQACABtAAGkAD9NYAhzSABgABABoADYAGQAOAAAANgAZAA6ABQACABtAAGgANgAYAAQAaQANoAA2gAdAAIABAA2gADaABNAAaAAQAaAANoAE0gAbQABoABABoAA2gATSABtAAgAAADaABNIAG0AAaAASAU0ADaAANoAE0gAbQACAAQAOgATSABtAAGgAEAGgANIAG0AAaQAOAAAANgAZAA2gADQACADQAGgANoAE0AAgA0ABoADQAGgAEAGgADaAB0ABoABAAoAE0gAZAA6ABQACABtAAGkADaAA0AAgA0AAaQANoAA2ABgABABpAA2gADaABNIAGAAEAGkADaAANoAE0AAgAQANoAA2gATSABgABABpAA2gADaABNIAGAAEAGgANoAE0gAbQACAAQAOgATSABtAAGgAEAGgANAAaQANoABAAoAHQAGgADaABQACABkADoAHQACAAQANoAA2ABkADgAAADaABNAAaAA0AAgA0gAbQABpAA6ABQACABtAAGkADaAA0AAIA0AAaQANoAA2gATQAAgDQABpAA2gADaABQAAAGkADaAANoAE0AAgA0AAaQANoAA2gATQACADQAGgADaABNIAGAAEAGgANoAE0gAbQACAAQAOgAdAAGkADgAAADYAGQAN4nmgAEACgAdAAaAA0AAgA0AAaQAOgAdAAIABAA2gADYAGQAMgAAANoAE0gAbQAGgABACgATSABtAAGgANgAAANIAG0AAaQANoAA2AAAA0gAbQABpAA2gAEACABtAAGkADaAANAAIANIAG0AAaQANoAA0AAgA0ABpAA2gADaABQACABkADaAANoAE0AAgA0ABoADSABtAAIABAA6AB0ACeJxoABABoADQAGgANgAAANIAG0ABoADQAAgDQABpAA6AB0AAIAEADaAANoAE0ABoAAQBoAA2gATSABkADIAAADaABNIAG0AAaQAMgAAANoAE0gAbQABoABACgATSABtAAGkADgAAADaABNIAG0AAaQAOAAAANgAbQABpAA2gAEACgAdAAtp0G0AAaAAQAaAA0ABpAA2gABIAAAA2ABkADoAEQAIAGQAOgAdAACABAA2gADYAGQAMgAAANoAE0ABoADYAAADSABtAAGkADoAEQAIAG0AAaQANoADQAAgDQABpAA2gADaABNAACANAAGkADaAANoAFAAAAaQANoAA2gATQACADQABpAA2gADaABNAAIANAAaAANoAE0gAYAAQAaAA1g22kADaABEACABkADoAE0gAZAAAAaAA2ABkADIAAADYAGQAOgARAAgAbQAGcbYIiDSQNoAA2gARAAwHnZAJcuvvsaDTDPBvibe+NoIYQ90AC7szaEaNv13wDv/YWb7jty3/b2Vl2P9kADVFUpxfNkPg1wemM62UkaAAEAvEADbN//hfpVb15459Vlsw2VBui9AW64ttr32u2//XxcXA6DHHbfb4Bnjp36jV87PN1tk1bsvQEuv/SS99540+c+91ftbFZV9XAbYGd7a3Nj/6FXxpQ0wDwaoNp/4UWnT53YnU40AAIAeJ4GSCmkavLAlxev++Xmja8uYw0wjwZ497Xdd09P//Uf4tJqyHmYDbCwuPLgPz9w0cWvfff1b9+ZzjRA3w0w2b389Zdc/OpL7rv383WzEAf5vZEQQlXVk52tdjbbf/DQMIP2fG+AUtXNytr6qePHctf5O0UAAM+ZACVWTdmdbN9/7+J1v6gB5nLTLpNu+ZZfyc+cmB59YLANEEJoFha/dN+Ri1/z2nddpwHm8OL6znR23Tuuufg1r/vikXvrUTPUBihVVW+d3mhnu/sOHioaoPcGyDmPFhfX1vedOqEBEADACzRAMyrbm9v3H9EAc7ljhxDDLC//6uH8nYE3QKxHoy8euVcDhPm8XZR2prN3Xff2i1/z2mE3QKiqanz6ZDubaYB5NcDi4vLqBRoAAQC8cAOMFjTAPBsg740GiDHVo0YDaIAX81kgDTDXBugWlzQAAgDQABrg5XiiaAANoAE0AAIA0ABoAM8TDaABNAACANAAaAA0gAbQAAgAQAOgAdAAaAAEAKAB0ABoADQAAgDQABpAA6AB0AAIAEADaAANgAZAAyAAAA2gATSABtAAaAAEAKABNIAG0AAaAA2AAAA0gAbQABpAA2gAf6cIAEADaAANoAE0gAZAAAgAQANoAA2gATSABkAAABpAA2gADaABNIAGQAAAGgANoAE0gAbQAAgAQAOgAdAAGkADIAAADYAGQANoAA2AAAA0ABoADYAGQAAAGgANgAZAAyAAAA2gATQAGgANgAAANIAG0ABoADQAAgDQABpAA2gADYAGQAAAGkADaAANoAHQAAgAQANoAA2gATSABvB3KgAANIAG0AAaQANoAAQAoAE0gAbQABpAA2gABACgAdwzNIAG0AAaQAMgAAANgAbQABpAA2gABACgAdAAaAANoAEQAIAGQAOgATSABkAAABoADYAGQAMgAAANgAZAA6ABEACABtAAGgANgAZAAAAaQANoADQAGgABAGgADaABNIAGQAMIAAANoAE0gAbQAK4oGkAAAGgADaABNIAG0AAIAAANoAE0gAbQABoAAQBoAA2gATSABtAAGgABAGgANIAG0AAaQAMgAAANgAbQABpAA2gABACgAdAAaAANoAEQAIAGQAOgATSABkAAABoADYAGQAMgAAANgAZAA6ABEACABtAAGgANgAYQAAAaQANoADQAGkAAAGgADaABNIAGQAMIAAANoAE0gAbQABpAAwgAAA2gATSABtAAGgABAKABNIAG0AAaQAMgAAANoAE0gAbQABpAAyAAAA2ABtAAGkADaAAEAKAB0AAaQANoAA2AAAA0ABoADaABNAACANAAaAA0gAbQAAgAQAOgAdAAaAABAKAB0ABoADSAAADQABpAA6AB0AACAEADaAANoAE0ABpAAABoAA2gATSABkADCAAADaABNIAG0AAaQAMIAAANoAE0gAbQABoAAQCgATSABtAAGkADIAAADaABNIAG0AAaQAMgAAANgAbQABpAA2gABACgAdAAGkADaAANgAAANAAaAA2gATQAAgDQAGgANIAG0AACAEADoAHQAGgAAQCgAdyxNQAaAA0gAAA0gAbQAGgANIAAANAAGkADaAANgAYQAAAaQANoAA2gAdAAAgBAA2gADaABNIAG0AACAEADaAANoAE0gAZAAABoAA2gATSABtAACABAA2gADaABNIAG0AAIAEADoAE0gAbQABoAAQBoADSABtAAGkADCAAADYAGQANoAA0gAAA0ABoADaABNIAAABh6A1z/S82bX1W2ckjRwcylASZHH0gLy2GIs+lHG2A662L0PJlXA3whVlVK1UAH07MNsP/gRcOslJ+JBljfd/L4sa7rogYQAADP2wA74+37j4ze8vbmskvDrATbrs8GKDHM8vIth8vmdHr0n2IzGnIDfOmv71vbd+Cd1/1822UNMJcGuPSyN/39l/+uy2Ww519V9fj0qd3dyQX7Dnrg5tIAC4tLa+v7xxsnu7b1d/pT/d05AuC8lXNcWOqOf6f91rdCHYM37vtvgFmOS2F05dVDPvxScl2PSp49+uh/RK/szuchCCGEt73tbYuLi2WInxb7oWf1ztY45xyMz7k8VXJeXFqumyaUIgAEAMCP36dTCKVsbhz8k79c++DvltM5VJVT6VXbplc0m5+553t/9NtxtDDYBqjrerxx7I7f/4O/uPvTu51V0bdZ266vLjx49JGbbrzxxImTVV0P80P2Mca2na2uXfDGq66p6loq9l6JJVVV13Xf+K9/H29upKryZQwBAPDj6z+XrfGBO+9eu+138v/6EvA81v+hevOue0589La0vBZiGmYA1HW9dfr47R/88J9/6k+3J20pQQD0vf5XFh46+sjhmw9vnD69sLScB/kOwLPrf/0NV1ydqip3ncduDuu/bb/59Ue3xht13Vj/AgDg+df/7e/Px9pQ105lDuv/s/ec+MhtcWV1+Ov/rk9/cmsyK8H6n8/6v/nmw6dOnVpcWh7msP7B9V/Vde58U3xu63+8af0LAADrf/jrP6RQ8vDXfwjRqpvv+u+sf6x/AQBg/Vv/1r/1b/1b/9a/AACw/q1/69/6t/6tfwQAYP1b/9a/9W/9W//WPwIAsP6x/q1/69/6t/4RAID1j/Vv/Vv/1r/1LwAArH+sf6x/69/6FwAA1j/WP9Y/1r8AALD+rX/rH+sf618AAFj/1r/1j/WP9S8AAKx/69/6t/6tf6x/AQBg/Vv/1r/1b/1b/9a/AACw/q1/69/6t/6tfwQAYP1b/9a/9W/9W//WPwIAsP6x/q1/69/6t/4RAID1j/Vv1Vn/1r/1jwAArH+sf6x/69/6FwAA1j/WP9Y/1r8AALD+rX/rH+sf618AAFj/1r/1j/WP9S8AAKx/69/6t/6tf6x/AQBg/Vv/1r/1b/1b/9a/AACw/q1/69/6t/6tfwQAYP1b/9a/9W/9W//WPwIAsP6x/q1/69/6t/4RAID1j/Xv0bP+rX/rHwEAWP9Y/1j/1r/1jwAArH+sf6x/rH8B4AgA69/6t/6x/rH+BQCA9W/9W/9Y/1j/AgDA+rf+rX/r3/rH+hcAANa/9W/9W//Wv/Vv/QsAAOvf+rf+rX/r3/pHAADWv/Vv/Vv/1r/1b/0jAADrH+vf+rf+rX/rHwEAWP9Y/1j/1r/1jwAArH+sf6x/69/6RwAA1j/WP9Y/1j8CALD+rX/rH+sf6x8BAFj/1r/1b/1b/1j/AgDA+rf+rX/r3/rH+hcAANa/9W/9W//Wv/Vv/QsAAOvf+rf+rX/r3/pHAADWv/Vv/Vv/1r/1b/0jAADrH+vf+rf+rX/rHwEAWP9Y/1j/1r/1jwAArH+sf6x/69/6RwAA1j/WP9Y/1j8CALD+rX/rH+sf6x8BAFj/1r/1b/1b/1j/CADA+rf+rX/r3/rH+hcAANa/9W/9W//Wv/Vv/QsAAOvf+rf+rX/r3/pHAADWv/Vv/Vv/1r/1b/0jAADrH+vf+rf+rX/rHwEAWP9Y/1j/1r/1jwAArH+sf6x/69/6RwAA1j/WP9Y/1j8CALD+rX/rH+sf6x8BAFj/1r/1b/1b/1j/CADA+rf+rX/r3/rH+kcAANa/9W/9W//Wv/XvWAQAgPVv/Vv/1r/1b/0jAADr3/q3/q1/69/6t/4RAID1j/Vv/Vv/1r/1jwAArH+sf6x/69/6RwAA1j/WP9a/54n1jwAArH+sf6x/rH8EAGD9W//WP9Y/1j8CALD+rX/r3/q3/rH+EQCA9W/9W//Wv/WP9Y8AAKx/69/6t/6tf+sfBABg/Vv/1r/1b/1b/wgAwPq3/q1/69/6t/6tfwQAYP1j/Vv/1r/1b/0jAADrH+sf69/6t/4RAID1j/WP9e/hs/4RAID1j/WP9Y/1jwAArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/rH+EQCA9W/9W//Wv/Vv/YMAAKx/69/6t/6tf+sfBABY/9a/9W/9W//Wv/UPAgCsf6x/69/6t/6tfwQAYP1j/WP9W//WPwIAsP6x/rH+sf4RAID1j/WP9Y/1jwAArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CADA+rf+rX/r3/q3/kEAgPWP9W/9W//Wv/UPAgCsf6x/69/6t/6tfxAAYP1j/WP9W//WPwIAsP6x/rH+sf4RAID1j/WP9Y/1jwAArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CADA+rf+rX/r3/q3/kEAgPWP9W/9W//Wv/UPAgCsf6x/69/6t/6tfxAAYP1j/WP9W//WPwgAsP6x/rH+sf4RAID1j/WP9Y/1jwAArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CADA+rf+rX/r3/q3/kEAgPWP9W/9W//Wv/UPAgCsf6x/69/6t/6tfxAAYP1j/WP9W//WPwgAsP6x/rH+sf5BAID1j/WP9Y/1jwAArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CACw/q1/69/6t/6tf+sfBABY/1j/1r/1b/1b/yAAwPrH+rf+rX/r3/oHAQDWP9Y/1r/1b/2DAADrH+sf6x/rHwQAWP/Wv/WP9Y/1DwIArH/r3/rH+sf6RwAA1r/1b/1b/9Y/1j8CALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CACw/q1/69/6t/6tf+sfBABY/1j/1r/1b/1b/yAAwPrH+rf+rX/r3/oHAQDWP9Y/1r/1b/2DAADrH+sf6x/rHwQAWP/Wv/WP9Y/1DwIArH/r3/rH+sf6BwEA1r/1b/1b/9Y/1j8IALD+rX/r3/q3/q1/6x8BAFj/1r/1b/1b/9Y/CACw/q1/69/6t/6tf+sfBABY/1j/1r/1b/1b/yAAwPrH+rfqrH/r3/oHAQDWP9Y/1r/1b/2DAADrH+sf6x/rHwQAWP/Wv/WP9Y/1DwIArH/r3/rH+sf6BwEA1r/1b/1b/9Y/1j8IALD+rX/r3/q3/q1/6x8EAFj/1r/1b/1b/9Y/CACw/q1/69/6t/6tf+sfBABY/1j/1r/1b/1b/yAAwPrH+vfoWf/Wv/UPAgCsf6x/rH/r3/oHAQDWP9Y/1j/WPwgAsP6tf+sf6x/rHwQAWP/Wv/WP9Y/1DwIArH/r3/q3/q1/rH8QAGD9W//Wv/Vv/Vv/1j8IALD+rX/r3/q3/q1/QABg/Vv/1r/1b/1b/9Y/CACw/rH+rX/r3/q3/kEAgPWP9Y/1b/1b/yAAwPrH+sf6t/6tfxAAYP1j/WP9Y/2DAADr3/rfS+u/WP/W/wus/9Uz67+y/q1/2KOMIc7j9R9L15bJ+ODH7177wPu7705j3YScHUx/ct4T6z+ltHX6+Afu+NBnPvXJze1pKTGlkA2LvnRdXl9dePDoI4eHv/5ns5W1C95w5dVVVeUuxxhDKUEC9HL81j+8nH9RC8vrToHzcv2fuTEf+Phn1+54Xz4WQhXcp/td/yEuhc277jnx0aGv/93J9of/8I8/cefHQgjF06RfZw78qw89fOstt54c8PoPIZbcrV6w7+z6zzl6pvT7TIkxzmYz6x8EALxgALRtWt8/esf1ZTwOKdl1ve+6EHKePviVkGJI9TDX/5kPFVRVdcMNN+Tc5Vx8oqP/86+r9PDXHjl54nuLSytDXf9n/6nLq2t13eTcWf9zCMUUdyc7k+3tqq6tfxAA8PwN0LV5MvZdl7k9AiHGlbUz02ng/9Tp9qbHa47qheWmafLgP6GXc1dKsf7n1QApxZQq6x8EAPykCVpZ/2G+n+/eE//MlJLX/uc6rPNeWXWeJ/N9E8YhQPAlYPjJrxntkQHK3AeoQ8AGBYKfAQUAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAABAAAAAAAIAAAAQAAAAwN5QOwLOiDG+hP+qlOLoAMBdGwHA3tO17TlfR0JIKcbofSQA6E8ppeu6+FLu2umllQMCgHBevpCwtm9/jDGUc7iOxBh3p5PpZMfVBAB6W/913SytrIZzfTk/xp2tcdvO3LURAIRSSlXVr3/TVXU9evFvDpZS6lHz7Scef/rJx+um8a4iAIT//xfsctctr6xe/pZrcm5DePFTvqRUP/bf/7Zx8niqa3dtAQAhhJBzl3N7TgGQ2+gKAgCh91fuctfmcm4BEIrvACAA+LGXFc7lOnL2hQinBgBzeS8glHO8cbtrE/wMKAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAAAeAIAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAADoU+0I+CnFGGOMzqFPpRSHAAznLuAQer/nOnMEAPNcorlt2xijSdrfmYeQUozR23fAIF6P6LrOGu0zANq2zblzFAgA5nbdX1hcWt9/sKrrIAD6Wv8xxt3pZDrZ8aobMPe7QF03SyurbgF9FkDuuuXVNa+7IQCYz4sQuev2X/iKAxddHFyF+rzdjppvP/H4008+XjeNGwAw37vA8srq5W+5JufWh1L6fTGolJydOQKAue3R0rYuQX0eeG594AoY0kWpa3MRAH2/F+wYEACE+b4K5AwcOPAzfVEqvpba54E7AoKfAQUAAAQAAAAgAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAB4brUj4Fnl2f8x7IepeIyAQV2W3DvcPhAA7E0pVSnVxdVh6PfZkuo6xugogCGIMaaqDjmE4Lo09BtISm4fPPuXu7C87hSIMS6vrsUYvYgz/LdpYoy708l0suM6Dsz9JYm6bpZWVr20vFdu9jtb47aduX0gADgrd51D2CsNkFKM0Rd4gEE0QM7ZnNw7t49k/RN8BIjvq2pPhr10x3UIQBjGG8i124fbBwIAFwUA3D6A4GdAAQAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAIAAAAAABAAAACAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAIAAAAAABAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAEAAAAAAAgAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAACAAAAAAAQAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAAIAAAAAABAAAACAAAABAAAACAAAAAAAQAAAAgAAAAAAEAAAAIAAAAQAAAAAACAAAAEAAAAIAAAAAABAAAAAgAAABAAAAAAAIAAAAQAAAAgAAAAAAEAAAA0Lf/Ayehbpa0f6QCAAAAAElFTkSuQmCC"
open("ios/Pylux/Assets.xcassets/AppIcon.appiconset/AppIcon.png", "wb").write(base64.b64decode(data))
open("ios/Pylux/Assets.xcassets/PyluxLogo.imageset/pylux-logo.png", "wb").write(base64.b64decode(data))
print("icon bytes", len(base64.b64decode(data)))
ICON_EOF

# --- Bundle-ID / Name / Entitlements --------------------------------------
sed -i '' 's/PRODUCT_BUNDLE_IDENTIFIER = com\.pylux\.stream;/PRODUCT_BUNDLE_IDENTIFIER = com.pulse.stream;/g' \
  ios/Pylux.xcodeproj/project.pbxproj
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Pulse" ios/Pylux/Info.plist \
  || /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Pulse" ios/Pylux/Info.plist
cat > ios/Pylux/Pylux.entitlements <<'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
</dict>
</plist>
PLIST_EOF

# --- Schärfe-Slider in die Video-Einstellungen ----------------------------
cat > /tmp/SharpnessRow.swift <<'ROW_EOF'
struct SharpnessRow: View {
    var onMaxQuality: () -> Void = {}
    var onStableLink: () -> Void = {}

    @AppStorage("pxSharpLevel") private var level: Double = 0.8
    @AppStorage("pxSharpClarity") private var clarity: Double = 0.0
    @AppStorage("pxSharpDetail") private var detail: Double = 0.60
    @AppStorage("pxSharpDenoise") private var denoise: Double = 0.10
    @AppStorage("pxSharpVibrance") private var vibrance: Double = 0.0
    @AppStorage("pxSharpSaturation") private var saturation: Double = 0.5
    @AppStorage("pxSharpContrast") private var contrast: Double = 0.5
    @AppStorage("pxSharpTemp") private var temp: Double = 0.5
    @AppStorage("pxSharpGamma") private var gamma: Double = 1.0
    @AppStorage("pxSharpBlack") private var black: Double = 0.0
    @AppStorage("pxSharpRange") private var rangeMode: Int = 0
    @AppStorage("pxSharpDiag") private var diag: String = "â€”"
    @AppStorage("pxSharpShowDiag") private var showDiag: Bool = false
    @AppStorage("pxSharpHdrPeak") private var hdrPeak: Double = 1600
    @AppStorage("pxSharpPacing") private var pacing: Bool = true
    @AppStorage("pxSharpPaceHz") private var paceHz: Int = 60
    @AppStorage("pxSharpBypass") private var bypass: Bool = false
    @AppStorage("pxSharpMaster") private var master: Double = 1.0
    @AppStorage("pxSharpAutoEngine") private var autoEngine: Bool = true
    @AppStorage("pxSharpWBNote") private var wbNote: String = ""
    @AppStorage("pxSharpHlBalance") private var hlBalance: Bool = true
    @AppStorage("pxSharpPixelPerfect") private var pixelPerfect: Bool = false
    @AppStorage("pxSharpPanel2x") private var panel2x: Bool = false
    @AppStorage("pxSharpPerfAuto") private var perfAuto: Bool = false
    @AppStorage("pxSharpTexDepth") private var texDepth: Double = 0.0
    @AppStorage("pxSharpUpscale") private var upscaleKernel: Bool = false
    @AppStorage("pxSharpUpScale") private var upscaleAmount: Double = 0.60
    @AppStorage("pxSharpLocalTone") private var localTone: Double = 0.0
    @AppStorage("pxSharpHueSat") private var hueSat: Double = 0.0
    @AppStorage("pxSharpCastFix") private var castFix: Double = 0.0
    // Build 2072: Diese vier Regler standen bisher NICHT im Preset-Code.
    // Dadurch blieben Split-Toning (0,35), HiSat, Vignette (0,07) und die
    // S-Kurve aus den einmaligen Defaults in jedem Modus aktiv -- auch in
    // "Natuerlich / kalibriert". Jetzt kann applyMode sie wirklich setzen.
    @AppStorage("pxSharpSplit") private var split: Double = 0.0
    @AppStorage("pxSharpHiSat") private var hiSat: Double = 0.0
    @AppStorage("pxSharpCEvig") private var ceVig: Double = 0.0
    @AppStorage("pxSharpCinema") private var cinema: Bool = false
    @AppStorage("pxSharpMetalFX") private var metalFX: Bool = true
    @AppStorage("pxSharpWB_R") private var wbR: Double = 1.0
    @AppStorage("pxSharpWB_G") private var wbG: Double = 1.0
    @AppStorage("pxSharpWB_B") private var wbB: Double = 1.0
    @AppStorage("pxSharpTunedV1") private var tunedV1: Bool = false
    @AppStorage("pxSharpTunedV2") private var tunedV2: Bool = false
    @AppStorage("pxSharpHdrOff") private var hdrOff: Bool = false
    @AppStorage("pxSharpDeblock") private var deblock: Double = 0.14
    @AppStorage("pxSharpGammaR") private var gammaR: Double = 1.0
    @AppStorage("pxSharpGammaG") private var gammaG: Double = 1.0
    @AppStorage("pxSharpGammaB") private var gammaB: Double = 1.0
    @AppStorage("pxSharpMode") private var mode: Int = 11
    @AppStorage("pxSharpClearImage") private var clearImage: Double = 0.25
    @AppStorage("pxSharpToneMap") private var toneMap: Int = 0
    @AppStorage("pxSharpWBPreset") private var wbPreset: Int = 3
    @AppStorage("pxSharpLocalDim") private var localDim: Double = 0.0
    @AppStorage("pxSharpDeband") private var deband: Double = 0.30
    @AppStorage("pxSharpBrightness") private var brightness: Double = 0.37
    @AppStorage("pxSharpLumaSharpen") private var lumaSharpen: Bool = true
    @AppStorage("pxSharpGamut") private var gamut: Int = 0
    @AppStorage("pxSharpColorEngine") private var colorEngine: Bool = true
    @AppStorage("pxSharpAuto") private var auto: Bool = false
    @AppStorage("pxSharpAutoStrength") private var autoStrength: Double = 0.65
    @AppStorage("pxSharpShadow") private var shadow: Double = 0.12
    @AppStorage("pxSharpTvBrightness") private var tvBrightness: Bool = false
    @AppStorage("pxSharpChroma") private var chroma: Double = 0.0
    @AppStorage("pxSharpCoring") private var coring: Double = 0.0
    @AppStorage("pxSharpHalo") private var halo: Double = 0.12
    @AppStorage("pxSharpAiUpscale") private var aiUpscale: Bool = false
    @AppStorage("pxSharpDeconv") private var deconv: Double = 0.0
    @AppStorage("pxSharpScaler") private var scaler: Int = 0
    @AppStorage("pxSharpEasu") private var easuAmt: Double = 0.6
    @AppStorage("pxAudio3D") private var audio3D: Double = 0.20
    @AppStorage("pxAudioSpace") private var audioSpace: Double = 0.70
    @AppStorage("pxAudioBass") private var audioBass: Double = 0.50
    @AppStorage("pxAudioEQ90") private var audioEQ90: Double = 8.0
    @AppStorage("pxAudioPunch") private var audioPunch: Double = 0.35
    @AppStorage("pxAudioGain") private var audioGain: Double = 1.0
    @AppStorage("pxAudioEQ0") private var eq0: Double = 7.5
    @AppStorage("pxAudioEQ1") private var eq1: Double = 5.5
    @AppStorage("pxAudioEQ2") private var eq2: Double = -1.0
    @AppStorage("pxAudioEQ3") private var eq3: Double = 4.0
    @AppStorage("pxAudioEQ4") private var eq4: Double = 9.5
    @AppStorage("pxAudioPreset") private var audioPreset: Int = 0
    @AppStorage("pxSharpStreamMbps") private var streamMbps: String = "â€”"
    @AppStorage("pxSharpFPS") private var liveFPS: String = "â€”"
    @AppStorage("pxRenderMs") private var liveRender: String = "â€”"
    @AppStorage("pxPerfLevel") private var perfLevel: String = "0"
    @AppStorage("pxSharpDiag") private var liveDiag: String = "â€”"

    // MARK: - Bildmodi

    /// Die Presets sind aus Messreihen abgeleitet (eingefrorenes Bild, 2732x2048).
    /// Jeder Regler wurde in Stufen gemessen: KantenschÃ¤rfe, Rauschen, Clipping,
    /// zugelaufene SchwÃ¤rzen, Farbton. Die Werte sind das Optimum aus SchÃ¤rfe
    /// pro Artefakt â€” nicht "Regler auf Anschlag".
    private func applyMode(_ m: Int) {
        colorEngine = true
        lumaSharpen = true
        gamut = 0
        // Neutrale Grundlage. Jeder Modus Ã¼berschreibt nur, was er wirklich braucht.
        // Vorher standen hier auto = true, shadow = 0.35, tvBrightness = true,
        // deconv = 0.95, chroma = 0.50 und halo = 0.45 â€” das war die Ursache fÃ¼r
        // die kÃ¼nstliche Optik: Schatten angehoben, SDR abgedunkelt, Details
        // rekonstruiert, Farbe aufgedreht und Halos zugelassen.
        auto = false
        autoStrength = 0.65
        shadow = 0.0
        tvBrightness = false
        chroma = 0.0
        coring = 0.02
        deconv = 0.0
        localTone = 0.0
        texDepth = 0.0
        hueSat = 0.0
        castFix = 0.0
        scaler = 0
        easuAmt = 0.60
        halo = 0.10
        vibrance = 0.0
        // Build 2072: echte Neutralstellung fuer ALLE Modi. Split-Toning,
        // HiSat, Vignette, S-Kurve und der Cinema-Pass waren vorher nur
        // "zufaellig" aus, weil sie niemand zuruecksetzte.
        split = 0.0
        hiSat = 0.0
        ceVig = 0.0
        toneMap = 0
        cinema = false
        wbR = 1.00; wbG = 1.00; wbB = 1.00
        gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        switch m {
        case 0: // Kino / Filmmaker (D65, BT.1886) - Referenz, kaum Eingriff
            level = 0.35; detail = 0.15; clarity = 0.08
            deblock = 0.30; denoise = 0.20; vibrance = 0.12
            saturation = 0.52; contrast = 0.48; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 600
            clearImage = 0.00; localDim = 0.15; toneMap = 0; deband = 0.35
            brightness = 0.48; shadow = 0.20
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 1: // Sony BRAVIA 7 II (XR Clear Image, Contrast Booster)
            level = 0.95; detail = 0.85; clarity = 0.26
            deblock = 0.35; denoise = 0.20; vibrance = 0.30
            saturation = 0.58; contrast = 0.50; temp = 0.475
            gamma = 1.00; black = 0.0; hdrPeak = 800
            clearImage = 0.85; toneMap = 1; localDim = 0.30; deband = 0.30
            brightness = 0.45; shadow = 0.35; chroma = 0.55
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 2: // Sony Vivid / Live Colour
            gamut = 1
            level = 1.00; detail = 0.90; clarity = 0.30
            deblock = 0.28; denoise = 0.10; vibrance = 0.62
            saturation = 0.66; contrast = 0.54; temp = 0.545
            gamma = 1.00; black = 0.0; hdrPeak = 900
            clearImage = 0.88; toneMap = 2; localDim = 0.40; deband = 0.30
            brightness = 0.50; shadow = 0.40; chroma = 0.65
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 3: // LG QNED93 (Precision Dimming, QNED Color Pro)
            gamut = 0
            level = 0.28; detail = 0.10; clarity = 0.0
            deblock = 0.14; denoise = 0.06; vibrance = 0.0
            saturation = 0.50; contrast = 0.50; temp = 0.500
            gamma = 1.00; black = 0.0; hdrPeak = 850
            clearImage = 0.0; toneMap = 0; localDim = 0.0; deband = 0.10
            brightness = 0.50; shadow = 0.0; chroma = 0.0; coring = 0.02
            deconv = 0.0
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 9: // NatÃ¼rlich / kalibriert â€” Standardmodus
            gamut = 0
            level = 1.0; detail = 0.55; clarity = 0.0
            deblock = 0.14; denoise = 0.06; vibrance = 0.0
            saturation = 0.50; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 600
            clearImage = 0.20; toneMap = 0; localDim = 0.0; deband = 0.30
            // Build 2072: "Natuerlich" heisst wirklich neutral -- keine
            // Schattenanhebung, keine Chroma-Rekonstruktion, kein
            // Textur-Zusatz, keine Halos, kein Split-Toning, keine Vignette.
            brightness = 0.50; shadow = 0.0; chroma = 0.0; coring = 0.03
            deconv = 0.0; scaler = 0; easuAmt = 0.6; halo = 0.06; texDepth = 0.0
            split = 0.0; hiSat = 0.0; ceVig = 0.0; cinema = false
            // Keine Szenen-Automatik in "Natuerlich": sie hat Nachtszenen um
            // bis zu +22 % aufgehellt und den Schwarzpunkt um 4,5 % geliftet --
            // genau das machte Nachtbilder grau statt dunkel.
            autoEngine = false
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 11: // OLED Referenz (W-OLED, BT.709, D65)
            gamut = 0
            level = 1.0; detail = 0.90; clarity = 0.35
            deblock = 0.14; denoise = 0.06; vibrance = 0.0
            saturation = 0.50; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 1000
            clearImage = 0.25; toneMap = 0; localDim = 0.0; deband = 0.30
            brightness = 0.50; shadow = 0.10; chroma = 0.55; coring = 0.20
            deconv = 0.35; scaler = 0; easuAmt = 0.6; halo = 0.18; texDepth = 0.50
        case 12: // QD-OLED (RGB-Tandem, DCI-P3, 2500 Nits)
            gamut = 1
            level = 1.0; detail = 0.95; clarity = 0.40
            deblock = 0.14; denoise = 0.06; vibrance = 0.0
            saturation = 0.50; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 2500
            clearImage = 0.30; toneMap = 0; localDim = 0.0; deband = 0.30
            brightness = 0.50; shadow = 0.14; chroma = 0.60; coring = 0.18
            deconv = 0.40; scaler = 0; easuAmt = 0.6; halo = 0.20; texDepth = 0.55
        case 10: // TV-Max: alles, was messbar gewinnt â€” ohne erfundene Details
            gamut = 1
            level = 1.0; detail = 0.55; clarity = 0.0
            deblock = 0.14; denoise = 0.06; vibrance = 0.04
            saturation = 0.52; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 900
            clearImage = 0.20; toneMap = 0; localDim = 0.0; deband = 0.30
            brightness = 0.50; shadow = 0.14; chroma = 0.30; coring = 0.03
            deconv = 0.0; scaler = 0; easuAmt = 0.6; halo = 0.12; texDepth = 0.20
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 8: // Referenz: reiner Durchlauf, keine Nachbearbeitung
            gamut = 0
            level = 0.0; detail = 0.0; clarity = 0.0
            deblock = 0.0; denoise = 0.0; vibrance = 0.0
            saturation = 0.50; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 600
            clearImage = 0.0; toneMap = 0; localDim = 0.0; deband = 0.0
            brightness = 0.50; shadow = 0.0; chroma = 0.0; coring = 0.0
            deconv = 0.0
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 4: // LG Vivid (Dynamic QNED Color Pro)
            gamut = 1
            level = 1.00; detail = 0.92; clarity = 0.30
            deblock = 0.26; denoise = 0.08; vibrance = 0.65
            saturation = 0.66; contrast = 0.54; temp = 0.555
            gamma = 1.00; black = 0.0; hdrPeak = 950
            clearImage = 0.88; toneMap = 2; localDim = 0.45; deband = 0.30
            brightness = 0.50; shadow = 0.45; chroma = 0.65
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 6: // Game (scharf, Schatten lesbar, wenig Filter)
            gamut = 0
            level = 1.00; detail = 0.88; clarity = 0.26
            deblock = 0.25; denoise = 0.08; vibrance = 0.30
            saturation = 0.58; contrast = 0.50; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 600
            clearImage = 0.82; toneMap = 0; localDim = 0.15; deband = 0.15
            brightness = 0.47; shadow = 0.50; chroma = 0.62; coring = 0.60
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 7: // Realistisch / kalibriert (BT.709, D65, +4 % SÃ¤ttigung)
            gamut = 0
            level = 0.80; detail = 0.70; clarity = 0.22
            deblock = 0.35; denoise = 0.18; vibrance = 0.15
            saturation = 0.52; contrast = 0.48; temp = 0.500
            gamma = 1.00; black = 0.0; hdrPeak = 700
            clearImage = 0.75; toneMap = 1; localDim = 0.10; deband = 0.25
            brightness = 0.45; shadow = 0.25; chroma = 0.45
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        default: // Ultra (max. Detail)
            level = 1.00; detail = 0.90; clarity = 0.30
            deblock = 0.30; denoise = 0.12; vibrance = 0.25
            saturation = 0.56; contrast = 0.48; temp = 0.50
            gamma = 1.00; black = 0.0; hdrPeak = 600
            clearImage = 0.90; toneMap = 0; localDim = 0.25; deband = 0.18
            brightness = 0.45; shadow = 0.35; chroma = 0.60; coring = 0.60
            wbR = 1.00; wbG = 1.00; wbB = 1.00
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        }
        wbPreset = 3
        pacing = true
    }

    private var modeTitle: String {
        switch mode {
        case 0: return "Kino / Filmmaker"
        case 1: return "Sony BRAVIA 7 II"
        case 2: return "Sony Vivid"
        case 3: return "LG QNED93"
        case 8: return "Referenz (unverfÃ¤lscht)"
        case 4: return "LG Vivid"
        case 6: return "Game"
        case 7: return "Realistisch"
        case 9: return "NatÃ¼rlich / kalibriert"
        case 10: return "TV-Max"
        case 11: return "OLED Referenz"
        case 12: return "QD-OLED"
        default: return "Ultra"
        }
    }

    /// Was der gewÃ¤hlte Modus tut und wann man ihn nimmt. Das ist die einzige
    /// ErklÃ¤rung, die man im Alltag braucht.
    private var modeInfo: String {
        switch mode {
        case 0:
            return "Referenz: D65-WeiÃŸpunkt, kein Tone-Mapping, kleinste SchÃ¤rfewerte. So sieht der Regisseur den Film. Nimm ihn fÃ¼r Filme und Serien im dunklen Raum."
        case 1:
            return "Sony-typisch: moderate SchÃ¤rfung, XR-Clear-Image-Kurve, krÃ¤ftige Mitten. Nimm ihn fÃ¼r Spiele und Streaming bei Tageslicht."
        case 2:
            return "Sony Live Colour: mehr SÃ¤ttigung, nativer Farbraum, knackigere Kurve. Nimm ihn, wenn du es bunt magst â€” Farben bleiben trotzdem im Farbton."
        case 3:
            return "Der QNED93: Precision-Dimming-Kurve, QNED-Farbprofil, Clear Image. Nimm ihn als Standard fÃ¼r alles â€” das ist der Fernseher, den du nachbaust."
        case 4:
            return "LG Vivid: maximale SchÃ¤rfe, nativer Farbraum, stÃ¤rkstes Dimming. Nimm ihn fÃ¼r Sport und helle RÃ¤ume."
        case 6:
            return "Minimal: kaum SchÃ¤rfung, kein Tone-Mapping, kleinste Latenz. Nimm ihn fÃ¼r Shooter und Online-Spiele."
        case 7:
            return "Kalibriert: BT.709 (kein Nativ-Farbraum), D65, nur +4 % SÃ¤ttigung, weiches Dimming. So sieht ein abgeglichener Fernseher im Cinema-Modus aus â€” wenn dir alles andere zu bunt ist, nimm den."
        case 9:
            return "Der Referenzpfad: BT.709, D65, SÃ¤ttigung und Kontrast neutral, keine Schattenanhebung, kein Tone-Mapping, keine Detail-Rekonstruktion. Eine Luma-SchÃ¤rfung (CAS 0,65), halo-begrenzt, dazu Debanding 0,30 gegen die niedrige Bitrate. Gemessen: +5 % SchÃ¤rfe, âˆ’13 % Banding gegenÃ¼ber der reinen Quelle, ohne erfundene Details (Energie Ã¼ber der Quell-Nyquistfrequenz: 0,04 %)."
        case 10:
            return "Alles, was messbar gewinnt: P3-Farbumfang (+13 % SÃ¤ttigung, kein Clipping), Schattendurchzeichnung 0,14 (greift nur unter 34 % Bildhelligkeit), Debanding 0,30, CAS 0,65. Das ist der Modus, der einem Fernseher im Standard-/Vivid-Modus am nÃ¤chsten kommt â€” mehr Punch, aber keine erfundenen Details."
        default:
            return "Maximale Detail-SchÃ¤rfung (Textur 2,7 px) bei neutraler Farbe. Nimm ihn, wenn du die PS5-OberflÃ¤che oder Text scharf sehen willst."
        }
    }

    /// Klangprofile wie bei einem Fernseher (Sony-Klangmodi).
    private var mbpsValue: Double {
        Double(streamMbps.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private var linkVerdict: String {
        let mb = mbpsValue
        if mb <= 0 { return "unbekannt" }
        if mb < 6 { return "sehr schwach â€” Bild wird weich" }
        if mb < 12 { return "schwach â€” Filter aktiv" }
        if mb < 20 { return "gut" }
        return "sehr gut"
    }

    private var linkColor: Color {
        let mb = mbpsValue
        if mb <= 0 { return .secondary }
        if mb < 6 { return .red }
        if mb < 12 { return .orange }
        if mb < 20 { return .yellow }
        return .green
    }

    /// Ein-Tap-Profile: setzen nur Schaerfe/Detail/Nacht + Ton.
    /// Farbe, Helligkeit und Kontrast bleiben unangetastet.
    private func applyQuickProfile(_ p: Int) {
        switch p {
        case 0: // Club (Bass, dunkel/Innen)
            colorEngine = false; brightness = 0.40
            detail = 0.60; clearImage = 0.30; easuAmt = 0.80; halo = 0.06; shadow = 0.40
            applyAudioPreset(11)
        case 1: // Radio (neutral, kein Bass-Boost) - Bild bleibt
            applyAudioPreset(12)
        case 2: // Strand (hell): Farbschicht an, Helligkeit runter
            colorEngine = true; brightness = 0.35; shadow = 0.40
        default:
            break
        }
    }

    private func applyAudioPreset(_ p: Int) {        switch p {
        case 0: // Standard (voller Bass)
            eq0 = 3.0; eq1 = 1.5; eq2 = 0; eq3 = 0.5; eq4 = 0; audio3D = 0.0
        case 1: // Sony Kino
            eq0 = 3.5; eq1 = 1.5; eq2 = 0; eq3 = 2; eq4 = 1.5; audio3D = 0.20
        case 2: // Sony Musik
            eq0 = 4.0; eq1 = 0; eq2 = -1; eq3 = 1; eq4 = 3; audio3D = 0.45
        case 3: // Sony Spiel
            eq0 = 5.5; eq1 = 3.0; eq2 = 0; eq3 = 3; eq4 = 1; audio3D = 0.30
        case 4: // Nacht
            eq0 = 6.0; eq1 = 2.5; eq2 = 0; eq3 = -1; eq4 = -3; audio3D = 0.55
        case 5: // Sony Bass Boost
            eq0 = 7.0; eq1 = 4.0; eq2 = 0; eq3 = 1.5; eq4 = 1.0; audio3D = 0.10
        case 6: // Dolby Atmos (weite BÃ¼hne)
            eq0 = 3.0; eq1 = 1.0; eq2 = 0; eq3 = 4.0; eq4 = 2.0; audio3D = 0.70
        case 7: // Bose (warm, bassbetont)
            eq0 = 5.0; eq1 = 3.5; eq2 = -1.0; eq3 = 1.0; eq4 = 1.5; audio3D = 0.20
        case 8: // Sony WH-1000XM4 (starker Bass, weite Buehne)
            eq0 = 7.0; eq1 = 4.0; eq2 = 0; eq3 = 2.0; eq4 = 2.0; audio3D = 0.15
        case 9: // Sony WH-1000XM4 maximal (mit Subbass)
            eq0 = 9.0; eq1 = 5.0; eq2 = 0; eq3 = 2.5; eq4 = 2.0; audio3D = 0.20
        case 11: // Club (mein Setup)
            eq0 = 14.0; eq1 = 12.0; eq2 = 5.5; eq3 = 7.0; eq4 = 10.5
            audioEQ90 = 12.0; audioPunch = 0.30; audioSpace = 0.82
            audioBass = 0.20; audio3D = 0.50; audioGain = 0.90
        case 12: // Musik / Radio (neutral, kein Bass-Boost)
            eq0 = 0.0; eq1 = 0.0; eq2 = 0.0; eq3 = 0.0; eq4 = 0.0
            audioEQ90 = 0.0; audioPunch = 0.0; audioBass = 0.0
            audioSpace = 0.30; audio3D = 0.30; audioGain = 1.00
        case 13: // Film / Serie (Sprache klar, wenig Bass)
            eq0 = 2.0; eq1 = 0.5; eq2 = 2.0; eq3 = 1.5; eq4 = 0.5
            audioEQ90 = 0.0; audioPunch = 0.10; audioBass = 0.0
            audioSpace = 0.40; audio3D = 0.25; audioGain = 0.95
        default: break
        }
    }

    private func applyWB(_ p: Int) {
        switch p {
        case 0: // Neutral / D65
            wbR = 1.000; wbG = 1.000; wbB = 1.000
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 1: // Warm (Kino / Sony Standard)
            wbR = 1.020; wbG = 1.000; wbB = 0.980
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        case 2: // KÃ¼hl (LG / Vivid)
            wbR = 0.985; wbG = 1.000; wbB = 1.030
            gammaR = 1.00; gammaG = 1.00; gammaB = 1.00
        default: break
        }
    }

    private func resetAll() {
        level = 0.0; detail = 0.0; clarity = 0.0; denoise = 0.0
        vibrance = 0.0; saturation = 0.5; contrast = 0.5; temp = 0.5
        gamma = 1.0; black = 0.0; rangeMode = 0; hdrPeak = 600
        wbR = 1.0; wbG = 1.0; wbB = 1.0
        gammaR = 1.0; gammaG = 1.0; gammaB = 1.0
        deblock = 0.0
        clearImage = 0.0
        toneMap = 0
        localDim = 0.0
        deband = 0.0
        brightness = 0.50
        gamut = 0
        colorEngine = true
        lumaSharpen = true
        auto = true
        autoStrength = 0.65
        shadow = 0.35
        tvBrightness = true
        chroma = 0.50
        audio3D = 0.0
        eq0 = 0; eq1 = 0; eq2 = 0; eq3 = 0; eq4 = 0
        audioPreset = 0
        metalFX = false; pixelPerfect = false
    }

    // MARK: - UI-Bausteine

    /// Ein Regler mit Wert, "Je ..."-Regel und optionaler ErklÃ¤rung.
    @ViewBuilder
    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double, display: String, rule: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(display)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
            Text(rule)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    /// Ein EQ-Band mit dB-Anzeige.
    @ViewBuilder
    private func eqRow(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).font(.caption)
            Slider(value: value, in: -18...18, step: 0.5)
            Text(String(format: "%+.1f dB", value.wrappedValue))
                .font(.caption2)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .frame(width: 62, alignment: .trailing)
        }
    }

    var body: some View {
        Group {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("PXSharp Bild").font(.headline)
                    Text("Build 113 Â· jede Stufe einzeln schaltbar").font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
                Button("Notfall-Reset") { resetAll() }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .foregroundColor(.red)
            }

            // ---- Ein-Tap-Profile: Bild-Schaerfe + Ton zusammen ----------
            VStack(alignment: .leading, spacing: 6) {
                Text("Profile (ein Tap)").font(.headline)
                HStack(spacing: 8) {
                    Button("Club") { applyQuickProfile(0) }
                        .buttonStyle(.borderedProminent)
                    Button("Radio") { applyQuickProfile(1) }
                        .buttonStyle(.bordered)
                    Button("Strand") { applyQuickProfile(2) }
                        .buttonStyle(.bordered)
                }
                Text("Club = Bass + maximale Schaerfe. Radio = Bass neutral, kein Droehnen. Strand = helles Bild ohne Ueberstrahlen (Farbschicht an, Helligkeit 0,35).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Direktvergleich: schaltet jede Nachbearbeitung ab. Wenn sich hier
            // nichts Ã¤ndert, wirkt auch kein einzelner Regler â€” umgekehrt sieht
            // man so sofort, was die Regler zusammen bewirken.
            Toggle("Vergleich: unbearbeitetes Bild (A/B)", isOn: $bypass)
            Text("An = reine Quelle ohne jede Verarbeitung. Schalte hin und her: was du im Bild siehst, ist der Unterschied, den die Regler machen. Bleibt das Bild gleich, hat der Stream gerade ein Problem, nicht die Einstellung.")
                .font(.caption)
                .foregroundColor(.secondary)

            sliderRow("GesamtstÃ¤rke der Bearbeitung", value: $master, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", master * 100),
                      rule: "Skaliert SchÃ¤rfe, Detail, Klarheit, SÃ¤ttigung und Kontrast gemeinsam. 0 % = unbearbeitet, 100 % = wie eingestellt, 200 % = doppelt so stark. Ein Regler fÃ¼r den ganzen Bildeindruck.")
            Toggle("Bildautomatik (passt sich jeder Szene an)", isOn: $autoEngine)
            Text("Misst Helligkeit, Lichter und Rauschen in jeder Szene und korrigiert nur, was messbar danebenliegt: ausgebrannte Lichter zurÃ¼ck, abgesoffene SchwÃ¤rzen leicht hoch, SchÃ¤rfe bei Rauschen zurÃ¼ck. Bewusst kleine Korridore, damit nichts pumpt.")
                .font(.caption)
                .foregroundColor(.secondary)
            // ---------------------------------------------------------------- 1
            // ---------------------------------------------------------------- 0
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Leitung").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Text(linkVerdict).font(.caption).bold()
                        .foregroundColor(linkColor)
                }
                Text("\(streamMbps) Mbit/s Â· \(liveFPS) fps Â· Render \(liveRender) ms Â· " +
                     (liveDiag.isEmpty ? "" : liveDiag))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)

            Text("1 Â· Bildmodus").font(.headline)
            Picker("Bildmodus", selection: $mode) {
                Text("NatÃ¼rlich / kalibriert (empfohlen)").tag(9)
                Text("TV-Max (P3 + Kontrast + Deband)").tag(10)
                Text("Kino / Filmmaker (D65)").tag(0)
                Text("Sony BRAVIA 7 II").tag(1)
                Text("Sony Vivid (Live Colour)").tag(2)
                Text("LG QNED93").tag(3)
                Text("LG Vivid").tag(4)
                Text("Ultra (max. Detail)").tag(5)
                Text("Game (minimal)").tag(6)
                Text("Realistisch (kalibriert)").tag(7)
                Text("Referenz (unverfÃ¤lscht)").tag(8)
            }
            .onChange(of: mode) { m in applyMode(m) }
            Text(modeTitle + ": " + modeInfo)
                .font(.caption)
                .foregroundColor(.secondary)
            if mbpsValue > 0 && mbpsValue < 10 {
                Text("Die Verbindung liefert gerade nur \(streamMbps) Mbit/s. Bei 1080p braucht ein sauberes Bild 20â€“30 Mbit. Das ist die Ursache fÃ¼r weiche Kanten und Blockbildung â€” kein Regler kann das ausgleichen. NÃ¤chster Router oder 5-GHz-Band prÃ¼fen, dann neu verbinden.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            Text("Der Bildmodus setzt alle Regler darunter auf gemessene Werte. Ã„ndere zuerst ihn, nicht die Einzelregler.")
                .font(.caption2)
                .foregroundColor(.secondary)

            // ---------------------------------------------------------------- 2
            Text("2 Â· Automatik").font(.headline)
            Toggle("Szenen-Automatik (empfohlen)", isOn: $auto)
            Text("Misst jede Szene: Helligkeit, Spitzlicht, Rauschen. Regelt Belichtung nach und passt Rauschfilter und SchÃ¤rfe an. Genau das macht ein Fernseher mit â€žAI Brightnessâ€œ und â€žDynamic Tone Mappingâ€œ.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Automatik-StÃ¤rke", value: $autoStrength, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", autoStrength * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker zieht die Automatik dunkle Szenen hoch und helle herunter. Ãœber 80 % fÃ¤ngt es an zu pumpen.")

            // ---------------------------------------------------------------- 3
            Text("3 Â· SchÃ¤rfe").font(.headline)
            Picker("Skalierer (Upscaling)", selection: $scaler) {
                Text("Lanczos (Standard)").tag(0)
                Text("Kantengerichtet (Richtungs-SchÃ¤rfung)").tag(1)
            }
            Text("Lanczos interpoliert gleichmÃ¤ÃŸig. Der kantengerichtete Skalierer (EASU-Prinzip aus AMD FSR 1.0) schÃ¤tzt die Kantenrichtung und tastet ENTLANG der Kante ab â€” schrÃ¤ge Konturen bleiben dadurch schÃ¤rfer. Gemessen wird nach dem Install, welcher bei deinem Bild gewinnt.")
                .font(.caption)
                .foregroundColor(.secondary)
            if scaler == 1 {
                sliderRow("Skalierer-StÃ¤rke", value: $easuAmt, range: 0...1, step: 0.1,
                          display: String(format: "%.0f %%", easuAmt * 100),
                          rule: "Je hÃ¶her, desto stÃ¤rker folgt die Abtastung der Kantenrichtung. Ãœber 80 % kÃ¶nnen dÃ¼nne Linien unruhig werden.")
            }
            sliderRow("BildschÃ¤rfe (Kanten, 1 px)", value: $level, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", level * 100),
                      rule: "Je hÃ¶her, desto hÃ¤rter werden Konturen. Ãœber 85 % bekommen Kanten einen hellen Saum (Halo).")
            Toggle("SchÃ¤rfung nur auf Helligkeit (Farbe lÃ¤uft separat)", isOn: $lumaSharpen)
            Text("Fernseher schÃ¤rfen die Helligkeit, nicht die Farbe. Dadurch entstehen an Kanten keine farbigen RÃ¤nder.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Texturdichte (Feinstruktur 2â€“5 px)", value: $detail, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", detail * 100),
                      rule: "Feine Struktur: Gras, Kies, Stoff, Metall. Das ist das Band, in dem sich Detaildichte abspielt â€” nicht die Kante. Gemessen +170 % Textur bei 10 % Rauschen.")
            sliderRow("FarbschÃ¤rfe (Chroma)", value: $chroma, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", chroma * 100),
                      rule: "Je hÃ¶her, desto schÃ¤rfer werden FARBkanten (Schildtext, Zierleisten, Lichter). Der Stream liefert Farbe nur mit halber AuflÃ¶sung (4:2:0) â€” dieser Regler holt die PrÃ¤zision zurÃ¼ck, ohne Helligkeitsrauschen zu erzeugen.")
            sliderRow("Detail-Klarheit (Coring)", value: $coring, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", coring * 100),
                      rule: "Je hÃ¶her, desto konsequenter wird Rauschen von echter Textur getrennt: alles unter dem Rauschpegel wird verworfen, Struktur darÃ¼ber verstÃ¤rkt. Das ist der Unterschied zwischen verrauscht-scharf und kristallklar.")
            sliderRow("Kanten-Rekonstruktion (Deconvolution)", value: $deconv, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", deconv * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker wird die KantenglÃ¤ttung des Spiels (TAA/FXAA) rechnerisch zurÃ¼ckgenommen â€” ein 3Ã—3-Laplace gegen einen 1-px-Blur. Ãœber 50 % entstehen Ringe an harten Kanten.")
            sliderRow("Halo-Grenze (Textur gegen HÃ¶fe)", value: $halo, range: 0.15...0.55, step: 0.01,
                      display: String(format: "%.0f %%", halo * 100),
                      rule: "Je hÃ¶her, desto mehr Ãœberschwinger an Kanten sind erlaubt â€” das gibt mehr Textur, aber sichtbare helle HÃ¶fe an harten Konturen. Gemessen: 30 % = 0 % Halos, 45 % = 5â€“8 % Halos.")
            sliderRow("Clear Image (Vor-SchÃ¤rfung 1080p)", value: $clearImage, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", clearImage * 100),
                      rule: "Je hÃ¶her, desto mehr echte Kanten bekommt der Upscaler zu sehen. Ãœber 75 % werden feine Linien unruhig.")
            sliderRow("Texturtiefe (Grobband 8â€“16 px)", value: $clarity, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", clarity * 100),
                      rule: "Grobe Textur und Tiefe: Mauerwerk, Fels, Bodenwellen. GroÃŸes Band, wenig Halo. Ãœber 40 % wirkt es wie ein Grauschleier.")
            sliderRow("Rauschfilter (MPEG)", value: $denoise, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", denoise * 100),
                      rule: "Je hÃ¶her, desto glatter verrauschte FlÃ¤chen. Ãœber 60 % wirkt das Bild plastikartig.")
            sliderRow("MPEG-BlÃ¶cke entfernen", value: $deblock, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", deblock * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker werden 8Ã—8-Blockkanten bei niedriger Bitrate geglÃ¤ttet. Gemessen: 0,6 = âˆ’21 % Rauschen bei +4 % SchÃ¤rfe.")

            // ---------------------------------------------------------------- 4
            Text("4 Â· Farbe").font(.headline)
            sliderRow("SÃ¤ttigung", value: $saturation, range: 0...1, step: 0.05,
                      display: String(format: "%+.0f %%", (saturation - 0.5) * 75),
                      rule: "0 % ist neutral. Der Wert zeigt die echte Abweichung: +38 % bei Anschlag. Gerechnet wird im YCbCr-Raum, der Farbton bleibt dabei exakt erhalten.")
            sliderRow("Farbdynamik (Vibrance)", value: $vibrance, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", vibrance * 100),
                      rule: "Je hÃ¶her, desto mehr werden blasse Farben angehoben, krÃ¤ftige bleiben stehen. Der Regler fÃ¼r â€žnatÃ¼rlich buntâ€œ.")
            sliderRow("Kontrast", value: $contrast, range: 0...1, step: 0.05,
                      display: String(format: "%+.0f %%", (contrast - 0.5) * 40),
                      rule: "0 % ist neutral. Der Wert ist die echte Kontrastabweichung: +20 % bei Anschlag.")
            sliderRow("Farbtemperatur", value: $temp, range: 0...1, step: 0.025,
                      display: String(format: "%.0f K", 6500 + (temp - 0.5) * 8000),
                      rule: "Je hÃ¶her, desto kÃ¼hler (blauer). 6500 K ist D65 und damit der Referenz-WeiÃŸpunkt. Darunter wirkt es wÃ¤rmer (Kerzenlicht).")
            DisclosureGroup("WeiÃŸabgleich RGB (Feinschliff)") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Preset", selection: $wbPreset) {
                        Text("Neutral (D65)").tag(0)
                        Text("Warm (Kino / Sony)").tag(1)
                        Text("KÃ¼hl (LG / Vivid)").tag(2)
                        Text("Eigene").tag(3)
                    }
                    .onChange(of: wbPreset) { p in if p < 3 { applyWB(p) } }
                    Button {
                        NotificationCenter.default.post(name: Notification.Name("pxWhitePointMeasure"), object: nil)
                    } label: {
                        Label("WeiÃŸpunkt jetzt abgleichen", systemImage: "eyedropper.halffull")
                            .font(.callout)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Misst die hellen neutralen FlÃ¤chen im laufenden Bild und korrigiert den Farbstich einmalig, maximal Â±6 %. Ziele dabei auf eine weiÃŸe oder graue FlÃ¤che â€” ein weiÃŸes Hemd, eine Wand, ein Schild.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !wbNote.isEmpty {
                        Text(wbNote)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                    Toggle("Wolken/WeiÃŸ neutral halten", isOn: $hlBalance)
                    Text("Zieht nur die hellen Bereiche (Wolken, Spitzlichter) soweit zur NeutralitÃ¤t, dass WeiÃŸ wieder weiÃŸ ist. Mitten und Schatten bleiben unangetastet â€” dort ist eine warme oder kÃ¼hle Note eine Stilfrage. Ohne das bleiben Wolken gelb-creme, wie im Spiel-Grade.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("WeiÃŸabgleich zurÃ¼cksetzen") {
                        wbR = 1.0; wbG = 1.0; wbB = 1.0; wbPreset = 3
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    HStack {
                        Text("Rot")
                        Slider(value: $wbR, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", wbR))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    HStack {
                        Text("GrÃ¼n")
                        Slider(value: $wbG, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", wbG))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    HStack {
                        Text("Blau")
                        Slider(value: $wbB, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", wbB))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Text("1,000 = neutral. Gegen Gelbstich: Blau hoch. Gegen Blaustich: Rot hoch. Immer nur ein Kanal, in 0,01-Schritten.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            DisclosureGroup("Kalibrierung (Gamma pro Kanal)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Rot")
                        Slider(value: $gammaR, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", gammaR))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    HStack {
                        Text("GrÃ¼n")
                        Slider(value: $gammaG, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", gammaG))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    HStack {
                        Text("Blau")
                        Slider(value: $gammaB, in: 0.85...1.15, step: 0.005)
                        Text(String(format: "%.3f", gammaB))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Text("Je hÃ¶her, desto dunkler wird dieser Kanal in den MitteltÃ¶nen. 1,000 = neutral. Korrigiert den Farbstich, den der WeiÃŸabgleich nicht trifft (CMS-Ebene eines kalibrierten Fernsehers).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            sliderRow("Gamma", value: $gamma, range: 0.7...1.3, step: 0.01,
                      display: String(format: "%.2f", gamma),
                      rule: "Je hÃ¶her, desto dunkler die Mitten, desto mehr Kontrast. 1,00 = neutral (BT.1886). Ãœber 1,10 werden Schatten zugedrÃ¼ckt.")
            sliderRow("Schwarzwert", value: $black, range: -0.10...0.10, step: 0.005,
                      display: String(format: "%+.0f", black * 100),
                      rule: "Je hÃ¶her, desto mehr wird die SchwÃ¤rze angehoben (Grauschleier). 0 ist meist richtig; nur bei zugelaufenen Schatten leicht ins Plus.")

            // ---------------------------------------------------------------- 5
            Text("5 Â· Bild-Engine (das Innenleben des Fernsehers)").font(.headline)
            Toggle("TV-Helligkeit (an Bildschirmhelligkeit anpassen)", isOn: $tvBrightness)
            Text("Das iPad zeigt SDR mit bis zu 600 cd/mÂ², ein Fernseher mit 100â€“200. Derselbe Bildpunkt wirkt hier also drei- bis sechsmal so hell. Diese Option skaliert die Ausgabe auf TV-Leuchtdichte â€” bei 100 % Bildschirmhelligkeit auf 55 %, bei 50 % auf 78 %. Wenn dir das Bild dann zu dunkel ist: Bildschirmhelligkeit am iPad erhÃ¶hen, nicht den Regler darunter.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Helligkeit (Hintergrundlicht)", value: $brightness, range: 0...1, step: 0.02,
                      display: String(format: "%+.0f %%", (pow(2.0, (brightness - 0.5) * 1.6) - 1.0) * 100),
                      rule: "Je hÃ¶her, desto heller das ganze Bild â€” linear gerechnet wie die Hintergrundbeleuchtung. 0 % = neutral. FÃ¼r dunkle RÃ¤ume 5â€“10 % darunter.")
            sliderRow("Lokales Dimming (Mini-LED-Zonen)", value: $localDim, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", localDim * 100),
                      rule: "Je hÃ¶her, desto tiefer werden dunkle Bildbereiche abgesenkt, helle bleiben stehen. Ãœber 60 % laufen Schatten zu. 30 % entspricht dem QNED93.")
            sliderRow("Schattendurchzeichnung (Black Stabilizer)", value: $shadow, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", shadow * 100),
                      rule: "Je hÃ¶her, desto mehr werden nur die dunklen Bereiche angehoben â€” echtes Schwarz bleibt schwarz. FÃ¼r Nachtszenen im Spiel: 50 %.")
            Picker("Tone Mapping (Kontrastkurve)", selection: $toneMap) {
                Text("Aus (linear)").tag(0)
                Text("Sony Contrast Booster").tag(1)
                Text("LG Precision Dimming").tag(2)
            }
            Text("Je stÃ¤rker die Kurve, desto mehr Kontrast in den Mitten und Rolloff in den Lichtern. LG (2) ist gemessen die beste Kurve: heller, aber nur 1,95 % Clipping.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Sanfte VerlÃ¤ufe (Deband)", value: $deband, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", deband * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker werden Treppenstufen in Himmel und Nebel geglÃ¤ttet. Gemessen praktisch gratis â€” 30 % reicht.")
            Toggle("Farb-Engine (3D-LUT, lineares Licht)", isOn: $colorEngine)
            Text("Rechnet WeiÃŸabgleich, SÃ¤ttigung, Gamma, Schwarzpegel und Kontrast in EINER 3D-LUT in linearem Licht. Verhindert Farbstiche und ausgebrannte KanÃ¤le. Eingeschaltet lassen.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Farbcharakter (hue-selektiv)", value: $hueSat, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", hueSat * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker behandelt die Engine FarbtÃ¶ne unterschiedlich: Blau und Cyan werden in Nachtbildern zurÃ¼ckgenommen (âˆ’16 % / âˆ’7 %), HauttÃ¶ne geschÃ¼tzt (âˆ’7 %), GrÃ¼n erhalten (+8 %). Genau das machen die Farbmanager guter Fernseher. 0 % = alle FarbtÃ¶ne gleich (alte Wirkung).")
            sliderRow("WeiÃŸpunkt-Korrektur (MittentÃ¶ne)", value: $castFix, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", castFix * 100),
                      rule: "Je hÃ¶her, desto mehr wird der Blaustich in den MittentÃ¶nen (Helligkeit 20â€“45 %) entfernt â€” dort liegt er gemessen bei 2â€“4 %. Schatten und Lichter bleiben unangetastet. 0 % = wie das PS5-Signal.")
            Picker("Farbumfang", selection: $gamut) {
                Text("BT.709 (korrekt)").tag(0)
                Text("Display P3 nativ (TV-Look)").tag(1)
            }
            Text("â€žNativâ€œ ist die Einstellung, die auf Fernsehern krÃ¤ftigere Farben macht: das Panel nutzt seinen echten Farbraum statt auf BT.709 zu begrenzen. FÃ¼r natÃ¼rliche Farben BT.709.")
                .font(.caption)
                .foregroundColor(.secondary)

            // ---------------------------------------------------------------- 6
            Text("6 Â· Anzeige").font(.headline)
            Toggle("Frame Pacing", isOn: $pacing)
            Picker("Bildrate (Pacing)", selection: $paceHz) {
                Text("60 Hz (Quelle liefert 60)").tag(60)
                Text("120 Hz (ProMotion, weniger Mikro-Ruckler)").tag(120)
                Text("240 Hz (Panel kann max. 120)").tag(240)
            }
            Text("Die PS5 liefert 60 Bilder pro Sekunde. 120 Hz lÃ¤sst das Panel zweimal pro Bild aktualisieren â€” das nimmt Mikro-Ruckler, kostet aber etwas Akku. 240 Hz kann das Panel nicht; der Wert wird auf 120 begrenzt.")
                .font(.caption)
                .foregroundColor(.secondary)
            Picker("Farbbereich (HDMI-Level)", selection: $rangeMode) {
                Text("Auto").tag(0)
                Text("Limited â†’ Full").tag(1)
                Text("Full â†’ Limited").tag(2)
            }
            sliderRow("HDR-Peak (Nits)", value: $hdrPeak, range: 300...1600, step: 50,
                      display: String(format: "%.0f", hdrPeak),
                      rule: "Je hÃ¶her, desto mehr Spielraum fÃ¼r Spitzlichter in HDR. Nur relevant, wenn der Stream HDR liefert (Diagnose: hdr=1).")
            Text(diag)
                .font(.caption2)
                .foregroundColor(.secondary)
            Toggle("Diagnose im Bild anzeigen", isOn: $showDiag)
            Toggle("HDR deaktivieren (Test bei Farbfehlern)", isOn: $hdrOff)
            Text("FÃ¼r echtes HDR: Codec auf \"H.265 + HDR\" stellen und auf der PS5 HDR einschalten. Dann liefert die Konsole 10 Bit, und das Panel nutzt seine 1600 Nits â€” der einzige echte HDR-Weg, der hier mÃ¶glich ist.")
                .font(.caption)
                .foregroundColor(.secondary)
            Toggle("1:1 Pixelmodus (kein Scaling)", isOn: $pixelPerfect)
            Text("Je grÃ¶ÃŸer der Unterschied zwischen Quelle und Panel, desto mehr bringt Scaling. 1:1 zeigt die echte Quelle (kleiner, aber pixelgenau).")
                .font(.caption)
                .foregroundColor(.secondary)
            Toggle("Panel 2Ã— (2266 px statt 2732 px)", isOn: $panel2x)
            Text("Je niedriger die Panel-AuflÃ¶sung, desto mehr Bilder pro Sekunde â€” und desto weicher die feinste Textur. Aus: volle 2732 px (maximale SchÃ¤rfe). An: 2266 px, hÃ¤lt 60 fps, wenn das iPad warm wird. Wirkt sofort.")
                .font(.caption)
                .foregroundColor(.secondary)
            Toggle("Bei Hitze automatisch SchÃ¤rfe sparen", isOn: $perfAuto)
            Text("Je wÃ¤rmer das iPad, desto eher schaltet die Automatik Klarheit und Dimming ab, um die Bildrate zu halten â€” das kostet sichtbar Textur. Aus (Standard): die volle Kette lÃ¤uft immer, auch wenn die Bildrate dadurch sinkt. An: stabilere Bildrate, weicheres Bild bei Hitze.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Texturtiefe (Struktur-Radius)", value: $texDepth, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", texDepth * 100),
                      rule: "Je hÃ¶her, desto grÃ¶ÃŸere Strukturen werden betont â€” Gras, Stoff, Mauerwerk, Rinde (Radius 2,7 bis 5,0 px). Je niedriger, desto mehr Feinstkontur. Ãœber 70 % kann es an harten Kanten sÃ¤umen.")
            sliderRow("Lokale Tonwertspreizung (Tiefenwirkung)", value: $localTone, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", localTone * 100),
                      rule: "Je hÃ¶her, desto stÃ¤rker werden dunkle Partien tiefer und helle Partien heller â€” rÃ¤umlich, nicht global (wie â€žObject-Based HDR Remasterâ€œ bei Sony). Das erzeugt Tiefenwirkung, ohne das Bild aufzuhellen. Ãœber 60 % kÃ¶nnen RÃ¤nder um sehr helle FlÃ¤chen entstehen.")

            // ---------------------------------------------------------------- 7
            // ---------------------------------------------------------------- 7
            Text("7 Â· Audio (3D + Equalizer)").font(.headline)
            Picker("Klangprofil", selection: $audioPreset) {
                Text("Standard").tag(0)
                Text("Sony Kino").tag(1)
                Text("Sony Musik").tag(2)
                Text("Sony Spiel").tag(3)
                Text("Nacht").tag(4)
                Text("Sony Bass Boost").tag(5)
                Text("Dolby Atmos (weit)").tag(6)
                Text("Bose (warm)").tag(7)
                Text("Sony WH-1000XM4 (starker Bass)").tag(8)
                Text("Sony WH-1000XM4 maximal").tag(9)
                Text("Eigene").tag(10)
                Text("Club (Spiel)").tag(11)
                Text("Musik / Radio (neutral)").tag(12)
                Text("Film / Serie").tag(13)
            }
            .onChange(of: audioPreset) { p in if p != 10 { applyAudioPreset(p) } }
            Text("Die Profile setzen Equalizer und 3D-Weite gemeinsam. â€žSony Spielâ€œ hebt Tiefbass und PrÃ¤senz an, damit Schritte und SchÃ¼sse ortbar sind.")
                .font(.caption)
                .foregroundColor(.secondary)
            sliderRow("Spiel-LautstÃ¤rke (Mix mit Spotify)", value: $audioGain, range: 0.25...2.0, step: 0.05,
                      display: String(format: "%.0f %%", audioGain * 100),
                      rule: "Regelt nur den Spielton: 25 % = deutlich leiser, 100 % = original, 200 % = lauter. Spotify lÃ¤uft separat Ã¼ber die SystemlautstÃ¤rke.")
            sliderRow("Club 90 Hz", value: $audioEQ90, range: 0...18, step: 0.5,
                      display: String(format: "%+.1f dB", audioEQ90),
                      rule: "Punch-Bereich zwischen Sub und 150 Hz. Mehr = mehr Club-Druck, ohne dass der Sub draeht.")
            sliderRow("Bass-Punch", value: $audioPunch, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", audioPunch * 100),
                      rule: "Komprimiert nur den Bass: Spitzen werden gezogen, der Pegel bleibt. Mehr Druck, weniger Droehnen.")
            sliderRow("Raum (mittendrin)", value: $audioSpace, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", audioSpace * 100),
                      rule: "Verzoegert den Seitenanteil um ~9 ms: Klang von ringsum, Stimmen bleiben vorn. 30-45 % natuerlich, ueber 70 % hallig.")
            sliderRow("Bass-Druck (Harmonik)", value: $audioBass, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", audioBass * 100),
                      rule: "Erzeugt aus dem Mono-Bass die 3. Oberwelle: auf iPad-Lautsprechern hoerbarer Druck, der Bass bleibt mono.")
            sliderRow("3D-Weite (Raumklang)", value: $audio3D, range: 0...1, step: 0.05,
                      display: String(format: "%.0f %%", audio3D * 100),
                      rule: "Je hÃ¶her, desto breiter die BÃ¼hne (Mitten/Seiten-Verbreiterung mit kurzer LaufzeitverzÃ¶gerung). Ãœber 60 % wird es phasig.")
            VStack(alignment: .leading, spacing: 8) {
                eqRow("Subbass 45 Hz", $eq0)
                eqRow("Bass 150 Hz", $eq1)
                eqRow("Mitten 600 Hz", $eq2)
                eqRow("PrÃ¤senz 2,4 kHz", $eq3)
                eqRow("HÃ¶hen 9 kHz", $eq4)
            }
            Text("Je hÃ¶her ein Band, desto stÃ¤rker wird dieser Frequenzbereich angehoben (max. Â±18 dB). Gegen dumpfen Klang: HÃ¶hen +3. Gegen drÃ¶hnenden Bass: 300 Hz âˆ’3.")
                .font(.caption)
                .foregroundColor(.secondary)

            DisclosureGroup("Welcher Regler wofÃ¼r? (Kurzfassung)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Willst du ein besseres Bild: Bildmodus wechseln. Fertig.")
                    Text("Ist es zu hell: Helligkeit âˆ’10 %, dann Kontrast âˆ’0,05.")
                    Text("Ist es zu bunt: SÃ¤ttigung âˆ’0,05, Farbumfang auf BT.709.")
                    Text("Ist es zu blass: Farbdynamik +10 %, SÃ¤ttigung +0,05.")
                    Text("Ist es unscharf: zuerst Detail, dann Clear Image, zuletzt BildschÃ¤rfe.")
                    Text("Nachtszenen zu dunkel: Schattendurchzeichnung auf 50â€“60 %.")
                    Text("Rauscht es: MPEG-BlÃ¶cke auf 50 %, Rauschfilter auf 40 %.")
                    Text("Schatten laufen zu: lokales Dimming âˆ’10 %, Schwarzwert +1 %.")
                    Text("Farbstich: Farbtemperatur in 0,025-Schritten, dann WeiÃŸabgleich RGB.")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            DisclosureGroup("Warum sieht ein 8500-â‚¬-Fernseher so aus?") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1 Â· Zonen: 2880 Mini-LED-Zonen schalten Licht wirklich ab. Hier macht das pxLocalDim auf einer Luma-Karte mit ~3300 Zonen.")
                    Text("2 Â· Farbvolumen: bei 1000 cd/mÂ² bleibt die SÃ¤ttigung erhalten, weil in linearem Licht gerechnet wird â€” das macht die 3D-LUT.")
                    Text("3 Â· Tone Mapping: 3000 cd/mÂ² Spitze erlauben eine flache Kurve. Auf 600 cd/mÂ² muss gestaucht werden â€” dafÃ¼r die S-Kurven.")
                    Text("4 Â· Upscaling: Kanten werden vor der Skalierung rekonstruiert (Clear Image), nicht danach.")
                    Text("5 Â· Kalibrierung: D65, BT.1886, Kanal-Gamma. Das ist der unsichtbare Teil, der â€žnatÃ¼rlichâ€œ wirkt.")
                    Text("Physik bleibt Physik: echte Zonen, echte Spitzenhelligkeit und die Bitrate der Quelle kann keine Software erzeugen.")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            DisclosureGroup("Was technisch nicht geht") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("4K/120: Die PS5 gibt Ã¼ber Remote Play maximal 1080p60 aus.")
                    Text("Dolby Vision: Der Stream liefert SDR bzw. HDR10, kein DV.")
                    Text("Motion Booster (Zwischenbilder): kostet 1â€“2 Frames Latenz, im Spiel unbrauchbar.")
                    Text("Echte 2880 Zonen: kein Backlight im iPad â€” nur der Eindruck ist nachbaubar.")
                    Text("Ambient-Light-Anpassung: iOS gibt den Lichtsensor nicht frei.")
                    Text("10-Bit-Panel: 8 Bit + Deband ist die NÃ¤herung.")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Button("Stabile Leitung: 1080p Â· 60 fps Â· 18 Mbit Â· H.265 (bei WLAN empfohlen)") {
                onStableLink()
            }
            Button("Maximale Quelle: 1080p Â· 60 fps Â· 30 Mbit Â· H.265 (greift beim nÃ¤chsten Verbinden)") {
                onMaxQuality()
            }
        }
        .onAppear {
            if UserDefaults.standard.object(forKey: "pxSharpTunedV3") == nil {
                SharpnessRow.applyCalibratedPreset()
            }
            // Einmalige Migration: die alten Modi 0-10 gibt es im Schnellpanel
            // nicht mehr. Steht der Wert noch darauf, bleibt der Schalter leer.
            if UserDefaults.standard.object(forKey: "pxSharpTunedV4") == nil {
                UserDefaults.standard.set(true, forKey: "pxSharpTunedV4")
                if mode != 11 && mode != 12 {
                    mode = 11
                    SharpnessRow.applyPreset(11)
                }
            }
            if UserDefaults.standard.object(forKey: "pxAudioEQ0") == nil {
                applyAudioPreset(audioPreset)
            }
        }
    }

    // MARK: - Kalibrierter Standard (Migration)

    /// Schreibt den neutralen Referenzpfad direkt in die UserDefaults.
    /// Der Renderer ruft das beim Start auf, weil `onAppear` dieser Ansicht
    /// erst lÃ¤uft, wenn man die Einstellungen Ã¶ffnet â€” die Bildfehler sieht
    /// man aber vorher schon im Stream.
    static func applyCalibratedPreset() {
        let d = UserDefaults.standard
        let values: [String: Any] = [
            // Build 2072: Standard ist der Modus, der auch als "empfohlen"
            // in der Liste steht -- vorher stand hier 11 (OLED-Referenz) mit
            // Rekonstruktions-Reglern, obwohl das Menue 9 empfiehlt.
            "pxSharpMode": 9,
            "pxSharpLevel": 1.0,
            "pxSharpClarity": 0.0,
            "pxSharpDetail": 0.55,
            "pxSharpDenoise": 0.06,
            "pxSharpVibrance": 0.0,
            "pxSharpSaturation": 0.5,
            "pxSharpContrast": 0.5,
            "pxSharpTemp": 0.5,
            "pxSharpGamma": 1.0,
            "pxSharpBlack": 0.0,
            "pxSharpRange": 0,
            "pxSharpTexDepth": 0.0,
            "pxSharpLocalTone": 0.0,
            "pxSharpHueSat": 0.0,
            "pxSharpCastFix": 0.0,
            "pxSharpDeblock": 0.14,
            "pxSharpDeband": 0.30,
            "pxSharpClearImage": 0.20,
            "pxSharpToneMap": 0,
            "pxSharpLocalDim": 0.0,
            "pxSharpBrightness": 0.50,
            "pxSharpShadow": 0.0,
            "pxSharpTvBrightness": false,
            "pxSharpChroma": 0.0,
            "pxSharpCoring": 0.03,
            "pxSharpHalo": 0.06,
            // Build 2072: keine eingebaute Grading-Schicht als Werkseinstellung.
            "pxSharpSplit": 0.0,
            "pxSharpHiSat": 0.0,
            "pxSharpCEvig": 0.0,
            "pxSharpCinema": false,
            "pxSharpCEblack": 0.0,
            "pxSharpCEcontrast": 0.06,
            "pxSharpCEsat": 1.0,
            "pxSharpCEwb": 1.0,
            "pxSharpDeconv": 0.0,
            "pxSharpAuto": false,
            "pxSharpAutoStrength": 0.65,
            "pxSharpGamut": 0,
            "pxSharpColorEngine": true,
            "pxSharpLumaSharpen": true,
            "pxSharpScaler": 0,
            "pxSharpEasu": 0.6,
            "pxSharpWB_R": 1.0,
            "pxSharpWB_G": 1.0,
            "pxSharpWB_B": 1.0,
            "pxSharpGammaR": 1.0,
            "pxSharpGammaG": 1.0,
            "pxSharpGammaB": 1.0,
            "pxSharpWBPreset": 3,
            "pxSharpPacing": true,
            "pxSharpPaceHz": 60,
            "pxSharpBypass": false,
            "pxSharpHlBalance": true,
            "pxSharpMaster": 1.0,
            "pxSharpAutoEngine": false,
            "pxSharpHdrPeak": 1600,
            "pxSharpMetalFX": true,
            "pxSharpLockFps": 60,
            "pxSharpPace120": true,
            "pxAudioEQ0": 7.5,
            "pxAudioEQ1": 5.5,
            "pxAudioEQ2": -1.0,
            "pxAudioEQ3": 4.0,
            "pxAudioEQ4": 9.5,
            "pxAudio3D": 0.20,
            "pxSharpTunedV1": true,
            "pxSharpTunedV2": true,
            "pxSharpTunedV3": true,
        ]
        for (key, value) in values { d.set(value, forKey: key) }
    }

    /// Setzt einen Bildmodus, ohne die Einstellungen zu Ã¶ffnen. Wird vom
    /// Schnellpanel Ã¼ber dem Stream benutzt.
    static let profileKeys = ["pxSharpLevel","pxSharpDetail","pxSharpTexDepth","pxSharpClarity",
        "pxSharpClearImage","pxSharpDeconv","pxSharpHalo","pxSharpCoring","pxSharpChroma",
        "pxSharpSaturation","pxSharpVibrance","pxSharpContrast","pxSharpTemp","pxSharpBrightness",
        "pxSharpShadow","pxSharpDenoise","pxSharpDeblock","pxSharpDeband","pxSharpLocalDim",
        "pxSharpAutoStrength"]

    /// Sichert die aktuellen Regler unter dem gerade aktiven Modus.
    static func saveProfile(_ mode: Int) {
        let d = UserDefaults.standard
        var dict: [String: Double] = [:]
        for k in profileKeys { dict[k] = d.double(forKey: k) }
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            d.set(data, forKey: "pxProfile\(mode)")
        }
    }

    /// Laedt ein gesichertes Profil, falls es eines gibt.
    static func loadProfile(_ mode: Int) {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: "pxProfile\(mode)"),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Double] else { return }
        for (k, v) in dict { d.set(v, forKey: k) }
    }

    static func applyPreset(_ m: Int) {
        let d = UserDefaults.standard
        // Beim Wechsel: alten Modus sichern, neuen spaeter wiederherstellen.
        let cur = d.integer(forKey: "pxSharpMode")
        if cur != m && cur >= 0 { saveProfile(cur) }
        var v: [String: Any] = [
            "pxSharpClarity": 0.0, "pxSharpClearImage": 0.0, "pxSharpDeconv": 0.0,
            "pxSharpLocalTone": 0.0, "pxSharpLocalDim": 0.0, "pxSharpAuto": false,
            "pxSharpChroma": 0.0, "pxSharpHueSat": 0.0, "pxSharpCastFix": 0.0,
            "pxSharpRange": 0, "pxSharpTvBrightness": false, "pxSharpTemp": 0.5,
            "pxSharpGamma": 1.0, "pxSharpBlack": 0.0, "pxSharpScaler": 0,
            "pxSharpEasu": 0.6, "pxSharpCoring": 0.05, "pxSharpHalo": 0.12,
            "pxSharpDeblock": 0.14, "pxSharpDenoise": 0.10, "pxSharpDeband": 0.30,
            // Build 2072: Grading-Schicht in jedem Preset neutral.
            "pxSharpSplit": 0.0, "pxSharpHiSat": 0.0, "pxSharpCEvig": 0.0,
            "pxSharpCinema": false,
        ]
        switch m {
        case 11:
            v["pxSharpLevel"] = 1.0; v["pxSharpDetail"] = 0.90; v["pxSharpTexDepth"] = 0.50
            v["pxSharpClarity"] = 0.35; v["pxSharpDeconv"] = 0.35
            v["pxSharpClearImage"] = 0.25; v["pxSharpChroma"] = 0.55
            v["pxSharpCoring"] = 0.20; v["pxSharpHalo"] = 0.18
            v["pxSharpDenoise"] = 0.06; v["pxSharpDeblock"] = 0.14; v["pxSharpDeband"] = 0.30
            v["pxSharpSaturation"] = 0.50; v["pxSharpContrast"] = 0.50
            v["pxSharpBrightness"] = 0.50; v["pxSharpVibrance"] = 0.0
            v["pxSharpGamut"] = 0; v["pxSharpToneMap"] = 0; v["pxSharpShadow"] = 0.10
        case 12:
            v["pxSharpLevel"] = 1.0; v["pxSharpDetail"] = 0.95; v["pxSharpTexDepth"] = 0.55
            v["pxSharpClarity"] = 0.40; v["pxSharpDeconv"] = 0.40
            v["pxSharpClearImage"] = 0.30; v["pxSharpChroma"] = 0.60
            v["pxSharpCoring"] = 0.18; v["pxSharpHalo"] = 0.20
            v["pxSharpDenoise"] = 0.06; v["pxSharpDeblock"] = 0.14; v["pxSharpDeband"] = 0.30
            v["pxSharpSaturation"] = 0.50; v["pxSharpContrast"] = 0.50
            v["pxSharpBrightness"] = 0.49; v["pxSharpVibrance"] = 0.0
            v["pxSharpGamut"] = 1; v["pxSharpToneMap"] = 0; v["pxSharpShadow"] = 0.14
        case 10: // TV-Max
            v["pxSharpLevel"] = 1.0; v["pxSharpDetail"] = 0.55; v["pxSharpTexDepth"] = 0.20
            v["pxSharpSaturation"] = 0.52; v["pxSharpContrast"] = 0.5
            v["pxSharpBrightness"] = 0.5; v["pxSharpVibrance"] = 0.04
            v["pxSharpGamut"] = 1; v["pxSharpToneMap"] = 0; v["pxSharpShadow"] = 0.14
        case 8: // Aus / reiner Durchlauf
            v["pxSharpLevel"] = 0.0; v["pxSharpDetail"] = 0.0; v["pxSharpTexDepth"] = 0.0
            v["pxSharpDeblock"] = 0.0; v["pxSharpDenoise"] = 0.0; v["pxSharpDeband"] = 0.0
            v["pxSharpShadow"] = 0.0; v["pxSharpVibrance"] = 0.0
            v["pxSharpSaturation"] = 0.5; v["pxSharpContrast"] = 0.5
            v["pxSharpBrightness"] = 0.5; v["pxSharpCoring"] = 0.0
            v["pxSharpGamut"] = 0; v["pxSharpToneMap"] = 0
        default: // NatÃ¼rlich
            v["pxSharpLevel"] = 1.0; v["pxSharpDetail"] = 0.55; v["pxSharpTexDepth"] = 0.0
            v["pxSharpSaturation"] = 0.5; v["pxSharpContrast"] = 0.5
            v["pxSharpBrightness"] = 0.5; v["pxSharpVibrance"] = 0.0
            v["pxSharpChroma"] = 0.0; v["pxSharpHalo"] = 0.06
            v["pxSharpGamut"] = 0; v["pxSharpToneMap"] = 0; v["pxSharpShadow"] = 0.0
        }
        v["pxSharpMode"] = m
        v["pxSharpBypass"] = false
        for (key, value) in v { d.set(value, forKey: key) }
        // Eigenes Profil dieses Modus zurueckholen, falls vorhanden.
        loadProfile(m)
    }
}

// MARK: - Schnellpanel Ã¼ber dem Stream

/// Schwebendes Bild-Panel. Schreibt direkt in die UserDefaults, die der
/// Renderer in jedem Frame neu liest â€” jede Ã„nderung ist sofort sichtbar,
/// ohne den Stream zu verlassen oder das Spiel zu schlieÃŸen.
struct PXQuickPicturePanel: View {
    @Binding var isPresented: Bool

    @AppStorage("pxSharpLevel") private var level: Double = 0.8
    @AppStorage("pxSharpDetail") private var detail: Double = 0.60
    @AppStorage("pxSharpShadow") private var shadow: Double = 0.12
    @AppStorage("pxSharpSaturation") private var saturation: Double = 0.5
    @AppStorage("pxSharpContrast") private var contrast: Double = 0.5
    @AppStorage("pxSharpBrightness") private var brightness: Double = 0.5
    @AppStorage("pxSharpGamut") private var gamut: Int = 0
    @AppStorage("pxSharpMode") private var mode: Int = 11
    @AppStorage("pxSharpMaster") private var master: Double = 1.0
    @AppStorage("pxSharpAutoEngine") private var autoEngine: Bool = true
    @AppStorage("pxSharpWBNote") private var wbNote: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Kopfzeile
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                Text("Bild")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                Text("wirkt sofort")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.4))
                Spacer()
                Button { isPresented = false } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.white.opacity(0.5))
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            // Schnellwahl
            Picker("Bildmodus", selection: $mode) {
                Text("OLED Referenz").tag(11)
                Text("QD-OLED").tag(12)
                if mode != 11 && mode != 12 {
                    Text("Eigener").tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
            .onChange(of: mode) { m in SharpnessRow.applyPreset(m) }

            HStack(spacing: 12) {
                Text("StÃ¤rke")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.8))
                Slider(value: $master, in: 0...1).tint(.white)
                Text(String(format: "%.0f%%", master * 100))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(width: 46, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 6)

            Toggle(isOn: $autoEngine) {
                Text("Bildautomatik")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.85))
            }
            .toggleStyle(.switch)
            .padding(.horizontal, 18)
            .padding(.bottom, 12)

            // Alle Einstellungen â€” dieselbe Ansicht wie in den Einstellungen,
            // nur Ã¼ber dem Spiel.
            ScrollView {
                PXSettingsClean()
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 22)
            }
        }
        .frame(maxWidth: 640, maxHeight: 680)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(white: 0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                )
        )
        .preferredColorScheme(.dark)
        .shadow(color: .black.opacity(0.6), radius: 30, y: 12)
    }
}

// MARK: - Konsolenkarte fÃ¼r den Startbildschirm

/// Grosse, zentrierte Karte mit rundem Verbinden-Knopf. Ein Ziel pro Karte,
/// ein Tipp genuegt -- bewusst wie die PlayStation-Startseite gehalten.
struct PXConsoleCard: View {
    let name: String
    let address: String
    let isPS5: Bool
    let isRegistered: Bool
    let onConnect: () -> Void
    let onWake: (() -> Void)?
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?

    var body: some View {
        VStack(spacing: 20) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .frame(width: 46, height: 46)
                    Text(isPS5 ? "5" : "4")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isRegistered ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(isRegistered ? "Bereit" : "Nicht registriert")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(address)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if onEdit != nil || onWake != nil {
                    Menu {
                        if let w = onWake { Button("Aufwecken", action: w) }
                        if let e = onEdit { Button("Bearbeiten", action: e) }
                        if let d = onDelete { Button("Entfernen", role: .destructive, action: d) }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button(action: onConnect) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.52, blue: 1.0),
                                                      Color(red: 0.08, green: 0.26, blue: 0.80)],
                                             startPoint: .topLeading,
                                             endPoint: .bottomTrailing))
                        .frame(width: 132, height: 132)
                        .shadow(color: Color.black.opacity(0.30), radius: 20, y: 10)
                    Image(systemName: "play.fill")
                        .font(.system(size: 46, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 5)
                }
            }
            .buttonStyle(PXPressStyle())

            Text("Antippen zum Verbinden")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: 400)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
        )
    }
}

struct PXPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - Sortierte Einstellungen fÃ¼r das Schnellpanel

/// Bewusst neu geordnet: erst was schaerfer macht, dann Farbe, dann Licht,
/// dann eine eigene Sektion fuer Regler, die das Bild auch verschlechtern
/// koennen -- mit Warnung. Ganz unten die Ausgabe.
struct PXSettingsClean: View {
    @AppStorage("pxSharpLevel") private var level: Double = 0.8
    @AppStorage("pxSharpDetail") private var detail: Double = 0.60
    @AppStorage("pxSharpTexDepth") private var texDepth: Double = 0.0
    @AppStorage("pxSharpClarity") private var clarity: Double = 0.0
    @AppStorage("pxSharpClearImage") private var clearImage: Double = 0.25
    @AppStorage("pxSharpDeconv") private var deconv: Double = 0.0
    @AppStorage("pxSharpHalo") private var halo: Double = 0.12
    @AppStorage("pxSharpCoring") private var coring: Double = 0.0
    @AppStorage("pxSharpChroma") private var chroma: Double = 0.0
    @AppStorage("pxSharpSaturation") private var saturation: Double = 0.5
    @AppStorage("pxSharpVibrance") private var vibrance: Double = 0.0
    @AppStorage("pxSharpContrast") private var contrast: Double = 0.5
    @AppStorage("pxSharpTemp") private var temp: Double = 0.5
    @AppStorage("pxSharpGamut") private var gamut: Int = 0
    @AppStorage("pxSharpHlBalance") private var hlBalance: Bool = true
    @AppStorage("pxSharpBrightness") private var brightness: Double = 0.37
    @AppStorage("pxSharpShadow") private var shadow: Double = 0.0
    @AppStorage("pxSharpAuto") private var auto: Bool = false
    @AppStorage("pxSharpAutoStrength") private var autoStrength: Double = 0.5
    @AppStorage("pxSharpAutoEngine") private var autoEngine: Bool = true
    @AppStorage("pxSharpDenoise") private var denoise: Double = 0.10
    @AppStorage("pxSharpDeblock") private var deblock: Double = 0.14
    @AppStorage("pxSharpDeband") private var deband: Double = 0.30
    @AppStorage("pxSharpLocalDim") private var localDim: Double = 0.0
    @AppStorage("pxSharpTvBrightness") private var tvBrightness: Bool = false
    @AppStorage("pxSharpPacing") private var pacing: Bool = true
    @AppStorage("pxSharpPaceHz") private var paceHz: Int = 60
    @AppStorage("pxSharpLockFps") private var lockFps: Int = 60
    @AppStorage("pxSharpDetailEarly") private var detailEarly: Bool = false
    @AppStorage("pxSharpHdrEnable") private var hdrEnable: Bool = false
    @AppStorage("pxSharpPanel2x") private var panel2x: Bool = false
    @AppStorage("pxSharpMetalFX") private var metalFX: Bool = true
    @AppStorage("pxSharpLutSize") private var lutSize: Int = 33
    @AppStorage("pxSharpDirSharp") private var dirSharp: Bool = true
    @AppStorage("pxSharpDiffuse") private var diffuse: Bool = false
    @AppStorage("pxSharpTemporal") private var temporal: Double = 0.0
    @AppStorage("pxSharpAccum") private var accum: Double = 0.0
    @AppStorage("pxSharpNeural") private var neural: Bool = false
    @AppStorage("pxSharpAiUpscale") private var aiUpscale: Bool = false
    @AppStorage("pxSharpBypass") private var bypass: Bool = false
    @AppStorage("pxAiUpMsgUI") private var aiMsg: String = ""
    @AppStorage("pxAiUpConvUI") private var aiConv: String = "0"
    @AppStorage("pxAiUpNetUI") private var aiNet: String = "0"
    @AppStorage("pxSharpShowDiag") private var showDiag: Bool = false
    @AppStorage("pxSharpMfxActive") private var mfxActive: String = "0"
    @AppStorage("pxSharpMfxFlip") private var mfxFlip: Int = 0
    @AppStorage("pxAudioEQ0") private var eq0: Double = 7.5
    @AppStorage("pxAudioEQ1") private var eq1: Double = 5.5
    @AppStorage("pxAudioEQ2") private var eq2: Double = -1.0
    @AppStorage("pxAudioEQ3") private var eq3: Double = 4.0
    @AppStorage("pxAudioEQ4") private var eq4: Double = 9.5
    @AppStorage("pxAudio3D") private var audio3D: Double = 0.20
    @AppStorage("pxAudioSpace") private var audioSpace: Double = 0.70
    @AppStorage("pxAudioBass") private var audioBass: Double = 0.50
    @AppStorage("pxAudioEQ90") private var audioEQ90: Double = 8.0
    @AppStorage("pxAudioPunch") private var audioPunch: Double = 0.35
    @AppStorage("pxAudioGain") private var audioGain: Double = 1.0
    @State private var requestedRes: String = "-"

    /// Was das Panel wirklich kann -- vom System, nicht von mir behauptet.
    private var deviceMaxHz: Int {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.compactMap { $0.screen.maximumFramesPerSecond }.max() ?? 0
    }
    @AppStorage("pxSharpStreamMbps") private var streamMbps: String = "â€”"
    @AppStorage("pxSharpFPS") private var liveFPS: String = "â€”"
    @AppStorage("pxRenderMs") private var liveRender: String = "â€”"
    @AppStorage("pxSharpStreamRes") private var streamRes: String = "â€”"
    @AppStorage("pxSharpStreamLoss") private var streamLoss: String = "â€”"

    // Codec und Bitrate liegen im Stream-Preferences-Profil, nicht in
    // einzelnen UserDefaults-Schluesseln -- deshalb eigener Zustand.
    @State private var codecIdx: Int = 1
    @State private var bitrateVal: Int = 30000
    @State private var resIdx: Int = 3

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 18) {

            // Leitung: die Zahlen, an denen man sofort sieht, was der Stream
            // gerade hergibt. Ganz oben, damit man nicht suchen muss.
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 12) {
                    Text("Leitung").font(.system(size: 13, weight: .semibold))
                    Text(streamMbps + " Mbit")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(streamColor)
                    Spacer()
                    Text(streamRes).font(.system(size: 11)).foregroundColor(.secondary)
                }
                HStack(spacing: 12) {
                    Text(liveFPS + " fps").font(.system(size: 11, design: .monospaced))
                    Text("Bild " + liveRender + " ms").font(.system(size: 11, design: .monospaced))
                    Text("Verlust " + streamLoss + " %").font(.system(size: 11, design: .monospaced))
                }
                .foregroundColor(.secondary)
                HStack(spacing: 12) {
                    Text("AuflÃ¶sung " + requestedRes + " â†’ " + streamRes)
                    Text("Pacing " + String(paceHz) + " Hz")
                    Text("GerÃ¤t max " + String(deviceMaxHz) + " Hz")
                    Text(mfxActive == "1" ? "MetalFX" : "Lanczos")
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
            )

            Toggle("Diagnose im Bild anzeigen", isOn: $showDiag)
            Text("Blendet die Messzeile oben links ein (Format, Aufloesung, Farbraum). Aus lassen, wenn nicht gebraucht - der Text liegt sonst ueber dem Bild.")
                .font(.caption)
                .foregroundColor(.secondary)

            // KI-Upscaler: eigener Block ganz oben, damit er sofort zu finden ist.
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $aiUpscale) {
                    Text("KI-Upscaler 2Ã— â€” schÃ¤rfere Texturen")
                        .font(.system(size: 15, weight: .semibold))
                }
                .toggleStyle(.switch)
                Text("Rechnet das Bild mit einem selbst trainierten Netz von 1080p auf 2160p hoch, bevor es auf das Panel kommt. Mehr echte Textur, aber 4Ã— Rechenarbeit â€” wenn es ruckelt, wieder aus.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("Vorher/Nachher: Rohbild zeigen (A/B)", isOn: $bypass)
                    .padding(.top, 4)
                Text("An = du siehst den unverÃ¤nderten Stream. Damit kannst du direkt umschalten und vergleichen.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(aiMsg.isEmpty ? "Tempo: noch nicht gemessen" : "Tempo: \(aiConv) ms Umwandlung + \(aiNet) ms Netz  Â·  \(aiMsg)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(aiMsg.contains("aus") ? .orange : .secondary)
                    .padding(.top, 2)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
            )
            .padding(.bottom, 10)

            pxHead("1 Â· SchÃ¤rfe und Detail", "Nur diese Regler machen das Bild schÃ¤rfer.")
            pxSlider("BildschÃ¤rfe (Kanten)", $level, 0...1, pct(level),
                     "Konturen und Text. Ab 85 % entstehen helle SÃ¤ume an Kanten.")
            Toggle("RichtungsschÃ¤rfe (NVIDIA-Prinzip)", isOn: $dirSharp)
            Text("SchÃ¤rft nur in der Richtung der stÃ¤rksten Kante statt rundum. Gemessen: mehr Detail bei weniger hellen SÃ¤umen. Ausschalten, wenn es kÃ¶rnig wirkt.")
                .font(.caption)
                .foregroundColor(.secondary)
            pxSlider("FarbschÃ¤rfe (Farbkanten)", $chroma, 0...1, pct(chroma),
                     "SchÃ¤rft nur die FARBE, nicht die Helligkeit. Die Farbe kommt im Stream mit halber AuflÃ¶sung â€” hier wird sie zurÃ¼ckgeholt. Wirkt auf farbige Kanten, Schilder, Text.")
            pxSlider("Texturdichte (Feinstruktur)", $detail, 0...1, pct(detail),
                     "Gras, Kies, Stoff, Metall. Der wichtigste Regler fÃ¼r Detail.")
            pxSlider("Texturtiefe (grobe Struktur)", $texDepth, 0...1, pct(texDepth),
                     "Mauerwerk, Fels, Bodenwellen. Zu hoch = fleckig.")
            pxSlider("Clear Image (Vor-SchÃ¤rfung 1080p)", $clearImage, 0...1, pct(clearImage),
                     "Gibt dem Hochskalieren echte Kanten. 20â€“30 % ist der gute Bereich.")
            pxSlider("Halo-Grenze", $halo, 0.05...0.90, pct(halo),
                     "Wie viel Ãœberschwinger erlaubt ist. Niedriger = sauberer, hÃ¶her = knackiger.")

            pxHead("2 Â· Farbe und Realismus", "FÃ¼r natÃ¼rliche Farben: alles hier auf neutral lassen.")
            pxSlider("SÃ¤ttigung", $saturation, 0.3...0.8, signed(saturation),
                     "0 % ist neutral. Mehr wird schnell kÃ¼nstlich.")
            pxSlider("Farbdynamik (nur blasse Farben)", $vibrance, 0...1, pct(vibrance),
                     "Hebt nur schwache Farben â€” wirkt natÃ¼rlicher als SÃ¤ttigung.")
            pxSlider("Kontrast", $contrast, 0.35...0.65, signedContrast(contrast),
                     "0 % ist neutral.")
            pxSlider("Farbtemperatur", $temp, 0.35...0.65,
                     String(format: "%.0f K", 6500 + (temp - 0.5) * 8000),
                     "6500 K ist der Referenz-WeiÃŸpunkt.")
            Picker("Farbumfang", selection: $gamut) {
                Text("BT.709 (realistisch)").tag(0)
                Text("DCI-P3 (krÃ¤ftiger)").tag(1)
            }
            Toggle("Wolken und WeiÃŸ neutral halten", isOn: $hlBalance)
            Text("Zieht nur die hellen FlÃ¤chen auf WeiÃŸ. Ohne das bleiben Wolken gelb-creme.")
                .font(.caption).foregroundColor(.secondary)

            pxHead("3 Â· Licht und Automatik", "Helligkeit und wie viel die App selbst regelt.")
            pxSlider("Helligkeit", $brightness, 0.35...0.65,
                     String(format: "%+.0f %%", (pow(2.0, (brightness - 0.5) * 1.6) - 1.0) * 100),
                     "0 % ist neutral. Bei zu hellem Bild 3â€“5 % darunter.")
            pxSlider("Schattendurchzeichnung", $shadow, 0...0.6, pct(shadow),
                     "Nur fÃ¼r dunkle Szenen. Ãœber 30 % wird das Bild flau.")
            Toggle("Automatik (Belichtung)", isOn: $auto)
            Text("Nimmt Ãœberbelichtung zurÃ¼ck und hellt dunkle Szenen leicht auf. Maximal Â±6 %.")
                .font(.caption).foregroundColor(.secondary)
            if auto {
                pxSlider("Automatik-StÃ¤rke", $autoStrength, 0.2...1.0, pct(autoStrength),
                         "50 % ist ein guter Wert. HÃ¶her greift stÃ¤rker ein.")
            }
            Toggle("Bildautomatik (Feinabgleich)", isOn: $autoEngine)
            Text("Kleine Korrekturen pro Szene: Lichter zurÃ¼ck, SchwÃ¤rzen leicht hoch, SchÃ¤rfe bei Rauschen runter. Bewusst klein gehalten.")
                .font(.caption).foregroundColor(.secondary)

            pxHead("4 Â· Kann das Bild verschlechtern", "Vorsicht: Diese Regler helfen nur bei schlechter Quelle.")
            Toggle("Neuronales Entrauschen (nur helle Szenen)", isOn: $neural)
            Text("Ein kleines, selbst trainiertes Netz entfernt das Kompressions-Korn in FlÃ¤chen â€” gemessen 34 % weniger bei gleicher SchÃ¤rfe. LÃ¤uft nur, wenn das Bild hell genug ist.")
                .font(.caption)
                .foregroundColor(.secondary)
            Toggle("Kantenbewahrte Entrauschung (Diffusion)", isOn: $diffuse)
            Text("GlÃ¤ttet nur dort, wo keine Kante ist â€” das Prinzip aus NVIDIAs Denoisern. Gemessen: Korn âˆ’12 %, Detail âˆ’6 %.")
                .font(.caption)
                .foregroundColor(.secondary)
            pxSlider("Zeitliche Akkumulation (echte Mehrbild-SchÃ¤rfe)", $accum, 0...0.85, pct(accum),
                     "Nutzt aus, dass die Kamera sich zwischen zwei Bildern um Bruchteile eines Pixels bewegt: 2â€“4 ausgerichtete Bilder ergeben echte zusÃ¤tzliche Abtastpunkte. Das ist der einzige Weg zu mehr AuflÃ¶sung, der nichts erfindet â€” kein ÃœberschÃ¤rfen, keine Halos. Bei schneller Bewegung greift der Ghosting-Schutz.")
            pxSlider("Zeitliches Entrauschen (Nacht)", $temporal, 0...0.9, pct(temporal),
                     "Mittelt das Bild Ã¼ber die Zeit â€” aber nur, wo sich nichts bewegt. Das ist das einzige Mittel gegen flackernde KompressionsblÃ¶cke bei niedriger Bitrate (nachts, 5â€“10 Mbit). Bei Bewegung bleibt alles scharf.")
            pxSlider("Rauschfilter", $denoise, 0...0.5, pct(denoise),
                     "Zu hoch = Textur verschwindet.")
            pxSlider("MPEG-BlÃ¶cke glÃ¤tten", $deblock, 0...0.5, pct(deblock),
                     "Zu hoch = matschig.")
            pxSlider("Sanfte VerlÃ¤ufe (Deband)", $deband, 0...1.2, pct(deband),
                     "Hilft gegen Streifen im Himmel. Zu hoch = Textur weg.")
            pxSlider("Klarheit (lokaler Kontrast)", $clarity, 0...1.2, pct(clarity),
                     "Mehr â€žPopâ€œ, aber flach und teuer in der Rechnung.")
            pxSlider("Lokales Dimming", $localDim, 0...1, pct(localDim),
                     "Hebt in Tests das Schwarz an. Meist aus lassen.")
            Toggle("TV-Helligkeit (dunkler machen)", isOn: $tvBrightness)

            pxHead("5 Â· Ausgabe", "Bildrate und Rechenlast.")
            Toggle("Frame Pacing", isOn: $pacing)
            Picker("Bildrate", selection: $paceHz) {
                Text("60 Hz").tag(60)
                Text("120 Hz").tag(120)
            }
            Picker("Bildtakt einrasten", selection: $lockFps) {
                Text("automatisch").tag(0)
                Text("60 fps").tag(60)
                Text("40 fps").tag(40)
                Text("30 fps").tag(30)
            }
            Text("Rastet die Anzeige auf ein festes Vielfaches des Bildschirmtakts ein. Bei 120 Hz sind 40 fps (120 Ã· 3) vÃ¶llig gleichmÃ¤ÃŸig â€” das wirkt deutlich flÃ¼ssiger als unregelmÃ¤ÃŸige 45. Bei ausgeschaltetem KI-Upscaler schafft â€žautomatischâ€œ wieder 60.")
                .font(.caption)
                .foregroundColor(.secondary)
            Toggle("Panel 0,83Ã— (weniger Rechenlast)", isOn: $panel2x)
            Toggle("FrÃ¼h schÃ¤rfen (halbe Rechenzeit, etwas weicher)", isOn: $detailEarly)
            Text("SchÃ¤rft bei 1080p vor dem Hochskalieren statt bei Panel-GrÃ¶ÃŸe: halbe Pixelzahl, halbe Rechenzeit. Kostet laut Messung rund 5 % KantenschÃ¤rfe.")
                .font(.caption)
                .foregroundColor(.secondary)
            Picker("Upscaler", selection: $metalFX) {
                Text("Lanczos (stabil)").tag(false)
                Text("MetalFX (kantenschÃ¤rfer)").tag(true)
            }
            Text("Lanczos ist der bewÃ¤hrte Weg. MetalFX ist Apples GPU-Scaler â€” er kann Kanten besser schÃ¤rfen, war aber bisher instabil. Wenn das Bild grau wird: zurÃ¼ck auf Lanczos.")
                .font(.caption)
                .foregroundColor(.secondary)

            pxHead("6 Â· Audio (EQ)", "Bass, PrÃ¤senz und 3D-Weite â€” wirkt auf KopfhÃ¶rer und Lautsprecher.")
            pxSlider("Bass-Shelf 100 Hz", $eq0, -18...18, String(format: "%+.1f dB", eq0),
                     "Hebt den ganzen Bassbereich an. Hochpass unter 35 Hz hÃ¤lt ihn trocken.")
            pxSlider("Bass 150 Hz", $eq1, -18...18, String(format: "%+.1f dB", eq1),
                     "Punch. Zu viel klingt boxig.")
            pxSlider("Mitten 600 Hz", $eq2, -18...18, String(format: "%+.1f dB", eq2),
                     "Gegen dumpfen Klang.")
            pxSlider("PrÃ¤senz 2,4 kHz", $eq3, -18...18, String(format: "%+.1f dB", eq3),
                     "Stimmen und Schritte ortbar.")
            pxSlider("HÃ¶hen 9 kHz", $eq4, -18...18, String(format: "%+.1f dB", eq4),
                     "Luft. Zu viel zischt.")
            pxSlider("Spiel-LautstÃ¤rke (Mix mit Spotify)", $audioGain, 0.25...2.0,
                     String(format: "%.0f %%", audioGain * 100),
                     "Regelt nur den Spielton: 25 % leiser, 100 % original, 200 % lauter. Spotify lÃ¤uft separat Ã¼ber die SystemlautstÃ¤rke.")
            pxSlider("Club 90 Hz", $audioEQ90, 0...18, String(format: "%+.1f dB", audioEQ90),
                     "Punch-Bereich zwischen Sub und 150 Hz: Club-Druck ohne Droehnen.")
            pxSlider("Bass-Punch", $audioPunch, 0...1, pct(audioPunch),
                     "Komprimiert nur den Bass: mehr Druck, weniger Droehnen.")
            pxSlider("Raum (mittendrin)", $audioSpace, 0...1, pct(audioSpace),
                     "Seitenanteil ~9 ms verzoegert: Klang von ringsum, Stimmen bleiben vorn. 30-45 % natuerlich.")
            pxSlider("Bass-Druck (Harmonik)", $audioBass, 0...1, pct(audioBass),
                     "3. Oberwelle des Mono-Basses: auf iPad-Lautsprechern hoerbarer Druck.")
            pxSlider("3D-Weite", $audio3D, 0...0.6, pct(audio3D),
                     "Stereo-Verbreiterung. Der Bass bleibt mono, damit nichts hohl wird.")

            pxHead("7 Â· GPU-Techniken", "Was moderne Karten kÃ¶nnen â€” als Option, soweit Ã¼bertragbar.")
            Picker("Upscaler (DLSS-Super-Resolution-Prinzip)", selection: $metalFX) {
                Text("Lanczos â€” bewÃ¤hrt").tag(false)
                Text("MetalFX â€” Apples KI-Scaler").tag(true)
            }
            Picker("Bildlage bei MetalFX", selection: $mfxFlip) {
                Text("normal").tag(0)
                Text("kopfÃ¼ber").tag(1)
                Text("seitenverkehrt").tag(2)
                Text("beides").tag(3)
            }
            Text("Metal-Texturen und Core Image zÃ¤hlen die Y-Achse verschieden â€” deshalb kann das Bild bei MetalFX kopfÃ¼ber stehen. Die passende Lage hier einmal einstellen; sie bleibt gespeichert.")
                .font(.caption)
                .foregroundColor(.secondary)
            Text("Bildet DLSS Super Resolution nach: rekonstruiert Kanten beim Hochskalieren. Lanczos ist stabil, MetalFX schÃ¤rfer â€” wird das Bild grau, zurÃ¼ck auf Lanczos.")
                .font(.caption)
                .foregroundColor(.secondary)
            Picker("Latenz-Modus (Reflex-Prinzip)", selection: $paceHz) {
                Text("60 Hz â€” 1:1 mit der Quelle").tag(60)
                Text("120 Hz â€” Bild frÃ¼her auf dem Glas").tag(120)
                Text("240 Hz â€” Maximum").tag(240)
            }
            Text("Reflex senkt die Latenz der Render-Pipeline. Bei uns entspricht das der Anzeige-Frequenz: 120 Hz zeigt jedes Bild bis zu 8 ms frÃ¼her.")
                .font(.caption)
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Nicht Ã¼bertragbar:").font(.caption).bold()
                Text("â€¢ Frame Generation braucht Bewegungsvektoren je Pixel â€” die liefert nur die Engine, nicht der Stream.")
                Text("â€¢ Ray Reconstruction braucht Raytracing-Daten. Der Stream enthÃ¤lt nur ein fertiges Bild.")
                Text("â€¢ 3D-Guided Rendering braucht Tiefe und Material-IDs.")
            }
            .font(.caption2)
            .foregroundColor(.secondary)

            pxHead("8 Â· Verbindung", "Gilt beim nÃ¤chsten Verbinden.")
            Picker("Codec", selection: $codecIdx) {
                Text("H.264 (kompatibel)").tag(0)
                Text("H.265 (bessere QualitÃ¤t)").tag(1)
                Text("H.265 + HDR (10 Bit)").tag(2)
            }
            .onChange(of: codecIdx) { v in
                var p = StreamPreferences.load()
                p.codec = v
                p.save()
            }
            Toggle("HDR erlauben (10 Bit, experimentell)", isOn: $hdrEnable)
                .onChange(of: hdrEnable) { on in
                    var p = StreamPreferences.load()
                    p.codec = on ? 2 : 1
                    p.save()
                    codecIdx = p.codec
                }
            Text("Nur mit PS5-HDR und einem HDR-Spiel. Wirkt beim nÃ¤chsten Verbinden. Bei einer Absturz-Schleife schaltet die App HDR nach 3 Fehlstarts selbst ab.")
                .font(.caption)
                .foregroundColor(.secondary)
            Picker("AuflÃ¶sung", selection: $resIdx) {
                Text("4K (3840Ã—2160, experimentell)").tag(4)
                Text("1080p").tag(3)
                Text("720p").tag(2)
                Text("540p").tag(1)
            }
            .onChange(of: resIdx) { v in
                var p = StreamPreferences.load()
                p.resolutionIndex = v
                p.save()
            }
            Stepper("Bitrate: \(bitrateVal) kbit", value: $bitrateVal, in: 2000...200000, step: 5000)
                .onChange(of: bitrateVal) { v in
                    var p = StreamPreferences.load()
                    p.bitrate = v
                    p.save()
                }
            Text("Die Konsole deckelt selbst â€” 30000 bis 50000 anfordern reicht. HÃ¶here Werte schaden nicht, bringen aber nichts.")
                .font(.caption)
                .foregroundColor(.secondary)

            PXProfileSection()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        }
        .onAppear {
            var p = StreamPreferences.load()
            if p.codec == 2 && !hdrEnable { p.codec = 1; p.save() }
            codecIdx = p.codec
            bitrateVal = p.bitrate == 0 ? 30000 : p.bitrate
            resIdx = p.resolutionIndex
            requestedRes = "\(p.resolution.width)Ã—\(p.resolution.height)"
        }
    }

    private var streamColor: Color {
        let v = Double(streamMbps.replacingOccurrences(of: ",", with: ".")) ?? 0
        if v <= 0 { return .secondary }
        if v < 12 { return .red }
        if v < 25 { return .orange }
        if v < 45 { return .yellow }
        return .green
    }

    private func pct(_ v: Double) -> String { String(format: "%.0f %%", v * 100) }
    private func signed(_ v: Double) -> String { String(format: "%+.0f %%", (v - 0.5) * 75) }
    private func signedContrast(_ v: Double) -> String { String(format: "%+.0f %%", (v - 0.5) * 40) }

    private func pxHead(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(t).font(.system(size: 15, weight: .semibold))
            Text(sub).font(.caption).foregroundColor(.secondary)
        }
        .padding(.top, 6)
    }

    private func pxSlider(_ title: String, _ value: Binding<Double>,
                          _ range: ClosedRange<Double>, _ display: String,
                          _ rule: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                Text(display).font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range)
            Text(rule).font(.caption2).foregroundColor(.secondary)
        }
    }
}

// MARK: - PX-Profile + PSN-Presence

enum PXProfileStore {
    static let doubleKeys = ["pxSharpLevel","pxSharpDetail","pxSharpDenoise","pxSharpDeband",
        "pxSharpDeblock","pxSharpClearImage","pxSharpChroma","pxSharpTexDepth","pxSharpCoring",
        "pxSharpHalo","pxSharpBrightness","pxSharpContrast","pxSharpShadow","pxSharpSaturation",
        "pxSharpVibrance","pxSharpTemp","pxAudioEQ0","pxAudioEQ1","pxAudioEQ2","pxAudioEQ3",
        "pxAudioEQ4","pxAudio3D"]
    static let intKeys = ["pxSharpLockFps","pxSharpPaceHz","pxSharpGamut"]
    static let boolKeys = ["pxSharpHlBalance","pxSharpAutoEngine","pxSharpMetalFX","pxSharpPacing"]
    static let listKey = "pxProfileNames"

    static func names() -> [String] { UserDefaults.standard.stringArray(forKey: listKey) ?? [] }

    static func save(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        let d = UserDefaults.standard
        var dict: [String: Any] = [:]
        for k in doubleKeys { dict[k] = d.double(forKey: k) }
        for k in intKeys { dict[k] = d.integer(forKey: k) }
        for k in boolKeys { dict[k] = d.bool(forKey: k) }
        d.set(dict, forKey: "pxProfile_\(n)")
        var list = names()
        if !list.contains(n) { list.append(n); d.set(list, forKey: listKey) }
    }

    static func apply(_ name: String) {
        let d = UserDefaults.standard
        guard let dict = d.dictionary(forKey: "pxProfile_\(name)") else { return }
        for k in doubleKeys {
            if let n = dict[k] as? NSNumber { d.set(n.doubleValue, forKey: k) }
            else if let v = dict[k] as? Double { d.set(v, forKey: k) }
        }
        for k in intKeys {
            if let n = dict[k] as? NSNumber { d.set(n.intValue, forKey: k) }
        }
        for k in boolKeys {
            if let n = dict[k] as? NSNumber { d.set(n.boolValue, forKey: k) }
        }
    }

    static func delete(_ name: String) {
        let d = UserDefaults.standard
        d.removeObject(forKey: "pxProfile_\(name)")
        var list = names(); list.removeAll { $0 == name }; d.set(list, forKey: listKey)
    }

    static func has(_ name: String) -> Bool {
        UserDefaults.standard.dictionary(forKey: "pxProfile_\(name)") != nil
    }

    static func autoMap() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: "pxAutoProfileMap"),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }

    static func setAuto(title: String, profile: String) {
        var m = autoMap(); m[title] = profile
        if let data = try? JSONEncoder().encode(m) {
            UserDefaults.standard.set(data, forKey: "pxAutoProfileMap")
        }
    }

    static func autoProfile(for title: String) -> String? { autoMap()[title] }
}

enum PSNPresence {
    /// Fragt die PSN-Presence des eingeloggten Accounts ab und liefert den laufenden Spieltitel.
    static func fetchCurrentGame(_ completion: @escaping (String?) -> Void) {
        let token = SecureStore.shared.authToken
        guard !token.isEmpty else { completion(nil); return }
        let hosts = ["us-prof.np.community.playstation.net",
                     "eu-prof.np.community.playstation.net"]
        func tryHost(_ i: Int) {
            guard i < hosts.count else { completion(nil); return }
            let urlString = "https://\(hosts[i])/userProfile/v1/users/me/profile2?fields=presence"
            guard let url = URL(string: urlString) else { completion(nil); return }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 8
            URLSession.shared.dataTask(with: req) { data, _, _ in
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let profile = json["profile"] as? [String: Any],
                      let presence = profile["presence"] as? [[String: Any]],
                      let games = presence.first?["gameTitleInfoList"] as? [[String: Any]],
                      let title = games.first?["titleName"] as? String,
                      !title.isEmpty else {
                    tryHost(i + 1)
                    return
                }
                DispatchQueue.main.async { completion(title) }
            }.resume()
        }
        tryHost(0)
    }
}

struct PXProfileSection: View {
    @State private var profileName: String = ""
    @State private var profileNames: [String] = PXProfileStore.names()
    @State private var presenceMsg: String = ""
    @State private var presenceTitle: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("9 Â· Profile").font(.system(size: 15, weight: .semibold))
                Text("Eigene Werte speichern, laden und mit dem laufenden Spiel verknÃ¼pfen.")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(.top, 6)

            HStack {
                TextField("Profilname (z. B. GTA Tag)", text: $profileName)
                    .textFieldStyle(.roundedBorder)
                Button("Speichern") {
                    PXProfileStore.save(profileName)
                    profileNames = PXProfileStore.names()
                }
                .buttonStyle(.borderedProminent)
            }

            ForEach(profileNames, id: \.self) { name in
                HStack {
                    Text(name).font(.system(size: 13))
                    Spacer()
                    Button("Laden") { PXProfileStore.apply(name) }
                        .buttonStyle(.bordered)
                    Button("LÃ¶schen") {
                        PXProfileStore.delete(name)
                        profileNames = PXProfileStore.names()
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }

            HStack {
                Button("Aktuelles Spiel erkennen") {
                    PSNPresence.fetchCurrentGame { t in
                        presenceTitle = t ?? ""
                        presenceMsg = t.map { "Erkannt: \($0)" } ?? "Kein Titel sichtbar (PSN-PrivatsphÃ¤re?)"
                    }
                }
                .buttonStyle(.bordered)
                if !presenceTitle.isEmpty {
                    Button("Mit Profil verknÃ¼pfen") {
                        let n = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !n.isEmpty else { presenceMsg = "Erst Profilnamen eingeben/speichern."; return }
                        PXProfileStore.setAuto(title: presenceTitle, profile: n)
                        presenceMsg = "VerknÃ¼pft: \(presenceTitle) â†’ \(n)"
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            Text(presenceMsg).font(.caption).foregroundColor(.secondary)
        }
    }
}
ROW_EOF


cat > ios/Pylux/Bridge/VideoDecoder.m <<'VDEC_CI_EOF'
// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// VideoToolbox-based H.264/HEVC decoder

#import "VideoDecoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <os/log.h>

static os_log_t g_vdec_log;

@interface PyluxVideoDecoder ()
@property (nonatomic, assign) VTDecompressionSessionRef session;
@property (nonatomic, assign) CMVideoFormatDescriptionRef formatDesc;
@property (nonatomic, assign) uint64_t presentationTimeStamp;
@property (nonatomic, strong) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, assign) uint64_t framesDecoded;
@property (nonatomic, assign) BOOL loggedFirstFrame;
@end

static void outputCallback(void *decompressionOutputRefCon,
                           void *sourceFrameRefCon,
                           OSStatus status,
                           VTDecodeInfoFlags infoFlags,
                           CVImageBufferRef imageBuffer,
                           CMTime presentationTimeStamp,
                           CMTime presentationDuration) {
    @autoreleasepool {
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
    // PXSharp 2032: HDR-Frames als PQ/BT.2020 taggen, sonst rechnet der
    // Renderer sie als SDR (ausgewaschen).
    if (dec.codec == PyluxVideoCodecH265HDR) {
        CVBufferSetAttachment(imageBuffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_2020,
                              kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(imageBuffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                              kCVAttachmentMode_ShouldPropagate);
    }
    dec.framesDecoded++;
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
    // Build 2048: Wenn Metal zeichnet (pxSharpAvSkip), wird die AV-Schicht
    // nicht mehr beliefert -- spart pro Frame einen Main-Queue-Aufruf.
    BOOL skipLayer = [[NSUserDefaults standardUserDefaults] boolForKey:@"pxSharpAvSkip"];
    if (layer && !skipLayer) {
        CMVideoFormatDescriptionRef fmtDesc = NULL;
        OSStatus err = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, imageBuffer, &fmtDesc);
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
            err = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, imageBuffer, true, NULL, NULL, fmtDesc, &timing, &sbuf);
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
    }
    }  // @autoreleasepool
}

@implementation PyluxVideoDecoder

+ (void)initialize {
    if (self == [PyluxVideoDecoder class]) {
        g_vdec_log = os_log_create("com.pylux.stream", "VideoDecoder");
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
        os_log(g_vdec_log, "[init] VideoDecoder %dx%d codec=%{public}@", width, height, codec == PyluxVideoCodecH265HDR ? @"HEVC-HDR" : (codec == PyluxVideoCodecH265 ? @"HEVC" : @"H264"));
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
    BOOL isH265 = (self.codec == PyluxVideoCodecH265 || self.codec == PyluxVideoCodecH265HDR);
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
        (id)kCVPixelBufferPixelFormatTypeKey: @(self.codec == PyluxVideoCodecH265HDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    VTDecompressionOutputCallbackRecord cb = { outputCallback, (__bridge void *)self };
    OSStatus err = VTDecompressionSessionCreate(kCFAllocatorDefault, self.formatDesc, NULL, (__bridge CFDictionaryRef)attrs, &cb, &_session);
    os_log(g_vdec_log, "[createSession] err=%d session=%p", (int)err, (void *)self.session);
    if (err != noErr) {
        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);
    } else {
        // Build 2036: RealTime-Modus -> VideoToolbox puffert weniger (weniger Decoder-Latenz).
        VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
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
    BOOL isH265 = (self.codec == PyluxVideoCodecH265 || self.codec == PyluxVideoCodecH265HDR);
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
    @autoreleasepool {
        PyluxVideoDecoder *dec = (__bridge PyluxVideoDecoder *)user;
        return [dec feedSample:buf size:buf_size framesLost:frames_lost frameRecovered:frame_recovered];
    }
}
VDEC_CI_EOF

cat > ios/Pylux/Bridge/ChiakiAudioOutputIOS.m <<'AUDIO_CI_EOF'
// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// PCM playback: Chiaki decodes Opus to int16; we buffer and feed AudioQueue (pull callback, ring buffer).
// PXSharp: echter 5-Band-Peaking-EQ + Stereo-3D-Weite im Audio-Callback.
// Die Werte kommen aus den Menue-Reglern (pxAudioEQ0..4 in dB, pxAudio3D 0..1).

#import "ChiakiAudioOutputIOS.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dispatch/dispatch.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <math.h>
#import <os/log.h>

#define RING_BYTES (512 * 1024)
#define NUM_AQ_BUFS 4
#define AQ_BUF_BYTES 4096
#define EQ_BANDS 5
#define EQ_MAX_CH 8

static os_log_t g_audio_log;

typedef struct {
    float b0[EQ_BANDS], b1[EQ_BANDS], b2[EQ_BANDS], a1[EQ_BANDS], a2[EQ_BANDS];
    float width;
    float space;        // 0..1 Haas/Raum: Seitenanteil verzoegert zumischen
    float bass;         // 0..1 Bass-Harmonik (auf kleinen Speakern hoerbar)
    float punch;        // 0..1 Bass-Kompressor (Club-Punch, kein Dröhnen)
    float preGain;      // Headroom gegen Clipping bei Bass-Boost
    float userGain;     // Nutzer-Lautstaerke des Spieltons (pxAudioGain, 0.25..2.0)
    float bassAlpha;    // Low-Pass fuer Bass-Mono (200 Hz)
    float hpB0, hpB1, hpB2, hpA1, hpA2; // Hochpass 35 Hz gegen Sub-Rumpe
    float x90b0, x90b1, x90b2, x90a1, x90a2; // 90-Hz-Punch-Band
    uint32_t channels;
} PyluxEqCfg;

typedef struct PyluxChiakiAudioOutput {
    AudioQueueRef aq;
    AudioQueueBufferRef bufs[NUM_AQ_BUFS];
    int n_bufs;
    uint32_t channels;
    uint32_t rate;
    uint8_t *ring;
    size_t ring_cap;
    size_t read_pos;
    size_t byte_count;
    pthread_mutex_t mtx;
    // EQ-Konfiguration (decode thread schreibt, audio thread liest)
    PyluxEqCfg cfg;
    float cfgDb[EQ_BANDS];
    float cfgDb90;
    // Filterzustand (nur audio thread)
    float z1[EQ_MAX_CH][EQ_BANDS];
    float z2[EQ_MAX_CH][EQ_BANDS];
    float z90_1[EQ_MAX_CH], z90_2[EQ_MAX_CH];
    float hpz1[EQ_MAX_CH], hpz2[EQ_MAX_CH]; // Hochpass-Zustand
    float lpL, lpR; // Bass-Mono-Tiefpass (nur audio thread)
    float sideRing[4096]; // Raum: ein Puffer, vier Reflexionen (9/17/27/41 ms)
    int sidePos;
    int tapS[4];
    float dampZ;          // Daempfung der Reflexionen
    float bassEnv;        // Huellkurve des Bass-Kompressors
    float atkA, relA;     // Attack/Release-Koeffizienten
} PyluxChiakiAudioOutput;

// Audio-Unterbrechung (z. B. Spotify uebernimmt): Queue pausieren und danach
// sauber wieder starten. Ohne das konnte ein Callback auf einer bereits
// abgebauten Queue landen -> Absturz.
static id g_interruptionObserver = nil;
static PyluxChiakiAudioOutput *g_interruptionAO = NULL;

static size_t ring_space(PyluxChiakiAudioOutput *a) {
    return a->ring_cap - a->byte_count;
}

// Biquad-Koeffizienten (RBJ Cookbook, Peaking EQ). Wird unter a->mtx gerufen.
static void eq_rebuild_locked(PyluxChiakiAudioOutput *a) {
    static const double freqs[EQ_BANDS] = {45.0, 150.0, 600.0, 2400.0, 9000.0};
    double fs = a->rate > 0 ? (double)a->rate : 48000.0;
    const double Q = 1.0;
    for (int i = 0; i < EQ_BANDS; i++) {
        double db = a->cfgDb[i];
        if (db > 18.0) db = 18.0;
        if (db < -18.0) db = -18.0;
        double A = pow(10.0, db / 40.0);
        double b0, b1, b2, a0, a1, a2;
        if (i == 0) {
            // Low-Shelf 100 Hz: hebt den ganzen Bassbereich an, statt eines
            // schmalen 45-Hz-Peaks (der klingt hohl/roehrend).
            double w0 = 2.0 * M_PI * 100.0 / fs;
            double cw = cos(w0);
            double alpha = sin(w0) / 2.0 * sqrt(2.0);
            double sq = 2.0 * sqrt(A) * alpha;
            b0 = A * ((A + 1.0) - (A - 1.0) * cw + sq);
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cw);
            b2 = A * ((A + 1.0) - (A - 1.0) * cw - sq);
            a0 = (A + 1.0) + (A - 1.0) * cw + sq;
            a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cw);
            a2 = (A + 1.0) + (A - 1.0) * cw - sq;
        } else {
            double w0 = 2.0 * M_PI * freqs[i] / fs;
            double alpha = sin(w0) / (2.0 * Q);
            b0 = 1.0 + alpha * A;
            b1 = -2.0 * cos(w0);
            b2 = 1.0 - alpha * A;
            a0 = 1.0 + alpha / A;
            a1 = -2.0 * cos(w0);
            a2 = 1.0 - alpha / A;
        }
        a->cfg.b0[i] = (float)(b0 / a0);
        a->cfg.b1[i] = (float)(b1 / a0);
        a->cfg.b2[i] = (float)(b2 / a0);
        a->cfg.a1[i] = (float)(a1 / a0);
        a->cfg.a2[i] = (float)(a2 / a0);
    }
    // 90-Hz-Punch-Band (Peaking, Q=1.2): der "Club"-Bereich zwischen Sub
    // und 150 Hz. Genau hier sitzt der Druck, ohne dass es draehnend wird.
    {
        double db = a->cfgDb90;
        if (db > 18.0) db = 18.0;
        if (db < -18.0) db = -18.0;
        double A = pow(10.0, db / 40.0);
        double w0 = 2.0 * M_PI * 90.0 / fs;
        double alpha = sin(w0) / (2.0 * 1.2);
        double cw = cos(w0);
        double b0 = 1.0 + alpha * A;
        double b1 = -2.0 * cw;
        double b2 = 1.0 - alpha * A;
        double a0 = 1.0 + alpha / A;
        double a1 = -2.0 * cw;
        double a2 = 1.0 - alpha / A;
        a->cfg.x90b0 = (float)(b0 / a0);
        a->cfg.x90b1 = (float)(b1 / a0);
        a->cfg.x90b2 = (float)(b2 / a0);
        a->cfg.x90a1 = (float)(a1 / a0);
        a->cfg.x90a2 = (float)(a2 / a0);
    }
    // Hochpass 35 Hz (Q=0.707): entfernt Sub-Rumpe, die den Bass aufblaeht.
    {
        double w0 = 2.0 * M_PI * 35.0 / fs;
        double alpha = sin(w0) / (2.0 * 0.70710678);
        double cw = cos(w0);
        double hb0 = (1.0 + cw) / 2.0;
        double hb1 = -(1.0 + cw);
        double hb2 = (1.0 + cw) / 2.0;
        double ha0 = 1.0 + alpha;
        double ha1 = -2.0 * cw;
        double ha2 = 1.0 - alpha;
        a->cfg.hpB0 = (float)(hb0 / ha0);
        a->cfg.hpB1 = (float)(hb1 / ha0);
        a->cfg.hpB2 = (float)(hb2 / ha0);
        a->cfg.hpA1 = (float)(ha1 / ha0);
        a->cfg.hpA2 = (float)(ha2 / ha0);
    }
    // KEIN Vorab-Absenken mehr: das hat den Bass um genau den Boost leiser
    // gemacht (+6 dB Bass, -6 dB Pre-Gain = netto 0). Stattdessen begrenzt
    // unten ein Soft-Limiter die Spitzen, damit nichts hart clippt.
    a->cfg.preGain = 1.0f;
    // Bass-Mono: Low-Pass bei 200 Hz (One-Pole).
    a->cfg.bassAlpha = (float)(1.0 - exp(-2.0 * M_PI * 200.0 / fs));
    a->cfg.channels = a->channels;
}

// Liest die Regler (decode thread, nicht Echtzeit) und aktualisiert nur bei Aenderung.
static void eq_update_from_defaults(PyluxChiakiAudioOutput *a) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    static const char *keys[EQ_BANDS] = {"pxAudioEQ0", "pxAudioEQ1", "pxAudioEQ2", "pxAudioEQ3", "pxAudioEQ4"};
    float db[EQ_BANDS];
    BOOL changed = NO;
    for (int i = 0; i < EQ_BANDS; i++) {
        db[i] = (float)[d doubleForKey:[NSString stringWithUTF8String:keys[i]]];
        if (fabsf(db[i] - a->cfgDb[i]) > 0.01f) changed = YES;
    }
    float w = (float)[d doubleForKey:@"pxAudio3D"];
    if (w < 0.0f) w = 0.0f;
    if (w > 1.0f) w = 1.0f;
    if (fabsf(w - a->cfg.width) > 0.005f) changed = YES;
    // 3D-Stufe: Raum (Haas) und Bass-Harmonik. Fehlt der Schluessel, bleibt
    // die Stufe aus -- das bisherige Klangbild aendert sich also nicht.
    NSNumber *spN = [d objectForKey:@"pxAudioSpace"];
    float sp = spN ? (float)spN.doubleValue : 0.55f;
    if (sp < 0.0f) sp = 0.0f;
    if (sp > 1.0f) sp = 1.0f;
    if (fabsf(sp - a->cfg.space) > 0.005f) changed = YES;
    NSNumber *bsN = [d objectForKey:@"pxAudioBass"];
    float bs = bsN ? (float)bsN.doubleValue : 0.35f;
    if (bs < 0.0f) bs = 0.0f;
    if (bs > 1.0f) bs = 1.0f;
    if (fabsf(bs - a->cfg.bass) > 0.005f) changed = YES;
    NSNumber *puN = [d objectForKey:@"pxAudioPunch"];
    float pu = puN ? (float)puN.doubleValue : 0.35f;
    if (pu < 0.0f) pu = 0.0f;
    if (pu > 1.0f) pu = 1.0f;
    if (fabsf(pu - a->cfg.punch) > 0.005f) changed = YES;
    NSNumber *q90 = [d objectForKey:@"pxAudioEQ90"];
    float db90 = q90 ? (float)q90.doubleValue : 8.0f;
    if (db90 < -18.0f) db90 = -18.0f;
    if (db90 > 18.0f) db90 = 18.0f;
    if (fabsf(db90 - a->cfgDb90) > 0.01f) changed = YES;
    float ug = (float)[d doubleForKey:@"pxAudioGain"];
    if (ug < 0.05f) ug = 1.0f;
    if (ug < 0.25f) ug = 0.25f;
    if (ug > 2.0f) ug = 2.0f;
    if (fabsf(ug - a->cfg.userGain) > 0.005f) changed = YES;
    if (!changed) return;

    pthread_mutex_lock(&a->mtx);
    for (int i = 0; i < EQ_BANDS; i++) a->cfgDb[i] = db[i];
    a->cfg.width = w;
    a->cfg.space = sp;
    a->cfg.bass = bs;
    a->cfg.punch = pu;
    a->cfgDb90 = db90;
    a->cfg.userGain = ug;
    eq_rebuild_locked(a);
    pthread_mutex_unlock(&a->mtx);
}

static void ring_push(PyluxChiakiAudioOutput *a, const void *data, size_t len) {
    eq_update_from_defaults(a);
    pthread_mutex_lock(&a->mtx);
    if (len > ring_space(a)) {
        os_log_with_type(g_audio_log, OS_LOG_TYPE_DEFAULT, "[ChiakiAudio] ring overflow, dropping %zu bytes", len);
        pthread_mutex_unlock(&a->mtx);
        return;
    }
    size_t w = (a->read_pos + a->byte_count) % a->ring_cap;
    size_t first = len;
    if (w + first > a->ring_cap)
        first = a->ring_cap - w;
    memcpy(a->ring + w, data, first);
    memcpy(a->ring, (const uint8_t *)data + first, len - first);
    a->byte_count += len;
    pthread_mutex_unlock(&a->mtx);
}

// Pop + Kopie der EQ-Konfiguration unter einem kurzen Lock (keine langen Blocks im Audio-Thread).
static size_t ring_pop_cfg(PyluxChiakiAudioOutput *a, void *dst, size_t max, PyluxEqCfg *cfg) {
    pthread_mutex_lock(&a->mtx);
    size_t n = max < a->byte_count ? max : a->byte_count;
    size_t first = n;
    if (a->read_pos + first > a->ring_cap)
        first = a->ring_cap - a->read_pos;
    memcpy(dst, a->ring + a->read_pos, first);
    memcpy((uint8_t *)dst + first, a->ring, n - first);
    a->read_pos = (a->read_pos + n) % a->ring_cap;
    a->byte_count -= n;
    *cfg = a->cfg;
    pthread_mutex_unlock(&a->mtx);
    return n;
}

static void ring_reset(PyluxChiakiAudioOutput *a) {
    pthread_mutex_lock(&a->mtx);
    a->read_pos = 0;
    a->byte_count = 0;
    pthread_mutex_unlock(&a->mtx);
    memset(a->z1, 0, sizeof(a->z1));
    memset(a->z2, 0, sizeof(a->z2));
    memset(a->hpz1, 0, sizeof(a->hpz1));
    memset(a->hpz2, 0, sizeof(a->hpz2));
    memset(a->z90_1, 0, sizeof(a->z90_1));
    memset(a->z90_2, 0, sizeof(a->z90_2));
    a->bassEnv = 0.0f;
    a->lpL = 0.0f;
    a->lpR = 0.0f;
}

// Chiaki calls settings from a worker thread; AVAudioSession and AudioQueue setup must run on the main thread.
static void run_on_main(void (^block)(void)) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

static void audio_teardown(PyluxChiakiAudioOutput *ao) {
    if (g_interruptionObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_interruptionObserver];
        g_interruptionObserver = nil;
    }
    g_interruptionAO = NULL;
    if (!ao->aq)
        return;
    AudioQueueStop(ao->aq, true);
    for (int i = 0; i < ao->n_bufs; i++) {
        if (ao->bufs[i]) {
            AudioQueueFreeBuffer(ao->aq, ao->bufs[i]);
            ao->bufs[i] = NULL;
        }
    }
    ao->n_bufs = 0;
    AudioQueueDispose(ao->aq, true);
    ao->aq = NULL;
    ring_reset(ao);
}

static inline float biquad(float x, float b0, float b1, float b2, float a1, float a2,
                           float *z1, float *z2) {
    float y = b0 * x + *z1;
    *z1 = b1 * x - a1 * y + *z2;
    *z2 = b2 * x - a2 * y;
    return y;
}

// Sanfter Limiter: unter 0.85 linear, darueber weich abgerundet (kein hartes Clipping).
static inline float softclip(float x) {
    const float t = 0.95f;
    if (x > t) return t + (1.0f - t) * tanhf((x - t) / (1.0f - t));
    if (x < -t) return -t - (1.0f - t) * tanhf((-x - t) / (1.0f - t));
    return x;
}

static inline int16_t clamp16(float v) {
    if (v > 1.0f) v = 1.0f;
    if (v < -1.0f) v = -1.0f;
    long r = lrintf(v * 32767.0f);
    if (r > 32767) r = 32767;
    if (r < -32768) r = -32768;
    return (int16_t)r;
}

static void audio_process(PyluxChiakiAudioOutput *a, int16_t *s, size_t frames, const PyluxEqCfg *cfg) {
    uint32_t ch = cfg->channels;
    if (ch < 1 || ch > EQ_MAX_CH) return;
    float widthGain = 1.0f + cfg->width * 1.5f; // 1.0 .. 2.5

    float pre = cfg->preGain > 0.01f ? cfg->preGain : 1.0f;
    float ug = cfg->userGain > 0.01f ? cfg->userGain : 1.0f;
    pre *= ug;
    float alpha = cfg->bassAlpha;
    if (alpha <= 0.0f || alpha > 1.0f) alpha = 0.02f;

    for (size_t n = 0; n < frames; n++) {
        if (ch >= 2) {
            float L = ((float)s[n * ch] / 32768.0f) * pre;
            float R = ((float)s[n * ch + 1] / 32768.0f) * pre;
            L = biquad(L, cfg->hpB0, cfg->hpB1, cfg->hpB2, cfg->hpA1, cfg->hpA2,
                       &a->hpz1[0], &a->hpz2[0]);
            R = biquad(R, cfg->hpB0, cfg->hpB1, cfg->hpB2, cfg->hpA1, cfg->hpA2,
                       &a->hpz1[1], &a->hpz2[1]);
            for (int b = 0; b < EQ_BANDS; b++) {
                L = biquad(L, cfg->b0[b], cfg->b1[b], cfg->b2[b], cfg->a1[b], cfg->a2[b],
                           &a->z1[0][b], &a->z2[0][b]);
                R = biquad(R, cfg->b0[b], cfg->b1[b], cfg->b2[b], cfg->a1[b], cfg->a2[b],
                           &a->z1[1][b], &a->z2[1][b]);
            }
            L = biquad(L, cfg->x90b0, cfg->x90b1, cfg->x90b2, cfg->x90a1, cfg->x90a2,
                       &a->z90_1[0], &a->z90_2[0]);
            R = biquad(R, cfg->x90b0, cfg->x90b1, cfg->x90b2, cfg->x90a1, cfg->x90a2,
                       &a->z90_1[1], &a->z90_2[1]);
            // Bass (<200 Hz) bleibt mono -- sonst wird er hohl/phasig ("roehrend").
            a->lpL += alpha * (L - a->lpL);
            a->lpR += alpha * (R - a->lpR);
            float lowM = (a->lpL + a->lpR) * 0.5f;
            // Bass-Punch: sanfte Kompression des Mono-Basses. Spitzen (Droehen)
            // werden gezogen, der Grundpegel bleibt -- mehr Druck, weniger Kiste.
            if (cfg->punch > 0.005f) {
                float bx = fabsf(lowM);
                float bcoef = (bx > a->bassEnv) ? a->atkA : a->relA;
                a->bassEnv += bcoef * (bx - a->bassEnv);
                const float thr = 0.20f;
                if (a->bassEnv > thr) {
                    float gr = powf(thr / a->bassEnv, 0.45f);
                    lowM *= gr * (1.0f + cfg->punch * 0.55f);
                }
            }
            float highL = L - a->lpL;
            float highR = R - a->lpR;
            float Mh = (highL + highR) * 0.5f;
            float Sh = (highL - highR) * 0.5f;
            L = lowM + Mh + Sh * widthGain;
            R = lowM + Mh - Sh * widthGain;
            // Raum: vier Reflexionen (9/17/27/41 ms) aus einem Ringpuffer.
            // Die spaeteren sind leiser und werden gedaempft -- Reflexionen
            // sind dunkler als der Direktschall. Das erzeugt das Gefuehl,
            // "im Raum" zu stehen, nicht nur breites Stereo.
            a->sideRing[a->sidePos] = Sh;
            if (cfg->space > 0.005f) {
                static const float rg[4] = {0.85f, 0.52f, 0.38f, 0.26f};
                float acc = 0.0f;
                for (int t = 0; t < 4; t++) {
                    int idx = a->sidePos - a->tapS[t];
                    if (idx < 0) idx += 4096;
                    acc += a->sideRing[idx] * rg[t];
                }
                a->dampZ += 0.45f * (acc - a->dampZ);
                float add = a->dampZ * cfg->space * 0.60f;
                L += add;
                R -= add;
            }
            if (++a->sidePos >= 4096) a->sidePos = 0;
            // Bass-Harmonik: aus dem Mono-Bass die 3. Oberwelle. Bewusst
            // schlank gehalten -- zu viel davon klingt "röhrig" (Kiste).
            if (cfg->bass > 0.005f) {
                float bh = lowM * lowM * lowM * 4.5f * cfg->bass;
                L += bh;
                R += bh;
            }
            L = softclip(L);
            R = softclip(R);
            s[n * ch] = clamp16(L);
            s[n * ch + 1] = clamp16(R);
            // Restliche Kanaele nur EQ (kein Width), falls je >2 geliefert wird.
            for (uint32_t c = 2; c < ch; c++) {
                float v = ((float)s[n * ch + c] / 32768.0f) * pre;
                for (int b = 0; b < EQ_BANDS; b++) {
                    v = biquad(v, cfg->b0[b], cfg->b1[b], cfg->b2[b], cfg->a1[b], cfg->a2[b],
                               &a->z1[c][b], &a->z2[c][b]);
                }
                s[n * ch + c] = clamp16(softclip(v));
            }
        } else {
            float v = ((float)s[n * ch] / 32768.0f) * pre;
            v = biquad(v, cfg->hpB0, cfg->hpB1, cfg->hpB2, cfg->hpA1, cfg->hpA2,
                       &a->hpz1[0], &a->hpz2[0]);
            for (int b = 0; b < EQ_BANDS; b++) {
                v = biquad(v, cfg->b0[b], cfg->b1[b], cfg->b2[b], cfg->a1[b], cfg->a2[b],
                           &a->z1[0][b], &a->z2[0][b]);
            }
            s[n * ch] = clamp16(softclip(v));
        }
    }
}

static void aq_output_callback(void *userdata, AudioQueueRef q, AudioQueueBufferRef buf) {
    PyluxChiakiAudioOutput *ao = userdata;
    // Nur die aktuell aktive Queue bedienen. Nach einem Abbau/Neuaufbau darf ein
    // alter Callback nicht mehr auf die dispose-te Queue schreiben.
    if (!ao || !q || ao->aq != q) return;
    UInt32 cap = buf->mAudioDataBytesCapacity;
    PyluxEqCfg cfg;
    size_t n = ring_pop_cfg(ao, buf->mAudioData, cap, &cfg);
    if (n < cap)
        memset((uint8_t *)buf->mAudioData + n, 0, cap - n);
    if (n > 0 && cfg.channels > 0) {
        size_t frames = n / (sizeof(int16_t) * cfg.channels);
        audio_process(ao, (int16_t *)buf->mAudioData, frames, &cfg);
    }
    buf->mAudioDataByteSize = cap;
    AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

void *ios_chiaki_audio_output_create(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_audio_log = os_log_create("com.pylux.stream", "ChiakiAudio");
    });
    PyluxChiakiAudioOutput *ao = calloc(1, sizeof(*ao));
    if (!ao)
        return NULL;
    ao->ring_cap = RING_BYTES;
    ao->ring = malloc(ao->ring_cap);
    if (!ao->ring) {
        free(ao);
        return NULL;
    }
    pthread_mutex_init(&ao->mtx, NULL);
    // Startwerte: neutral, bis der Decode-Thread die Regler liest.
    ao->cfg.width = 0.0f;
    return ao;
}

void ios_chiaki_audio_output_free(void *ptr) {
    if (!ptr)
        return;
    PyluxChiakiAudioOutput *ao = ptr;
    run_on_main(^{
        audio_teardown(ao);
    });
    pthread_mutex_destroy(&ao->mtx);
    free(ao->ring);
    free(ao);
}

void ios_chiaki_audio_output_settings(uint32_t channels, uint32_t rate, void *ptr) {
    PyluxChiakiAudioOutput *ao = ptr;
    if (!ao || channels < 1 || channels > 8 || rate < 8000)
        return;

    ao->channels = channels;
    ao->rate = rate;
    // Raum: vier Reflexionen (9/17/27/41 ms) aus einem Ringpuffer. Das ist
    // ein echtes fruehes Reflexionsmuster -- dadurch klingt es nach Raum
    // statt nur nach breitem Stereo.
    ao->tapS[0] = (int)(rate * 0.009);
    ao->tapS[1] = (int)(rate * 0.017);
    ao->tapS[2] = (int)(rate * 0.027);
    ao->tapS[3] = (int)(rate * 0.041);
    for (int t = 0; t < 4; t++) {
        if (ao->tapS[t] < 8) ao->tapS[t] = 8;
        if (ao->tapS[t] > 4095) ao->tapS[t] = 4095;
    }
    ao->sidePos = 0;
    ao->dampZ = 0.0f;
    memset(ao->sideRing, 0, sizeof(ao->sideRing));
    // Bass-Punch: 8 ms Attack, 150 ms Release.
    ao->atkA = 1.0f - expf(-1.0f / ((float)rate * 0.008f));
    ao->relA = 1.0f - expf(-1.0f / ((float)rate * 0.150f));
    ao->bassEnv = 0.0f;
    memset(ao->z90_1, 0, sizeof(ao->z90_1));
    memset(ao->z90_2, 0, sizeof(ao->z90_2));

    run_on_main(^{
        audio_teardown(ao);

        NSError *nserr = nil;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        // Reset session before reconfiguring; avoids paramErr -50 when category/options change mid-stream.
        [session setActive:NO error:nil];

        // MixWithOthers: Spotify darf parallel weiterlaufen (Spielton + Musik).
        // pxAudioMix (Default an) erlaubt das Abschalten per /set.
        NSNumber *mixNum = [[NSUserDefaults standardUserDefaults] objectForKey:@"pxAudioMix"];
        BOOL mix = mixNum ? mixNum.boolValue : YES;
        AVAudioSessionCategoryOptions opts = mix ? AVAudioSessionCategoryOptionMixWithOthers : 0;
        if (![session setCategory:AVAudioSessionCategoryPlayback withOptions:opts error:&nserr]) {
            os_log_with_type(g_audio_log, OS_LOG_TYPE_ERROR, "[ChiakiAudio] setCategory failed: %{public}@", nserr.localizedDescription);
        }
        [session setMode:AVAudioSessionModeMoviePlayback error:&nserr];
        [session setPreferredSampleRate:(double)rate error:&nserr];
        [session setPreferredIOBufferDuration:0.02 error:&nserr];
        if (![session setActive:YES error:&nserr])
            os_log_with_type(g_audio_log, OS_LOG_TYPE_ERROR, "[ChiakiAudio] setActive failed: %{public}@", nserr.localizedDescription);

        AudioStreamBasicDescription fmt;
        memset(&fmt, 0, sizeof(fmt));
        fmt.mSampleRate = rate;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mBitsPerChannel = 16;
        fmt.mChannelsPerFrame = channels;
        fmt.mBytesPerFrame = (fmt.mBitsPerChannel / 8) * channels;
        fmt.mFramesPerPacket = 1;
        fmt.mBytesPerPacket = fmt.mBytesPerFrame;

        OSStatus st = AudioQueueNewOutput(&fmt, aq_output_callback, ao, NULL, NULL, 0, &ao->aq);
        if (st != noErr) {
            os_log_with_type(g_audio_log, OS_LOG_TYPE_ERROR, "[ChiakiAudio] AudioQueueNewOutput failed: %d", (int)st);
            ao->aq = NULL;
            return;
        }

        ao->n_bufs = 0;
        for (int i = 0; i < NUM_AQ_BUFS; i++) {
            AudioQueueBufferRef b = NULL;
            st = AudioQueueAllocateBuffer(ao->aq, AQ_BUF_BYTES, &b);
            if (st != noErr || !b)
                break;
            memset(b->mAudioData, 0, AQ_BUF_BYTES);
            b->mAudioDataByteSize = AQ_BUF_BYTES;
            AudioQueueEnqueueBuffer(ao->aq, b, 0, NULL);
            ao->bufs[ao->n_bufs++] = b;
        }

        st = AudioQueueStart(ao->aq, NULL);
        if (st != noErr) {
            os_log_with_type(g_audio_log, OS_LOG_TYPE_ERROR, "[ChiakiAudio] AudioQueueStart failed: %d", (int)st);
        } else {
            os_log(g_audio_log, "[ChiakiAudio] stream started ch=%u rate=%u", channels, rate);
            g_interruptionAO = ao;
            if (g_interruptionObserver) {
                [[NSNotificationCenter defaultCenter] removeObserver:g_interruptionObserver];
            }
            g_interruptionObserver = [[NSNotificationCenter defaultCenter]
                addObserverForName:AVAudioSessionInterruptionNotification
                object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    PyluxChiakiAudioOutput *a = g_interruptionAO;
                    if (!a || !a->aq) return;
                    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
                    if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) {
                        AudioQueuePause(a->aq);
                    } else {
                        NSNumber *opt = note.userInfo[AVAudioSessionInterruptionOptionKey];
                        if (opt.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume) {
                            [[AVAudioSession sharedInstance] setActive:YES error:nil];
                            // Der Stream lief waehrend der Pause weiter: Ring leeren,
                            // sonst spielt der Ton danach dauerhaft Sekunden hinterher.
                            ring_reset(a);
                            AudioQueueFlush(a->aq);
                            AudioQueueStart(a->aq, NULL);
                        }
                    }
                }];
        }
    });
}

void ios_chiaki_audio_output_frame(int16_t *buf, size_t total_interleaved_samples, void *ptr) {
    PyluxChiakiAudioOutput *ao = ptr;
    if (!ao || !buf || total_interleaved_samples == 0)
        return;
    ring_push(ao, buf, total_interleaved_samples * sizeof(int16_t));
}

void ios_chiaki_opus_frame_bridge(int16_t *buf, size_t samples_per_channel, void *user) {
    PyluxChiakiAudioOutput *ao = user;
    if (!ao || !ao->channels || !buf || samples_per_channel == 0)
        return;
    ios_chiaki_audio_output_frame(buf, samples_per_channel * ao->channels, user);
}
AUDIO_CI_EOF

cat > ios/Pylux/Views/StreamView.swift <<'STREAMVIEW_CI_EOF'
// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Stream screen matching Android's StreamActivity

import SwiftUI
import UIKit
import os.log

private struct QuickCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

private let streamViewLog = OSLog(subsystem: "com.pylux.stream", category: "StreamView")

private func chiakiQuitReasonDescription(_ reason: Int32) -> String {
    switch reason {
    case 0: return "Stream stopped normally."
    case 1: return "Stopped."
    case 4: return "Stream connection lost. Check the network and try again."
    case 0x01000001: return "Session request failed (unknown reason)."
    case 0x01000002: return "Connection refused by console. It may be in use or not ready."
    case 0x01000003: return "Streaming is already in use on the console."
    case 0x01000004: return "The console ended streaming unexpectedly. Please wait and try again."
    case 0x02000001: return "Control connection failed (unknown)."
    case 0x02000002: return "Control connection refused. Check network settings."
    case 0x04000001: return "Stream connection timed out."
    default:
        return String(format: "Stream ended (code: 0x%08x).", UInt32(bitPattern: reason))
    }
}

enum DisplayMode: String, CaseIterable {
    case fit = "Fit"
    case zoom = "Zoom"
    case stretch = "Stretch"
}

struct StreamView: View {
    let connectInfo: StreamConnectInfo
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: StreamSession
    @State private var showOverlay = true
    @State private var showPXSettings = false
    @State private var latencyText = ""
    @State private var lastPresenceCheck: TimeInterval = 0
    @AppStorage("pxSharpLatencyHud") private var latencyHud = false
    @State private var displayMode: DisplayMode = .fit
    @State private var onScreenControls: Bool
    @State private var touchpadOnly: Bool
    @State private var showStats: Bool
    @State private var statsText: String = ""
    /// Previous cumulative dropped-frame total so the overlay can show drops *this tick*
    /// (per second) instead of a lifetime total. -1 = uninitialized.
    @State private var lastDroppedFrames: Int64 = -1
    @State private var showQuitAlert = false
    @State private var showErrorAlert = false
    @State private var errorMessage = ""
    @State private var showPinAlert = false
    @State private var pinIncorrect = false
    @State private var pinEntry = ""
    @State private var videoHostView: StreamVideoUIView?
    @State private var hideOverlayTask: Task<Void, Never>?
    @State private var pipClosedByUser = false
    @State private var pipIsPossible = false
    @StateObject private var donationCoordinator = DonationPromptCoordinator.shared

    init(connectInfo: StreamConnectInfo) {
        self.connectInfo = connectInfo
        // Build 2037: Verbindungsart sichtbar machen (LAN vs PSN).
        UserDefaults.standard.set(connectInfo.host.isEmpty ? "PSN" : connectInfo.host, forKey: "pxSharpHost")
        let prefs = StreamPreferences.load()
        let tpOnly = prefs.touchpadOnlyEnabled
        let fullOn = prefs.onScreenControlsEnabled
        _onScreenControls = State(initialValue: tpOnly ? false : fullOn)
        _touchpadOnly = State(initialValue: tpOnly)
        _showStats = State(initialValue: prefs.streamStatsOverlayEnabled)
        _session = StateObject(wrappedValue: StreamSession(connectInfo: connectInfo, input: StreamInput()))
    }

    private func persistStreamOverlayPreferences() {
        var p = StreamPreferences.load()
        p.onScreenControlsEnabled = onScreenControls
        p.touchpadOnlyEnabled = touchpadOnly
        p.streamStatsOverlayEnabled = showStats
        p.save()
    }

    private var isConnected: Bool {
        if case .connected = session.state { return true }
        return false
    }

    /// Single compact top row with short labels, e.g.
    /// "4.7 Mbps • PL 1.1% • DF/s 0 • 60 FPS • 90 ms • 1280×720".
    private func updateStats() {
        // ECHTE Bitrate immer in den Key schreiben -- frueher blieb dort ein
        // Testwert (2,5) stehen, die App hat dann Schaerfe weggenommen und
        // alle 6 s Keyframes angefordert.
        if isConnected, let m = session.metrics() {
            UserDefaults.standard.set(String(format: "%.1f", m.bitrateMbps), forKey: "pxSharpStreamMbps")
            // Latenz-Schaetzung: Controller + Encode + halber RTT + Decode + Frame + Display.
            let frame = 1000.0 / max(m.fps, 1)
            let est = 10.0 + 5.0 + m.rttMs * 0.5 + 5.0 + frame + 8.0
            latencyText = String(format: "LATENZ ~%.0f ms\nRTT %.0f · Frame %.0f · PL %.1f%%",
                                 est, m.rttMs, frame, m.packetLoss * 100)

            // Build 2037: Live-RTT/Loss wieder schreiben (Diagnose Bitrate/Route).
            let d = UserDefaults.standard
            d.set(m.rttMs, forKey: "pxRttMs")
            d.set(m.packetLoss, forKey: "pxLoss")
        }
        // No native read unless the overlay is actually showing — zero cost when off.
        guard showStats, isConnected, let m = session.metrics() else { return }
        let drops: Int64 = lastDroppedFrames < 0 ? 0 : max(0, Int64(m.droppedFrames) - lastDroppedFrames)
        lastDroppedFrames = Int64(m.droppedFrames)
        var parts: [String] = []
        parts.append(String(format: "%.1f Mbps", m.bitrateMbps))
        parts.append(String(format: "PL %.1f%%", m.packetLoss * 100.0))
        parts.append("DF/s \(drops)")
        parts.append(String(format: "%.0f FPS", m.fps))
        if m.rttMs > 0 { parts.append(String(format: "%.0f ms", m.rttMs)) }
        parts.append("\(m.width)×\(m.height)")
        statsText = parts.joined(separator: "   •   ")
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Full-screen video bounds; fit/zoom/stretch come only from AVLayerVideoGravity (matches Android
            // SurfaceView in a full-screen AspectRatioFrameLayout — a fixed 16:9 SwiftUI box made fit≈zoom for 16:9 streams).
            StreamVideoView(
                aspectRatio: CGFloat(connectInfo.videoWidth) / CGFloat(max(connectInfo.videoHeight, 1)),
                displayMode: displayMode
            ) { view in
                videoHostView = view
                session.attachToView(view)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .clipped()

            // Always show at least PS when full/touchpad controls are off (no tap-to-show overlay anymore).
            StreamTouchControlsOverlayRepresentable(
                mode: touchpadOnly ? .touchpadOnly : (onScreenControls ? .full : .psOnly),
                streamInput: session.input,
                onPSButtonPressed: {
                    showOverlay = true
                    scheduleHideOverlay()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .allowsHitTesting(true)

            // Performance stats overlay: single top-centered row. Stays visible while
            // toggled on and connected, independent of the auto-hiding control bar.
            if showStats, isConnected {
                VStack {
                    Text(statsText)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.4))
                        .cornerRadius(6)
                        .padding(.top, 1)
                        .allowsHitTesting(false)
                    Spacer()
                }
                .transition(.opacity)
            }

            // Latenz-HUD (optional, Standard aus) -- rein additiv.
            if latencyHud, isConnected, !latencyText.isEmpty {
                VStack {
                    HStack {
                        Text(latencyText)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.black.opacity(0.55))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(psBlue.opacity(0.35), lineWidth: 1)
                                    )
                            )
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.top, showStats ? 34 : 10)
                .padding(.leading, 14)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Bottom overlay bar (PlayStation-Kartenmenü)
            if showOverlay {
                VStack {
                    Spacer()
                    overlayBar
                }
                .transition(.move(edge: .bottom))
            }

            // Full-screen connecting overlay (above touch controls so STUN/holepunch is always visible)
            if case .connecting = session.state {
                ZStack {
                    Color.black.opacity(0.62)
                        .ignoresSafeArea()
                    VStack(spacing: 18) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(1.35)
                        Text(session.connectionPhase.isEmpty ? "Connecting…" : session.connectionPhase)
                            .font(.headline)
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Text("This can take a while on some networks.")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.72))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                }
                .allowsHitTesting(true)
            }

            // PIN entry in-stream (not .alert TextField, not fullScreenCover): those paths use separate UIKit
            // controllers that can force portrait and fight AppOrientationLock, then crash when rotating back.
            if showPinAlert {
                LoginPinEntryView(
                    pinIncorrect: pinIncorrect,
                    pinEntry: $pinEntry,
                    onSubmit: {
                        let pin = pinEntry
                        pinEntry = ""
                        showPinAlert = false
                        session.sendLoginPin(pin)
                    },
                    onCancel: {
                        pinEntry = ""
                        showPinAlert = false
                        session.pause()
                        dismiss()
                    }
                )
                .zIndex(20_000)
                .allowsHitTesting(true)
            }
        }
        // NavigationStack / fullScreenCover still propose safe-area-inset size to children; expand to physical edges
        // so zoom (resizeAspectFill) can use full width (Android SurfaceView is match_parent).
        .ignoresSafeArea()
        .statusBar(hidden: true)
        .onAppear {
            // Match Android StreamActivity userLandscape (async so presentation from parent is committed).
            DispatchQueue.main.async { AppOrientationLock.lockLandscapeForStream() }
            session.pipManager.pipClosedByUser = { [weak session] in
                session?.pause()
                pipClosedByUser = true
            }
            session.resume()
            scheduleHideOverlay()
        }
        .onChange(of: onScreenControls) { on in
            if on { touchpadOnly = false }
            if !on && !touchpadOnly { session.input.clearTouchOverlayState() }
            persistStreamOverlayPreferences()
        }
        .onChange(of: touchpadOnly) { on in
            if on { onScreenControls = false }
            if !on && !onScreenControls { session.input.clearTouchOverlayState() }
            persistStreamOverlayPreferences()
        }
        .onChange(of: showStats) { on in
            if on { lastDroppedFrames = -1 } // first tick reads 0, not the lifetime total
            persistStreamOverlayPreferences()
        }
        // Refresh the overlay once per second to match libchiaki's CONNECTIONQUALITY
        // cadence. The closure no-ops (no native read) unless the overlay is showing.
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            updateStats()
        }
        // Build 2042: Lebenszeichen fuer den Controller. Die App sendet den
        // Zustand sonst NUR bei Aenderung -- geht unterwegs ein Paket
        // verloren, bleibt die Konsole stumm, bis eine Taste den Zustand
        // aendert (z. B. Pause). 2x pro Sekunde kostet praktisch nichts.
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            if isConnected {
                session.input.resendMergedControllerStateIfNeeded()
            }
        }
        .onDisappear {
            session.input.clearTouchOverlayState()
            AppOrientationLock.unlockAfterStream()
            donationCoordinator.cancelScheduledOffer()
            donationCoordinator.flushStreamTime()
            if !session.pipManager.isActive {
                session.pause()
            }
        }
        .sheet(isPresented: $donationCoordinator.showPaywall) {
            DonationPaywallView()
        }
        .sheet(isPresented: $showPXSettings) {
            PXSettingsClean()
                .preferredColorScheme(.dark)
        }
        .onChange(of: session.menuRequestToken) { _ in
            // OPTIONS+SHARE chord fired -> surface the in-stream menu (auto-hides), same as a tap.
            showOverlay = true
            scheduleHideOverlay()
        }
        .onChange(of: session.state) { newState in
            switch newState {
            case .connected:
                if let view = videoHostView {
                    session.attachToView(view)
                }
                lastDroppedFrames = -1 // reset stats baseline for the new session
                donationCoordinator.markConnected()
                donationCoordinator.scheduleOfferIfEligible()
            case .quit(_, _):
                donationCoordinator.cancelScheduledOffer()
                donationCoordinator.flushStreamTime()
                showQuitAlert = true
            case .createError(let code, let message):
                donationCoordinator.cancelScheduledOffer()
                donationCoordinator.flushStreamTime()
                if let m = message, !m.isEmpty {
                    errorMessage = "\(m) (code \(code))"
                } else {
                    errorMessage = "Connection failed (code \(code))"
                }
                showErrorAlert = true
            case .loginPinRequest(let incorrect):
                donationCoordinator.cancelScheduledOffer()
                donationCoordinator.flushStreamTime()
                pinIncorrect = incorrect
                pinEntry = ""
                showPinAlert = true
            case .connecting:
                donationCoordinator.cancelScheduledOffer()
            default:
                break
            }
        }
        .alert("Stream Ended", isPresented: $showQuitAlert) {
            Button("OK") { dismiss() }
        } message: {
            if case .quit(let reason, let reasonStr) = session.state {
                let msg = reasonStr ?? chiakiQuitReasonDescription(reason)
                Text(msg)
            } else {
                Text("The stream has ended.")
            }
        }
        .alert("Connection Error", isPresented: $showErrorAlert) {
            Button("OK") { dismiss() }
        } message: {
            Text(errorMessage)
        }
        .onChange(of: showPinAlert) { show in
            if show {
                AppOrientationLock.lockLandscapeForStream()
            }
        }
        .onChange(of: pipClosedByUser) { closed in
            if closed { dismiss() }
        }
        .onReceive(session.pipManager.$isPossible) { possible in
            pipIsPossible = possible
        }
    }

    // MARK: - Overlay bar (matches Android's stream overlay: controls, display mode, disconnect)

    private var overlayBar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("OPTIONEN")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(2.2)
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showOverlay = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 12) {
                quickCard("Trennen", "power", .red) {
                    session.pause()
                    dismiss()
                }
                quickCard("Bild & Audio", "slider.horizontal.3", psBlue) {
                    showOverlay = false
                    showPXSettings = true
                }
                quickCard("Anzeige", "rectangle.arrowtriangle.2.inward", psBlue) {
                    switch displayMode {
                    case .fit: displayMode = .zoom
                    case .zoom: displayMode = .stretch
                    case .stretch: displayMode = .fit
                    }
                }
                quickCard("Steuerung", "gamecontroller.fill", psBlue) {
                    onScreenControls.toggle()
                }
                quickCard("Stats", "chart.bar.fill", psBlue) {
                    showStats.toggle()
                }
                quickCard("Latenz", "speedometer", psBlue) {
                    latencyHud.toggle()
                }
                if pipIsPossible {
                    quickCard("PiP", "pip.enter", psBlue) {
                        session.pipManager.startIfPossible()
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(Color(red: 0.03, green: 0.05, blue: 0.09).opacity(0.55))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [psBlue.opacity(0.55), Color.white.opacity(0.06)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1
                        )
                )
                .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
    }

    private var psBlue: Color { Color(red: 0.0, green: 0.44, blue: 0.82) }

    private func quickCard(_ title: String, _ icon: String, _ tint: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(LinearGradient(colors: [tint.opacity(0.32), tint.opacity(0.08)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 52, height: 52)
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(.white)
                }
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(height: 26)
            }
            .frame(width: 84)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(QuickCardStyle())
    }

    private func displayModeButton(_ mode: DisplayMode, icon: String) -> some View {
        Button {
            displayMode = mode
        } label: {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundColor(displayMode == mode ? .accentColor : .white.opacity(0.7))
                .frame(width: 48, height: 36)
        }
    }

    private func scheduleHideOverlay() {
        hideOverlayTask?.cancel()
        hideOverlayTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000) // 4 seconds, matches Android
            if !Task.isCancelled {
                withAnimation { showOverlay = false }
            }
        }
    }
}

// MARK: - Login PIN entry (in-stream overlay; avoids UIAlertController and fullScreenCover)

private struct LoginPinEntryView: View {
    let pinIncorrect: Bool
    @Binding var pinEntry: String
    let onSubmit: () -> Void
    let onCancel: () -> Void
    @State private var keyboardBottomInset: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.92)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Text(pinIncorrect ? "Incorrect PIN" : "Login PIN required")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(
                    pinIncorrect
                        ? "The PIN was incorrect. Enter the PIN shown on your console."
                        : "Enter the PIN displayed on your console."
                )
                .font(.body)
                .foregroundStyle(.white.opacity(0.88))
                .multilineTextAlignment(.center)
                TextField("PIN", text: $pinEntry)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 26, weight: .medium, design: .monospaced))
                    .padding(.vertical, 12)
                    .padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.15)))
                    .foregroundStyle(.white)
                    .frame(maxWidth: 280)
                    .onChange(of: pinEntry) { newValue in
                        let digits = String(newValue.filter(\.isNumber).prefix(4))
                        if digits != newValue {
                            pinEntry = digits
                        }
                    }
                HStack(spacing: 24) {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .foregroundStyle(.white)
                    Button("Submit", action: onSubmit)
                        .buttonStyle(.borderedProminent)
                        .disabled(pinEntry.count != 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 28)
            .padding(.top, 52)
            .padding(.bottom, 20 + keyboardBottomInset)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            let inset = keyboardBottomOverlap(keyboardFrameScreen: frame)
            withAnimation(.easeOut(duration: duration)) {
                keyboardBottomInset = inset
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: duration)) {
                keyboardBottomInset = 0
            }
        }
    }

    private func keyboardBottomOverlap(keyboardFrameScreen: CGRect) -> CGFloat {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow })
        else {
            return max(0, UIScreen.main.bounds.height - keyboardFrameScreen.minY)
        }
        let kbInWindow = window.convert(keyboardFrameScreen, from: nil)
        return max(0, window.bounds.maxY - kbInWindow.minY)
    }
}
STREAMVIEW_CI_EOF

cat > ios/Pylux/Bridge/ChiakiSessionBridge.m <<'BRIDGE_CI_EOF'
// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// ObjC bridge to Chiaki session API for iOS

#import "ChiakiSessionBridge.h"
#import "PyluxChiakiLog.h"
#import <dispatch/dispatch.h>
#include <chiaki/config.h>
#include <chiaki/session.h>
#include <chiaki/ios_bridge_helpers.h>
#include <chiaki/log.h>
#include <chiaki/common.h>
#include <chiaki/controller.h>
#if CHIAKI_LIB_ENABLE_OPUS
#include <chiaki/opusdecoder.h>
#import "ChiakiAudioOutputIOS.h"
#endif
#include <stdlib.h>
#include <string.h>
#include <os/log.h>

static os_log_t s_log;

typedef struct {
    ChiakiSession *session;  // Separately allocated via chiaki_session_get_sizeof()
    ChiakiLog *log;
    char *host_copy;
    /// chiaki_session_init stores these pointers on ChiakiSession for cloud BIG; must live until bridge_free.
    char *cloud_launch_spec_copy;
    char *cloud_handshake_key_copy;
    ChiakiSessionBridgeEventCallback event_cb;
    void *event_user;
    uint8_t last_haptic_amp; // throttles the haptics->rumble bridge (emit only on change)
    uint16_t haptic_same_amp_frames; // consecutive frames suppressed by the throttle
    bool (*video_sample_cb)(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user);
    void *video_sample_cb_user;
#if CHIAKI_LIB_ENABLE_OPUS
    ChiakiOpusDecoder opus_decoder;
    void *audio_output;
    bool use_opus_audio; // Remote Play, PS Now, PS Cloud — same Opus → PCM sink (lib handles PS Cloud reassembly)
#endif
} iOSChiakiSession;

static void log_cb(ChiakiLogLevel level, const char *msg, void *user)
{
    (void)user;
    // Use DEFAULT (not INFO) so messages are persisted and visible via idevicesyslog.
    // INFO messages are dropped by the OS unless a logging profile is installed.
    os_log_type_t type = OS_LOG_TYPE_DEFAULT;
    if (level == CHIAKI_LOG_ERROR)
        type = OS_LOG_TYPE_ERROR;
    os_log_with_type(s_log, type, "%{public}s", msg ? msg : "");

    // PXSharp 2030: Log mitlesen, damit /log den Sitzungsfehler zeigt
    // (z. B. "avcap failed to initialize video"). Max. 16 KB, aeltere Zeilen fallen raus.
    static NSObject *pxLogLock = nil;
    static dispatch_once_t pxOnce;
    dispatch_once(&pxOnce, ^{ pxLogLock = [NSObject new]; });
    NSString *line = [NSString stringWithFormat:@"[%d] %s\n", (int)level, msg ? msg : ""];
    @synchronized (pxLogLock) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSString *cur = [d stringForKey:@"pxLogTail"] ?: @"";
        cur = [cur stringByAppendingString:line];
        if (cur.length > 16000)
            cur = [cur substringFromIndex:cur.length - 16000];
        [d setObject:cur forKey:@"pxLogTail"];
    }
}

static void event_cb_chiaki(ChiakiEvent *event, void *user)
{
    iOSChiakiSession *s = (iOSChiakiSession *)user;
    if (!s->event_cb)
        return;
    ChiakiSessionBridgeEvent bridge_event = { 0 };
    bridge_event.type = (ChiakiSessionBridgeEventType)event->type;
    switch (event->type) {
        case CHIAKI_EVENT_QUIT:
            bridge_event.quit_reason = (int)event->quit.reason;
            bridge_event.quit_reason_str = event->quit.reason_str;
            break;
        case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
            bridge_event.login_pin_incorrect = event->login_pin_request.pin_incorrect;
            break;
        case CHIAKI_EVENT_RUMBLE:
            bridge_event.rumble_left = event->rumble.left;
            bridge_event.rumble_right = event->rumble.right;
            break;
        case CHIAKI_EVENT_REGIST:
            bridge_event.regist_target = (int)event->host.target;
            memcpy(bridge_event.regist_server_mac, event->host.server_mac, 6);
            memcpy(bridge_event.regist_server_nickname, event->host.server_nickname, sizeof(bridge_event.regist_server_nickname));
            memcpy(bridge_event.regist_rp_regist_key, event->host.rp_regist_key, 16);
            bridge_event.regist_rp_key_type = event->host.rp_key_type;
            memcpy(bridge_event.regist_rp_key, event->host.rp_key, 16);
            break;
        case CHIAKI_EVENT_TRIGGER_EFFECTS:
            bridge_event.trigger_type_left = event->trigger_effects.type_left;
            bridge_event.trigger_type_right = event->trigger_effects.type_right;
            memcpy(bridge_event.trigger_left, event->trigger_effects.left, sizeof(bridge_event.trigger_left));
            memcpy(bridge_event.trigger_right, event->trigger_effects.right, sizeof(bridge_event.trigger_right));
            break;
        case CHIAKI_EVENT_HAPTIC_INTENSITY:
        case CHIAKI_EVENT_TRIGGER_INTENSITY:
            // Console's per-session DualSense intensity settings; Swift scales
            // rumble amplitude / trigger effects with these (matching Qt).
            bridge_event.effect_intensity = (int)event->intensity;
            break;
        default:
            // Other DualSense feedback (LED, PLAYER_INDEX, MOTION_RESET) isn't
            // surfaced yet; the bridge event type still maps 1:1 with
            // ChiakiEventType so Swift can see them if needed.
            break;
    }
    s->event_cb(&bridge_event, s->event_user);
}

static bool video_sample_cb_stub(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user)
{
    (void)buf;
    (void)buf_size;
    (void)frames_lost;
    (void)frame_recovered;
    iOSChiakiSession *s = (iOSChiakiSession *)user;
    if (s->video_sample_cb)
        return s->video_sample_cb(buf, buf_size, frames_lost, frame_recovered, s->video_sample_cb_user);
    return true; // consume to avoid keyframe request
}

// RP-Prohibit: Die PS5 lehnt die Sitzung ab (z. B. weil bereits ein Stream laeuft).
// Ohne diesen Callback ruft ctrl_connect einen NULL-Zeiger auf -> Sprung nach 0 -> Absturz.
static void cantdisplay_cb_stub(void *user, bool cant_display)
{
    iOSChiakiSession *s = (iOSChiakiSession *)user;
    if (!s)
        return;
    os_log_with_type(s_log, OS_LOG_TYPE_ERROR,
                     "[ChiakiSessionBridge] RP-Prohibit: Konsole verweigert die Verbindung (cant=%d)",
                     cant_display ? 1 : 0);
    [[NSUserDefaults standardUserDefaults]
        setObject:(cant_display ? @"Die PS5 verweigert die Verbindung (RP-Prohibit). Laeuft bereits ein anderer Stream?"
                                : @"")
           forKey:@"pxProhibitMsg"];
}

static int codec_from_int(int c)
{
    switch (c) {
        case 1: return CHIAKI_CODEC_H265;
        case 2: return CHIAKI_CODEC_H265_HDR;
        default: return CHIAKI_CODEC_H264;
    }
}

int chiaki_session_bridge_init(void)
{
    static dispatch_once_t once;
    static int init_err = 0;
    dispatch_once(&once, ^{
        s_log = os_log_create("com.pylux.stream", "ChiakiSessionBridge");
        init_err = (int)chiaki_lib_init();
    });
    return init_err;
}

ChiakiSessionRef chiaki_session_bridge_create(const ChiakiSessionBridgeConnectInfo *connect_info,
                                               ChiakiSessionBridgeEventCallback event_cb,
                                               void *event_user,
                                               int *err_code)
{
    if (err_code)
        *err_code = 0;
    if (!connect_info || !connect_info->host)
        return NULL;
    int err = chiaki_session_bridge_init();
    if (err != 0) {
        if (err_code) *err_code = err;
        return NULL;
    }
    // PXSharp 2028: LaunchSpec-Felder zur Laufzeit ueberschreibbar (4K-Test).
    // Die Werte kommen aus /set (pxLaunch*) und werden bei jedem Verbinden gelesen.
    {
        extern void px_launch_override(int idx, const char *val);
        NSUserDefaults *pd = [NSUserDefaults standardUserDefaults];
        px_launch_override(0, [[pd stringForKey:@"pxLaunchEnc"] UTF8String]);
        px_launch_override(1, [[pd stringForKey:@"pxLaunchModel"] UTF8String]);
        px_launch_override(2, [[pd stringForKey:@"pxLaunchPlatform"] UTF8String]);
        px_launch_override(3, [[pd stringForKey:@"pxLaunchMode"] UTF8String]);
        px_launch_override(4, [[pd stringForKey:@"pxLaunchHdr"] UTF8String]);
        px_launch_override(4, [[pd stringForKey:@"pxLaunchScore"] UTF8String]);
    }
    iOSChiakiSession *s = (iOSChiakiSession *)calloc(1, sizeof(iOSChiakiSession));
    if (!s) {
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    s->host_copy = strdup(connect_info->host);
    if (!s->host_copy) {
        free(s);
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    // Allocate using the library's own sizeof to avoid struct layout mismatch
    s->session = (ChiakiSession *)calloc(1, chiaki_session_get_sizeof());
    if (!s->session) {
        free(s->host_copy);
        free(s);
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    s->log = (ChiakiLog *)malloc(sizeof(ChiakiLog));
    if (!s->log) {
        free(s->session);
        free(s->host_copy);
        free(s);
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    pylux_chiaki_log_init(s->log, log_cb, NULL);

    ChiakiConnectInfo ci = { 0 };
    ci.ps5 = connect_info->ps5;
    ci.host = s->host_copy;
    memcpy(ci.regist_key, connect_info->regist_key, sizeof(ci.regist_key));
    memcpy(ci.morning, connect_info->morning, sizeof(ci.morning));
    ci.video_profile.width = connect_info->video_width;
    ci.video_profile.height = connect_info->video_height;
    ci.video_profile.max_fps = connect_info->video_max_fps;
    ci.video_profile.bitrate = connect_info->video_bitrate;
    ci.video_profile.codec = (ChiakiCodec)codec_from_int(connect_info->video_codec);
    ci.enable_dualsense = connect_info->enable_dualsense;
    ci.video_profile_auto_downgrade = true;
    ci.audio_video_disabled = CHIAKI_NONE_DISABLED;
    ci.holepunch_session = (ChiakiHolepunchSession)connect_info->holepunch_session;
    ci.auto_regist = connect_info->auto_regist;
    memcpy(ci.psn_account_id, connect_info->psn_account_id, sizeof(ci.psn_account_id));

    // Cloud streaming fields (matching Android chiaki-jni.c).
    // Session keeps pointers to launch_spec / handshake_key — do NOT free until after chiaki_session_fini.
    ci.service_type = (ChiakiServiceType)connect_info->service_type;
    s->cloud_launch_spec_copy = connect_info->cloud_launch_spec ? strdup(connect_info->cloud_launch_spec) : NULL;
    s->cloud_handshake_key_copy = connect_info->cloud_handshake_key ? strdup(connect_info->cloud_handshake_key) : NULL;
    if ((connect_info->cloud_launch_spec && !s->cloud_launch_spec_copy)
        || (connect_info->cloud_handshake_key && !s->cloud_handshake_key_copy)) {
        free(s->cloud_launch_spec_copy);
        free(s->cloud_handshake_key_copy);
        free(s->log);
        free(s->session);
        free(s->host_copy);
        free(s);
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    char *cloud_session_id_copy = connect_info->cloud_session_id ? strdup(connect_info->cloud_session_id) : NULL;
    if (connect_info->cloud_session_id && !cloud_session_id_copy) {
        free(s->cloud_launch_spec_copy);
        free(s->cloud_handshake_key_copy);
        s->cloud_launch_spec_copy = NULL;
        s->cloud_handshake_key_copy = NULL;
        free(s->log);
        free(s->session);
        free(s->host_copy);
        free(s);
        if (err_code) *err_code = CHIAKI_ERR_MEMORY;
        return NULL;
    }
    ci.cloud_launch_spec = s->cloud_launch_spec_copy;
    ci.cloud_handshake_key = s->cloud_handshake_key_copy;
    ci.cloud_session_id = cloud_session_id_copy;
    ci.cloud_port = connect_info->cloud_port;
    ci.cloud_psn_wrapper_type = connect_info->cloud_psn_wrapper_type;
    ci.cloud_mtu_in = connect_info->cloud_mtu_in;
    ci.cloud_mtu_out = connect_info->cloud_mtu_out;
    ci.cloud_rtt_us = connect_info->cloud_rtt_us;

    ChiakiErrorCode ec = chiaki_session_init(s->session, &ci, s->log);

    if (cloud_session_id_copy)
        free(cloud_session_id_copy);

    if (ec != CHIAKI_ERR_SUCCESS) {
        free(s->cloud_launch_spec_copy);
        free(s->cloud_handshake_key_copy);
        s->cloud_launch_spec_copy = NULL;
        s->cloud_handshake_key_copy = NULL;
        free(s->log);
        free(s->session);
        free(s->host_copy);
        free(s);
        if (err_code) *err_code = (int)ec;
        return NULL;
    }
    s->event_cb = event_cb;
    s->event_user = event_user;
    chiaki_session_set_event_cb_ex(s->session, event_cb_chiaki, s);
    chiaki_session_set_video_sample_cb_ex(s->session, video_sample_cb_stub, s);

    /* Display-Sink: ohne cantdisplay_cb springt ctrl_connect bei RP-Prohibit nach 0. */
    ChiakiCtrlDisplaySink px_display_sink = { 0 };
    px_display_sink.user = s;
    px_display_sink.cantdisplay_cb = cantdisplay_cb_stub;
    chiaki_session_ctrl_set_display_sink(s->session, &px_display_sink);

#if CHIAKI_LIB_ENABLE_OPUS
    /* ChiakiOpusDecoder + ios_chiaki_audio_output: header_cb configures Opus; frame_cb receives raw packets (codec 5).
     * PS Cloud vs other modes differ inside lib/audioreceiver.c only; the session audio_sink contract is the same. */
    s->use_opus_audio = false;
    s->audio_output = ios_chiaki_audio_output_create();
    if (!s->audio_output) {
        os_log_with_type(s_log, OS_LOG_TYPE_ERROR, "Audio: failed to alloc output (service_type=%d)", connect_info->service_type);
    } else {
        chiaki_opus_decoder_init(&s->opus_decoder, s->log);
        s->opus_decoder.cb_user = s->audio_output;
        s->opus_decoder.settings_cb = ios_chiaki_audio_output_settings;
        s->opus_decoder.frame_cb = ios_chiaki_opus_frame_bridge;
        ChiakiAudioSink audio_sink;
        chiaki_opus_decoder_get_sink(&s->opus_decoder, &audio_sink);
        chiaki_session_set_audio_sink_ex(s->session, &audio_sink);
        s->use_opus_audio = true;
        os_log(s_log, "Audio: ChiakiOpusDecoder + queue (service_type=%d)", connect_info->service_type);
    }
#endif

    return (ChiakiSessionRef)s;
}

void chiaki_session_bridge_free(ChiakiSessionRef ref)
{
    if (!ref) return;
    iOSChiakiSession *s = (iOSChiakiSession *)ref;
    if (s->session) {
        chiaki_session_fini(s->session);
        free(s->session);
    }
    free(s->cloud_launch_spec_copy);
    free(s->cloud_handshake_key_copy);
#if CHIAKI_LIB_ENABLE_OPUS
    if (s->use_opus_audio && s->audio_output) {
        chiaki_opus_decoder_fini(&s->opus_decoder);
        ios_chiaki_audio_output_free(s->audio_output);
    }
#endif
    free(s->log);
    free(s->host_copy);
    free(s);
}

int chiaki_session_bridge_start(ChiakiSessionRef ref)
{
    if (!ref)
        return CHIAKI_ERR_UNINITIALIZED;
    iOSChiakiSession *s = (iOSChiakiSession *)ref;
    return (int)chiaki_session_start(s->session);
}

int chiaki_session_bridge_stop(ChiakiSessionRef ref)
{
    if (!ref) return CHIAKI_ERR_UNINITIALIZED;
    return (int)chiaki_session_stop(((iOSChiakiSession *)ref)->session);
}

int chiaki_session_bridge_join(ChiakiSessionRef ref)
{
    if (!ref) return CHIAKI_ERR_UNINITIALIZED;
    return (int)chiaki_session_join(((iOSChiakiSession *)ref)->session);
}

int chiaki_session_bridge_set_controller_state(ChiakiSessionRef ref, const void *state)
{
    if (!ref || !state) return CHIAKI_ERR_INVALID_DATA;
    return (int)chiaki_session_set_controller_state(((iOSChiakiSession *)ref)->session, (ChiakiControllerState *)state);
}

// When enable_dualsense is on, a PS5 delivers rumble as DualSense HAPTIC AUDIO
// frames (not classic rumble packets). We aren't playing rich DualSense body
// haptics here, but to avoid losing rumble entirely we convert the haptic PCM to
// a single amplitude (same approach as the Qt client) and re-emit it as a normal
// Rumble bridge event, so the existing Swift rumble path drives the controller.
static void haptics_frame_cb_chiaki(uint8_t *buf, size_t buf_size, void *user)
{
    iOSChiakiSession *s = (iOSChiakiSession *)user;
    if (!s->event_cb || !buf)
        return;
    const size_t sample_size = 2 * sizeof(int16_t); // interleaved stereo int16
    size_t n = buf_size / sample_size;
    if (n == 0)
        return;
    uint64_t sum = 0;
    for (size_t i = 0; i < n; i++)
    {
        int16_t l = 0, r = 0;
        memcpy(&l, buf + i * sample_size, sizeof(int16_t));
        memcpy(&r, buf + i * sample_size + sizeof(int16_t), sizeof(int16_t));
        int al = l < 0 ? -l : l, ar = r < 0 ? -r : r;
        sum += (uint64_t)(al > ar ? al : ar);
    }
    uint32_t avg = (uint32_t)(sum / n); // 0..32767
    uint8_t amp = avg >= 32767 ? 255 : (uint8_t)((avg * 255) / 32767);
    // Only emit on change -- but the consumer plays a FINITE (1s) haptic pattern,
    // so a constant non-zero amplitude sustained past that would go silent. Let
    // equal amplitudes through periodically to re-arm the effect (~every 0.5s at
    // the ~100 frames/s haptic rate).
    if (amp == s->last_haptic_amp) {
        if (amp == 0 || ++s->haptic_same_amp_frames < 50)
            return;
    }
    s->haptic_same_amp_frames = 0;
    s->last_haptic_amp = amp;
    ChiakiSessionBridgeEvent ev = { 0 };
    ev.type = ChiakiSessionBridgeEventRumble;
    ev.rumble_left = amp;
    ev.rumble_right = amp;
    s->event_cb(&ev, s->event_user);
}

void chiaki_session_bridge_enable_haptics_rumble(ChiakiSessionRef ref)
{
    iOSChiakiSession *s = (iOSChiakiSession *)ref;
    if (!s) return;
    ChiakiAudioSink sink = { 0 };
    sink.user = s;
    sink.frame_cb = haptics_frame_cb_chiaki;
    // MUST be the _ex variant: chiaki_session_set_haptics_sink is static inline,
    // so calling it from this ObjC translation unit computes the haptics_sink
    // offset from THIS file's view of ChiakiSession -- which differs from the
    // library's (different config defines; same reason the session is allocated
    // via chiaki_session_get_sizeof). The inline version wrote the sink pointer
    // to the wrong offset, the lib read NULL, and RP rumble stayed silent.
    chiaki_session_set_haptics_sink_ex(s->session, &sink);
}

void chiaki_session_bridge_set_ps_chord(ChiakiSessionRef ref, bool enabled, uint32_t hold_ms)
{
    if (!ref) return;
    chiaki_session_set_ps_chord(((iOSChiakiSession *)ref)->session, enabled, hold_ms);
}

void chiaki_session_bridge_get_metrics(ChiakiSessionRef ref, ChiakiSessionBridgeMetrics *out)
{
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!ref) return;
    iOSChiakiSession *s = (iOSChiakiSession *)ref;
    if (!s->session) return;
    chiaki_session_get_stream_metrics_ex(s->session,
        &out->bitrate_mbps, &out->packet_loss, &out->dropped_frames,
        &out->fps, &out->rtt_ms, &out->width, &out->height);
}

int chiaki_session_bridge_set_login_pin(ChiakiSessionRef ref, const uint8_t *pin, size_t pin_size)
{
    if (!ref) return CHIAKI_ERR_UNINITIALIZED;
    return (int)chiaki_session_set_login_pin(((iOSChiakiSession *)ref)->session, pin, pin_size);
}

void chiaki_session_bridge_set_video_sample_cb(ChiakiSessionRef ref,
                                               bool (*cb)(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user),
                                               void *user)
{
    if (!ref) return;
    iOSChiakiSession *s = (iOSChiakiSession *)ref;
    s->video_sample_cb = cb;
    s->video_sample_cb_user = user;
}

const char *chiaki_session_bridge_error_string(int code)
{
    return chiaki_error_string((ChiakiErrorCode)code);
}

const char *chiaki_session_bridge_quit_reason_string(int reason)
{
    return chiaki_quit_reason_string((ChiakiQuitReason)reason);
}

bool chiaki_session_bridge_quit_reason_is_error(int reason)
{
    return chiaki_quit_reason_is_error((ChiakiQuitReason)reason);
}
BRIDGE_CI_EOF

python3 - <<'PATCH_EOF'
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
changed = []

old_support = '''    private var supportSection: some View {
        Section {
            Button {
                showDonationPaywall = true
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Support Pylux")
                        .foregroundColor(.primary)
                    Text("Donate to support development. Thank you for using Pylux.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .sheet(isPresented: $showDonationPaywall) {
                DonationPaywallView()
            }
        } header: {
            Text("Support")
        }
    }'''
new_support = '''    private var supportSection: some View {
        EmptyView()
    }'''
if old_support in s:
    s = s.replace(old_support, new_support, 1)
    changed.append('donation-section')

anchor = '            .onChange(of: prefs.codec) { _ in prefs.save() }\n'
if 'SharpnessRow' not in s and anchor in s:
    call = '\n            SharpnessRow(onMaxQuality: { prefs.resolutionIndex = 3; prefs.fps = 60; prefs.bitrate = 30000; prefs.codec = 1; prefs.save() }, onStableLink: { prefs.resolutionIndex = 3; prefs.fps = 60; prefs.bitrate = 18000; prefs.codec = 1; prefs.save() })\n'
    s = s.replace(anchor, anchor + call, 1)
    s = s.rstrip('\n') + '\n\n' + open('/tmp/SharpnessRow.swift', encoding='utf-8').read()
    changed.append('sharpness-row')

codec_old = '                Text("H.265 (PS5 only)").tag(1)\n'
codec_new = '                Text("H.265 (HDR-f\u00e4hig)").tag(1)\n'
if codec_old in s:
    s = s.replace(codec_old, codec_new, 1)
    changed.append('codec-label')

if changed:
    open(p, 'w', encoding='utf-8').write(s)
print('settings changed:', changed)
PATCH_EOF

python3 - <<'HDR_PATCH_EOF'
# HDR-Codec (H.265 HDR = BT.2020/PQ, 10 Bit) in der App anwaehlbar machen.
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
if 'H.265 + HDR' not in s:
    for cand in ('                Text("H.265 (HDR-fähig)").tag(1)\n',
                 '                Text("H.265 (PS5 only)").tag(1)\n'):
        if cand in s:
            s = s.replace(cand, cand + '                Text("H.265 + HDR (BT.2020, 10 Bit)").tag(2)\n', 1)
            print('settings: HDR-Option eingebaut')
            break
s = s.replace('case 1080: return codec == 1 ? 12000 : 15000',
              'case 1080: return codec >= 1 ? 12000 : 15000')
open(p, 'w', encoding='utf-8').write(s)

p2 = 'ios/Pylux/Views/ConnectInfoEntryView.swift'
s2 = open(p2, encoding='utf-8').read()
if 'H.265 HDR' not in s2:
    s2 = s2.replace('private let codecs = ["H.264", "H.265"]',
                    'private let codecs = ["H.264", "H.265", "H.265 HDR"]', 1)
    s2 = s2.replace('let ci = clamped(codecIndex, min: 0, max: 1)',
                    'let ci = clamped(codecIndex, min: 0, max: 2)', 1)
    open(p2, 'w', encoding='utf-8').write(s2)
    print('connect-info: HDR-Option')
HDR_PATCH_EOF

python3 - <<'PATCH_EOF'
p = 'ios/Pylux/App/PyluxAppDelegate.swift'
s = open(p, encoding='utf-8').read()
anchor = '    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {\n'
if 'PXTuner.shared.start()' not in s and anchor in s:
    s = s.replace(anchor, anchor + '        PXTuner.shared.start()\n', 1)
old = '                AppReviewHelper.shared.requestReviewIfEligible(in: scene)\n'
if old in s:
    s = s.replace(old, '                // pxsharp: App-Store-Bewertung deaktiviert\n', 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('review: disabled')
else:
    print('review: anchor not found')
PATCH_EOF

python3 - <<'HERO_UI_PATCH'
# Startbildschirm: grosse zentrierte Konsolenkarte statt Liste mit Button oben.
p = 'ios/Pylux/Views/RemotePlayView.swift'
s = open(p, encoding='utf-8').read()
old = '''
    private var hostListView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(hostStore.displayHosts) { host in
                    HostCardView(
                        host: host,
                        onTap: { hostTriggered(host) },
                        onWakeup: host.isRegistered ? { hostStore.wakeupHost(host) } : nil,
                        onEdit: {
                            if case .manual(let mh) = host {
                                manualHostToEdit = mh.manualHost
                            }
                        },
                        onDelete: {
                            hostToDelete = host
                            showDeleteAlert = true
                        }
                    )
                }
            }
            .padding(.bottom, 96) // room for FAB
        }
    }
'''
new = '''
    private var hostListView: some View {
        ScrollView {
            VStack(spacing: 26) {
                ForEach(hostStore.displayHosts) { host in
                    PXConsoleCard(
                        name: host.name ?? "PlayStation",
                        address: host.hostAddress,
                        isPS5: host.isPS5,
                        isRegistered: host.isRegistered,
                        onConnect: { hostTriggered(host) },
                        onWake: host.isRegistered ? { hostStore.wakeupHost(host) } : nil,
                        onEdit: {
                            if case .manual(let mh) = host {
                                manualHostToEdit = mh.manualHost
                            }
                        },
                        onDelete: {
                            hostToDelete = host
                            showDeleteAlert = true
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 36)
            .padding(.bottom, 110)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
'''
if old in s and 'PXConsoleCard(' not in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('startbildschirm: zentrierte Karte')
else:
    print('startbildschirm: Anker nicht gefunden')
HERO_UI_PATCH

python3 - <<'TENBIT_DECODE_PATCH'
# Sperre: Decoder gab immer 8 Bit aus -- damit war HDR (10 Bit) unmoeglich.
h = 'ios/Pylux/Bridge/VideoDecoder.h'
s = open(h, encoding='utf-8').read()
if 'output10Bit' not in s:
    anchor = '@property (nonatomic, copy, nullable) PyluxVideoDecoderFrameCallback frameCallback;'
    if anchor in s:
        s = s.replace(anchor, anchor + '\n/// 10-Bit-Ausgabe (HDR). Wird nur gesetzt, wenn der Stream HDR liefert.\n@property (nonatomic, assign) BOOL output10Bit;', 1)
        open(h, 'w', encoding='utf-8').write(s)
        print('header: output10Bit')

m = 'ios/Pylux/Bridge/VideoDecoder.m'
s = open(m, encoding='utf-8').read()
changed = []
old_fmt = '(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),'
new_fmt = '(id)kCVPixelBufferPixelFormatTypeKey: @(self.output10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),'
if old_fmt in s and 'self.output10Bit ?' not in s:
    s = s.replace(old_fmt, new_fmt, 1); changed.append('fmt')

old_err = '    if (err != noErr) {\n        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);\n    }'
new_err = ('    if (err != noErr && self.output10Bit) {\n'
           '        NSDictionary *attrs8 = @{\n'
           '            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),\n'
           '            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}\n'
           '        };\n'
           '        err = VTDecompressionSessionCreate(kCFAllocatorDefault, self.formatDesc, NULL, (__bridge CFDictionaryRef)attrs8, &cb, &_session);\n'
           '        os_log(g_vdec_log, "[createSession] 10-bit nicht moeglich, Fallback 8-bit err=%d", (int)err);\n'
           '    }\n'
           '    if (err != noErr) {\n'
           '        os_log_with_type(g_vdec_log, OS_LOG_TYPE_ERROR, "[createSession] VTDecompressionSessionCreate FAILED %d", (int)err);\n'
           '    }')
if old_err in s and 'Fallback 8-bit' not in s:
    s = s.replace(old_err, new_err, 1); changed.append('fallback')
if changed:
    open(m, 'w', encoding='utf-8').write(s)
print('decoder:', changed)

# Swift: 10 Bit nur bei HDR-Codec (2)
p = 'ios/Pylux/Services/StreamSession.swift'
s = open(p, encoding='utf-8').read()
old = ('            codec: (connectInfo.videoCodec == 1 || connectInfo.videoCodec == 2)\n'
       '                ? PyluxVideoCodec(rawValue: 1)!\n'
       '                : PyluxVideoCodec(rawValue: 0)!')
new = ('            codec: (connectInfo.videoCodec == 1 || connectInfo.videoCodec == 2)\n'
       '                ? PyluxVideoCodec(rawValue: 1)!\n'
       '                : PyluxVideoCodec(rawValue: 0)!')
cnt = s.count(old)
if 'output10Bit = ' not in s and cnt:
    s = s.replace(old, old, 1)
    s = s.replace('        var cInfo = ChiakiSessionBridgeConnectInfo()\n        var err: Int32 = 0',
                  '        // HDR (Codec 2) braucht 10 Bit, sonst ist PQ-Bild stark gebandet.\n'
                  '        decoder.output10Bit = (connectInfo.videoCodec == 2)\n\n'
                  '        var cInfo = ChiakiSessionBridgeConnectInfo()\n        var err: Int32 = 0', 2)
    open(p, 'w', encoding='utf-8').write(s)
print('swift: 10bit =', 'output10Bit' in s)
TENBIT_DECODE_PATCH

python3 - <<'QUEUE_PATCH'
# Puffer-Reserve fuer hohe Bitraten (Idee aus iPlay5): der Reorder-Queue
# verwirft Pakete, wenn er volllaeuft -- bei 65 Mbit sind 256 Eintraege
# nur ~36 ms. 1024 Eintraege geben Reserve, ohne Latenz zu kosten.
p = 'lib/src/takion.c'
s = open(p, encoding='utf-8').read()
old = '#define TAKION_REORDER_QUEUE_SIZE_EXP 8 // => 256 entries'
new = '#define TAKION_REORDER_QUEUE_SIZE_EXP 10 // => 1024 entries (PXSHARP)'
if old in s and 'PXSHARP' not in s.split(old)[0][-200:]:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('takion: queue 1024')
else:
    print('takion: nichts zu tun')
QUEUE_PATCH
python3 - <<'LAUNCHSPEC_PATCH'
# Die PS5 liest ihre Bitraten-Obergrenze aus dem LaunchSpec-Feld
# "bwKbpsSent". Community-Ergebnisse: 25000 -> ~15 Mbit, 65000 -> ~63 Mbit,
# 100000 -> ~97 Mbit. Wir heben die Untergrenze auf 65000, damit die
# angeforderte Rate auch wirklich ankommt.
p = 'lib/src/streamconnection.c'
s = open(p, encoding='utf-8').read()
old = 'launch_spec.bw_kbps_sent = session->connect_info.video_profile.bitrate;'
new = ('launch_spec.bw_kbps_sent = session->connect_info.video_profile.bitrate;\n'
       '\t// PXSHARP: Untergrenze 65000. Die Konsole uebernimmt diesen Wert als'
       ' Ziel-Bitrate; 25000 (Standard) ergibt nur ~15 Mbit.\n'
       '\tif(launch_spec.bw_kbps_sent < 100000)\n'
       '\t\tlaunch_spec.bw_kbps_sent = 100000;')
if old in s and 'PXSHARP: Untergrenze 65000' not in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('launchspec: Untergrenze 65000')
else:
    print('launchspec: nichts zu tun')
p2 = 'lib/src/launchspec.c'
s2 = open(p2, encoding='utf-8').read()
if '0.001000' in s2:
    s2 = s2.replace('0.001000', '0.000000', 1)
    open(p2, 'w', encoding='utf-8').write(s2)
    print('launchspec: bwLoss 0')
p3 = 'lib/src/streamconnection.c'
s3 = open(p3, encoding='utf-8').read()
if 'launch_spec.rtt = session->rtt_us / 1000;' in s3:
    s3 = s3.replace('launch_spec.rtt = session->rtt_us / 1000;',
        'launch_spec.rtt = session->rtt_us / 1000;\n\tif(launch_spec.rtt > 8) launch_spec.rtt = 8;', 1)
    open(p3, 'w', encoding='utf-8').write(s3)
    print('launchspec: rtt begrenzt')


LAUNCHSPEC_PATCH
python3 - <<'KEYFRAME_PATCH'
# Keyframe-Anforderung: false im Sample-Callback meldet der Konsole ein
# korruptes Bild -> sie sendet ein neues I-Frame. Bekanntes chiaki-Problem:
# der Stream wird mit der Zeit schlechter; ein Keyframe holt die Qualitaet
# zurueck, ohne die Sitzung zu trennen.
h = 'ios/Pylux/Bridge/VideoDecoder.h'
sh = open(h, encoding='utf-8').read()
if 'PyluxVideoDecoderRequestKeyframe' not in sh:
    a = 'bool PyluxVideoDecoderVideoSampleCallback('
    ins = '/// Fordert beim naechsten Sample ein neues Keyframe an.\nvoid PyluxVideoDecoderRequestKeyframe(void);\n\n' + a
    sh = sh.replace(a, ins, 1)
    open(h, 'w', encoding='utf-8').write(sh)
    print('keyframe: header')
m = 'ios/Pylux/Bridge/VideoDecoder.m'
sm = open(m, encoding='utf-8').read()
if 'g_px_keyframe_request' not in sm:
    a2 = 'bool PyluxVideoDecoderVideoSampleCallback(uint8_t *buf, size_t buf_size, int32_t frames_lost, bool frame_recovered, void *user) {'
    ins2 = 'static volatile int g_px_keyframe_request = 0;\n\nvoid PyluxVideoDecoderRequestKeyframe(void) { g_px_keyframe_request = 1; }\n\n' + a2
    sm = sm.replace(a2, ins2, 1)
    b_old = '    PyluxVideoDecoder *dec = (__bridge PyluxVideoDecoder *)user;\n    return [dec feedSample:buf size:buf_size framesLost:frames_lost frameRecovered:frame_recovered];'
    b_new = '    PyluxVideoDecoder *dec = (__bridge PyluxVideoDecoder *)user;\n    if (g_px_keyframe_request) {\n        g_px_keyframe_request = 0;\n        return false;\n    }\n    return [dec feedSample:buf size:buf_size framesLost:frames_lost frameRecovered:frame_recovered];'
    sm = sm.replace(b_old, b_new, 1)
    open(m, 'w', encoding='utf-8').write(sm)
    print('keyframe: impl')
KEYFRAME_PATCH
python3 - <<'FOURK_PATCH'
# 4K als Auswahl: die PS5 bekommt im LaunchSpec 3840x2160 angeboten.
# Ob sie es annimmt, entscheidet die Konsole -- deshalb experimentell.
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
old = '    StreamResolution(width: 1920, height: 1080),\n]'
new = ('    StreamResolution(width: 1920, height: 1080),\n'
       '    StreamResolution(width: 3840, height: 2160),   // PXSHARP_4K (experimentell)\n]')
if old in s and 'PXSHARP_4K' not in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('4k: Auswahl ergaenzt')
else:
    print('4k: nichts zu tun')
FOURK_PATCH
python3 - <<'HDR_ATTACH_PATCH'
# HDR: VideoToolbox setzt bei selbst erzeugter Formatbeschreibung keine
# Farb-Anhaenge. Ohne diese Markierung erkennt der Renderer PQ nie -> HDR
# bleibt aus, selbst wenn die Konsole HDR sendet.
p = 'ios/Pylux/Bridge/VideoDecoder.m'
s = open(p, encoding='utf-8').read()
old = '''    if (layer) {
        CMVideoFormatDescriptionRef fmtDesc = NULL;'''
new = '''    if (layer) {
        // Nur im 10-Bit/HDR-Pfad markieren -- sonst wuerde SDR als PQ gerechnet.
        OSType pxFmt = CVPixelBufferGetPixelFormatType(imageBuffer);
        if (dec.output10Bit &&
            (pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
             pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)) {
            CVBufferSetAttachment(imageBuffer, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_2020,
                                  kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(imageBuffer, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                                  kCVAttachmentMode_ShouldPropagate);
        }
        CMVideoFormatDescriptionRef fmtDesc = NULL;'''
if old in s and 'kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ' not in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('hdr-attach: gesetzt')
else:
    print('hdr-attach: nichts zu tun')
HDR_ATTACH_PATCH

python3 - <<'HOST_BITRATE_PATCH'
# Vierte Sperre: manuell angelegte Hosts hatten 15000 kbit fest im Code.
p = 'ios/Pylux/Views/ConnectInfoEntryView.swift'
s = open(p, encoding='utf-8').read()
old = 'let bitrate: UInt32 = r.h == 1080 ? 15000 : 10000'
new = 'let bitrate: UInt32 = UInt32(max(2000, min(200000, StreamPreferences.load().effectiveBitrate)))'
if old in s and 'StreamPreferences.load().effectiveBitrate)))' not in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('host-bitrate: nutzt jetzt die Einstellung')
else:
    print('host-bitrate: nichts zu tun')
HOST_BITRATE_PATCH

python3 - <<'CTRL_BITRATE_PATCH'
# Die angeforderte Bitrate wirklich an die Konsole senden.
p = 'lib/src/ctrl.c'
s = open(p, encoding='utf-8').read()
if 'PXSHARP_REAL_BITRATE' not in s:
    old = '\t\tuint8_t bitrate[4] = { 0 };\n'
    new = ('\t\tuint8_t bitrate[4] = { 0 };\n'
           '\t\t// PXSHARP_REAL_BITRATE: Kodierung wie streaming_type darunter --\n'
           '\t\t// 32 Bit little-endian, in kbps. Vorher standen hier immer vier\n'
           '\t\t// Nullbytes, deshalb waehlte die Konsole die Rate selbst und der\n'
           '\t\t// Regler in der App hatte keine Wirkung.\n'
           '\t\t{\n'
           '\t\t\tunsigned int px_br = session->connect_info.video_profile.bitrate;\n'
           '\t\t\tif(px_br >= 2000 && px_br <= 200000)\n'
           '\t\t\t{\n'
           '\t\t\t\tbitrate[0] = px_br & 0xff;\n'
           '\t\t\t\tbitrate[1] = (px_br >> 8) & 0xff;\n'
           '\t\t\t\tbitrate[2] = (px_br >> 16) & 0xff;\n'
           '\t\t\t\tbitrate[3] = (px_br >> 24) & 0xff;\n'
           '\t\t\t}\n'
           '\t\t}\n')
    if old in s:
        s = s.replace(old, new, 1)
        open(p, 'w', encoding='utf-8').write(s)
        print('ctrl.c: Bitrate wird jetzt gesendet')
    else:
        print('ctrl.c: Anker nicht gefunden')
else:
    print('ctrl.c: schon gepatcht')
CTRL_BITRATE_PATCH

python3 - <<'CAPS_PATCH'
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
n = 0
for old, new in [
    ('(bitrate >= 2000 && bitrate <= 50000)', '(bitrate >= 2000 && bitrate <= 200000)'),
    ('prefs.bitrate < 2000 || prefs.bitrate > 50000', 'prefs.bitrate < 2000 || prefs.bitrate > 200000'),
    ('Valid range: 2000 - 50000 kbps', 'Valid range: 2000 - 200000 kbps'),
    ('// Bitrate (with validation 2000-50000, matches Android)', '// Bitrate (PXSharp: 2000-200000 kbps)'),
]:
    if old in s:
        s = s.replace(old, new, 1); n += 1
if n:
    open(p, 'w', encoding='utf-8').write(s)
print('caps entfernt:', n)
CAPS_PATCH

python3 - <<'QUICKPANEL_PATCH'
# Bild-Panel direkt im Stream (ohne die Einstellungen zu verlassen).
p = 'ios/Pylux/Views/StreamView.swift'
s = open(p, encoding='utf-8').read()
changed = []

anchor = '    @State private var showStats: Bool\n'
if 'showPicturePanel' not in s and anchor in s:
    s = s.replace(anchor, anchor + '    @State private var showPicturePanel = false\n', 1)
    changed.append('state')

anchor = '            Spacer()\n\n            // Display mode toggle group'
if 'Bild einstellen' not in s and anchor in s:
    btn = ('            Button {\n'
           '                showPicturePanel = true\n'
           '            } label: {\n'
           '                Image(systemName: "slider.horizontal.3")\n'
           '                    .font(.system(size: 15, weight: .medium))\n'
           '                    .foregroundColor(.white)\n'
           '                    .frame(width: 44, height: 36)\n'
           '            }\n'
           '            .overlay(\n'
           '                RoundedRectangle(cornerRadius: 9)\n'
           '                    .stroke(Color.white.opacity(0.45), lineWidth: 1)\n'
           '            )\n'
           '            .accessibilityLabel("Bild einstellen")\n\n'
           '            Spacer()\n\n'
           '            // Display mode toggle group')
    s = s.replace(anchor, btn, 1)
    changed.append('button')

anchor = ('            if showOverlay {\n'
          '                VStack {\n'
          '                    Spacer()\n'
          '                    overlayBar\n'
          '                }\n'
          '                .transition(.move(edge: .bottom))\n'
          '            }\n')
if 'PXQuickPicturePanel(' not in s and anchor in s:
    panel = anchor + ('\n'
        '            if showPicturePanel {\n'
        '                ZStack {\n'
        '                    Color.black.opacity(0.45).ignoresSafeArea()\n'
        '                        .onTapGesture { showPicturePanel = false }\n'
        '                    PXQuickPicturePanel(isPresented: $showPicturePanel)\n'
        '                        .frame(maxWidth: 540)\n'
        '                        .padding(.horizontal, 20)\n'
        '                }\n'
        '                .transition(.opacity)\n'
        '                .zIndex(15_000)\n'
        '            }\n')
    s = s.replace(anchor, panel, 1)
    changed.append('panel')

# Leiste als schwebende Karte statt voller schwarzer Streifen
s = s.replace('                    overlayBar\n',
              '                    overlayBar\n                        .padding(.horizontal, 22)\n                        .padding(.bottom, 14)\n', 1)
s = s.replace('        .background(Color.black.opacity(0.6))\n    }',
              '        .background(\n'
              '            RoundedRectangle(cornerRadius: 14, style: .continuous)\n'
              '                .fill(Color.black.opacity(0.55))\n'
              '                .overlay(\n'
              '                    RoundedRectangle(cornerRadius: 14, style: .continuous)\n'
              '                        .stroke(Color.white.opacity(0.08), lineWidth: 1)\n'
              '                )\n'
              '        )\n    }', 1)

open(p, 'w', encoding='utf-8').write(s)
print('quickpanel:', changed)
QUICKPANEL_PATCH

python3 - <<'BITRATE_PATCH_EOF'
# Automatik-Bitrate fuer 1080p. Der alte Deckel (12000) begrenzte die
# Bildqualitaet: die PS5 liefert ueber Remote Play praktisch bis ~30 Mbit.
# Wichtig: der HDR-Patch oben schreibt die Zeile ggf. schon in die Form
# "codec >= 1" um. Deshalb per Regex ersetzen, nicht per festem String.
import re
p = 'ios/Pylux/Views/SettingsView.swift'
s = open(p, encoding='utf-8').read()
pat = re.compile(r'case 1080: return codec\s*[=><!]+\s*1\s*\?\s*\d+\s*:\s*\d+')
new = 'case 1080: return codec >= 1 ? 60000 : 40000'
s2, n = pat.subn(new, s, count=1)
if n:
    open(p, 'w', encoding='utf-8').write(s2)
    print('bitrate auto: 1080p -> 60000 (H.265) / 40000 (H.264)')
else:
    print('bitrate auto: anchor not found')
BITRATE_PATCH_EOF

cat > /tmp/pxaudio.txt <<'PX_AUDIO_EOF'
// ---- PXSHARP_AUDIO_DSP: 5-Band-EQ + 3D-Weite + Soft-Limiter ----------------
#include <math.h>
#include <stdint.h>

typedef struct {
    float b0, b1, b2, a1, a2;
    float x1[2], x2[2], y1[2], y2[2];
} PXBiquad;

static PXBiquad g_px_bands[5];
static float g_px_db[5] = {0,0,0,0,0};
static float g_px_3d = 0.0f;
static int g_px_ready = 0;
static int g_px_tick = 0;
static float g_px_delay[64];
static int g_px_dpos = 0;

static void px_band(PXBiquad *q, float fs, float f, float db, float Q) {
    float A = powf(10.0f, db / 40.0f);
    float w0 = 2.0f * (float)M_PI * f / fs;
    float cw = cosf(w0), sw = sinf(w0);
    float al = sw / (2.0f * Q);
    float a0 = 1.0f + al / A;
    q->b0 = (1.0f + al * A) / a0;
    q->b1 = (-2.0f * cw) / a0;
    q->b2 = (1.0f - al * A) / a0;
    q->a1 = (-2.0f * cw) / a0;
    q->a2 = (1.0f - al / A) / a0;
}

static float px_bq(PXBiquad *q, float x, int ch) {
    float y = q->b0 * x + q->b1 * q->x1[ch] + q->b2 * q->x2[ch]
            - q->a1 * q->y1[ch] - q->a2 * q->y2[ch];
    q->x2[ch] = q->x1[ch]; q->x1[ch] = x;
    q->y2[ch] = q->y1[ch]; q->y1[ch] = y;
    return y;
}

static void px_dsp_update(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    static const float freqs[5] = {45.0f, 150.0f, 600.0f, 2400.0f, 9000.0f};
    for (int i = 0; i < 5; i++) {
        NSString *k = [NSString stringWithFormat:@"pxAudioEQ%d", i];
        float v = (float)[d doubleForKey:k];
        if (v < -18.0f) v = -18.0f;
        if (v > 18.0f) v = 18.0f;
        if (!g_px_ready || fabsf(v - g_px_db[i]) > 0.05f) {
            g_px_db[i] = v;
            px_band(&g_px_bands[i], 48000.0f, freqs[i], v, 0.75f);
        }
    }
    float w = (float)[d doubleForKey:@"pxAudio3D"];
    if (w < 0.0f) w = 0.0f;
    if (w > 1.0f) w = 1.0f;
    g_px_3d = w;
    g_px_ready = 1;
}

static inline float px_soft(float x) {
    float a = fabsf(x);
    if (a <= 0.95f) return x;
    float over = a - 0.95f;
    float y = 0.95f + over / (1.0f + over * 2.2f);
    return x < 0 ? -y : y;
}

/// Wird pro Audio-Puffer aufgerufen. frames = Samples pro Kanal.
static void pylux_audio_process(int16_t *buf, size_t frames, int channels) {
    if (channels < 1) return;
    if (!g_px_ready || (++g_px_tick & 31) == 0) px_dsp_update();
    int nch = channels > 2 ? 2 : channels;
    float amt = g_px_3d;

    // Headroom: bei starkem Bass- oder 3D-Einsatz den Eingang absenken, damit
    // der Limiter nicht dauerhaft arbeitet (das klang "schmutzig").
    float boost = 0.0f;
    for (int b = 0; b < 3; b++) if (g_px_db[b] > 0) boost += g_px_db[b];
    float head = 1.0f / (1.0f + boost * 0.012f + amt * 0.20f);
    if (head < 0.55f) head = 0.55f;

    for (size_t i = 0; i < frames; i++) {
        int16_t *fr = buf + i * channels;
        float L = fr[0] / 32768.0f * head;
        float R = nch > 1 ? fr[1] / 32768.0f * head : L;

        for (int b = 0; b < 5; b++) {
            L = px_bq(&g_px_bands[b], L, 0);
            R = px_bq(&g_px_bands[b], R, 1);
        }

        if (amt > 0.01f) {
            float mid = (L + R) * 0.5f;
            float side = (L - R) * 0.5f;
            g_px_delay[g_px_dpos & 63] = side;
            float sd = g_px_delay[(g_px_dpos - 9) & 63];
            g_px_dpos++;
            // Breitere 3D-Buehne: mehr Seitenanteil und laengerer Haas-Abstand.
            // 2,30 war zu viel: mit vollem EQ kam ein unsauberer, dröhnender
            // Bass. Jetzt milder und mit geregeltem Seitenanteil.
            side = side * (1.0f + 1.45f * amt) + sd * 0.55f * amt;
            L = mid + side;
            R = mid - side;
        }

        L = px_soft(L);
        R = px_soft(R);
        fr[0] = (int16_t)lrintf(fmaxf(-1.0f, fminf(1.0f, L)) * 32767.0f);
        if (nch > 1) fr[1] = (int16_t)lrintf(fmaxf(-1.0f, fminf(1.0f, R)) * 32767.0f);
    }
}
// ---- ENDE PXSHARP_AUDIO_DSP ------------------------------------------------
PX_AUDIO_EOF

python3 - <<'TENBIT_PATCH_EOF'
print('10-Bit-Decoder deaktiviert (verursachte Absturz in Build 89)')
TENBIT_PATCH_EOF

python3 - <<'METRICS_PATCH_EOF'
# Stream-Messwerte (Bitrate, Paketverlust) bereitstellen.
p = 'ios/Pylux/Views/StreamView.swift'
s = open(p, encoding='utf-8').read()
anchor = '    private func updateStats() {\n'
add = (
    '        // pxsharp: Messwerte der Leitung bereitstellen (auch ohne Overlay)\n'
    '        if isConnected, let pxm = session.metrics() {\n'
    '            UserDefaults.standard.set(String(format: "%.1f", pxm.bitrateMbps), forKey: "pxSharpStreamMbps")\n'
    '            UserDefaults.standard.set(String(format: "%.2f", pxm.packetLoss * 100.0), forKey: "pxSharpStreamLoss")\n'
    '            UserDefaults.standard.set("\\(pxm.width)x\\(pxm.height)", forKey: "pxSharpStreamRes")\n'
    '        }\n'
)
if anchor in s and 'pxSharpStreamMbps' not in s:
    s = s.replace(anchor, anchor + add, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('stream-metrics: eingebaut')
else:
    print('stream-metrics: uebersprungen')
METRICS_PATCH_EOF

python3 - <<'AUDIO_PATCH_EOF'
p = 'ios/Pylux/Bridge/ChiakiAudioOutputIOS.m'
s = open(p, encoding='utf-8').read()
if 'PXSHARP_AUDIO_DSP' not in s:
    dsp = open('/tmp/pxaudio.txt', encoding='utf-8').read()
    anchor = 'static void aq_output_callback(void *userdata, AudioQueueRef q, AudioQueueBufferRef buf) {'
    if anchor in s:
        s = s.replace(anchor, dsp + '\n' + anchor, 1)
    old_tail = '    buf->mAudioDataByteSize = cap;\n    AudioQueueEnqueueBuffer(ao->aq, buf, 0, NULL);'
    new_tail = ('    buf->mAudioDataByteSize = cap;\n'
                '    int pch = (int)(ao->channels > 2 ? 2 : (ao->channels > 0 ? ao->channels : 2));\n'
                '    pylux_audio_process((int16_t *)buf->mAudioData, (size_t)(cap / 2 / pch), pch);\n'
                '    AudioQueueEnqueueBuffer(ao->aq, buf, 0, NULL);')
    if old_tail in s:
        s = s.replace(old_tail, new_tail, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print('audio-dsp: eingebaut')
else:
    print('audio-dsp: schon vorhanden')
AUDIO_PATCH_EOF

python3 - <<'PATCH_EOF'
# Spenden-Aufforderung ("Keep Pylux alive") komplett abschalten.
p = 'ios/Pylux/Donation/DonationPromptCoordinator.swift'
s = open(p, encoding='utf-8').read()
done = []
a = '    func scheduleOfferIfEligible() {\n'
if a in s and 'pxsharp-spenden-aus' not in s:
    s = s.replace(a, a + '        return  // pxsharp-spenden-aus\n', 1)
    done.append('auto-prompt')
b = '    func openSupportFromSettings() {\n'
if b in s and s.count('pxsharp-spenden-aus') < 2:
    s = s.replace(b, b + '        return  // pxsharp-spenden-aus\n', 1)
    done.append('settings-entry')
if done:
    open(p, 'w', encoding='utf-8').write(s)
print('spenden-aufforderung:', done)
PATCH_EOF

git --no-pager diff --stat | tail -8

echo "--- Abhängigkeiten ---"
brew install cmake ninja protobuf@29 python-setuptools
pip3 install --user --break-system-packages 'protobuf>=5.29.6,<6'
export PATH="$(brew --prefix)/opt/protobuf@29/bin:$PATH"

echo "--- iOS Toolchain ---"
cd ios
if [ ! -f ios.toolchain.cmake ]; then
  curl -sL -o ios.toolchain.cmake \
    https://raw.githubusercontent.com/leetal/ios-cmake/master/ios.toolchain.cmake
fi
cd ..

echo "--- RP-Prohibit-Guard ---"
python3 - <<'RP_GUARD_EOF'
p = "lib/src/ctrl.c"
s = open(p, encoding="utf-8").read()
old = "\tif(response.rp_prohibit)\n\t\tctrl->session->display_sink.cantdisplay_cb(ctrl->session->display_sink.user, true);"
new = "\tif(response.rp_prohibit && ctrl->session->display_sink.cantdisplay_cb)\n\t\tctrl->session->display_sink.cantdisplay_cb(ctrl->session->display_sink.user, true);"
if old in s:
    s = s.replace(old, new, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("rp-guard: gesetzt")
elif "response.rp_prohibit && ctrl->session->display_sink.cantdisplay_cb" in s:
    print("rp-guard: schon vorhanden")
else:
    raise SystemExit("rp-guard: ANKER FEHLT")
RP_GUARD_EOF

echo "--- PSN/LAN-Guard ---"
python3 - <<'PSN_GUARD_EOF'
p = "ios/Pylux/Services/StreamSession.swift"
s = open(p, encoding="utf-8").read()
old = '    var isPsnConnection: Bool {\n        guard let duid = duid, !duid.isEmpty,\n              let token = psnToken, !token.isEmpty else { return false }\n        return true\n    }'
new = '    var isPsnConnection: Bool {\n        // Lokaler Host (IP) hat Vorrang: LAN statt PSN-Holepunch.\n        if !host.isEmpty { return false }\n        guard let duid = duid, !duid.isEmpty,\n              let token = psnToken, !token.isEmpty else { return false }\n        return true\n    }'
if old in s:
    s = s.replace(old, new, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("psn-local-guard: gesetzt")
elif "Lokaler Host (IP) hat Vorrang" in s:
    print("psn-local-guard: schon vorhanden")
else:
    raise SystemExit("psn-local-guard: ANKER FEHLT")
PSN_GUARD_EOF

echo "--- 4K-Option (SettingsView) ---"
python3 - <<'RES4K_EOF'
p = "ios/Pylux/Views/SettingsView.swift"
s = open(p, encoding="utf-8").read()
old = """let kResolutions: [StreamResolution] = [
    StreamResolution(width: 640, height: 360),
    StreamResolution(width: 960, height: 540),
    StreamResolution(width: 1280, height: 720),
    StreamResolution(width: 1920, height: 1080),
]"""
new = """let kResolutions: [StreamResolution] = [
    StreamResolution(width: 640, height: 360),
    StreamResolution(width: 960, height: 540),
    StreamResolution(width: 1280, height: 720),
    StreamResolution(width: 1920, height: 1080),
    StreamResolution(width: 3840, height: 2160),
]"""
if old in s:
    s = s.replace(old, new, 1)
elif "3840, height: 2160" not in s:
    raise SystemExit("4k-res: ANKER FEHLT")
if "2560, height: 1440" not in s:
    a1440 = "    StreamResolution(width: 1920, height: 1080),\n"
    if a1440 not in s:
        raise SystemExit("1440p: ANKER FEHLT")
    s = s.replace(a1440, a1440 + "    StreamResolution(width: 2560, height: 1440),\n", 1)

open(p, "w", encoding="utf-8").write(s)
print("4k-option: gesetzt")
RES4K_EOF

echo "--- Controller-Resend (StreamInput) ---"
python3 - <<'RESEND_EOF'
p = "ios/Pylux/Services/StreamInput.swift"
s = open(p, encoding="utf-8").read()
if "PXSharpResendTimer" not in s:
    anchor = "    private weak var attachedController: GCController?"
    if anchor not in s:
        raise SystemExit("resend-prop: ANKER FEHLT")
    s = s.replace(anchor, anchor + "\n    private var PXSharpResendTimer: Timer?\n    private var PXSharpWatchdogTick = 0", 1)
    anchor2 = """        if let controller = GCController.controllers().first {
            attachController(controller)
        } else {
            reconfigureMotionSources()
        }
    }"""
    if anchor2 not in s:
        raise SystemExit("resend-init: ANKER FEHLT")
    new2 = anchor2[:-6] + """
        // PXSharp-Watchdog: haelt den Controller auch fest, wenn iOS ihn kurz verliert.
        PXSharpResendTimer = Timer.scheduledTimer(withTimeInterval: 0.0167, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.PXSharpWatchdogTick += 1
            if self.attachedController == nil {
                if let c = GCController.controllers().first {
                    self.attachController(c)
                } else {
                    GCController.startWirelessControllerDiscovery(completionHandler: nil)
                }
            } else if self.PXSharpWatchdogTick % 6 == 0, let c = self.attachedController {
                // Handler neu registrieren, falls die Events haengen.
                self.attachController(c)
            }
            self.resendMergedControllerStateIfNeeded()
        }
    }"""
    s = s.replace(anchor2, new2, 1)
    old4 = """        if notification.object as? GCController === attachedController {
            attachedController = nil
        }"""
    new4 = """        if notification.object as? GCController === attachedController {
            attachedController = nil
        }
        GCController.startWirelessControllerDiscovery(completionHandler: nil)"""
    if old4 in s:
        s = s.replace(old4, new4, 1)
    old3 = "        deviceMotion.stopDeviceMotionUpdates()"
    if old3 in s:
        s = s.replace(old3, "        PXSharpResendTimer?.invalidate()\n" + old3, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("resend/watchdog: gesetzt")
else:
    print("resend: schon vorhanden")
RESEND_EOF

echo "--- LaunchSpec-Overrides (4K-Test) ---"
python3 - <<'LSOVR_EOF'
p = "lib/src/launchspec.c"
s = open(p, encoding="utf-8").read()
if "PXSHARP_LAUNCH_OVERRIDE" not in s:
    if "#include <string.h>" not in s:
        s = s.replace("#include <stdio.h>", "#include <stdio.h>\n#include <string.h>", 1)
    helpers = """
/* PXSHARP_LAUNCH_OVERRIDE: LaunchSpec-Felder zur Laufzeit (4K-Test). */
static const char *px_ov[5];
__attribute__((visibility("default"))) void px_launch_override(int idx, const char *val);
__attribute__((visibility("default")))
void px_launch_override(int idx, const char *val)
{
    if (idx < 0 || idx >= 5) return;
    free((void *)px_ov[idx]);
    px_ov[idx] = val ? strdup(val) : NULL;
}

static void px_rep(char *buf, size_t n, const char *from, const char *to)
{
    if (!to || !from) return;
    char *p = strstr(buf, from);
    if (!p) return;
    size_t fl = strlen(from), tl = strlen(to);
    size_t rest = strlen(p + fl) + 1;
    if ((size_t)(p - buf) + tl + rest > n) return;
    memmove(p + tl, p + fl, rest);
    memcpy(p, to, tl);
}
"""
    marker = "static const char launchspec_fmt[] ="
    if marker not in s:
        raise SystemExit("launchspec: helper anchor missing")
    s = s.replace(marker, helpers + "\n" + marker, 1)
    ret_old = "\treturn written;"
    ret_new = ("\tif(px_ov[0]) px_rep(buf, buf_size, \"hw4.1\", px_ov[0]);\n"
               "\tif(px_ov[1]) px_rep(buf, buf_size, \"bravia_tv\", px_ov[1]);\n"
               "\tif(px_ov[2]) px_rep(buf, buf_size, \"android\", px_ov[2]);\n"
               "\tif(px_ov[3]) px_rep(buf, buf_size, \"resize\", px_ov[3]);\n"
               "\tif(px_ov[4]) px_rep(buf, buf_size, \"SDR\", px_ov[4]);\n"
               "\treturn written;")
    if ret_old not in s:
        raise SystemExit("launchspec: tail anchor missing")
    s = s.replace(ret_old, ret_new, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("launch-overrides: gesetzt")
else:
    print("launch-overrides: schon vorhanden")
LSOVR_EOF

echo "--- Bitrate-Deckel 100 Mbit ---"
python3 - <<'BIT100_EOF'
p = "ios/Pylux/Views/SettingsView.swift"
s = open(p, encoding="utf-8").read()
n = 0
if "(bitrate >= 2000 && bitrate <= 50000)" in s:
    s = s.replace("(bitrate >= 2000 && bitrate <= 50000)", "(bitrate >= 2000 && bitrate <= 100000)", 1)
    n += 1
if "Valid range: 2000 - 50000 kbps" in s:
    s = s.replace("Valid range: 2000 - 50000 kbps", "Valid range: 2000 - 100000 kbps", 1)
    n += 1
if n:
    open(p, "w", encoding="utf-8").write(s)
    print("bitrate-cap: 100000 gesetzt")
else:
    print("bitrate-cap: nichts zu tun")
BIT100_EOF

echo "--- HDR-Codec (2032) ---"
python3 - <<'HDRCODEC_EOF'
h = "ios/Pylux/Bridge/VideoDecoder.h"
s = open(h, encoding="utf-8").read()
if "PyluxVideoCodecH265HDR" not in s:
    old = "    PyluxVideoCodecH265 = 1,"
    if old not in s:
        raise SystemExit("hdr-codec: header anchor missing")
    s = s.replace(old, old + "\n    PyluxVideoCodecH265HDR = 2,", 1)
    open(h, "w", encoding="utf-8").write(s)
    print("hdr-codec: enum gesetzt")
p = "ios/Pylux/Services/StreamSession.swift"
s = open(p, encoding="utf-8").read()
old2 = """            // Treat H265_HDR like H265 for the hardware decoder path.
            codec: (connectInfo.videoCodec == 1 || connectInfo.videoCodec == 2)
                ? PyluxVideoCodec(rawValue: 1)!
                : PyluxVideoCodec(rawValue: 0)!"""
new2 = """            // H265_HDR wird als eigener Codec an den Decoder gegeben (10-Bit).
            codec: PyluxVideoCodec(rawValue: (connectInfo.videoCodec >= 0 && connectInfo.videoCodec <= 2) ? connectInfo.videoCodec : 0)!"""
if old2 in s:
    s = s.replace(old2, new2, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("hdr-codec: session mapping gesetzt")
elif "H265_HDR wird als eigener Codec" in s:
    print("hdr-codec: session schon gesetzt")
else:
    raise SystemExit("hdr-codec: session anchor missing")
v = "ios/Pylux/Views/SettingsView.swift"
s = open(v, encoding="utf-8").read()
old3 = '                Text("H.265 (PS5 only)").tag(1)'
if old3 in s and 'tag(2)' not in s:
    s = s.replace(old3, old3 + '\n                Text("H.265 HDR (PS5)").tag(2)', 1)
    open(v, "w", encoding="utf-8").write(s)
    print("hdr-codec: settings option gesetzt")
else:
    print("hdr-codec: settings nichts zu tun")
HDRCODEC_EOF

echo "--- Controller-Touchpad Deadzone ---"
python3 - <<'PAD_EOF'
p = "ios/Pylux/Services/StreamInput.swift"
s = open(p, encoding="utf-8").read()
a1 = "present: ds.touchpadButton.isTouched || pri.xAxis.value != 0 || pri.yAxis.value != 0"
b1 = "present: ds.touchpadButton.isTouched || abs(pri.xAxis.value) > 0.08 || abs(pri.yAxis.value) > 0.08"
a2 = "present: sec.xAxis.value != 0 || sec.yAxis.value != 0"
b2 = "present: abs(sec.xAxis.value) > 0.08 || abs(sec.yAxis.value) > 0.08"
for a, b in ((a1, b1), (a2, b2)):
    if a in s:
        s = s.replace(a, b)
        print("touchpad-deadzone: gesetzt")
    elif b in s:
        print("touchpad-deadzone: schon da")
    else:
        print("touchpad-deadzone: ANKER FEHLT")
open(p, "w", encoding="utf-8").write(s)
PAD_EOF

echo "--- Bitrate-Bereich ---"
python3 - <<'BITRATE_EOF'
p = "ios/Pylux/Views/SettingsView.swift"
s = open(p, encoding="utf-8").read()
old = "(bitrate >= 2000 && bitrate <= 50000) ? bitrate : autoBitrate"
new = "(bitrate >= 2000 && bitrate <= 200000) ? bitrate : autoBitrate"
if old in s:
    s = s.replace(old, new, 1)
    print("bitrate-range: gesetzt")
elif new in s:
    print("bitrate-range: schon da")
else:
    print("bitrate-range: ANKER FEHLT")
open(p, "w", encoding="utf-8").write(s)
BITRATE_EOF

echo "--- Baue chiaki-lib ---"
cd ios
cmake -S . -B build-iphoneos -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE=ios.toolchain.cmake \
  -DPLATFORM=OS64 \
  -DCMAKE_BUILD_TYPE=Release \
  -DUSE_LIBIDN2=OFF \
  -DCURL_USE_LIBPSL=OFF \
  -DUSE_NGHTTP2=OFF \
  -DCHIAKI_ENABLE_GUI=OFF \
  -DCHIAKI_ENABLE_CLI=OFF \
  -DCHIAKI_ENABLE_TESTS=OFF \
  -DCHIAKI_ENABLE_IOS=ON \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_C_FLAGS="-Wno-overriding-option" \
  -DCMAKE_CXX_FLAGS="-Wno-overriding-option"
cmake --build build-iphoneos --config Release --target chiaki-lib
cd ..

echo "--- Kombiniere statische Libs ---"
cd ios
find build-iphoneos -name "*.a" -print0 | \
  xargs -0 libtool -static -o build-iphoneos/libchiaki_complete.a
cd ..

echo "--- Baue App (ohne Signatur) ---"
cd ios
xcodebuild -project Pylux.xcodeproj -scheme Pylux \
  -sdk iphoneos -configuration Release \
  -derivedDataPath build-derived \
  MARKETING_VERSION=1.0.0 \
  CURRENT_PROJECT_VERSION=${BUILD_NUM} \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build
cd ..

echo "--- Neuronales Netz (Core ML) ---"
APP="${APP:-ios/build-derived/Build/Products/Release-iphoneos/Pylux.app}"

python3 -m pip install --quiet --break-system-packages --upgrade pip || true
python3 -m pip install --quiet --break-system-packages numpy || true
python3 -m pip install --quiet --break-system-packages torch --index-url https://download.pytorch.org/whl/cpu || python3 -m pip install --quiet torch || true
python3 -m pip install --quiet --break-system-packages coremltools || true
cat > /tmp/pxmake.py <<'PXMODEL'
import base64, io, numpy as np, torch, torch.nn as nn, torch.nn.functional as F, coremltools as ct

# ---- 1. Entrauscher (1:1, 1080p -> 1080p) ----
b64 = open("ci/pxnet_b64.txt").read().strip()
d = np.load(io.BytesIO(base64.b64decode(b64)))
class Net(nn.Module):
    def __init__(s, ch=32):
        super().__init__()
        s.body = nn.Sequential(nn.Conv2d(3,ch,3,padding=1), nn.ReLU(inplace=True),
                               nn.Conv2d(ch,ch,3,padding=1), nn.ReLU(inplace=True),
                               nn.Conv2d(ch,ch,3,padding=1), nn.ReLU(inplace=True),
                               nn.Conv2d(ch,3,3,padding=1))
    def forward(s, x): return torch.clamp((x + s.body(x)) * 255.0, 0.0, 255.0)
net = Net(); convs = [m for m in net.body if isinstance(m, nn.Conv2d)]
sd = {}
for i, c in enumerate(convs):
    sd["body.%d.weight" % (2*i)] = torch.from_numpy(np.ascontiguousarray(d["w%d" % i]))
    sd["body.%d.bias" % (2*i)]   = torch.from_numpy(np.ascontiguousarray(d["b%d" % i]))
net.load_state_dict(sd); net.eval()
dummy = torch.rand(1,3,1080,1920)
traced = torch.jit.trace(net, dummy)
m = ct.convert(traced,
    inputs=[ct.ImageType(name="input", shape=(1,3,1080,1920), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
    convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16)
m.save("/tmp/pxdenoise.mlpackage")
print("Entrauscher gespeichert")

# ---- 2. KI-Upscaler (2x, 1080p -> 2160p) ----
b64 = open("ci/pxsr_b64.txt").read().strip()
d = np.load(io.BytesIO(base64.b64decode(b64)))
class Up(nn.Module):
    def __init__(s):
        super().__init__()
        s.body = nn.Sequential(
            nn.Conv2d(3,32,5,padding=2), nn.ReLU(inplace=True),
            nn.Conv2d(32,16,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(16,12,3,padding=1),
            nn.PixelShuffle(2))
    def forward(s, x):
        return torch.clamp((F.interpolate(x, scale_factor=2, mode="nearest") + s.body(x)) * 255.0, 0.0, 255.0)
up = Up(); sd2 = {}
for i in range(3):
    sd2["body.%d.weight" % (2*i)] = torch.from_numpy(np.ascontiguousarray(d["w%d" % i]))
    sd2["body.%d.bias" % (2*i)]   = torch.from_numpy(np.ascontiguousarray(d["b%d" % i]))
up.load_state_dict(sd2); up.eval()
traced2 = torch.jit.trace(up, dummy)
m2 = ct.convert(traced2,
    inputs=[ct.ImageType(name="input", shape=(1,3,1080,1920), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
    convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16)
m2.save("/tmp/pxup.mlpackage")
print("Upscaler 2x gespeichert")

# ---- 3. Detail-Netz 1:1 (1080p -> 1080p, kein Hochrechnen) ----
b64 = open("ci/pxsr1x_b64.txt").read().strip()
d = np.load(io.BytesIO(base64.b64decode(b64)))
class One(nn.Module):
    def __init__(s):
        super().__init__()
        s.body = nn.Sequential(
            nn.Conv2d(3,24,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(24,16,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(16,3,3,padding=1))
    def forward(s, x):
        return torch.clamp((x + s.body(x)) * 255.0, 0.0, 255.0)
one = One(); sd3 = {}
for i in range(3):
    sd3["body.%d.weight" % (2*i)] = torch.from_numpy(np.ascontiguousarray(d["w%d" % i]))
    sd3["body.%d.bias" % (2*i)]   = torch.from_numpy(np.ascontiguousarray(d["b%d" % i]))
one.load_state_dict(sd3); one.eval()
traced3 = torch.jit.trace(one, dummy)
m3 = ct.convert(traced3,
    inputs=[ct.ImageType(name="input", shape=(1,3,1080,1920), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
    convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16)
m3.save("/tmp/pxup1x.mlpackage")
print("Detail-Netz 1:1 gespeichert")

# ---- 4. Detail-Netz 1:1 schlank (Tiefenfaltung + Punktfaltung) ----
b64 = open("ci/pxsr1xdw_b64.txt").read().strip()
d = np.load(io.BytesIO(base64.b64decode(b64)))
class DW(nn.Module):
    def __init__(s):
        super().__init__()
        s.body = nn.Sequential(
            nn.Conv2d(3,24,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(24,24,3,padding=1,groups=24), nn.ReLU(inplace=True),
            nn.Conv2d(24,16,1), nn.ReLU(inplace=True),
            nn.Conv2d(16,3,3,padding=1))
    def forward(s, x):
        return torch.clamp((x + s.body(x)) * 255.0, 0.0, 255.0)
dw = DW(); sd4 = {}
for i in range(4):
    sd4["body.%d.weight" % (2*i)] = torch.from_numpy(np.ascontiguousarray(d["w%d" % i]))
    sd4["body.%d.bias" % (2*i)]   = torch.from_numpy(np.ascontiguousarray(d["b%d" % i]))
dw.load_state_dict(sd4); dw.eval()
traced4 = torch.jit.trace(dw, dummy)
m4 = ct.convert(traced4,
    inputs=[ct.ImageType(name="input", shape=(1,3,1080,1920), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
    convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16)
m4.save("/tmp/pxup1xdw.mlpackage")
print("Detail-Netz schlank gespeichert")

# ---- 5. Luma-Detailnetz (1 Kanal, ohne Farbumwandlung) ----
b64 = open("ci/pxluma_b64.txt").read().strip()
d = np.load(io.BytesIO(base64.b64decode(b64)))
class Luma(nn.Module):
    def __init__(s):
        super().__init__()
        s.body = nn.Sequential(
            nn.Conv2d(1,16,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(16,12,3,padding=1), nn.ReLU(inplace=True),
            nn.Conv2d(12,1,3,padding=1))
    def forward(s, x):
        return torch.clamp((x + s.body(x)) * 255.0, 0.0, 255.0)
luma = Luma(); sd5 = {}
for i in range(3):
    sd5["body.%d.weight" % (2*i)] = torch.from_numpy(np.ascontiguousarray(d["w%d" % i]))
    sd5["body.%d.bias" % (2*i)]   = torch.from_numpy(np.ascontiguousarray(d["b%d" % i]))
luma.load_state_dict(sd5); luma.eval()
dummy1 = torch.rand(1,1,1080,1920)
traced5 = torch.jit.trace(luma, dummy1)
m5 = ct.convert(traced5,
    inputs=[ct.ImageType(name="input", shape=(1,1,1080,1920), scale=1/255.0, color_layout=ct.colorlayout.GRAYSCALE)],
    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.GRAYSCALE)],
    convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16)
m5.save("/tmp/pxluma.mlpackage")
print("Luma-Netz gespeichert")
PXMODEL
python3 /tmp/pxmake.py || echo "PXMODEL FEHLER"
xcrun coremlcompiler compile /tmp/pxdenoise.mlpackage /tmp/pxout 2>&1 | tail -3 || true
ls -d /tmp/pxout/pxdenoise.mlmodelc >/dev/null 2>&1 && cp -R /tmp/pxout/pxdenoise.mlmodelc "$APP/" && echo "MLMODEL im Bundle" || echo "MLMODEL FEHLT"
xcrun coremlcompiler compile /tmp/pxup.mlpackage /tmp/pxout2 2>&1 | tail -3 || true
ls -d /tmp/pxout2/pxup.mlmodelc >/dev/null 2>&1 && cp -R /tmp/pxout2/pxup.mlmodelc "$APP/" && echo "UPMODEL im Bundle" || echo "UPMODEL FEHLT"
xcrun coremlcompiler compile /tmp/pxup1x.mlpackage /tmp/pxout3 2>&1 | tail -3 || true
ls -d /tmp/pxout3/pxup1x.mlmodelc >/dev/null 2>&1 && cp -R /tmp/pxout3/pxup1x.mlmodelc "$APP/" && echo "UP1XMODEL im Bundle" || echo "UP1XMODEL FEHLT"
xcrun coremlcompiler compile /tmp/pxup1xdw.mlpackage /tmp/pxout4 2>&1 | tail -3 || true
ls -d /tmp/pxout4/pxup1xdw.mlmodelc >/dev/null 2>&1 && cp -R /tmp/pxout4/pxup1xdw.mlmodelc "$APP/" && echo "DWMODEL im Bundle" || echo "DWMODEL FEHLT"
xcrun coremlcompiler compile /tmp/pxluma.mlpackage /tmp/pxout5 2>&1 | tail -3 || true
ls -d /tmp/pxout5/pxluma.mlmodelc >/dev/null 2>&1 && cp -R /tmp/pxout5/pxluma.mlmodelc "$APP/" && echo "LUMAMODEL im Bundle" || echo "LUMAMODEL FEHLT"

echo "--- Packe IPA ---"
APP="ios/build-derived/Build/Products/Release-iphoneos/Pylux.app"
test -d "$APP"
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Print :CFBundleDisplayName" "$APP/Info.plist"
mkdir -p out/Payload
cp -R "$APP" out/Payload/
cd out
zip -qry PXSharp-unsigned.ipa Payload
ls -lh PXSharp-unsigned.ipa
