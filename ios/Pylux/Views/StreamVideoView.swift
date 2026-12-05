// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// SwiftUI view for displaying decoded video stream

import SwiftUI
import AVFoundation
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
        // PXPlay: 10-bit PQ/EDR only for HDR; SDR uses 8-bit sRGB so the
        // image keeps its natural contrast (no PQ/LDR mismatch).
        let hdr = UserDefaults.standard.bool(forKey: "px.hdr10")
        metalLayer.pixelFormat = hdr ? .bgr10a2Unorm : .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        metalLayer.wantsExtendedDynamicRangeContent = hdr
        if let cs = CGColorSpace(name: hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB) {
            metalLayer.colorspace = cs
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
        let hz = UserDefaults.standard.integer(forKey: "px.displayHz")
        link.preferredFramesPerSecond = (hz == 120) ? 120 : 60
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private var displayLink: CADisplayLink?

    @objc private func displayTick() {
        // Live 60/120 Hz switch: no restart required.
        let hz = UserDefaults.standard.integer(forKey: "px.displayHz")
        let target = (hz == 120) ? 120 : 60
        if let link = displayLink, link.preferredFramesPerSecond != target {
            link.preferredFramesPerSecond = target
        }
        PXPlaceboTick()
    }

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
		// PlayNation: HDR/EDR auf dem iPad (10-bit PQ/BT.2020), ab iOS 17
		if #available(iOS 17.0, *) {
			avLayer.wantsExtendedDynamicRangeContent = true
		}
		os_log(.default, log: videoViewLog, "[StreamVideoUIView] setupDisplayLayer ok (EDR)")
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
