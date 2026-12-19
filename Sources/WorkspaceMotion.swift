import AppKit
import QuartzCore

struct WorkspacePacing {
    let interval: TimeInterval
    let durationScale: Double
    let proMotionBlend: Double
    let timings: ReleaseTimingCurves

    init?(settings: SwipeSettings, refreshRate: Double, keyboard: Bool = false) {
        let level = settings.tempoLevel
        let timings = settings.activeTimings
        let hasCustomTiming = keyboard ? timings.finish != ReleaseTiming() : timings != ReleaseTimingCurves()
        let matchesNativeReference = (level == 0 && (119...121).contains(refreshRate)) ||
            (level == TempoSelection.standard && (59...61).contains(refreshRate))
        guard !settings.usesLegacyProfile, refreshRate.isFinite, refreshRate > 0,
              hasCustomTiming || !matchesNativeReference else { return nil }
        self.timings = timings
        interval = 1 / min(240, max(30, refreshRate))
        durationScale = Self.scale(at: level)
        proMotionBlend = Self.blend(at: level)
    }

    static func scale(at level: Double) -> Double {
        let fraction = max(0, (level - TempoSelection.standard) / (1 - TempoSelection.standard))
        return 1 - 0.56 * fraction
    }

    static func blend(at level: Double) -> Double {
        max(0, 1 - level / TempoSelection.standard)
    }

    func scale(forReturning returning: Bool, accelerateReturn: Bool) -> Double {
        returning && !accelerateReturn ? max(1, durationScale) : durationScale
    }
}

struct WorkspaceMotion {
    private static let referenceStep = 1.0 / 60
    private static let velocityRetention = 0.695

    private struct Samples {
        let positions: [Double]
        let step: TimeInterval

        var duration: TimeInterval { Double(positions.count - 1) * step }

        func position(at elapsed: TimeInterval) -> Double {
            let index = min(Double(positions.count - 1), max(0, elapsed / step))
            let lower = min(positions.count - 2, Int(index))
            return positions[lower] + (positions[lower + 1] - positions[lower]) * (index - Double(lower))
        }
    }

    private let reference: Samples
    private let proMotion: Samples?
    private let proMotionBlend: Double
    private let returning: Bool

    init(from start: Double, speed: Double, returning: Bool, proMotionBlend: Double = 0) {
        self.returning = returning
        self.proMotionBlend = proMotionBlend
        let initial = returning ? 1 - start : start
        reference = Self.fixedSixty(from: initial, speed: speed)
        proMotion = proMotionBlend > 0 ? Self.proMotion(from: initial, speed: speed) : nil
    }

    private static func fixedSixty(from start: Double, speed: Double) -> Samples {
        let step = referenceStep
        var position = start
        var velocity = min(ReleaseProfile.maximumSpeed, max(0, speed))
        var values = [position]
        // Integrate on the measured 60 Hz reference clock. Display ticks only sample this curve.
        while position < 0.998 && values.count < 91 {
            velocity = velocityRetention * velocity + 2 * (1 - position)
            position += velocity * step
            values.append(min(position, 1))
        }
        if values.count == 1 { values.append(1) }
        values[values.count - 1] = 1
        return Samples(positions: values, step: step)
    }

    private static func proMotion(from start: Double, speed: Double) -> Samples {
        let step = 1.0 / 120
        let distance = 1 - start
        let relativeSpeed = min(ReleaseProfile.maximumSpeed, max(0, speed)) / max(0.001, distance)
        let fastShare = min(0.94, max(0, (relativeSpeed - 9) * 0.028))
        let tailTime = max(0.045, 0.112 - max(0, relativeSpeed - 31) * 0.0042)
        var values = [start]
        for frame in 1...180 {
            let time = Double(frame) * step
            let remaining: Double
            if start == 0 && speed == 0 {
                let tailStart = 0.48
                let t = min(tailStart, time) / 0.078
                remaining = (1 + t) * exp(-t - max(0, time - tailStart) / 0.165)
            } else {
                // The measured ProMotion settle has a longer tail and a quicker initial component on flings.
                let tailStart = 3.7 * tailTime
                let decay = min(tailStart, time) / tailTime + max(0, time - tailStart) / (1.36 * tailTime)
                remaining = distance * (fastShare * exp(-time / 0.026) + (1 - fastShare) * exp(-decay))
            }
            if remaining <= 0.004 {
                values.append(1)
                break
            }
            values.append(1 - remaining)
        }
        values[values.count - 1] = 1
        return Samples(positions: values, step: step)
    }

    static let dragScale = 0.94

    static func dragPosition(_ progress: Double) -> Double {
        min(1, dragScale * abs(progress))
    }

    var duration: TimeInterval {
        guard let proMotion else { return reference.duration }
        return reference.duration + (proMotion.duration - reference.duration) * proMotionBlend
    }

    func position(at elapsed: TimeInterval) -> Double {
        let progress: Double
        if let proMotion {
            let fraction = elapsed / duration
            let regular = reference.position(at: fraction * reference.duration)
            let slow = proMotion.position(at: fraction * proMotion.duration)
            progress = regular + (slow - regular) * proMotionBlend
        } else {
            progress = reference.position(at: elapsed)
        }
        return returning ? 1 - progress : progress
    }
}

struct WorkspaceRelease {
    let motion: WorkspaceMotion
    let scale: Double
    let timing: ReleaseTiming

    var duration: TimeInterval { motion.duration * scale * timing.durationMultiplier }

    func position(at elapsed: TimeInterval) -> Double {
        if timing == ReleaseTiming() { return motion.position(at: elapsed / scale) }
        let reference = timing.referenceFraction(at: elapsed / duration)
        return motion.position(at: reference * motion.duration)
    }
}

final class WorkspaceAnimator {
    struct Continuation {
        fileprivate let stageID: UUID
        let position: Double
        let previousTarget: Int
        let target: Int
        fileprivate let direction: Double
        fileprivate let bounds: ClosedRange<Double>

        var swipeDirection: Int { (target - previousTarget) * Int(direction) }

        func position(for progress: Double) -> Double {
            min(bounds.upperBound, max(bounds.lowerBound, position + WorkspaceMotion.dragScale * direction * progress))
        }
    }

    private final class Stage {
        let route: WorkspaceRoute
        let id = UUID()
        var position = 0.0
        var spaces: [Int: UInt64]
        var inFrame = [0, 1]
        var touched: Set<UInt64>

        init(route: WorkspaceRoute) {
            self.route = route
            spaces = [0: route.origin, 1: route.destination]
            touched = [route.origin, route.destination]
        }
    }

    private struct Release {
        let motion: WorkspaceRelease
        let started: TimeInterval
        let target: Int
        let direction: Double
        var lastFrame: TimeInterval = 0

        func position(at elapsed: TimeInterval) -> Double {
            Double(target) + direction * (motion.position(at: elapsed) - 1)
        }
    }

    private struct Selection {
        let space: UInt64
        let deadline: TimeInterval
    }

    private struct VisibilityCheck {
        var touched: Set<UInt64>
        var lateTargets: Set<UInt64>
        let earliestHide: TimeInterval
        var unconfirmedOrigin: UInt64?
        var previous: WorkspaceVisibility?

        // A timed-out request can still take effect after the original Space is clean.
        var waitingForChange: Bool {
            guard !lateTargets.isEmpty, let previous else { return false }
            return previous.visible == [previous.current]
        }
    }

    private final class DisplayLinkTarget: NSObject {
        weak var animator: WorkspaceAnimator?

        @objc func step(_ link: CADisplayLink) {
            animator?.displayFrame(link)
        }
    }

    private let currentSpace: (String) -> UInt64?
    private let settledVisibility: (String) -> WorkspaceVisibility?
    private let positionSpace: (UInt64, Double) -> Bool
    private let showSpace: (UInt64, Bool) -> Bool
    private let selectSpace: (String, UInt64) -> Bool
    private let didSelectSpace: (String, UInt64) -> Void
    private var stage: Stage?
    private var release: Release?
    private var selection: Selection?
    private var pendingVisibility: [String: VisibilityCheck] = [:]
    private var visibilityTimer: Timer?
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var isClearing = false
    var handoffFinished: (() -> Void)?

    init(currentSpace: @escaping (String) -> UInt64?,
         settledVisibility: @escaping (String) -> WorkspaceVisibility?,
         positionSpace: @escaping (UInt64, Double) -> Bool = tempoPositionSpace,
         showSpace: @escaping (UInt64, Bool) -> Bool = tempoShowSpace,
         selectSpace: @escaping (String, UInt64) -> Bool = { display, space in
             display.withCString { tempoSelectSpace($0, space) }
         },
         didSelectSpace: @escaping (String, UInt64) -> Void = { _, _ in }) {
        self.currentSpace = currentSpace
        self.settledVisibility = settledVisibility
        self.positionSpace = positionSpace
        self.showSpace = showSpace
        self.selectSpace = selectSpace
        self.didSelectSpace = didSelectSpace
    }

    deinit {
        stopFrames()
        visibilityTimer?.invalidate()
    }

    var isSettling: Bool { release != nil || selection != nil }
    var isReleasing: Bool { release != nil }

    func canStageMotion(on display: String) -> Bool {
        guard selection == nil, !isClearing else { return false }
        guard let check = pendingVisibility[display], let origin = check.unconfirmedOrigin else { return true }
        // A change notification can precede the new selection becoming readable.
        guard let current = currentSpace(display), current != origin else { return false }
        return check.lateTargets.contains(current)
    }

    func beginMotion(in layout: DesktopLayout, direction: Int) -> Continuation? {
        guard let route = layout.route(direction: direction), drag(route, to: 0), let stage else { return nil }
        return Continuation(stageID: stage.id, position: 0, previousTarget: 0, target: 1,
                            direction: Double(direction), bounds: 0...1)
    }

    func continueMotion(in layout: DesktopLayout, direction: Int) -> Continuation? {
        guard let stage, let release, let workspace = layout.workspace, direction == 1 || direction == -1 else { return nil }
        let axis = stage.route.width > 0 ? 1 : -1
        guard layout.route(direction: axis) == stage.route else { return nil }
        for (offset, space) in stage.spaces {
            let index = layout.index + offset * axis
            guard layout.spaceIDs.indices.contains(index), layout.spaceIDs[index] == space,
                  workspace.supportedSpaces.contains(space) else { return nil }
        }

        // Successive inputs step from the intended desktop while drawing from the current position.
        guard let next = continuation(stage, in: layout, from: release.target, at: stage.position,
                                      direction: direction) else { return nil }
        stopFrames()
        self.release = nil
        return next
    }

    func redirect(_ current: Continuation, in layout: DesktopLayout, direction: Int) -> Continuation? {
        guard let stage, stage.id == current.stageID else { return nil }
        return continuation(stage, in: layout, from: current.previousTarget, at: current.position,
                            direction: direction)
    }

    private func continuation(_ stage: Stage, in layout: DesktopLayout, from previous: Int,
                              at position: Double, direction: Int) -> Continuation? {
        let axis = stage.route.width > 0 ? 1 : -1
        let target = previous + axis * direction
        let index = layout.index + target * axis
        guard layout.spaceIDs.indices.contains(index),
              layout.workspace?.supportedSpaces.contains(layout.spaceIDs[index]) == true else { return nil }
        stage.spaces[target] = layout.spaceIDs[index]
        let lower = Double(stage.spaces.keys.min() ?? 0)
        let upper = Double(stage.spaces.keys.max() ?? 0)
        return Continuation(stageID: stage.id, position: position, previousTarget: previous,
                            target: target, direction: Double(axis), bounds: lower...upper)
    }

    func prepareForInput() -> Bool {
        guard !isClearing else { return false }
        if let release { finish(at: release.target) }
        if selection != nil { resolveSelection() }
        guard selection == nil, !isClearing else { return false }
        reset()
        return true
    }

    func drag(_ route: WorkspaceRoute, to position: Double) -> Bool {
        guard canStageMotion(on: route.display) else { return false }
        if stage?.route != route {
            reset()
            guard currentSpace(route.display) == route.origin else { return false }
            if let check = pendingVisibility[route.display], check.lateTargets.contains(route.origin) {
                // The system can select a previously hidden destination without showing it.
                guard let snapshot = settledVisibility(route.display), snapshot.current == route.origin,
                      snapshot.visible.isSubset(of: check.touched),
                      positionSpace(route.origin, 0), showSpace(route.origin, true) else { return false }
                for space in snapshot.visible where space != route.origin && space != route.destination {
                    guard positionSpace(space, -route.width) else { return false }
                }
            }
            guard positionSpace(route.destination, route.width),
                  showSpace(route.destination, true) else {
                _ = positionSpace(route.destination, 0)
                return false
            }
            stage = Stage(route: route)
        }
        return drag(to: position)
    }

    @discardableResult
    func drag(_ continuation: Continuation, progress: Double) -> Bool {
        guard stage?.id == continuation.stageID else { return false }
        return drag(to: continuation.position(for: progress))
    }

    private func drag(to position: Double) -> Bool {
        let id = stage?.id
        guard draw(position) else {
            if stage?.id == id { reset() }
            return false
        }
        return true
    }

    func settle(speed: Double, committing: Bool, pacing: WorkspacePacing, accelerateReturn: Bool) {
        settle(at: committing ? 1 : 0, speed: speed, pacing: pacing,
               returning: !committing, accelerateReturn: accelerateReturn)
    }

    func settle(_ continuation: Continuation, speed: Double, completing: Bool,
                pacing: WorkspacePacing, accelerateReturn: Bool) {
        guard stage?.id == continuation.stageID else { return }
        let target = completing ? continuation.target : continuation.previousTarget
        settle(at: target, speed: speed, pacing: pacing, returning: !completing, accelerateReturn: accelerateReturn)
    }

    private func settle(at target: Int, speed: Double, pacing: WorkspacePacing,
                        returning: Bool, accelerateReturn: Bool) {
        guard let stage else { return }
        let distance = Double(target) - stage.position
        let scale = pacing.scale(forReturning: returning, accelerateReturn: accelerateReturn)
        let motion = WorkspaceMotion(from: 1 - abs(distance), speed: speed, returning: false,
                                     proMotionBlend: pacing.proMotionBlend)
        let timing = pacing.timings.timing(forReturning: returning)
        stopFrames()
        let now = CACurrentMediaTime()
        release = Release(motion: WorkspaceRelease(motion: motion, scale: scale, timing: timing),
                          started: now, target: target, direction: distance < 0 ? -1 : 1)
        advance(to: now + pacing.interval)
        if isSettling { startFrames(for: stage.route.displayID, interval: pacing.interval) }
    }

    private func startFrames(for displayID: CGDirectDisplayID?, interval: TimeInterval) {
        if let displayID, let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) {
            let target = DisplayLinkTarget()
            target.animator = self
            let link = screen.displayLink(target: target, selector: #selector(DisplayLinkTarget.step(_:)))
            let rate = Float(1 / interval)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
            displayLink = link
            link.add(to: .main, forMode: .common)
            return
        }

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.advance(to: CACurrentMediaTime() + interval)
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopFrames() {
        displayLink?.invalidate()
        displayLink = nil
        timer?.invalidate()
        timer = nil
    }

    private func displayFrame(_ link: CADisplayLink) {
        guard displayLink === link else { return }
        advance(to: link.targetTimestamp)
    }

    func activeSpaceDidChange() -> Bool {
        for (display, check) in pendingVisibility {
            let current = currentSpace(display)
            if current == nil || current != check.previous?.current { pendingVisibility[display]?.previous = nil }
        }
        scheduleVisibilityCheck()
        guard let stage, let current = currentSpace(stage.route.display) else { return false }
        guard current != stage.route.origin else { return false }
        return clear(stage, current: current)
    }

    func reset() {
        if let stage {
            _ = clear(stage, current: currentSpace(stage.route.display))
        } else if visibilityTimer?.isValid != true {
            scheduleVisibilityCheck()
        }
    }

    private func draw(_ position: Double) -> Bool {
        guard let stage, position.isFinite else { return false }
        if stage.position == position { return true }
        let lower = Int(floor(position))
        let upper = Int(ceil(position))
        // Fill the part of the display the other desktop is about to uncover.
        let visible = lower == upper ? [lower] : position > stage.position ? [upper, lower] : [lower, upper]
        for index in visible {
            let offset = stage.route.width * (Double(index) - position)
            guard let space = stage.spaces[index], positionSpace(space, offset) else { return false }
            if !stage.touched.contains(space) {
                guard showSpace(space, true) else {
                    _ = positionSpace(space, 0)
                    return false
                }
                stage.touched.insert(space)
            }
            guard self.stage === stage else { return false }
        }

        // Keep a departing layer just outside the display. A reversal can reuse it
        // without racing an asynchronous hide from an earlier frame.
        for index in stage.inFrame where !visible.contains(index) {
            let offset = Double(index) < position ? -stage.route.width : stage.route.width
            guard let space = stage.spaces[index], positionSpace(space, offset) else { return false }
        }
        guard self.stage === stage else { return false }
        stage.inFrame = visible
        stage.position = position
        return true
    }

    private func advance(to presentationTime: TimeInterval) {
        if selection != nil {
            resolveSelection()
            return
        }
        guard var release, let stage, presentationTime.isFinite else { return }
        let elapsed = presentationTime - release.started
        guard elapsed > release.lastFrame else { return }
        release.lastFrame = elapsed
        self.release = release
        if elapsed >= release.motion.duration {
            finish(at: release.target)
        } else if !draw(release.position(at: elapsed)), self.stage === stage {
            reset()
        }
    }

    private func finish(at target: Int) {
        guard let stage, let space = stage.spaces[target], target != 0 else {
            reset()
            return
        }
        let drawn = draw(Double(target))
        guard self.stage === stage, selection == nil else { return }
        guard drawn else {
            reset()
            return
        }
        release = nil
        selection = Selection(space: space, deadline: ProcessInfo.processInfo.systemUptime + 0.10)
        guard selectSpace(stage.route.display, space) else {
            if self.stage === stage {
                selection = nil
                reset()
            }
            return
        }
        resolveSelection()
    }

    private func resolveSelection() {
        guard let stage, let selection else { return }
        let current = currentSpace(stage.route.display)
        if current == selection.space || ProcessInfo.processInfo.systemUptime >= selection.deadline {
            _ = clear(stage, current: current)
        }
    }

    private func clear(_ stage: Stage, current reported: UInt64?) -> Bool {
        guard self.stage === stage else { return false }
        isClearing = true
        defer {
            isClearing = false
            handoffFinished?()
        }
        let display = stage.route.display
        let current = reported ?? settledVisibility(display)?.current
        let lateTarget = current != selection?.space ? selection?.space : nil
        let confirmedSelection = current == selection?.space ? current : nil
        stopFrames()
        release = nil
        selection = nil
        self.stage = nil

        let previous = pendingVisibility[display]
        let touched = stage.touched.union(previous?.touched ?? [])
        var lateTargets = previous?.lateTargets ?? []
        if let lateTarget { lateTargets.insert(lateTarget) }
        let awaitingSelection = lateTarget != nil && (current == nil || current == stage.route.origin)
        pendingVisibility[display] = VisibilityCheck(touched: touched, lateTargets: lateTargets,
                                                     earliestHide: ProcessInfo.processInfo.systemUptime + 0.28,
                                                     unconfirmedOrigin: awaitingSelection ? stage.route.origin : nil)
        if lateTarget == nil, let current, stage.touched.contains(current),
           positionSpace(current, 0), showSpace(current, true) {
            for (index, space) in stage.spaces where space != current && stage.touched.contains(space) {
                if stage.inFrame.contains(index) {
                    let offset = Double(index) < stage.position ? -stage.route.width : stage.route.width
                    _ = positionSpace(space, offset)
                }
                _ = showSpace(space, false)
            }
        }
        scheduleVisibilityCheck()
        if let confirmedSelection { didSelectSpace(display, confirmedSelection) }
        return true
    }

    // A hide request is asynchronous. Verify the final layers once, with bounded
    // retries if WindowServer is still handing the display over to another Space.
    private func scheduleVisibilityCheck(after delay: TimeInterval = 0.02) {
        guard delay < 3, pendingVisibility.values.contains(where: { !$0.waitingForChange }) else { return }
        if let existing = visibilityTimer, existing.isValid, existing.fireDate.timeIntervalSinceNow <= delay { return }
        visibilityTimer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] timer in
            guard let self, self.visibilityTimer === timer else { return }
            self.visibilityTimer = nil
            self.checkVisibility(waitForSelection: true)
            self.scheduleVisibilityCheck(after: delay * 2)
        }
        visibilityTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func prepareForNativeInput(on display: String) {
        guard stage?.route.display != display, let check = pendingVisibility[display],
              !check.waitingForChange else { return }
        checkVisibility(on: display, stopping: true)
        // Dock may immediately reuse a neighbor for a rebound or a native swipe.
        if let remaining = pendingVisibility[display], !remaining.waitingForChange {
            restorePositions(remaining)
        }
    }

    func nativeInputEnded() {
        scheduleVisibilityCheck()
    }

    private func restorePositions(_ check: VisibilityCheck) {
        for space in check.touched where stage?.touched.contains(space) != true {
            _ = positionSpace(space, 0)
        }
    }

    func stopCheckingVisibility() {
        for display in pendingVisibility.keys { prepareForNativeInput(on: display) }
        visibilityTimer?.invalidate()
        visibilityTimer = nil
        pendingVisibility.removeAll()
    }

    func checkVisibility(on requested: String? = nil, waitForSelection: Bool = false, stopping: Bool = false) {
        for (display, check) in pendingVisibility where !check.waitingForChange {
            if let requested, display != requested { continue }
            guard stage?.route.display != display, let snapshot = settledVisibility(display) else {
                pendingVisibility[display]?.previous = nil
                continue
            }
            pendingVisibility[display]?.previous = snapshot
            if snapshot.visible == [snapshot.current] {
                // A submitted hide is not an acknowledgement. Restore transforms only
                // once the outgoing layers have actually left the display.
                restorePositions(check)
                let remaining = check.lateTargets.subtracting([snapshot.current])
                if remaining.isEmpty { pendingVisibility[display] = nil }
                else {
                    pendingVisibility[display]?.unconfirmedOrigin = nil
                    pendingVisibility[display]?.lateTargets = remaining
                    pendingVisibility[display]?.touched = remaining.union([snapshot.current])
                }
                continue
            }
            // Leave time for a late selection. Native animations can also expose unrelated Spaces.
            if waitForSelection && check.unconfirmedOrigin == snapshot.current && ProcessInfo.processInfo.systemUptime < check.earliestHide { continue }
            let leftovers = snapshot.visible.subtracting([snapshot.current])
            guard leftovers.isSubset(of: check.touched), stopping || check.previous == snapshot else { continue }
            if !snapshot.visible.contains(snapshot.current) {
                if check.lateTargets.contains(snapshot.current), currentSpace(display) == snapshot.current {
                    if positionSpace(snapshot.current, 0) { _ = showSpace(snapshot.current, true) }
                }
                continue
            }
            if check.touched.contains(snapshot.current) {
                guard currentSpace(display) == snapshot.current, positionSpace(snapshot.current, 0) else { continue }
            }
            for space in leftovers {
                guard currentSpace(display) == snapshot.current, stage?.route.display != display else { break }
                _ = showSpace(space, false)
            }
        }
    }
}
