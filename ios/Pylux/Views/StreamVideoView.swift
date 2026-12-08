// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// SwiftUI view for displaying decoded video stream

import SwiftUI
import AVFoundation
import CoreImage
import QuartzCore
import os.log

private let videoViewLog = OSLog(subsystem: "com.pylux.stream", category: "StreamVideoView")

/// UIViewRepresentable that displays video via AVSampleBufferDisplayLayer.
/// Attach a PyluxVideoDecoder via setDecoder to receive decoded frames.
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
        view.setupPlaceboLayer()
        view.updateVideoGravity(displayMode)
        let b = view.bounds
        os_log(.default, log: videoViewLog, "[StreamVideoView] makeUIView created bounds=%.0fx%.0f (may be 0 before layout)", b.width, b.height)
        onViewCreated?(view)
        return view
    }

    func updateUIView(_ uiView: StreamVideoUIView, context: Context) {
        context.coordinator.aspectRatio = aspectRatio
        uiView.updateVideoGravity(displayMode)
        let b = uiView.bounds
        if b.width > 0 && b.height > 0 && (context.coordinator.lastLoggedBounds?.width != b.width || context.coordinator.lastLoggedBounds?.height != b.height) {
            os_log(.default, log: videoViewLog, "[StreamVideoView] updateUIView bounds=%.0fx%.0f", b.width, b.height)
            context.coordinator.lastLoggedBounds = b
        }
    }

    class Coordinator {
        var aspectRatio: CGFloat
        var lastLoggedBounds: CGRect?
        init(aspectRatio: CGFloat) { self.aspectRatio = aspectRatio }
    }
}

/// UIView that hosts AVSampleBufferDisplayLayer for video display.
final class StreamVideoUIView: UIView {
    weak var coordinator: StreamVideoView.Coordinator?

    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }

    /// CAMetalLayer used by the libplacebo direct-present path.
    private(set) var placeboLayer: CAMetalLayer?
    private var placeboProbed = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metalLayer = placeboLayer else { return }
        metalLayer.frame = bounds
        let scale = UIScreen.main.scale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        probePlaceboIfNeeded()
    }

    func setupPlaceboLayer() {
        let metalLayer = CAMetalLayer()
        metalLayer.frame = bounds
        // PXPlay HDR path: always the 10-bit PQ/EDR backbuffer, exactly like
        // 6054. The 6075 SDR-8-bit conditional made the whole picture follow
        // the iPad's absolute brightness and look grell.
        // 6148: the layer must match what the renderer writes. The renderer
        // encodes PQ only while px.hdr10 is on; with it off it writes sRGB. This
        // layer was hard-wired to PQ/EDR, so an SDR frame was displayed as PQ -
        // milky, blacks lifted, everything too bright. Same rule as the renderer.
        let hdrOn = UserDefaults.standard.bool(forKey: "px.hdr10")
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        if hdrOn {
            metalLayer.pixelFormat = .bgr10a2Unorm
            metalLayer.wantsExtendedDynamicRangeContent = true
            if let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
                metalLayer.colorspace = pq
            }
            // 6171: PXPlay iOS (PXSharp) sets CAEDRMetadata on the HDR layer.
            // Without it the compositor has no mastering peak for the PQ signal
            // and maps it like SDR -> grey, washed-out sky. Peak = px.hdrPeak.
            if #available(iOS 16.0, *) {
                let peak = Float(UserDefaults.standard.object(forKey: "px.hdrPeak") as? Double ?? 800.0)
                metalLayer.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005,
                                                            maxLuminance: peak,
                                                            opticalOutputScale: 100)
            }
        } else {
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.wantsExtendedDynamicRangeContent = false
            if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
                metalLayer.colorspace = srgb
            }
            if #available(iOS 16.0, *) {
                metalLayer.edrMetadata = nil
            }
        }
        metalLayer.zPosition = 1
        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.drawableSize = CGSize(width: bounds.width * UIScreen.main.scale,
                                         height: bounds.height * UIScreen.main.scale)
        metalLayer.isHidden = true
        layer.addSublayer(metalLayer)
        placeboLayer = metalLayer
        UserDefaults.standard.set(Int(metalLayer.pixelFormat.rawValue), forKey: "px.plLayerFmt")
        UserDefaults.standard.set(metalLayer.colorspace?.name as String? ?? "-", forKey: "px.plLayerCS")

        // Do NOT create the libplacebo swapchain here: SwiftUI often calls
        // makeUIView before layoutSubviews, so `bounds` is 0x0 and the
        // swapchain would stay black. The probe runs from layoutSubviews once
        // the view has a real size.
        probePlaceboIfNeeded()
    }

    /// Creates the libplacebo renderer/swapchain only when the layer has a
    /// real drawable size. This fixes the intermittent black stream at start
    /// (CAMetalLayer drawableSize = 0x0 -> black swapchain).
    private func probePlaceboIfNeeded() {
        guard !placeboProbed,
              let metalLayer = placeboLayer,
              bounds.width > 0, bounds.height > 0 else { return }
        placeboProbed = true

        let scale = UIScreen.main.scale
        metalLayer.frame = bounds
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)

        let ready = PXPlaceboProbeLayer(Unmanaged.passUnretained(metalLayer).toOpaque())
        UserDefaults.standard.set(Int(metalLayer.pixelFormat.rawValue), forKey: "px.plLayerFmt")
        UserDefaults.standard.set(metalLayer.colorspace?.name as String? ?? "-", forKey: "px.plLayerCS")
        let magicSR = UserDefaults.standard.integer(forKey: "px.superRes") >= 3
        if UserDefaults.standard.integer(forKey: "px.placebo") > 0 && ready && !magicSR {
            metalLayer.isHidden = false
            startPlaceboDisplayLinkIfNeeded()
        }
    }

    /// Starts/restarts the FramePacing CADisplayLink. Must also run when the
    /// view returns to a window after a stream reconnect, otherwise decoded
    /// frames are never presented (black screen on every reconnect).
    private func startPlaceboDisplayLinkIfNeeded() {
        guard displayLink == nil, placeboProbed, let metalLayer = placeboLayer else { return }
        let placeboOn = UserDefaults.standard.integer(forKey: "px.placebo") > 0
        let magicSR = UserDefaults.standard.integer(forKey: "px.superRes") >= 3
        guard placeboOn && !magicSR else { return }
        metalLayer.isHidden = false
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        Self.applyPacingRate(to: link)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private var displayLink: CADisplayLink?

    /// 6079: `preferredFrameRateRange` (the modern API) instead of the
    /// deprecated fixed `preferredFramesPerSecond`. The range is locked to the
    /// stream rate so the 6054 pacing (60 fps content on a 60/120 Hz panel)
    /// stays identical and the system does not switch cadences mid-stream.
    private static func applyPacingRate(to link: CADisplayLink) {
        let hz = UserDefaults.standard.integer(forKey: "px.displayHz")
        let target = Float((hz == 120) ? 120 : 60)
        if #available(iOS 15.0, *) {
            let r = link.preferredFrameRateRange
            if r.minimum != target || r.maximum != target || r.preferred != target {
                link.preferredFrameRateRange = CAFrameRateRange(
                    minimum: target, maximum: target, preferred: target)
            }
        } else if link.preferredFramesPerSecond != Int(target) {
            link.preferredFramesPerSecond = Int(target)
        }
    }

    private static func pacingRateNeedsUpdate(_ link: CADisplayLink) -> Bool {
        let hz = UserDefaults.standard.integer(forKey: "px.displayHz")
        let target = Float((hz == 120) ? 120 : 60)
        if #available(iOS 15.0, *) {
            let r = link.preferredFrameRateRange
            return r.minimum != target || r.maximum != target || r.preferred != target
        } else {
            return link.preferredFramesPerSecond != Int(target)
        }
    }

    @objc private func displayTick() {
        // Live 60/120 Hz switch: no restart required.
        if let link = displayLink, Self.pacingRateNeedsUpdate(link) {
            Self.applyPacingRate(to: link)
        }
        // 6193: report what the display link really runs at. `duration` is the
        // actual refresh interval, so 8.33 ms proves 120 Hz and 16.67 ms proves
        // the system kept us at 60 no matter what we asked for.
        tickDiag += 1
        if tickDiag % 60 == 0, let link = displayLink {
            let d = UserDefaults.standard
            d.set(Double(link.duration * 1000.0), forKey: "px.linkDurMs")
            let r = link.preferredFrameRateRange
            d.set(Double(r.minimum), forKey: "px.linkMin")
            d.set(Double(r.maximum), forKey: "px.linkMax")
            d.set(Double(r.preferred ?? 0), forKey: "px.linkPref")
            d.set(Int(UIScreen.main.maximumFramesPerSecond), forKey: "px.screenMaxHz")
            d.set(Double(link.timestamp), forKey: "px.linkTs")
        }
        PXPlaceboTick()
    }

    private var tickDiag = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        } else {
            // Reconnect: the view came back into the window. The display link
            // was invalidated on the way out; without this restart the
            // decoder keeps running but nothing is ever presented (black).
            if placeboProbed { probePlaceboIfNeeded() }
            startPlaceboDisplayLinkIfNeeded()
        }
    }

	func setupDisplayLayer() {
		guard let avLayer = layer as? AVSampleBufferDisplayLayer else { return }
		avLayer.videoGravity = .resizeAspect
		avLayer.backgroundColor = UIColor.black.cgColor
		// 6174: EDR nur, wenn px.hdr10 an ist. Mit HDR aus liefert der Decoder
		// 8-bit BT.709 (SDR); ein EDR-Layer wuerde diese Werte trotzdem durch die
		// HDR-Anzeige schicken und das Bild aufhellen.
		let hdrEDR = UserDefaults.standard.bool(forKey: "px.hdr10")
		if #available(iOS 17.0, *) {
			avLayer.wantsExtendedDynamicRangeContent = hdrEDR
		}
		os_log(.default, log: videoViewLog, "[StreamVideoUIView] setupDisplayLayer ok (EDR=%d)", hdrEDR ? 1 : 0)
    }

    func updateVideoGravity(_ mode: DisplayMode) {
        let gravity: AVLayerVideoGravity
        switch mode {
        case .fit: gravity = .resizeAspect
        case .zoom: gravity = .resizeAspectFill
        case .stretch: gravity = .resize
        }
        guard let avLayer = layer as? AVSampleBufferDisplayLayer else { return }
        if avLayer.videoGravity == gravity { return }
        avLayer.videoGravity = gravity
        // Nudge the layer to re-apply videoGravity (otherwise it can look like "fit" until layout/orientation changes).
        avLayer.flush()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Display layer for attaching to VideoDecoder.
    var videoDisplayLayer: AVSampleBufferDisplayLayer? {
        layer as? AVSampleBufferDisplayLayer
    }
}
