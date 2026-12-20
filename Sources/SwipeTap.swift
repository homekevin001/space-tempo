import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

final class SwipeTap {
    private struct Gesture {
        let sender: UInt64
        let start: CGEventTimestamp
        let interrupted: SwipeHandoff?
    }

    private final class Session {
        var motion: SwipeMotion
        let point: CGPoint
        let sender: UInt64
        let start = CACurrentMediaTime()
        var delivered: Double
        var pendingFrame: CGEventTimestamp?
        var queuedEnd: CGEventTimestamp?
        var commitOnArrival = false

        init(motion: SwipeMotion, point: CGPoint, sender: UInt64) {
            self.sender = sender
            self.motion = motion
            self.point = point
            delivered = motion.progress
        }
    }

    private let desktops = DesktopLayoutReader()
    private let positionQueue = DispatchQueue(label: "space-tempo.position", qos: .userInitiated)
    private var session: Session?
    private var natural = true
    private var displayLink: CADisplayLink?
    private var deadline: Timer?
    private var interruptedAt: UInt64 = 0
    private var nativeHandoff: (motion: SwipeHandoff, expires: TimeInterval)?
    private var gesture: Gesture?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var settings = SwipeSettings()
    private var canPost = false
    private var inputMonitoring = false
    private var receivesKeyboard = false
    private static let keyboardMask: CGEventMask = 1 << CGEventType.keyDown.rawValue
    var disabled: (() -> Void)?

    var needsKeyboardPermission: Bool {
        canPost && settings.canAdjustWorkspace && tempoCanMatchSpaceShortcuts() && !receivesKeyboard && !inputMonitoring
    }

    func apply(_ settings: SwipeSettings) {
        if self.settings.canAdjustWorkspace && !settings.canAdjustWorkspace { invalidateTracking() }
        self.settings = settings
    }

    func start() -> Bool {
        natural = (UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool) ?? true
        let granted = CGPreflightListenEventAccess()
        if let tap, CGEvent.tapIsEnabled(tap: tap), granted == inputMonitoring { return true }
        stop()
        inputMonitoring = granted
        desktops.refresh(discard: true)
        canPost = CGPreflightPostEventAccess()
        let input: CGEventMask = 1 << 30 |
            1 << CGEventType.leftMouseDown.rawValue | 1 << CGEventType.rightMouseDown.rawValue |
            1 << CGEventType.otherMouseDown.rawValue
        if canPost, tempoCanMatchSpaceShortcuts(),
           install(mask: input | Self.keyboardMask) {
            receivesKeyboard = keyboardMaskIsEnabled()
            return true
        }
        return install(mask: input)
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
        finish(after: nil)
        nativeHandoff = nil
        gesture = nil
        canPost = false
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
        finish(after: nil)
        nativeHandoff = nil
        gesture = nil
        desktops.refresh(discard: true)
    }

    func activeSpaceDidChange() {
        nativeHandoff = nil
        desktops.refresh()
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

        if event.getIntegerValueField(.eventSourceUserData) == DockSwipe.forwardedEvent {
            guard event.getIntegerValueField(.eventSourceUnixProcessID) == getpid() else { return original }
            if event.timestamp <= interruptedAt { return nil }
            if let run = session {
                if event.timestamp == run.queuedEnd {
                    if run.motion.finished {
                        desktops.landed(on: run.motion.destination, in: run.motion.layout)
                    } else {
                        remember(run.motion)
                    }
                    clearSession()
                } else if event.timestamp == run.pendingFrame {
                    run.pendingFrame = nil
                    run.delivered = event.getDoubleValueField(.init(rawValue: 124)!)
                }
            }
            return original
        }
        guard settings.enabled else { return original }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            commitForInput(after: proxy, event: event)
            return original
        }
        if type == .keyDown {
            guard canPost, settings.canAdjustWorkspace else { return original }
            let direction = Int(tempoSpaceShortcutDirection(event))
            guard direction != 0 else {
                commitForInput(after: proxy, event: event)
                return original
            }
            if gesture != nil || (session != nil && event.getIntegerValueField(.keyboardEventAutorepeat) != 0) {
                return nil
            }
            let previous = takeOver(after: proxy, event: event)
            guard let layout = desktops.layout(at: event.location),
                  let motion = SwipeMotion(layout: layout, progress: 0, velocity: 0, phase: .ended,
                                           direction: direction, settings: settings, keyboard: true, interrupted: previous),
                  let first = DockFrame(phase: .began, progress: 0, delta: 0, at: event.location, natural: natural),
                  startRelease(motion, layout: layout, point: event.location) else { return original }
            first.send(after: proxy)
            return nil
        }
        guard let swipe = DockSwipe(event) else { return original }
        switch swipe.phase {
        case .began:
            let previous = takeOver(after: proxy, event: event)
            gesture = swipe.payload().map {
                Gesture(sender: $0.sender, start: event.timestamp, interrupted: previous)
            }
            return original
        case .changed:
            return original
        case .ended, .cancelled:
            guard let active = gesture, event.timestamp >= active.start else { return original }
            gesture = nil
            guard let payload = swipe.payload(), payload.sender == active.sender,
                  let layout = desktops.layout(at: event.location) else { return original }
            if let edge = SwipeHandoff.rebound(in: layout, after: active.interrupted, progress: swipe.progress) {
                // Keep Dock's rubber band. The next inward drag starts at this edge even if focus hasn't changed.
                remember(edge, for: WorkspaceMotion.continuationTime(width: layout.bounds.width))
                return original
            }
            if settings.usesLegacyProfile {
                guard let profile = settings.profile(for: swipe.phase),
                      let speed = profile.velocity(phase: swipe.phase, progress: swipe.progress, original: swipe.velocity)
                else { return original }
                return swipe.replacingVelocity(with: speed, payload: payload) ?? original
            }
            guard canPost,
                  let motion = SwipeMotion(layout: layout, progress: swipe.progress, velocity: swipe.velocity,
                                           phase: swipe.phase, direction: swipe.progress > 0 ? 1 : -1, settings: settings,
                                           interrupted: active.interrupted) else { return original }
            // When Quartz delivers a backlog, keep Dock's live coordinates.
            let duration = Double(event.timestamp - active.start) * 1e-9
            if motion.shouldCoast(liftDelay: swipe.age, gestureDuration: duration) {
                remember(motion)
                guard swipe.phase == .ended else { return original }
                let speed = motion.coastingSpeed
                guard abs(speed) > abs(swipe.velocity) else { return original }
                return swipe.replacingVelocity(with: speed, payload: payload) ?? original
            }
            guard startRelease(motion, layout: layout, point: event.location, sender: payload.sender)
            else { return original }
            // The original drag has already reached Dock. Replace just the lift
            // with the first sample and terminate this gesture once, at rest or on interruption.
            advance(elapsed: 1 / layout.refreshRate, proxy: proxy)
            return nil
        }
    }

    private func remember(_ motion: SwipeMotion) {
        let handoff = SwipeHandoff(layout: motion.layout, destination: motion.destination, state: .coasting)
        remember(handoff, for: max(motion.handoffTime, motion.release.duration))
    }

    private func remember(_ handoff: SwipeHandoff, for duration: TimeInterval) {
        // A round trip can end on the original Space without a change notification.
        desktops.landed(on: handoff.destination, in: handoff.layout)
        nativeHandoff = (handoff, CACurrentMediaTime() + duration)
    }

    private func startRelease(_ motion: SwipeMotion, layout: DesktopLayout, point: CGPoint, sender: UInt64 = 0) -> Bool {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == layout.displayID
        }) else { return false }
        let run = Session(motion: motion, point: point, sender: sender)
        session = run
        if sender != 0 && motion.needsPositionCheck && motion.phase == .ended {
            checkPosition(of: run, after: motion.release.duration / 2)
        }
        // Send the first event before allocating the display link.
        DispatchQueue.main.async { [weak self, weak run] in
            guard let self, let run, self.session === run, run.queuedEnd == nil, !run.motion.finished else { return }
            let link = screen.displayLink(target: self, selector: #selector(self.step(_:)))
            let rate = Float(min(240, max(30, layout.refreshRate)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(motion.minimumFrameRate), maximum: rate, preferred: rate)
            self.displayLink = link
            link.add(to: .main, forMode: .common)
        }
        let timer = Timer(timeInterval: 1 / motion.minimumFrameRate, repeats: true) { [weak self] timer in
            guard let self, self.deadline === timer, let run = self.session else { return }
            let elapsed = CACurrentMediaTime() - run.start
            if run.queuedEnd != nil {
                self.clearSession()
            } else if run.motion.finished {
                self.complete(run, at: run.motion.progress, proxy: nil)
            } else if run.motion.needsTick(at: elapsed) {
                self.advance(elapsed: elapsed, proxy: nil)
            }
        }
        deadline = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    @objc private func step(_ link: CADisplayLink) {
        guard displayLink === link, let session else { return }
        advance(elapsed: link.targetTimestamp - session.start, proxy: nil)
    }

    private func advance(elapsed: TimeInterval, proxy: CGEventTapProxy?) {
        guard let run = session, run.queuedEnd == nil, !run.motion.finished else { return }
        // Keep at most one frame in the event queue.
        if let pending = run.pendingFrame {
            let age = CACurrentMediaTime() - Double(pending) * 1e-9
            if run.motion.frameTimedOut(after: age) {
                complete(run, at: run.motion.progress, proxy: nil, speed: run.motion.coastingSpeed)
            }
            return
        }
        let previous = run.motion.progress
        guard run.motion.advanceFrame(to: elapsed) else { return }
        let coast = run.motion.nativeFinish(from: previous)
        let progress = coast ?? run.motion.progress
        guard let frame = DockFrame(phase: .changed, progress: progress, delta: progress - previous,
                                    at: run.point, natural: natural, sender: run.sender) else {
            finish(after: proxy)
            return
        }
        if proxy == nil { run.pendingFrame = frame.event.timestamp } else { run.delivered = progress }
        frame.send(after: proxy)
        guard run.motion.finished || coast != nil else { return }
        // The last visible frame can arrive while Dock would still accept a
        // new drag. Stop drawing and leave only the terminal event pending.
        let remaining = run.motion.handoffTime - (CACurrentMediaTime() - run.start)
        if !run.commitOnArrival, coast == nil, remaining > 0, let deadline {
            displayLink?.invalidate()
            displayLink = nil
            deadline.fireDate = Date(timeIntervalSinceNow: remaining)
            if run.motion.needsPositionCheck { checkPosition(of: run, after: 2 / run.motion.minimumFrameRate) }
        } else {
            complete(run, at: progress, proxy: proxy)
        }
    }

    private func complete(_ run: Session, at progress: Double, proxy: CGEventTapProxy?, speed: Double = 0) {
        guard let end = terminal(for: run, at: progress, speed: speed) else {
            finish(after: proxy)
            return
        }
        // A hardware begin may already be ahead of this event in the Quartz queue.
        if proxy == nil {
            run.queuedEnd = end.event.timestamp
            displayLink?.invalidate()
            displayLink = nil
            deadline?.fireDate = Date(timeIntervalSinceNow: WorkspaceMotion.continuationTime(width: run.motion.layout.bounds.width))
        } else {
            desktops.landed(on: run.motion.destination, in: run.motion.layout)
            clearSession()
        }
        end.send(after: proxy)
    }

    // A position sample can return the release to Dock, never redirect the next drag.
    private func checkPosition(of run: Session, after delay: TimeInterval) {
        let layout = run.motion.layout
        let destination = run.motion.destination
        positionQueue.asyncAfter(deadline: .now() + delay) { [weak self, weak run] in
            guard run != nil else { return }
            let offset = layout.remainingDistance(to: destination, translation: tempoSpaceTranslation)
            DispatchQueue.main.async { [weak self, weak run] in
                guard let self, let run, self.session === run, run.queuedEnd == nil else { return }
                if let speed = run.motion.recoverySpeed(offset: offset) {
                    self.complete(run, at: run.motion.progress, proxy: nil, speed: speed)
                } else if run.motion.shouldEndTracking(offset: offset) {
                    self.complete(run, at: run.motion.progress, proxy: nil)
                }
            }
        }
    }

    // A click or key ends the sequence without cutting the current animation short.
    private func commitForInput(after proxy: CGEventTapProxy?, event: CGEvent) {
        guard let run = session, run.queuedEnd == nil else { return }
        guard run.motion.finished else {
            run.commitOnArrival = true
            return
        }
        _ = takeOver(after: proxy, event: event)
        desktops.landed(on: run.motion.destination, in: run.motion.layout)
    }

    private func takeOver(after proxy: CGEventTapProxy?, event: CGEvent) -> SwipeHandoff? {
        defer { nativeHandoff = nil }
        let began = Double(event.timestamp) * 1e-9
        guard let run = session else {
            guard let nativeHandoff, began < nativeHandoff.expires else { return nil }
            return nativeHandoff.motion
        }
        // Queueing the new begin must not age the preceding animation.
        let age = run.sender == 0 ? TimeInterval.infinity : began - run.start
        let handoff = run.motion.handoff(at: run.delivered, releaseAge: age)
        interruptedAt = DispatchTime.now().uptimeNanoseconds
        finish(after: proxy)
        return handoff
    }

    private func terminal(for run: Session, at progress: Double, speed: Double) -> DockFrame? {
        DockFrame(phase: run.motion.phase, progress: progress, delta: 0, velocity: speed,
                  at: run.point, natural: natural, sender: run.sender)
    }

    private func finish(after proxy: CGEventTapProxy?) {
        guard let run = session else { return }
        clearSession()
        if proxy == nil, run.queuedEnd != nil { return }
        let speed = run.motion.finished ? 0 : min(60, max(-60, run.motion.velocity))
        terminal(for: run, at: run.delivered, speed: speed)?.send(after: proxy)
    }

    private func clearSession() {
        displayLink?.invalidate()
        displayLink = nil
        deadline?.invalidate()
        deadline = nil
        session = nil
    }
}
