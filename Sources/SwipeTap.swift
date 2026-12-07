import AppKit
import ApplicationServices
import CoreGraphics

final class SwipeTap {
    private struct NativeTracking {
        let sender: UInt64
        let started: UInt64
        var layout: DesktopLayout?
        var sawMotion = false
    }

    private struct WorkspaceGesture {
        let sender: UInt64
        let began: CGEvent
        let layout: DesktopLayout
        let pacing: WorkspacePacing?
        let accelerateReturn: Bool
        var ownsMotion = false
        var hitEdge = false
        var direction: Int?
    }

    private let desktops = DesktopLayoutReader()
    private lazy var inventory = SpaceInventory()
    private lazy var animator: WorkspaceAnimator = {
        let animator = WorkspaceAnimator(currentSpace: { [weak self] in self?.inventory?.currentSpace(on: $0) })
        animator.handoffFinished = { [weak self] in self?.scheduleDeferredInput() }
        return animator
    }()
    private var tracking: NativeTracking?
    private var gesture: WorkspaceGesture?
    private var deferredEvents: [CGEvent] = []
    private var deferredGestureSender: UInt64?
    private var replayScheduled = false
    private var abandonedSender: UInt64?
    private var gestureDeadline: Timer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var settings = SwipeSettings()
    private var workspaceAvailable = false
    private var inputMonitoring = false
    private var receivesKeyboard = false
    private static let keyboardMask: CGEventMask = 1 << CGEventType.keyDown.rawValue
    private static let forwardedEvent: Int64 = 0x5350_4143_4554_454d
    var disabled: (() -> Void)?

    var needsKeyboardPermission: Bool {
        shouldTryWorkspace && tempoCanMatchSpaceShortcuts() && !receivesKeyboard && !inputMonitoring
    }

    func apply(_ settings: SwipeSettings) {
        if self.settings.canAdjustWorkspace && !settings.canAdjustWorkspace { invalidateTracking() }
        self.settings = settings
    }

    func start() -> Bool {
        let granted = CGPreflightListenEventAccess()
        if let tap, CGEvent.tapIsEnabled(tap: tap), granted == inputMonitoring { return true }
        stop()
        inputMonitoring = granted
        workspaceAvailable = tempoLoadWorkspaceBridge()
        let gestures: CGEventMask = 1 << 30
        if workspaceAvailable, tempoCanMatchSpaceShortcuts(),
           install(mask: gestures | Self.keyboardMask) {
            receivesKeyboard = keyboardMaskIsEnabled()
            return true
        }
        return install(mask: gestures)
    }

    private func keyboardMaskIsEnabled() -> Bool {
        // Quartz can create a tap while dropping individual event types the process cannot monitor.
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success else { return inputMonitoring }
        var taps = [CGEventTapInformation](repeating: .init(), count: Int(count) + 4)
        guard CGGetEventTapList(UInt32(taps.count), &taps, &count) == .success else { return inputMonitoring }
        return taps.prefix(Int(count)).contains {
            $0.tappingProcess == getpid() && $0.enabled && $0.eventsOfInterest & Self.keyboardMask != 0
        }
    }

    private func install(mask: CGEventMask) -> Bool {
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask,
                                           callback: Self.receive, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let runLoopSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        else { return false }
        tap = port
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        if CGEvent.tapIsEnabled(tap: port) { return true }
        stop()
        return false
    }

    func stop() {
        invalidateTracking()
        abandonedSender = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        source = nil
        receivesKeyboard = false
    }

    func invalidateTracking() {
        tracking = nil
        abandonGesture()
        if let deferredGestureSender { abandonedSender = deferredGestureSender }
        deferredGestureSender = nil
        deferredEvents.removeAll(keepingCapacity: true)
        if workspaceAvailable { animator.reset() }
    }

    func activeSpaceDidChange() {
        tracking = nil
        if workspaceAvailable, animator.activeSpaceDidChange() { abandonGesture() }
    }

    deinit { stop() }

    private static let receive: CGEventTapCallBack = { proxy, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<SwipeTap>.fromOpaque(context).takeUnretainedValue()
        guard let result = tap.handle(proxy: proxy, type: type, event: event) else { return nil }
        return result === event ? Unmanaged.passUnretained(event) : Unmanaged.passRetained(result)
    }

    private func handle(proxy: CGEventTapProxy?, type: CGEventType, event: CGEvent) -> CGEvent? {
        let original = event
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            invalidateTracking()
            if type == .tapDisabledByTimeout, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else {
                DispatchQueue.main.async { [weak self] in self?.disabled?() }
            }
            return original
        }

        guard settings.enabled else { return original }
        if event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()),
           event.getIntegerValueField(.eventSourceUserData) == Self.forwardedEvent { return original }
        if type == .keyDown {
            return handleShortcut(event) ? nil : original
        }
        guard let swipe = DockSwipe(event) else { return original }
        if swipe.phase == .began {
            tracking = nil
            abandonGesture()
            abandonedSender = nil
            if workspaceAvailable, !shouldTryWorkspace { animator.reset() }
            guard let payload = swipe.payload() else { return original }
            if shouldTryWorkspace, !prepareWorkspace(for: event, sender: payload.sender) { return nil }
            if shouldTryWorkspace,
               let layout = inventory?.read(at: event.location),
               layout.route(direction: -1) != nil || layout.route(direction: 1) != nil,
               let began = event.copy() {
                let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate)
                if pacing != nil || layout.isAtEdge {
                    gesture = WorkspaceGesture(sender: payload.sender, began: began, layout: layout,
                                               pacing: pacing, accelerateReturn: settings.accelerateCancel)
                    let deadline = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
                        self?.invalidateTracking()
                    }
                    gestureDeadline = deadline
                    RunLoop.main.add(deadline, forMode: .common)
                    return nil
                }
            }
            beginNative(event, sender: payload.sender)
            return original
        }
        if let sender = deferredGestureSender, swipe.payload()?.sender == sender {
            deferEvent(event)
            if swipe.phase != .changed { deferredGestureSender = nil }
            return nil
        }
        if let gesture {
            return handleWorkspaceSwipe(swipe, gesture: gesture, proxy: proxy)
        }
        if let sender = abandonedSender, swipe.payload()?.sender == sender {
            if swipe.phase == .changed { return nil }
            abandonedSender = nil
            swipe.closeWithoutMotion()
            return original
        }
        return handleNativeSwipe(swipe)
    }

    private var shouldTryWorkspace: Bool {
        workspaceAvailable && settings.canAdjustWorkspace
    }

    private func prepareWorkspace(for event: CGEvent, sender: UInt64? = nil) -> Bool {
        if deferredEvents.isEmpty, animator.prepareForInput() { return true }
        // Keep each input sequence together until WindowServer confirms the previous selection.
        deferEvent(event)
        if let sender { deferredGestureSender = sender }
        return false
    }

    private func deferEvent(_ event: CGEvent) {
        if let copy = event.copy() { deferredEvents.append(copy) }
    }

    private func scheduleDeferredInput() {
        guard !deferredEvents.isEmpty, !replayScheduled else { return }
        replayScheduled = true
        DispatchQueue.main.async { [weak self] in self?.replayDeferredInput() }
    }

    private func replayDeferredInput() {
        replayScheduled = false
        let events = deferredEvents
        deferredEvents.removeAll(keepingCapacity: true)
        deferredGestureSender = nil
        // Posting through the session first would rewrite the original gesture's source.
        for event in events {
            if let result = handle(proxy: nil, type: event.type, event: event) {
                postDeferredEvent(result)
            }
        }
    }

    private func postDeferredEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.forwardedEvent)
        event.post(tap: .cgSessionEventTap)
    }

    private func handleShortcut(_ event: CGEvent) -> Bool {
        guard shouldTryWorkspace else { return false }
        let direction = Int(tempoSpaceShortcutDirection(event))
        guard direction != 0 else { return false }
        if animator.isSettling, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
        abandonGesture()
        guard prepareWorkspace(for: event) else { return true }
        guard let layout = inventory?.read(at: event.location),
              let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: true),
              let route = layout.route(direction: direction), animator.drag(route, to: 0) else { return false }
        tracking = nil
        animator.settle(speed: 0, committing: true, pacing: pacing, accelerateReturn: false)
        return true
    }

    private func handleWorkspaceSwipe(_ swipe: DockSwipe, gesture: WorkspaceGesture,
                                      proxy: CGEventTapProxy?) -> CGEvent? {
        let original = swipe.event
        guard swipe.payload()?.sender == gesture.sender else { return original }
        let pastEdge = gesture.layout.isPastEdge(swipe.progress)
        if swipe.phase == .changed {
            guard swipe.progress != 0, !pastEdge else {
                // Keep the gesture available in case the user's fingers turn back toward a desktop.
                if pastEdge { self.gesture?.hitEdge = true }
                if gesture.ownsMotion {
                    animator.reset()
                    self.gesture?.direction = nil
                }
                return nil
            }
            let direction = swipe.progress > 0 ? 1 : -1
            if gesture.pacing != nil, let route = gesture.layout.route(direction: direction),
               animator.drag(route, to: WorkspaceMotion.dragPosition(swipe.progress)) {
                self.gesture?.ownsMotion = true
                self.gesture?.direction = direction
                return nil
            }
            if gesture.ownsMotion {
                animator.reset()
                self.gesture?.direction = nil
                return nil
            }
            replayBegin(gesture, proxy: proxy)
            return handleNativeSwipe(swipe)
        }

        stopBuffering()
        if !gesture.ownsMotion, !gesture.hitEdge, !pastEdge {
            replayBegin(gesture, proxy: proxy)
            return handleNativeSwipe(swipe)
        }
        if let direction = gesture.direction, let pacing = gesture.pacing {
            let signedProgress = swipe.progress * Double(direction)
            let rawSpeed = swipe.velocity.isFinite ? swipe.velocity * Double(direction) : 0
            let committing = swipe.phase == .ended && signedProgress > 0 &&
                (signedProgress >= 0.33 || signedProgress + 0.036 * max(0, rawSpeed) >= 0.35)
            animator.settle(speed: 0.94 * max(0, committing ? rawSpeed : -rawSpeed),
                            committing: committing, pacing: pacing, accelerateReturn: gesture.accelerateReturn)
        }
        swipe.closeWithoutMotion()
        return original
    }

    private func replayBegin(_ gesture: WorkspaceGesture, proxy: CGEventTapProxy?) {
        stopBuffering()
        beginNative(gesture.began, sender: gesture.sender, layout: gesture.layout)
        if let proxy {
            gesture.began.tapPostEvent(proxy)
        } else {
            postDeferredEvent(gesture.began)
        }
    }

    private func abandonGesture() {
        if let gesture { abandonedSender = gesture.sender }
        stopBuffering()
    }

    private func stopBuffering() {
        gestureDeadline?.invalidate()
        gestureDeadline = nil
        gesture = nil
    }

    private func beginNative(_ event: CGEvent, sender: UInt64, layout: DesktopLayout? = nil) {
        let timestamp = event.timestamp
        tracking = NativeTracking(sender: sender, started: timestamp, layout: layout)
        if layout == nil {
            desktops.read(at: event.location) { [weak self] layout in
                guard let self, self.tracking?.started == timestamp else { return }
                self.tracking?.layout = layout
            }
        }
    }

    private func handleNativeSwipe(_ swipe: DockSwipe) -> CGEvent {
        let event = swipe.event
        let original = event
        switch swipe.phase {
        case .began:
            break
        case .changed:
            guard let tracking, swipe.progress.isFinite else { return original }
            if !tracking.sawMotion, swipe.progress != 0 {
                guard swipe.payload()?.sender == tracking.sender else { return original }
                self.tracking?.sawMotion = true
            }
        case .ended, .cancelled:
            guard let tracking, let payload = swipe.payload(), payload.sender == tracking.sender else { return original }
            self.tracking = nil
            guard tracking.sawMotion, let layout = tracking.layout,
                  event.timestamp > tracking.started, event.timestamp - tracking.started <= 10_000_000_000,
                  layout.bounds.contains(event.location), layout.neighbor(for: swipe.progress) != nil,
                  settings.usesLegacyProfile ||
                    (settings.tempoLevel > 0 && !(settings.tempoLevel <= TempoSelection.standard &&
                                                 (59...61).contains(layout.refreshRate))),
                  let target = settings.releaseVelocity(phase: swipe.phase, progress: swipe.progress,
                                                        original: swipe.velocity, refreshRate: layout.refreshRate),
                  let release = swipe.replacingVelocity(with: target, payload: payload)
            else { return original }
            return release
        }
        return original
    }
}
