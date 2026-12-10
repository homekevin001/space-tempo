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

    static func dragPosition(_ progress: Double) -> Double {
        min(1, max(0, 0.94 * abs(progress) - 0.035))
    }

    static func completesSwipe(phase: SwipePhase, progress: Double, velocity: Double) -> Bool {
        guard phase == .ended, progress.isFinite, velocity.isFinite,
              progress > 0, dragPosition(progress) > 0 else { return false }
        // Use the release curve's damping to estimate where the gesture would coast.
        let projected = progress + velocity * referenceStep / (1 - velocityRetention)
        return projected >= 0.33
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

        func position(for progress: Double) -> Double {
            min(bounds.upperBound, max(bounds.lowerBound, position + 0.94 * direction * progress))
        }
    }

    private final class Stage {
        let route: WorkspaceRoute
        let id = UUID()
        var position = 0.0
        var spaces: [Int: UInt64]
        var shown: Set<Int> = [0, 1]

        init(route: WorkspaceRoute) {
            self.route = route
            spaces = [0: route.origin, 1: route.destination]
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

    private final class DisplayLinkTarget: NSObject {
        weak var animator: WorkspaceAnimator?

        @objc func step(_ link: CADisplayLink) {
            animator?.displayFrame(link)
        }
    }

    private let currentSpace: (String) -> UInt64?
    private let positionSpace: (UInt64, Double) -> Bool
    private let showSpace: (UInt64, Bool) -> Bool
    private let selectSpace: (String, UInt64) -> Bool
    private var stage: Stage?
    private var release: Release?
    private var selection: Selection?
    private var unconfirmedSelection: WorkspaceRoute?
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var isClearing = false
    var handoffFinished: (() -> Void)?

    init(currentSpace: @escaping (String) -> UInt64?,
         positionSpace: @escaping (UInt64, Double) -> Bool = tempoPositionSpace,
         showSpace: @escaping (UInt64, Bool) -> Bool = tempoShowSpace,
         selectSpace: @escaping (String, UInt64) -> Bool = { display, space in
             display.withCString { tempoSelectSpace($0, space) }
         }) {
        self.currentSpace = currentSpace
        self.positionSpace = positionSpace
        self.showSpace = showSpace
        self.selectSpace = selectSpace
    }

    deinit { stopFrames() }

    var isSettling: Bool { release != nil || selection != nil }
    var isReleasing: Bool { release != nil }

    func continueMotion(in layout: DesktopLayout, direction: Int) -> Continuation? {
        guard let stage, let release, let workspace = layout.workspace, direction == 1 || direction == -1 else { return nil }
        let axis = stage.route.width > 0 ? 1 : -1
        guard layout.route(direction: axis) == stage.route else { return nil }
        for (offset, space) in stage.spaces {
            let index = layout.index + offset * axis
            guard layout.spaceIDs.indices.contains(index), layout.spaceIDs[index] == space,
                  workspace.ordinarySpaces.contains(space) else { return nil }
        }

        // Successive inputs step from the intended desktop while drawing from the current position.
        let target = release.target + axis * direction
        let index = layout.index + target * axis
        guard layout.spaceIDs.indices.contains(index),
              workspace.ordinarySpaces.contains(layout.spaceIDs[index]) else { return nil }
        stage.spaces[target] = layout.spaceIDs[index]
        let lower = Double(stage.spaces.keys.min() ?? 0)
        let upper = Double(stage.spaces.keys.max() ?? 0)
        stopFrames()
        self.release = nil
        return Continuation(stageID: stage.id, position: stage.position, previousTarget: release.target,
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
        guard selection == nil, !isClearing, unconfirmedSelection?.display != route.display else { return false }
        if stage?.route != route {
            reset()
            guard currentSpace(route.display) == route.origin else { return false }
            guard positionSpace(route.destination, route.width),
                  showSpace(route.destination, true) else {
                _ = positionSpace(route.destination, 0)
                return false
            }
            stage = Stage(route: route)
        }
        return drag(to: position)
    }

    func drag(_ continuation: Continuation, progress: Double) {
        guard stage?.id == continuation.stageID else { return }
        _ = drag(to: continuation.position(for: progress))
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
        if let pending = unconfirmedSelection,
           let current = currentSpace(pending.display), current != pending.origin {
            unconfirmedSelection = nil
        }
        guard let stage, let current = currentSpace(stage.route.display) else { return false }
        guard current != stage.route.origin else { return false }
        return clear(stage, current: current)
    }

    func reset() {
        if let stage {
            let current = currentSpace(stage.route.display) ?? (selection == nil ? stage.route.origin : nil)
            _ = clear(stage, current: current)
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
            if !stage.shown.contains(index) {
                guard showSpace(space, true) else {
                    _ = positionSpace(space, 0)
                    return false
                }
                stage.shown.insert(index)
            }
            guard self.stage === stage else { return false }
        }

        // Keep the selected desktop offscreen until WindowServer accepts the final selection.
        if !visible.contains(0), abs(stage.position) < 1 {
            let offset = position > 0 ? -stage.route.width : stage.route.width
            guard positionSpace(stage.route.origin, offset) else { return false }
        }
        for index in stage.shown.sorted() where index != 0 && !visible.contains(index) {
            guard let space = stage.spaces[index], showSpace(space, false) else { return false }
            guard positionSpace(space, 0) else { return false }
            stage.shown.remove(index)
        }
        guard self.stage === stage else { return false }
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
        // A late selection can still arrive. Give macOS ownership until the active desktop is known.
        if selection != nil, reported == nil || reported == stage.route.origin {
            unconfirmedSelection = stage.route
        }
        let current = selection != nil && reported != selection?.space ? nil : reported
        stopFrames()
        release = nil
        selection = nil
        self.stage = nil

        let shown = stage.shown.sorted().compactMap { stage.spaces[$0] }
        if let current, shown.contains(current) {
            let covered = positionSpace(current, 0) && showSpace(current, true)
            for previous in shown where previous != current {
                if covered { _ = showSpace(previous, false) }
                _ = positionSpace(previous, 0)
            }
        } else {
            for space in shown {
                _ = positionSpace(space, 0)
                if current != nil, space != stage.route.origin { _ = showSpace(space, false) }
            }
        }
        return true
    }
}
