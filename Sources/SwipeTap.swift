import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

final class SwipeTap {
    private final class Session {
        var motion: SwipeMotion
        let point: CGPoint
        let natural: Bool
        var sender: UInt64?
        var previous = 0.0

        init(layout: DesktopLayout, point: CGPoint, natural: Bool) {
            self.motion = SwipeMotion(layout: layout)
            self.point = point
            self.natural = natural
        }

        func frame(_ phase: SwipePhase, progress: Double, velocity: Double = 0) -> DockFrame? {
            guard let frame = DockFrame(phase: phase, progress: progress, delta: progress - previous,
                                        velocity: velocity, at: point, natural: natural) else { return nil }
            previous = progress
            return frame
        }
    }

    private let desktops = DesktopLayoutReader()
    private var session: Session?
    private var natural = true
    private var displayLink: CADisplayLink?
    private var deadline: Timer?
    private var legacySender: UInt64?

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
        let gestures: CGEventMask = 1 << 30
        if canPost, tempoCanMatchSpaceShortcuts(),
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
        finish(after: nil)
        legacySender = nil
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
        legacySender = nil
        desktops.refresh(discard: true)
    }

    func activeSpaceDidChange() {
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

        guard settings.enabled else { return original }
        if type == .keyDown {
            guard canPost, settings.canAdjustWorkspace else { return original }
            let direction = Int(tempoSpaceShortcutDirection(event))
            guard direction != 0 else { return original }
            if session != nil, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
            return shortcut(direction, at: event.location, proxy: proxy) ? nil : original
        }
        guard let swipe = DockSwipe(event) else { return original }
        if !canPost || settings.usesLegacyProfile { return retimeVelocity(swipe) }
        let progress = swipe.progress
        guard progress.isFinite, abs(progress) < 8, let sender = swipe.payload()?.sender else {
            guard session?.sender != nil else { return original }
            if swipe.phase == .changed { return nil }
            finish(after: proxy)
            if swipe.phase != .began { swipe.closeWithoutMotion() }
            return original
        }

        if swipe.phase == .began {
            if let run = session, run.sender != nil || !run.motion.layout.bounds.contains(event.location) {
                finish(after: proxy)
            }
            guard let layout = desktops.layout(at: event.location),
                  WorkspacePacing(settings: settings, refreshRate: layout.refreshRate) != nil,
                  session != nil || !layout.isPastEdge(progress) else { return original }
            guard let run = begin(layout, at: event.location, proxy: proxy) else { return original }
            run.sender = sender
            expire(after: 15)
        }
        guard let run = session, run.sender == sender else { return original }
        run.motion.drag(progress)
        switch swipe.phase {
        case .began, .changed:
            if run.motion.progress != run.previous {
                run.frame(.changed, progress: run.motion.progress)?.send(after: proxy)
            }
            return nil
        case .ended, .cancelled:
            run.sender = nil
            let direction = progress > 0 ? 1 : -1
            let complete = swipe.phase.completes(progressTowardDestination: abs(progress))
            let next = complete ? run.motion.next(direction) : nil
            let target = next ?? run.motion.destination
            let velocity = swipe.velocity.isFinite ? swipe.velocity : 0
            settle(run, target: target, speed: velocity, returning: next == nil, keyboard: false, proxy: proxy)
            swipe.closeWithoutMotion()
            return original
        }
    }

    private func begin(_ layout: DesktopLayout, at point: CGPoint, proxy: CGEventTapProxy?) -> Session? {
        if let run = session {
            if run.motion.isReleasing, run.motion.layout.displayID == layout.displayID,
               run.motion.layout.spaceIDs == layout.spaceIDs {
                run.motion.takeOver()
                return run
            }
            finish(after: proxy)
        }
        let run = Session(layout: layout, point: point, natural: natural)
        guard let first = run.frame(.began, progress: 0) else { return nil }
        session = run
        first.send(after: proxy)
        DispatchQueue.main.async { [weak self, weak run] in
            guard let self, let run, self.session === run else { return }
            self.startFrames(for: run)
        }
        return run
    }

    private func shortcut(_ direction: Int, at point: CGPoint, proxy: CGEventTapProxy?) -> Bool {
        if let run = session, run.sender != nil { return run.motion.layout.bounds.contains(point) }
        guard let layout = desktops.layout(at: point),
              WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: true) != nil else { return false }
        if let run = session, run.motion.layout.displayID == layout.displayID,
           run.motion.layout.spaceIDs == layout.spaceIDs {
            if run.motion.next(direction) == nil { return true }
        } else if layout.neighbor(for: Double(direction)) == nil { return false }
        guard let run = begin(layout, at: point, proxy: proxy) else { return false }
        guard let target = run.motion.next(direction) else {
            finish(after: proxy)
            return true
        }
        settle(run, target: target, speed: 0, returning: false, keyboard: true, proxy: proxy)
        return true
    }

    private func settle(_ run: Session, target: Int, speed: Double, returning: Bool, keyboard: Bool,
                        proxy: CGEventTapProxy?) {
        let layout = run.motion.layout
        guard let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: keyboard) else {
            finish(after: proxy)
            return
        }
        let now = CACurrentMediaTime()
        run.motion.settle(at: target, speed: speed, pacing: pacing, returning: returning,
                          accelerateReturn: settings.accelerateCancel, now: now)
        advance(to: now + pacing.interval, proxy: proxy)
        guard session === run else { return }
        expire(after: run.motion.releaseDuration + 0.35)
    }

    private func expire(after interval: TimeInterval) {
        deadline?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.finish(after: nil) }
        deadline = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startFrames(for run: Session) {
        let layout = run.motion.layout
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == layout.displayID
        }) else { finish(after: nil); return }
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        let rate = Float(min(240, max(30, layout.refreshRate)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) {
        guard displayLink === link else { return }
        advance(to: link.targetTimestamp, proxy: nil)
    }

    private func advance(to instant: Double, proxy: CGEventTapProxy?) {
        guard let run = session, run.motion.advance(to: instant) else { return }
        if !run.motion.isReleasing { finish(after: proxy); return }
        run.frame(.changed, progress: run.motion.progress)?.send(after: proxy)
    }

    private func finish(after proxy: CGEventTapProxy?) {
        displayLink?.invalidate()
        displayLink = nil
        deadline?.invalidate()
        deadline = nil
        guard let run = session else { return }
        session = nil
        let target = run.motion.endpoint
        let speed = target == 0 ? 0 : (target < 0 ? -8.0 : 8.0)
        let phase: SwipePhase = target == 0 ? .cancelled : .ended
        let gap = target - run.previous
        let tolerance = 0.002 * run.motion.layout.progressPerSpace
        if abs(gap) > tolerance {
            run.frame(.changed, progress: target - copysign(tolerance, gap))?.send(after: proxy)
        }
        run.frame(phase, progress: target, velocity: speed)?.send(after: proxy)
    }

    private func retimeVelocity(_ swipe: DockSwipe) -> CGEvent {
        let original = swipe.event
        if swipe.phase == .began { legacySender = swipe.payload()?.sender; return original }
        guard swipe.phase != .changed else { return original }
        defer { legacySender = nil }
        guard let payload = swipe.payload(), payload.sender == legacySender,
              let layout = desktops.layout(at: original.location), layout.neighbor(for: swipe.progress) != nil,
              let speed = settings.releaseVelocity(phase: swipe.phase, progress: swipe.progress,
                                                    original: swipe.velocity, refreshRate: layout.refreshRate)
        else { return original }
        return swipe.replacingVelocity(with: speed, payload: payload) ?? original
    }
}
