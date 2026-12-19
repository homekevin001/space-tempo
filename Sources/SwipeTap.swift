import AppKit
import ApplicationServices
import CoreGraphics

final class SwipeTap {
    private enum NativeRoute: Equatable {
        case fallback, edge, continuingEdge
    }

    private struct NativeTracking {
        let sender: UInt64
        let started: UInt64
        let route: NativeRoute
        var layout: DesktopLayout?
        var sawMotion = false
    }

    private struct NativeHandoff {
        let bounds: CGRect
        let expires: TimeInterval
        let shortcutOrigin: UInt64?
    }

    private struct WorkspaceGesture {
        let sender: UInt64
        let began: CGEvent
        var layout: DesktopLayout
        var pacing: WorkspacePacing?
        let accelerateReturn: Bool
        var followsRelease: Bool
        var continuation: WorkspaceAnimator.Continuation?
        var ownsMotion: Bool { continuation != nil }
    }

    private let desktops = DesktopLayoutReader()
    private lazy var inventory = SpaceInventory()
    private lazy var animator: WorkspaceAnimator = {
        let animator = WorkspaceAnimator(
            currentSpace: { [weak self] in self?.inventory?.currentSpace(on: $0) },
            settledVisibility: { [weak self] display in
                guard let self, self.tracking?.layout?.workspace?.identifier != display,
                      self.gesture?.layout.workspace?.identifier != display,
                      (self.nativeHandoffs[display]?.expires ?? 0) <= ProcessInfo.processInfo.systemUptime else { return nil }
                return self.inventory?.settledVisibility(on: display)
            },
            didSelectSpace: { [weak self] display, space in
                // Selecting a full-screen Space does not activate its application.
                guard let pid = self?.inventory?.fullscreenApplicationPID(on: display, selected: space),
                      let application = NSRunningApplication(processIdentifier: pid), !application.isActive else { return }
                application.activate(options: [])
            }
        )
        animator.handoffFinished = { [weak self] in self?.scheduleDeferredInput() }
        return animator
    }()
    private var tracking: NativeTracking?
    private var nativeHandoffs: [String: NativeHandoff] = [:]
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
        if self.settings.canAdjustWorkspace && !settings.canAdjustWorkspace { invalidateTracking(stopping: true) }
        self.settings = settings
    }

    func start() -> Bool {
        let granted = CGPreflightListenEventAccess()
        if let tap, CGEvent.tapIsEnabled(tap: tap), granted == inputMonitoring { return true }
        stop()
        inputMonitoring = granted
        workspaceAvailable = tempoLoadWorkspaceBridge() && inventory?.canCheckVisibility == true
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
        invalidateTracking(stopping: true)
        workspaceAvailable = false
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

    func invalidateTracking(stopping: Bool = false) {
        abandonGesture()
        if let deferredGestureSender { abandonedSender = deferredGestureSender }
        deferredGestureSender = nil
        deferredEvents.removeAll(keepingCapacity: true)
        if workspaceAvailable {
            animator.reset()
            if stopping { animator.stopCheckingVisibility() }
        }
        tracking = nil
        nativeHandoffs.removeAll()
    }

    func activeSpaceDidChange() {
        if tracking?.route == .fallback { tracking = nil }
        if workspaceAvailable, animator.activeSpaceDidChange(), gesture?.ownsMotion == true { abandonGesture() }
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
            let continuesEdge = nativeOwnsInput(at: event.location)
            tracking = nil
            abandonGesture()
            abandonedSender = nil
            if workspaceAvailable, !shouldTryWorkspace { animator.reset() }
            guard let payload = swipe.payload() else { return original }
            if shouldTryWorkspace {
                let layout = inventory?.read(at: event.location)
                if continuesEdge {
                    beginNative(event, sender: payload.sender, layout: layout, route: .continuingEdge)
                    return original
                }
                let followsRelease = deferredEvents.isEmpty && animator.isReleasing
                if !followsRelease, !prepareWorkspace(for: event, sender: payload.sender) { return nil }
                if let layout, let began = event.copy(),
                   followsRelease || layout.route(direction: -1) != nil || layout.route(direction: 1) != nil,
                   let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate) {
                    gesture = WorkspaceGesture(sender: payload.sender, began: began, layout: layout,
                                               pacing: pacing, accelerateReturn: settings.accelerateCancel,
                                               followsRelease: followsRelease)
                    let deadline = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
                        self?.invalidateTracking()
                    }
                    gestureDeadline = deadline
                    RunLoop.main.add(deadline, forMode: .common)
                    return nil
                }
                if followsRelease, !prepareWorkspace(for: event, sender: payload.sender) { return nil }
                beginNative(event, sender: payload.sender, layout: layout)
                return original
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
        var index = events.startIndex
        while index < events.endIndex {
            if let (last, terminal) = finishedOutwardSwipe(in: events[index...]) {
                terminal.closeWithoutMotion()
                postDeferredEvent(terminal.event)
                index = last + 1
                continue
            }
            let event = events[index]
            if let result = handle(proxy: nil, type: event.type, event: event) {
                postDeferredEvent(result)
            }
            index += 1
        }
    }

    private func finishedOutwardSwipe(in events: ArraySlice<CGEvent>) -> (Int, DockSwipe)? {
        // Replaying a completed swipe past the newly selected edge would start a late Dock rebound.
        guard shouldTryWorkspace, gesture == nil, !animator.isSettling, deferredEvents.isEmpty,
              let first = events.first, let begin = DockSwipe(first), begin.phase == .began,
              let sender = begin.payload()?.sender, !nativeOwnsInput(at: first.location),
              let layout = inventory?.read(at: first.location), layout.isAtEdge,
              let route = layout.route(direction: layout.index == 0 ? 1 : -1),
              animator.canStageMotion(on: route.display),
              WorkspacePacing(settings: settings, refreshRate: layout.refreshRate) != nil else { return nil }
        for index in events.indices.dropFirst() {
            guard let swipe = DockSwipe(events[index]), swipe.phase != .began,
                  swipe.payload()?.sender == sender,
                  swipe.progress == 0 || layout.isPastEdge(swipe.progress) else { return nil }
            if swipe.phase != .changed { return (index, swipe) }
        }
        return nil
    }

    private func postDeferredEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.forwardedEvent)
        event.post(tap: .cgSessionEventTap)
    }

    private func handleShortcut(_ event: CGEvent) -> Bool {
        guard shouldTryWorkspace else { return false }
        let direction = Int(tempoSpaceShortcutDirection(event))
        guard direction != 0 else { return false }
        if let tracking, tracking.route == .fallback, tracking.layout?.bounds.contains(event.location) != false { return false }
        if nativeOwnsInput(at: event.location) {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
            if let layout = inventory?.read(at: event.location), layout.neighbor(for: Double(direction)) != nil {
                keepNativeHandoff(in: layout, shortcutOrigin: layout.spaceIDs[layout.index])
            }
            return false
        }
        if animator.isSettling, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
        abandonGesture()
        if deferredEvents.isEmpty, animator.isReleasing,
           let layout = inventory?.read(at: event.location),
           let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: true),
           let continuation = animator.continueMotion(in: layout, direction: direction) {
            animator.settle(continuation, speed: 0, completing: true, pacing: pacing, accelerateReturn: false)
            return true
        }
        if animator.isReleasing {
            deferEvent(event)
            return true
        }
        guard prepareWorkspace(for: event) else { return true }
        guard let layout = inventory?.read(at: event.location) else { return false }
        guard let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: true),
              let route = layout.route(direction: direction), animator.drag(route, to: 0) else {
            if let display = layout.workspace?.identifier { animator.prepareForNativeInput(on: display) }
            return false
        }
        tracking = nil
        animator.settle(speed: 0, committing: true, pacing: pacing, accelerateReturn: false)
        return true
    }

    private func deferSwipe(_ gesture: WorkspaceGesture, _ swipe: DockSwipe) {
        stopBuffering()
        deferEvent(gesture.began)
        deferEvent(swipe.event)
        if swipe.phase == .changed { deferredGestureSender = gesture.sender }
    }

    private func handleWorkspaceSwipe(_ swipe: DockSwipe, gesture buffered: WorkspaceGesture,
                                      proxy: CGEventTapProxy?) -> CGEvent? {
        let original = swipe.event
        var gesture = buffered
        guard swipe.payload()?.sender == gesture.sender else { return original }
        if gesture.followsRelease {
            if swipe.phase == .changed && swipe.progress == 0 { return nil }
            let layout = inventory?.read(at: gesture.began.location)
            let pacing = layout.flatMap { WorkspacePacing(settings: settings, refreshRate: $0.refreshRate) }
            let direction = swipe.progress > 0 ? 1 : -1
            if let layout, pacing != nil, swipe.phase == .changed,
               let continuation = animator.continueMotion(in: layout, direction: direction) {
                gesture.continuation = continuation
            } else if animator.isSettling {
                deferSwipe(gesture, swipe)
                return nil
            }
            guard let layout else {
                replayBegin(gesture, proxy: proxy, layout: nil)
                return handleNativeSwipe(swipe)
            }
            gesture.layout = layout
            gesture.pacing = pacing
            gesture.followsRelease = false
            self.gesture = gesture
        }
        let pastEdge = gesture.layout.isPastEdge(swipe.progress)
        if let motion = gesture.continuation, swipe.phase != .cancelled,
           swipe.progress * Double(motion.swipeDirection) < 0 {
            if let redirected = animator.redirect(motion, in: gesture.layout, direction: -motion.swipeDirection) {
                gesture.continuation = redirected
                self.gesture = gesture
            } else if motion.previousTarget != 0, let pacing = gesture.pacing {
                // Let the pending selection finish before Dock handles a split view or an edge.
                deferSwipe(gesture, swipe)
                animator.settle(motion, speed: 0, completing: false, pacing: pacing,
                                accelerateReturn: gesture.accelerateReturn)
                if !animator.isSettling { scheduleDeferredInput() }
                return nil
            } else {
                animator.reset()
                replayBegin(gesture, proxy: proxy, layout: gesture.layout, route: pastEdge ? .edge : .fallback)
                return handleNativeSwipe(swipe)
            }
        }
        if swipe.phase == .changed {
            if gesture.continuation == nil {
                guard swipe.progress != 0 else { return nil }
                let direction = swipe.progress > 0 ? 1 : -1
                guard gesture.pacing != nil, let motion = animator.beginMotion(in: gesture.layout, direction: direction) else {
                    replayBegin(gesture, proxy: proxy, layout: gesture.layout, route: pastEdge ? .edge : .fallback)
                    return handleNativeSwipe(swipe)
                }
                gesture.continuation = motion
                self.gesture = gesture
            }
            if let motion = gesture.continuation, !animator.drag(motion, progress: swipe.progress) {
                abandonGesture()
            }
            return nil
        }

        stopBuffering()
        guard let motion = gesture.continuation, let pacing = gesture.pacing else {
            replayBegin(gesture, proxy: proxy, layout: gesture.layout, route: pastEdge ? .edge : .fallback)
            return handleNativeSwipe(swipe)
        }
        let direction = Double(motion.swipeDirection)
        let completes = swipe.phase.completes(progressTowardDestination: swipe.progress * direction)
        let rawSpeed = swipe.velocity.isFinite ? swipe.velocity * direction : 0
        let speed = WorkspaceMotion.dragScale * max(0, completes ? rawSpeed : -rawSpeed)
        animator.settle(motion, speed: speed, completing: completes, pacing: pacing,
                        accelerateReturn: gesture.accelerateReturn)
        swipe.closeWithoutMotion()
        return original
    }

    private func replayBegin(_ gesture: WorkspaceGesture, proxy: CGEventTapProxy?, layout: DesktopLayout?,
                             route: NativeRoute = .fallback) {
        stopBuffering()
        beginNative(gesture.began, sender: gesture.sender, layout: layout, route: route)
        if let proxy {
            gesture.began.tapPostEvent(proxy)
        } else {
            postDeferredEvent(gesture.began)
        }
    }

    private func abandonGesture() {
        if let gesture {
            abandonedSender = gesture.sender
            if gesture.ownsMotion { animator.reset() }
        }
        stopBuffering()
    }

    private func stopBuffering() {
        gestureDeadline?.invalidate()
        gestureDeadline = nil
        gesture = nil
    }

    private func nativeOwnsInput(at point: CGPoint) -> Bool {
        if let tracking, tracking.route != .fallback, tracking.layout?.bounds.contains(point) == true { return true }
        let now = ProcessInfo.processInfo.systemUptime
        return nativeHandoffs.values.contains { now < $0.expires && $0.bounds.contains(point) }
    }

    private func keepNativeHandoff(in layout: DesktopLayout, shortcutOrigin: UInt64? = nil) {
        guard let display = layout.workspace?.identifier else { return }
        let now = ProcessInfo.processInfo.systemUptime
        nativeHandoffs = nativeHandoffs.filter { now < $0.value.expires }
        let previous = nativeHandoffs[display]
        // A shortcut forwarded from the same Space may be ignored while Dock is still moving.
        if let shortcutOrigin, previous?.shortcutOrigin == shortcutOrigin { return }
        // Dock can still own the display after the visible part of the rebound ends.
        nativeHandoffs[display] = NativeHandoff(bounds: layout.bounds, expires: now + 1,
                                               shortcutOrigin: shortcutOrigin ?? previous?.shortcutOrigin)
    }

    private func beginNative(_ event: CGEvent, sender: UInt64, layout: DesktopLayout? = nil,
                             route: NativeRoute = .fallback) {
        if workspaceAvailable, route != .continuingEdge, let display = layout?.workspace?.identifier {
            animator.prepareForNativeInput(on: display)
        }
        let timestamp = event.timestamp
        tracking = NativeTracking(sender: sender, started: timestamp, route: route, layout: layout)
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
            if workspaceAvailable { animator.nativeInputEnded() }
            if tracking.route != .fallback, tracking.sawMotion || swipe.progress != 0, let layout = tracking.layout {
                keepNativeHandoff(in: layout)
            }
            guard tracking.route != .edge, tracking.sawMotion, let layout = tracking.layout,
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
