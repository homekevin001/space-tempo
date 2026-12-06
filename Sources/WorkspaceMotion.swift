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
    private struct Stage {
        let route: WorkspaceRoute
        var position = 0.0
    }

    private struct Release {
        let motion: WorkspaceRelease
        let started: TimeInterval
        let interval: TimeInterval
        let committing: Bool
    }

    private let currentSpace: (String) -> UInt64?
    private var stage: Stage?
    private var release: Release?
    private var selectionDeadline: TimeInterval?
    private var timer: Timer?

    init(currentSpace: @escaping (String) -> UInt64?) {
        self.currentSpace = currentSpace
    }

    var isSettling: Bool { release != nil || selectionDeadline != nil }

    func prepareForInput() -> Bool {
        if let release { finish(committing: release.committing) }
        if selectionDeadline != nil { resolveSelection() }
        guard selectionDeadline == nil else { return false }
        reset()
        return true
    }

    func drag(_ route: WorkspaceRoute, to position: Double) -> Bool {
        if stage?.route != route {
            reset()
            guard tempoPositionSpace(route.destination, route.width),
                  tempoShowSpace(route.destination, true) else {
                _ = tempoPositionSpace(route.destination, 0)
                return false
            }
            stage = Stage(route: route)
        }
        guard draw(position) else {
            reset()
            return false
        }
        return true
    }

    func settle(speed: Double, committing: Bool, pacing: WorkspacePacing, accelerateReturn: Bool) {
        guard let stage else { return }
        let scale = pacing.scale(forReturning: !committing, accelerateReturn: accelerateReturn)
        let motion = WorkspaceMotion(from: stage.position, speed: speed, returning: !committing,
                                     proMotionBlend: pacing.proMotionBlend)
        let timing = pacing.timings.timing(forReturning: !committing)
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
        guard let stage, let current = currentSpace(stage.route.display) else { return false }
        guard current != stage.route.origin else { return false }
        clear(stage, current: current)
        return true
    }

    func reset() {
        if let stage {
            let current = currentSpace(stage.route.display) ?? (selectionDeadline == nil ? stage.route.origin : nil)
            clear(stage, current: current)
        }
    }

    private func draw(_ position: Double) -> Bool {
        guard let stage else { return false }
        if stage.position == position { return true }
        let route = stage.route
        guard tempoPositionSpace(route.origin, -route.width * position),
              tempoPositionSpace(route.destination, route.width * (1 - position)) else { return false }
        self.stage?.position = position
        return true
    }

    private func advance() {
        if selectionDeadline != nil {
            resolveSelection()
            return
        }
        guard let release else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - release.started
        if elapsed >= release.motion.duration {
            finish(committing: release.committing)
        } else if !draw(release.motion.position(at: elapsed + release.interval)) {
            reset()
        }
    }

    private func finish(committing: Bool) {
        guard committing, let stage, draw(1) else {
            reset()
            return
        }
        let route = stage.route
        release = nil
        guard route.display.withCString({ tempoSelectSpace($0, route.destination) }) else {
            reset()
            return
        }
        selectionDeadline = ProcessInfo.processInfo.systemUptime + 0.10
        resolveSelection()
    }

    private func resolveSelection() {
        guard let stage, let deadline = selectionDeadline else { return }
        let current = currentSpace(stage.route.display)
        if current == stage.route.destination || ProcessInfo.processInfo.systemUptime >= deadline {
            clear(stage, current: current)
        }
    }

    private func clear(_ stage: Stage, current: UInt64?) {
        timer?.invalidate()
        timer = nil
        release = nil
        selectionDeadline = nil
        self.stage = nil
        let route = stage.route
        if current == route.destination {
            _ = tempoShowSpace(route.origin, false)
        } else if current != nil {
            _ = tempoPositionSpace(route.origin, 0)
            _ = tempoShowSpace(route.destination, false)
        }
        _ = tempoPositionSpace(route.origin, 0)
        _ = tempoPositionSpace(route.destination, 0)
    }
}
