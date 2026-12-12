// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Merges physical `GameController` input with on-screen touch controls into `ChiakiControllerState` (Android `StreamInput`).

import CoreMotion
import Foundation
import GameController
import os.log

private let inputLog = OSLog(subsystem: "com.pylux.stream", category: "StreamInput")

/// Owns merged `ChiakiControllerState` and notifies `StreamSession` when it changes.
/// Merges are **event-driven** like Android: touch overlay updates, `GCController` `valueChangedHandler`,
/// and connect/disconnect — not on a display link. Android's `StreamInput` calls `controllerStateUpdated()`
/// only from touch/sensor/key/motion handlers, which avoids stacking many `set_controller_state` calls per
/// frame and losing brief button edges in the feedback sender before its thread runs.
class StreamInput {
    // MARK: - Session hook

    var controllerStateChangedCallback: ((UnsafePointer<ChiakiControllerState>) -> Void)?

    // MARK: - State

    private var controllerState = ChiakiControllerState()
    private var touchOverlayState = ChiakiControllerState()
    // Physical DualSense touchpad (click + up to two fingers). Tracked persistently
    // because chiaki touch ids are handles that must survive across merges.
    private var physicalTouchpadState = ChiakiControllerState()
    private var padFinger1Id: Int8 = -1
    private var padFinger2Id: Int8 = -1
    private weak var attachedController: GCController?
    // 6182: strong reference as well. After a Bluetooth reconnect iOS can hand
    // out a new GCController object and drop the old one; a weak-only reference
    // then silently becomes nil while the app keeps polling a dead pad, which is
    // exactly the "controller sometimes does not react at all" symptom.
    private var strongController: GCController?
    private var lastInputEvent = CFAbsoluteTimeGetCurrent()
    private var lastDiscoveryAttempt: CFAbsoluteTime = 0
    private var lastStateHash: Int = -1
    private let swapButtons: Bool
    // Motion (gyro/accel/orientation) streamed to the console, per the user's
    // MotionSource setting: the controller's sensors (GCMotion), this device's
    // sensors (CoreMotion), or off. Raw gyro/accel are fed through the shared C
    // orientation tracker exactly like Qt's SDL path.
    private var motionSource: MotionSource
    private var orientationTracker = ChiakiOrientationTracker()
    private var accelZero = ChiakiAccelNewZero()
    private let deviceMotion = CMMotionManager()
    // 6171: 60 Hz poll. GameController events alone can miss a constant stick
    // bias; the poll lets the resting-centre adapt until the drift is zero.
    private var inputPollTimer: Timer?
    private let motionForceOff = true
    private var prefsObserver: NSObjectProtocol?

    // 6175: one-shot resting centre per controller.
    //
    // A worn stick rests off-centre, and the raw value then looks like a
    // permanent camera push ("pan up"). 6170/6171 tried to learn that centre
    // continuously, which also learned deliberately held positions and left a
    // permanent offset - that was the real pan-up. 6173 removed all of it, so
    // the drift came back. This version learns once, only from a stick that is
    // both near rest and measurably stable, stores it per controller, and
    // never adapts again while playing.
    private var stickCentre = (lx: Float(0), ly: Float(0), rx: Float(0), ry: Float(0))
    private var stickCentreKey: String?
    private var stickCentreReady = false
    private var stickLearnCount = 0
    private var stickLearnSum = (lx: Float(0), ly: Float(0), rx: Float(0), ry: Float(0))
    private var stickLearnMin = (lx: Float(2), ly: Float(2), rx: Float(2), ry: Float(2))
    private var stickLearnMax = (lx: Float(-2), ly: Float(-2), rx: Float(-2), ry: Float(-2))
    // 6188: Bluetooth spikes. The camera jumped down on its own every 20-30 s
    // and had to be fought back up, while the pad rested at zero in between:
    // that is a single-sample spike from the link, straight through the
    // deadzone and into a full stick deflection. A 3-tap median throws a
    // one-frame spike away completely, and a slew limit stops a longer burst
    // from snapping the camera in one step. Real stick movement survives both
    // (it is monotonic), at the cost of one poll (~16 ms) of latency.
    private var rawHistL = [(Float(0), Float(0)), (Float(0), Float(0)), (Float(0), Float(0))]
    private var rawHistR = [(Float(0), Float(0)), (Float(0), Float(0)), (Float(0), Float(0))]
    private var rawHistIdx = 0
    private var lastStable = (lx: Float(0), ly: Float(0), rx: Float(0), ry: Float(0))
    // 6240: Selbstheilung fuer ein falsch gelerntes Stick-Zentrum. Liegt der
    // Stick stabil weit weg vom gespeicherten Zentrum, wird nach ~1,5 s neu
    // gelernt. Ohne das zieht ein einmal falsch gelerntes Zentrum die Kamera
    // dauerhaft in eine Richtung ("rechter Stick dreht nach oben").
    private var stickDriftCount = 0
    private var stickDriftSum = (lx: Float(0), ly: Float(0), rx: Float(0), ry: Float(0))
    private var stickDriftMin = (lx: Float(2), ly: Float(2), rx: Float(2), ry: Float(2))
    private var stickDriftMax = (lx: Float(-2), ly: Float(-2), rx: Float(-2), ry: Float(-2))
    private var spikeRejects = 0
    private var stickDebugTick = 0
    // 6202: input timing probe. Measures what the app contributes to latency:
    // how often the 60 Hz poll actually runs, the longest gap between two poll
    // callbacks (main-thread stalls), how many controller events arrive, and how
    // long the state-send callback takes. Written to Documents/input.json once
    // per second (off the main thread).
    private var probeLastTick: CFAbsoluteTime = 0
    private var probeTicks = 0
    private var probeEvents = 0
    private var probeMaxGapMs: Double = 0
    private var probeLastWrite: CFAbsoluteTime = 0
    private var probeSendSumMs: Double = 0
    private var probeSendCount = 0

    private var sentTick = 0


    // 6202: written from a background queue so the probe itself cannot stall
    // the run loop it is measuring.
    private func writeInputProbe(_ now: CFAbsoluteTime) {
        let dt = now - probeLastWrite
        probeLastWrite = now
        let ticks = probeTicks, events = probeEvents, gap = probeMaxGapMs
        let sendAvg = probeSendCount > 0 ? probeSendSumMs / Double(probeSendCount) : 0
        probeTicks = 0
        probeEvents = 0
        probeMaxGapMs = 0
        probeSendSumMs = 0
        probeSendCount = 0
        guard dt > 0.2 else { return }
        let payload: [String: Any] = [
            "pollHz": Double(ticks) / dt,
            "evtHz": Double(events) / dt,
            "maxGapMs": gap,
            "sendMs": sendAvg,
            "t": Date().timeIntervalSince1970,
        ]
        DispatchQueue.global(qos: .utility).async {
            guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            try? data.write(to: docs.appendingPathComponent("input.json"), options: .atomic)
        }
    }

    private func median3(_ a: Float, _ b: Float, _ c: Float) -> Float {
        max(min(a, b), min(max(a, b), c))
    }

    private func stableSticks(lx: Float, ly: Float, rx: Float, ry: Float)
        -> (lx: Float, ly: Float, rx: Float, ry: Float) {
        // 6198: no latency on normal input. A jump of 0.35 or less between two
        // polls is ordinary stick movement - pass it straight through. Only a
        // larger step can be a Bluetooth spike, and only that goes through the
        // median/slew below. The previous version median-filtered EVERY sample,
        // which added a poll of delay to every movement (the "controller reacts
        // late" report).
        let step = max(max(abs(lx - lastStable.lx), abs(ly - lastStable.ly)),
                       max(abs(rx - lastStable.rx), abs(ry - lastStable.ry)))
        if step <= 0.35 {
            lastStable = (lx, ly, rx, ry)
            rawHistL[rawHistIdx] = (lx, ly)
            rawHistR[rawHistIdx] = (rx, ry)
            rawHistIdx = (rawHistIdx + 1) % 3
            return lastStable
        }

        rawHistL[rawHistIdx] = (lx, ly)
        rawHistR[rawHistIdx] = (rx, ry)
        rawHistIdx = (rawHistIdx + 1) % 3
        var f = (lx: median3(rawHistL[0].0, rawHistL[1].0, rawHistL[2].0),
                 ly: median3(rawHistL[0].1, rawHistL[1].1, rawHistL[2].1),
                 rx: median3(rawHistR[0].0, rawHistR[1].0, rawHistR[2].0),
                 ry: median3(rawHistR[0].1, rawHistR[1].1, rawHistR[2].1))
        // A real flick is still allowed to move fast: 0.8 per poll reaches full
        // deflection in two frames, while a one-sample spike is rejected by the
        // median before it ever gets here.
        let limit: Float = 0.8
        func slew(_ v: Float, _ last: Float) -> Float {
            if abs(v - last) > limit { return last + (v > last ? limit : -limit) }
            return v
        }
        let before = f
        f.lx = slew(f.lx, lastStable.lx)
        f.ly = slew(f.ly, lastStable.ly)
        f.rx = slew(f.rx, lastStable.rx)
        f.ry = slew(f.ry, lastStable.ry)
        if abs(before.lx - f.lx) > 0.001 || abs(before.ly - f.ly) > 0.001 ||
           abs(before.rx - f.rx) > 0.001 || abs(before.ry - f.ry) > 0.001 {
            spikeRejects += 1
            if spikeRejects % 20 == 1 {
                UserDefaults.standard.set(spikeRejects, forKey: "px.stickFiltered")
            }
        }
        lastStable = f
        return f
    }

    /// The currently attached physical controller (if any). Used by `StreamRumbleFeedback` to route haptics.
    var currentController: GCController? { attachedController ?? GCController.controllers().first }

    // MARK: - Lifecycle

    init() {
        let prefs = StreamPreferences.load()
        swapButtons = prefs.swapCrossMoon
        motionSource = motionForceOff ? .off : prefs.motionSource
        chiaki_controller_state_set_idle(&controllerState)
        chiaki_controller_state_set_idle(&touchOverlayState)
        chiaki_controller_state_set_idle(&physicalTouchpadState)
        chiaki_orientation_tracker_init(&orientationTracker)
        chiaki_accel_new_zero_set_inactive(&accelZero, false)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidConnect),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidDisconnect),
            name: .GCControllerDidDisconnect,
            object: nil
        )
        prefsObserver = NotificationCenter.default.addObserver(
            forName: .streamPreferencesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.motionSource = self.motionForceOff ? .off : StreamPreferences.load().motionSource
            self.reconfigureMotionSources()
        }
        if let controller = GCController.controllers().first {
            attachController(controller)
        } else {
            reconfigureMotionSources()
        }
        startInputPolling()
    }

    deinit {
        inputPollTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        if let obs = prefsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        deviceMotion.stopDeviceMotionUpdates()
        // Power down the controller's sensors too (they were manually activated);
        // leaving them on drains a Bluetooth DualSense after the stream ends.
        if let motion = (attachedController ?? GCController.controllers().first)?.motion {
            motion.valueChangedHandler = nil
            if motion.sensorsRequireManualActivation && motion.sensorsActive {
                motion.sensorsActive = false
            }
        }
    }

    // MARK: - Touch overlay (from `StreamTouchControlsContainerView`)

    /// Replaces cached overlay state and recomputes merge (always applied so button-only deltas are not skipped).
    func syncTouchOverlayState(_ state: ChiakiControllerState) {
        touchOverlayState = state
        mergeGamepadWithTouchAndNotify()
    }

    func clearTouchOverlayState() {
        chiaki_controller_state_set_idle(&touchOverlayState)
        mergeGamepadWithTouchAndNotify()
    }

    /// Momentary console button from the in-stream PXPlay bar (PS / Share / Options).
    func pulseButton(_ maskBit: UInt32, duration: TimeInterval = 0.14) {
        var state = ChiakiControllerState()
        state.buttons = maskBit
        syncTouchOverlayState(state)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.clearTouchOverlayState()
        }
    }

    /// Call when the Chiaki session is ready to send feedback so the first post-connect `set_controller_state` is not skipped.
    func resendMergedControllerStateIfNeeded() {
        lastStateHash = -1
        mergeGamepadWithTouchAndNotify()
    }

    // MARK: - GameController

    @objc private func controllerDidConnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        attachController(controller)
    }

    @objc private func controllerDidDisconnect(_ notification: Notification) {
        if notification.object as? GCController === attachedController ||
           notification.object as? GCController === strongController {
            attachedController = nil
            strongController = nil
        }
        // 6182: if another pad is still connected, bind it immediately instead
        // of waiting for the next connect notification (which iOS sometimes
        // never posts for the second controller).
        if let next = GCController.controllers().first {
            attachController(next)
        } else if let motion = (notification.object as? GCController)?.motion {
            motion.valueChangedHandler = nil
            if motion.sensorsRequireManualActivation && motion.sensorsActive {
                motion.sensorsActive = false
            }
        }
        reconfigureMotionSources()
        mergeGamepadWithTouchAndNotify()
    }

    private func startInputPolling() {
        inputPollTimer?.invalidate()
        // 6213: 120 Hz statt 60 Hz. Gemessen: der 60-Hz-Timer laeuft exakt, aber
        // jede Abfrage kommt ~1,5 ms zu spaet (maxGap 18,2 statt 16,7 ms) - die
        // Wartezeit zwischen Tastendruck und Abfrage halbiert sich damit von
        // durchschnittlich 9 ms auf 4,5 ms. Ueber px.inputHz einstellbar.
        let d = UserDefaults.standard
        let hz = d.object(forKey: "px.inputHz") != nil
            ? max(60, min(240, d.integer(forKey: "px.inputHz")))
            : 120
        let timer = Timer(timeInterval: 1.0 / Double(hz), repeats: true) { [weak self] _ in
            self?.inputWatchdogThenMerge()
        }
        RunLoop.main.add(timer, forMode: .common)
        inputPollTimer = timer
    }

    /// 6182: the poll also repairs the controller binding. GameController can
    /// drop a Bluetooth pad (idle, switch to another app, battery saver) without
    /// the app noticing: the poll then reads a controller that no longer
    /// delivers values and every input is lost until the stream is restarted.
    private func inputWatchdogThenMerge() {
        let now = CFAbsoluteTimeGetCurrent()
        probeTicks += 1
        if probeLastTick > 0 {
            let gap = (now - probeLastTick) * 1000.0
            if gap > probeMaxGapMs { probeMaxGapMs = gap }
        }
        probeLastTick = now
        if probeLastWrite <= 0 { probeLastWrite = now }
        if now - probeLastWrite >= 1.0 { writeInputProbe(now) }
        if now - lastInputEvent > 2.5 {
            // Nothing for 2.5 s while the pad should be alive: re-resolve it.
            let all = GCController.controllers()
            if let live = all.first(where: { $0 !== strongController }) ?? all.first {
                if live !== strongController {
                    os_log(.default, log: inputLog,
                           "[Input] reconnect: rebinding controller %{public}@",
                           live.vendorName ?? "?")
                    attachController(live)
                }
                // 6202: same object - leave it alone. Re-registering the handlers
                // every 2.5 s (and rebuilding the poll timer) made the input path
                // jitter for no benefit.
            } else if now - lastDiscoveryAttempt > 8.0 {
                lastDiscoveryAttempt = now
                os_log(.default, log: inputLog, "[Input] no controller, discovery")
                GCController.startWirelessControllerDiscovery(completionHandler: nil)
            }
            lastInputEvent = now
        }
        mergeGamepadWithTouchAndNotify()
    }

    private func attachController(_ controller: GCController) {
        attachedController = controller
        strongController = controller
        // 6182: let the system treat this pad as player 1. Without an index iOS
        // is free to re-order/replace controllers, which is one of the ways a
        // live pad can end up unbound.
        controller.playerIndex = .index1
        // By default iOS binds the Create/Share button to the system capture
        // gestures (press = screenshot, long-press = recording) and swallows the
        // presses, so the OPTIONS+SHARE menu chord could never fire from a
        // physical controller. Claim these buttons for the stream: SHARE/OPTIONS
        // must reach the console, and Home is the PS button.
        if let pad = controller.extendedGamepad {
            for button in [pad.buttonOptions, pad.buttonMenu, pad.buttonHome].compactMap({ $0 }) {
                button.preferredSystemGestureState = .disabled
            }
        }
        registerHandlers(on: controller)
        reconfigureMotionSources()
        startInputPolling()
        mergeGamepadWithTouchAndNotify()
    }

    /// 6182: (re)install every handler. Idempotent, so the watchdog can call it
    /// when a reconnect left the pads without handlers.
    private func registerHandlers(on controller: GCController) {
        let bump: () -> Void = { [weak self] in
            guard let self else { return }
            self.lastInputEvent = CFAbsoluteTimeGetCurrent()
            self.probeEvents += 1
            self.mergeGamepadWithTouchAndNotify()
        }
        // 6186: no physicalInputProfile handler - Swift cannot type its
        // valueDidChangeHandler here without more ceremony, and the pad
        // handlers below plus the watchdog already cover a reconnect. Keeping
        // the typed local out avoids re-breaking the build.
        controller.extendedGamepad?.valueChangedHandler = { _, _ in bump() }
        controller.microGamepad?.valueChangedHandler = { _, _ in bump() }
        if let ds = controller.extendedGamepad as? GCDualSenseGamepad {
            ds.touchpadButton.pressedChangedHandler = { _, _, _ in bump() }
            ds.touchpadPrimary.valueChangedHandler = { _, _, _ in bump() }
            ds.touchpadSecondary.valueChangedHandler = { _, _, _ in bump() }
        }
    }

    // MARK: - Motion sources

    /// True when the current MotionSource resolves to the controller's sensors.
    private var usesControllerMotion: Bool {
        // Resolve against the same controller the merge uses (currentController
        // falls back to GCController.controllers().first before the connect
        // notification lands), so buttons and motion always agree on the source.
        guard currentController?.motion != nil else { return false }
        return motionSource == .auto || motionSource == .controller
    }

    /// True when the current MotionSource resolves to this device's sensors.
    private var usesPhoneMotion: Bool {
        switch motionSource {
        case .phone: return true
        case .auto: return currentController?.motion == nil
        case .controller, .off: return false
        }
    }

    /// Start/stop the controller's and the phone's motion sensors to match the
    /// MotionSource setting and what is currently attached. Called at init, on
    /// controller connect/disconnect, and on preference changes (live).
    private func reconfigureMotionSources() {
        // Controller sensors (DualSense/DS4 need manual activation on iOS). Each
        // sample drives a merge so the feedback stream carries continuously-live
        // motion.
        if let motion = currentController?.motion {
            if usesControllerMotion {
                if motion.sensorsRequireManualActivation && !motion.sensorsActive {
                    motion.sensorsActive = true
                }
                motion.valueChangedHandler = { [weak self] _ in self?.mergeGamepadWithTouchAndNotify() }
            } else {
                motion.valueChangedHandler = nil
                if motion.sensorsRequireManualActivation && motion.sensorsActive {
                    motion.sensorsActive = false
                }
            }
        }

        // Phone sensors via CoreMotion, at the controller-sensor-comparable 60Hz.
        if usesPhoneMotion {
            if !deviceMotion.isDeviceMotionActive && deviceMotion.isDeviceMotionAvailable {
                deviceMotion.deviceMotionUpdateInterval = 1.0 / 60.0
                deviceMotion.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                    guard motion != nil else { return }
                    self?.mergeGamepadWithTouchAndNotify()
                }
            }
        } else if deviceMotion.isDeviceMotionActive {
            deviceMotion.stopDeviceMotionUpdates()
        }
    }

    // MARK: - Merge + notify

    private func mergeGamepadWithTouchAndNotify() {
        var gamepad = ChiakiControllerState()
        chiaki_controller_state_set_idle(&gamepad)
        let controller = attachedController ?? GCController.controllers().first
        if let c = controller {
            fillGamepadState(&gamepad, controller: c)
            updatePhysicalTouchpad(c)
        } else {
            clearPhysicalTouchpad()
        }
        applyMotion(to: &gamepad, controller: controller)
        var merged = ChiakiControllerState()
        chiaki_controller_state_set_idle(&merged)
        chiaki_controller_state_or(&merged, &gamepad, &touchOverlayState)
        chiaki_controller_state_or(&controllerState, &merged, &physicalTouchpadState)
        notifyIfChanged()
        // 6179: what we actually SEND, not just what the stick reports. If the
        // camera still moves while these are zero, the drift is not our input
        // path at all (game side, gyro or touchpad).
        sentTick += 1
        if sentTick % 60 == 0 {
            let d = UserDefaults.standard
            d.set([Int(controllerState.left_x), Int(controllerState.left_y),
                   Int(controllerState.right_x), Int(controllerState.right_y)],
                  forKey: "px.sentAxes")
            d.set(Int(controllerState.buttons), forKey: "px.sentButtons")
        }
    }

    // MARK: - Physical DualSense touchpad

    /// Poll the physical DualSense touchpad into `physicalTouchpadState`: the pad
    /// click -> BUTTON_TOUCHPAD (bit 14), and up to two fingers -> `touches[]`.
    /// DS4 and non-DualSense controllers expose no touchpad through GameController,
    /// so this is a no-op for them (physical pad unavailable — the on-screen
    /// overlay remains the touchpad path).
    private func updatePhysicalTouchpad(_ controller: GCController) {
        guard let ds = controller.extendedGamepad as? GCDualSenseGamepad else {
            clearPhysicalTouchpad()
            return
        }
        let touchpadBit = UInt32(1 << 14)
        if ds.touchpadButton.isPressed { physicalTouchpadState.buttons |= touchpadBit }
        else { physicalTouchpadState.buttons &= ~touchpadBit }

        // Finger presence: on iOS, GameController does not reliably surface the
        // DualSense capacitive touch through touchpadButton.isTouched — it tracks
        // the CLICK, which forced click-and-drag before swipes registered (and made
        // a plain click unusable). Treat non-zero axes as presence (like finger 2
        // always did), keeping isTouched as a bonus signal where it works. Only
        // false-negative is a finger resting exactly at dead center — a public-API
        // limitation, not worked around.
        // 6173: forward only the touchpad CLICK. Touch positions are not sent:
        // a resting thumb or axis noise made some games pan the camera.
        if padFinger1Id >= 0 { chiaki_controller_state_stop_touch(&physicalTouchpadState, UInt8(padFinger1Id)); padFinger1Id = -1 }
        if padFinger2Id >= 0 { chiaki_controller_state_stop_touch(&physicalTouchpadState, UInt8(padFinger2Id)); padFinger2Id = -1 }
    }

    private func updatePadFinger(present: Bool, dpad: GCControllerDirectionPad, id: inout Int8) {
        if present {
            // touchpad axes are [-1, 1]; PS touchpad space is [0, 1919] x [0, 941],
            // y down-positive (GameController y is up-positive, so invert).
            let x = UInt16(max(0, min(1919, Int(((dpad.xAxis.value + 1) / 2) * 1919))))
            let y = UInt16(max(0, min(941, Int(((1 - dpad.yAxis.value) / 2) * 941))))
            if id < 0 {
                id = chiaki_controller_state_start_touch(&physicalTouchpadState, x, y)
            } else {
                chiaki_controller_state_set_touch_pos(&physicalTouchpadState, UInt8(id), x, y)
            }
        } else if id >= 0 {
            chiaki_controller_state_stop_touch(&physicalTouchpadState, UInt8(id))
            id = -1
        }
    }

    private func clearPhysicalTouchpad() {
        if padFinger1Id >= 0 { chiaki_controller_state_stop_touch(&physicalTouchpadState, UInt8(padFinger1Id)); padFinger1Id = -1 }
        if padFinger2Id >= 0 { chiaki_controller_state_stop_touch(&physicalTouchpadState, UInt8(padFinger2Id)); padFinger2Id = -1 }
        physicalTouchpadState.buttons &= ~UInt32(1 << 14)
    }

    private func applyDeadzone(_ x: Float, _ y: Float, _ dz: Float = 0.15) -> (x: Float, y: Float) {
        let m = sqrt(x * x + y * y)
        guard m.isFinite, m >= dz, m > 0.0001 else { return (x: 0, y: 0) }
        let s = (m - dz) / (1 - dz) / m
        return (x: x * s, y: y * s)
    }

    // 6178: learn the resting centre once, then never touch it again.
    //
    // 6175 stored a centre of exactly (0,0,0,0) - it was learned from a
    // controller that had not reported yet, so the drift was never subtracted
    // and the camera kept walking. A real analog stick always has a little
    // noise; an exact zero over 45 samples means "no data", never "centred".
    private func updateStickCentre(controller: GCController,
                                   lx: Float, ly: Float, rx: Float, ry: Float) {
        let defaults = UserDefaults.standard
        let key = "px.stickCentre.\(controller.vendorName ?? "controller")"

        // Remote request to throw the stored centre away (remote.json
        // "stickRecal": 1, or after a controller swap that kept the same name).
        if defaults.integer(forKey: "px.stickRecal") != 0 {
            defaults.set(0, forKey: "px.stickRecal")
            defaults.removeObject(forKey: key)
            stickCentreKey = nil
            stickCentreReady = false
            stickLearnCount = 0
            stickCentre = (0, 0, 0, 0)
        }

        if stickCentreKey != key {
            stickCentreKey = key
            stickCentreReady = false
            stickLearnCount = 0
            stickLearnSum = (0, 0, 0, 0)
            stickLearnMin = (2, 2, 2, 2)
            stickLearnMax = (-2, -2, -2, -2)
            if let stored = defaults.array(forKey: key) as? [Double], stored.count == 4 {
                let bad = stored.allSatisfy { abs($0) < 1e-6 }
                // 6240: Ein ruhender Stick liegt immer nahe der Mitte. Ein
                // gespeichertes Zentrum mit |Wert| >= 0.35 wurde zwangslaeufig
                // gelernt, waehrend der Stick gehalten wurde, und verschiebt
                // danach jede Achse dauerhaft (Kamera laeuft von allein).
                let implausible = stored.contains { abs($0) >= 0.35 }
                if !bad && !implausible {
                    stickCentre = (Float(stored[0]), Float(stored[1]),
                                   Float(stored[2]), Float(stored[3]))
                    stickCentreReady = true
                    defaults.set([Double(stickCentre.lx), Double(stickCentre.ly),
                                  Double(stickCentre.rx), Double(stickCentre.ry)],
                                 forKey: "px.stickCentreUsed")
                    return
                }
                // Ungueltig (vor dem ersten Controllerbericht gelernt oder
                // waehrend der Stick gehalten wurde): verwerfen und neu lernen.
                defaults.removeObject(forKey: key)
            }
        }
        // 6240: Selbstheilung. Der Stick liegt stabil, aber weit weg vom
        // gespeicherten Zentrum (falsch gelernt, Controller getauscht, Stick
        // altert): nach ~1,5 s stabiler Ruhe wird neu gelernt. Ein falsches
        // Zentrum ist genau der Fehler "Stick dreht von allein nach oben".
        if stickCentreReady {
            let far = max(abs(lx - stickCentre.lx), abs(ly - stickCentre.ly),
                          abs(rx - stickCentre.rx), abs(ry - stickCentre.ry)) > 0.30
            if far {
                stickDriftCount += 1
                stickDriftSum.lx += lx; stickDriftSum.ly += ly
                stickDriftSum.rx += rx; stickDriftSum.ry += ry
                stickDriftMin.lx = min(stickDriftMin.lx, lx); stickDriftMin.ly = min(stickDriftMin.ly, ly)
                stickDriftMin.rx = min(stickDriftMin.rx, rx); stickDriftMin.ry = min(stickDriftMin.ry, ry)
                stickDriftMax.lx = max(stickDriftMax.lx, lx); stickDriftMax.ly = max(stickDriftMax.ly, ly)
                stickDriftMax.rx = max(stickDriftMax.rx, rx); stickDriftMax.ry = max(stickDriftMax.ry, ry)
                let stable = (stickDriftMax.lx - stickDriftMin.lx) < 0.03 &&
                             (stickDriftMax.ly - stickDriftMin.ly) < 0.03 &&
                             (stickDriftMax.rx - stickDriftMin.rx) < 0.03 &&
                             (stickDriftMax.ry - stickDriftMin.ry) < 0.03
                if stickDriftCount >= 90 && stable {
                    let n = Float(stickDriftCount)
                    stickCentre = (stickDriftSum.lx / n, stickDriftSum.ly / n,
                                   stickDriftSum.rx / n, stickDriftSum.ry / n)
                    defaults.set([Double(stickCentre.lx), Double(stickCentre.ly),
                                  Double(stickCentre.rx), Double(stickCentre.ry)], forKey: key)
                    defaults.set([Double(stickCentre.lx), Double(stickCentre.ly),
                                  Double(stickCentre.rx), Double(stickCentre.ry)],
                                 forKey: "px.stickCentreUsed")
                    stickDriftCount = 0
                }
            }
            if !far || stickDriftCount == 0 {
                stickDriftCount = 0
                stickDriftSum = (0, 0, 0, 0)
                stickDriftMin = (2, 2, 2, 2)
                stickDriftMax = (-2, -2, -2, -2)
            }
            return
        }
        guard !stickCentreReady else { return }

        // No controller data at all yet: exactly zero on every axis. Learning
        // from this is what produced the (0,0,0,0) centre.
        if lx == 0 && ly == 0 && rx == 0 && ry == 0 {
            stickLearnCount = 0
            stickLearnMin = (2, 2, 2, 2)
            stickLearnMax = (-2, -2, -2, -2)
            return
        }

        // Only a stick that is near rest AND steady counts: a held stick is
        // either further out than this, or still moving while it is held.
        let nearRest = max(abs(lx), abs(ly)) < 0.35 && max(abs(rx), abs(ry)) < 0.35
        guard nearRest else {
            stickLearnCount = 0
            stickLearnMin = (2, 2, 2, 2)
            stickLearnMax = (-2, -2, -2, -2)
            return
        }
        stickLearnSum.lx += lx; stickLearnSum.ly += ly
        stickLearnSum.rx += rx; stickLearnSum.ry += ry
        stickLearnMin.lx = min(stickLearnMin.lx, lx); stickLearnMin.ly = min(stickLearnMin.ly, ly)
        stickLearnMin.rx = min(stickLearnMin.rx, rx); stickLearnMin.ry = min(stickLearnMin.ry, ry)
        stickLearnMax.lx = max(stickLearnMax.lx, lx); stickLearnMax.ly = max(stickLearnMax.ly, ly)
        stickLearnMax.rx = max(stickLearnMax.rx, rx); stickLearnMax.ry = max(stickLearnMax.ry, ry)
        stickLearnCount += 1

        // ~0.75 s at the 60 Hz poll, and every axis must have stayed within
        // 0.04 - a resting stick is that stable, a held one is not.
        guard stickLearnCount >= 45 else { return }
        let stable = (stickLearnMax.lx - stickLearnMin.lx) < 0.04 &&
                     (stickLearnMax.ly - stickLearnMin.ly) < 0.04 &&
                     (stickLearnMax.rx - stickLearnMin.rx) < 0.04 &&
                     (stickLearnMax.ry - stickLearnMin.ry) < 0.04
        guard stable else {
            stickLearnCount = 0
            stickLearnMin = (2, 2, 2, 2)
            stickLearnMax = (-2, -2, -2, -2)
            return
        }
        let n = Float(stickLearnCount)
        stickCentre = (stickLearnSum.lx / n, stickLearnSum.ly / n,
                       stickLearnSum.rx / n, stickLearnSum.ry / n)
        stickCentreReady = true
        defaults.set([Double(stickCentre.lx), Double(stickCentre.ly),
                      Double(stickCentre.rx), Double(stickCentre.ry)],
                     forKey: key)
        defaults.set([Double(stickCentre.lx), Double(stickCentre.ly),
                      Double(stickCentre.rx), Double(stickCentre.ry)],
                     forKey: "px.stickCentreUsed")
    }

    /// Clamped float -> Int16. Never traps on >1.0 / NaN (Swift Int16(Float) does).
    private func axis16(_ v: Float) -> Int16 {
        guard v.isFinite else { return 0 }
        let c = max(-1.0, min(1.0, v))
        return Int16((c * 32767.0).rounded())
    }

    private func fillGamepadState(_ state: inout ChiakiControllerState, controller: GCController) {
        chiaki_controller_state_set_idle(&state)

        if let pad = controller.extendedGamepad {
            let crossBit: UInt32 = swapButtons ? UInt32(1 << 1) : UInt32(1 << 0)
            let moonBit: UInt32 = swapButtons ? UInt32(1 << 0) : UInt32(1 << 1)
            let boxBit: UInt32 = swapButtons ? UInt32(1 << 3) : UInt32(1 << 2)
            let pyrBit: UInt32 = swapButtons ? UInt32(1 << 2) : UInt32(1 << 3)
            if pad.buttonA.isPressed { state.buttons |= crossBit }
            if pad.buttonB.isPressed { state.buttons |= moonBit }
            if pad.buttonX.isPressed { state.buttons |= boxBit }
            if pad.buttonY.isPressed { state.buttons |= pyrBit }
            if pad.dpad.left.isPressed { state.buttons |= UInt32(1 << 4) }
            if pad.dpad.right.isPressed { state.buttons |= UInt32(1 << 5) }
            if pad.dpad.up.isPressed { state.buttons |= UInt32(1 << 6) }
            if pad.dpad.down.isPressed { state.buttons |= UInt32(1 << 7) }
            if pad.leftShoulder.isPressed { state.buttons |= UInt32(1 << 8) }
            if pad.rightShoulder.isPressed { state.buttons |= UInt32(1 << 9) }
            if pad.leftThumbstickButton?.isPressed == true { state.buttons |= UInt32(1 << 10) }
            if pad.rightThumbstickButton?.isPressed == true { state.buttons |= UInt32(1 << 11) }
            // Match SDL/Qt/Android: START → OPTIONS, BACK → SHARE. Apple maps Menu ≈ Start, Options ≈ View/Back.
            if pad.buttonMenu.isPressed { state.buttons |= UInt32(1 << 12) }
            if pad.buttonOptions?.isPressed == true { state.buttons |= UInt32(1 << 13) }
            if pad.buttonHome?.isPressed == true { state.buttons |= UInt32(1 << 15) }
            state.l2_state = UInt8(max(0, min(255, Int(pad.leftTrigger.value * 255))))
            state.r2_state = UInt8(max(0, min(255, Int(pad.rightTrigger.value * 255))))
            // 6165: radial deadzone + clamped Int16 (raw rescale could exceed 1.0
            // and trap the Swift Int16 conversion -> EXC_BREAKPOINT).
            // 6175: subtract the once-learned resting centre first, then apply a
            // 0.12 deadzone. A worn stick that rests 0.2 off-centre now reports
            // zero at rest instead of driving the camera, and because the centre
            // is fixed after learning it can never pull a held stick off.
            let rawLX = pad.leftThumbstick.xAxis.value
            let rawLY = pad.leftThumbstick.yAxis.value
            let rawRX = pad.rightThumbstick.xAxis.value
            let rawRY = pad.rightThumbstick.yAxis.value
            // 6178: deadzone back to 0.20 after the centre is subtracted. 0.12
            // let a stick that rests just outside the deadzone through, and the
            // camera then walked slowly on its own (the "pans by itself" bug).
            updateStickCentre(controller: controller, lx: rawLX, ly: rawLY, rx: rawRX, ry: rawRY)
            // 6178: report the raw resting values so the drift can be measured
            // remotely instead of guessed at.
            stickDebugTick += 1
            if stickDebugTick % 60 == 0 {
                let d = UserDefaults.standard
                d.set([Double(rawLX), Double(rawLY)], forKey: "px.stickRawL")
                d.set([Double(rawRX), Double(rawRY)], forKey: "px.stickRawR")
                d.set([Double(stickCentre.lx), Double(stickCentre.ly),
                       Double(stickCentre.rx), Double(stickCentre.ry)],
                      forKey: "px.stickCentreUsed")
                // 6240: Klartextdatei fuer die Ferndiagnose. UserDefaults werden
                // von cfprefsd verzoegert geschrieben (ein Push von aussen wird
                // dadurch sogar ueberschrieben), eine Datei ist sofort da.
                let payload: [String: Any] = [
                    "t": Date().timeIntervalSince1970,
                    "l": [Double(rawLX), Double(rawLY)],
                    "r": [Double(rawRX), Double(rawRY)],
                    "c": [Double(stickCentre.lx), Double(stickCentre.ly),
                          Double(stickCentre.rx), Double(stickCentre.ry)],
                    "ready": stickCentreReady
                ]
                if let docs = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first,
                   let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
                    try? data.write(to: docs.appendingPathComponent("stick.json"))
                }
            }
            let st = UserDefaults.standard.integer(forKey: "px.stickFilter") != 0
                ? stableSticks(lx: rawLX, ly: rawLY, rx: rawRX, ry: rawRY)
                : (lx: rawLX, ly: rawLY, rx: rawRX, ry: rawRY)
            let l = applyDeadzone(st.lx - stickCentre.lx, st.ly - stickCentre.ly, 0.20)
            let r = applyDeadzone(st.rx - stickCentre.rx, st.ry - stickCentre.ry, 0.20)
            state.left_x = axis16(l.x)
            state.left_y = axis16(-l.y)
            state.right_x = axis16(r.x)
            state.right_y = axis16(-r.y)
        } else if let micro = controller.microGamepad {
            if micro.buttonA.isPressed { state.buttons |= UInt32(1 << 0) }
            if micro.buttonX.isPressed { state.buttons |= UInt32(1 << 2) }
            if micro.dpad.left.isPressed { state.buttons |= UInt32(1 << 4) }
            if micro.dpad.right.isPressed { state.buttons |= UInt32(1 << 5) }
            if micro.dpad.up.isPressed { state.buttons |= UInt32(1 << 6) }
            if micro.dpad.down.isPressed { state.buttons |= UInt32(1 << 7) }
        }
    }

    /// Feed the active motion source (per MotionSource) through the shared C
    /// orientation tracker and stamp gyro/accel/orientation into `state`.
    private func applyMotion(to state: inout ChiakiControllerState, controller: GCController?) {
        if usesControllerMotion, let motion = controller?.motion,
           motion.sensorsActive || !motion.sensorsRequireManualActivation {
            // GCMotion units match chiaki: rotationRate is rad/s, acceleration is in G.
            // Frames differ though: Apple's controller frame is Z-up (observed: at rest
            // -(gravity) ≈ (0,0,1)) while the PS/chiaki frame is Y-up with +Z toward the
            // player. Right-handed remap: PS(x,y,z) = Apple(x, z, -y), applied to both
            // gyro and accel; Apple's acceleration also points along gravity while PS
            // reports the reaction force, hence the negation.
            let rr = motion.rotationRate
            let aX: Double, aY: Double, aZ: Double
            if motion.hasGravityAndUserAcceleration {
                aX = -(motion.gravity.x + motion.userAcceleration.x)
                aY = -(motion.gravity.y + motion.userAcceleration.y)
                aZ = -(motion.gravity.z + motion.userAcceleration.z)
            } else {
                aX = -motion.acceleration.x
                aY = -motion.acceleration.y
                aZ = -motion.acceleration.z
            }
            updateOrientationTracker(
                gyro: (Float(rr.x), Float(rr.z), Float(-rr.y)),
                accel: (Float(aX), Float(aZ), Float(-aY))
            )
            chiaki_orientation_tracker_apply_to_controller_state(&orientationTracker, &state)
        } else if usesPhoneMotion, let motion = deviceMotion.deviceMotion {
            // This device's sensors (CoreMotion), Android-parity mapping for a phone
            // held landscape: PS(x,y,z) = device(y, z, x). CoreMotion's portrait device
            // frame is X right / Y toward earpiece / Z out of the screen, and its
            // acceleration points along gravity while PS reports the reaction force,
            // hence the negation (same as the controller path).
            let rr = motion.rotationRate
            let aX = -(motion.gravity.x + motion.userAcceleration.x)
            let aY = -(motion.gravity.y + motion.userAcceleration.y)
            let aZ = -(motion.gravity.z + motion.userAcceleration.z)
            updateOrientationTracker(
                gyro: (Float(rr.y), Float(rr.z), Float(rr.x)),
                accel: (Float(aY), Float(aZ), Float(aX))
            )
            chiaki_orientation_tracker_apply_to_controller_state(&orientationTracker, &state)
        }
    }

    private func updateOrientationTracker(gyro: (Float, Float, Float), accel: (Float, Float, Float)) {
        let timestampUs = UInt32(truncatingIfNeeded: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
        chiaki_orientation_tracker_update(&orientationTracker,
                                          gyro.0, gyro.1, gyro.2,
                                          accel.0, accel.1, accel.2,
                                          &accelZero, true, timestampUs)
    }

    private func notifyIfChanged() {
        let h = stateHash()
        guard h != lastStateHash else { return }
        lastStateHash = h
        // 6171 camera diagnostics (readable over CoreDevice prefs).
        let d = UserDefaults.standard
        d.set(Int(controllerState.right_x), forKey: "px.camRX")
        d.set(Int(controllerState.right_y), forKey: "px.camRY")
        d.set(motionSource.rawValue, forKey: "px.camMotion")
        controllerStateChangedCallback?(&controllerState)
    }

    private func stateHash() -> Int {
        var h = Int(controllerState.buttons)
        h = h &* 31 &+ Int(controllerState.l2_state)
        h = h &* 31 &+ Int(controllerState.r2_state)
        h = h &* 31 &+ Int(controllerState.left_x)
        h = h &* 31 &+ Int(controllerState.left_y)
        h = h &* 31 &+ Int(controllerState.right_x)
        h = h &* 31 &+ Int(controllerState.right_y)
        h = hashTouchSlot(controllerState.touches.0, h)
        h = hashTouchSlot(controllerState.touches.1, h)
        // sample_index increments per tracker update, so hashing it defeats the
        // change-gate for motion-only updates (gyro aiming needs every sample).
        h = h &* 31 &+ Int(bitPattern: UInt(truncatingIfNeeded: orientationTracker.sample_index))
        return h
    }

    private func hashTouchSlot(_ t: chiaki_controller_touch_t, _ h: Int) -> Int {
        var x = h
        x = x &* 31 &+ Int(t.id)
        x = x &* 31 &+ Int(t.x)
        x = x &* 31 &+ Int(t.y)
        return x
    }
}
