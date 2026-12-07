import Foundation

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
        let step = 1.0 / 60
        var position = start
        var velocity = min(ReleaseProfile.maximumSpeed, max(0, speed))
        var values = [position]
        // Integrate on the measured 60 Hz reference clock. Display ticks only sample this curve.
        while position < 0.998 && values.count < 91 {
            velocity = 0.695 * velocity + 2 * (1 - position)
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
    struct Interruption {
        let route: WorkspaceRoute
        let position: Double
        let wasCommitting: Bool

        func position(for progress: Double) -> Double {
            let delta = route.width < 0 ? -progress : progress
            return min(1, max(0, position + 0.94 * delta))
        }
    }

    private struct Stage {
        let route: WorkspaceRoute
        let id = UUID()
        var position = 0.0
    }

    private struct Release {
        let motion: WorkspaceRelease
        let started: TimeInterval
        let interval: TimeInterval
        let committing: Bool
    }

    private let currentSpace: (String) -> UInt64?
    private let positionSpace: (UInt64, Double) -> Bool
    private let showSpace: (UInt64, Bool) -> Bool
    private let selectSpace: (String, UInt64) -> Bool
    private var stage: Stage?
    private var release: Release?
    private var selectionDeadline: TimeInterval?
    private var unconfirmedSelection: WorkspaceRoute?
    private var timer: Timer?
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

    var isSettling: Bool { release != nil || selectionDeadline != nil }
    var isReleasing: Bool { release != nil }

    func interrupt(in layout: DesktopLayout, direction: Int) -> Interruption? {
        guard let stage, let release else { return nil }
        let stagedDirection = stage.route.width > 0 ? 1 : -1
        let settlingDirection = release.committing ? stagedDirection : -stagedDirection
        guard direction == -settlingDirection, layout.route(direction: stagedDirection) == stage.route else { return nil }

        timer?.invalidate()
        timer = nil
        self.release = nil
        return Interruption(route: stage.route, position: stage.position, wasCommitting: release.committing)
    }

    func prepareForInput() -> Bool {
        guard !isClearing else { return false }
        if let release { finish(committing: release.committing) }
        if selectionDeadline != nil { resolveSelection() }
        guard selectionDeadline == nil, !isClearing else { return false }
        reset()
        return true
    }

    func drag(_ route: WorkspaceRoute, to position: Double) -> Bool {
        guard selectionDeadline == nil, !isClearing, unconfirmedSelection?.display != route.display else { return false }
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
        let id = stage?.id
        guard draw(position) else {
            if stage?.id == id { reset() }
            return false
        }
        return true
    }

    func settle(speed: Double, committing: Bool, pacing: WorkspacePacing, accelerateReturn: Bool,
                usingReturnTiming: Bool? = nil) {
        guard let stage else { return }
        let returning = usingReturnTiming ?? !committing
        let scale = pacing.scale(forReturning: returning, accelerateReturn: accelerateReturn)
        let motion = WorkspaceMotion(from: stage.position, speed: speed, returning: !committing,
                                     proMotionBlend: pacing.proMotionBlend)
        let timing = pacing.timings.timing(forReturning: returning)
        release = Release(motion: WorkspaceRelease(motion: motion, scale: scale, timing: timing),
                          started: ProcessInfo.processInfo.systemUptime, interval: pacing.interval,
                          committing: committing)
        let timer = Timer(timeInterval: pacing.interval, repeats: true) { [weak self] _ in self?.advance() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        // Submit the first visible release frame in the input callback.
        advance()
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
            let current = currentSpace(stage.route.display) ?? (selectionDeadline == nil ? stage.route.origin : nil)
            _ = clear(stage, current: current)
        }
    }

    private func draw(_ position: Double) -> Bool {
        guard let stage else { return false }
        if stage.position == position { return true }
        let route = stage.route
        let originOffset = -route.width * position
        let destinationOffset = route.width * (1 - position)
        // Fill the part of the display the other desktop is about to uncover.
        let moved = position > stage.position
            ? positionSpace(route.destination, destinationOffset) && positionSpace(route.origin, originOffset)
            : positionSpace(route.origin, originOffset) && positionSpace(route.destination, destinationOffset)
        guard moved, self.stage?.id == stage.id else { return false }
        self.stage?.position = position
        return true
    }

    private func advance() {
        if selectionDeadline != nil {
            resolveSelection()
            return
        }
        guard let release, let stage else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - release.started
        if elapsed >= release.motion.duration {
            finish(committing: release.committing)
        } else if !draw(release.motion.position(at: elapsed + release.interval)), self.stage?.id == stage.id {
            reset()
        }
    }

    private func finish(committing: Bool) {
        guard committing, let stage else {
            reset()
            return
        }
        let drawn = draw(1)
        guard self.stage?.id == stage.id, selectionDeadline == nil else { return }
        guard drawn else {
            reset()
            return
        }
        let route = stage.route
        release = nil
        selectionDeadline = ProcessInfo.processInfo.systemUptime + 0.10
        guard selectSpace(route.display, route.destination) else {
            if self.stage?.id == stage.id {
                selectionDeadline = nil
                reset()
            }
            return
        }
        resolveSelection()
    }

    private func resolveSelection() {
        guard let stage, let deadline = selectionDeadline else { return }
        let current = currentSpace(stage.route.display)
        if current == stage.route.destination || ProcessInfo.processInfo.systemUptime >= deadline {
            _ = clear(stage, current: current)
        }
    }

    private func clear(_ stage: Stage, current reported: UInt64?) -> Bool {
        // An acknowledgement can be delivered while another callback reads the active desktop.
        guard self.stage?.id == stage.id else { return false }
        isClearing = true
        defer {
            isClearing = false
            handoffFinished?()
        }
        let wasSelecting = selectionDeadline != nil
        // A late selection can still arrive. Release our transforms and leave switching to macOS
        // until there is a new active desktop on this display.
        if wasSelecting, reported == nil || reported == stage.route.origin {
            unconfirmedSelection = stage.route
        }
        let current = wasSelecting && reported != stage.route.destination ? nil : reported
        timer?.invalidate()
        timer = nil
        release = nil
        selectionDeadline = nil
        self.stage = nil
        let route = stage.route
        if let current, current == route.origin || current == route.destination {
            let previous = current == route.origin ? route.destination : route.origin
            if positionSpace(current, 0), showSpace(current, true) {
                _ = showSpace(previous, false)
            }
            _ = positionSpace(previous, 0)
        } else {
            _ = positionSpace(route.origin, 0)
            _ = positionSpace(route.destination, 0)
            if current != nil { _ = showSpace(route.destination, false) }
        }
        return true
    }
}
