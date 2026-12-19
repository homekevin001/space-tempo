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

struct SwipeMotion {
    let layout: DesktopLayout
    private(set) var position = 0.0
    private(set) var destination = 0
    private var anchor = 0.0
    private var release: WorkspaceRelease?
    private var started = 0.0
    private var direction = 1.0
    private var lastElapsed = 0.0

    init(layout: DesktopLayout) {
        self.layout = layout
    }

    var progress: Double { position * layout.progressPerSpace }
    var isReleasing: Bool { release != nil }
    var releaseDuration: TimeInterval { release?.duration ?? 0 }
    var endpoint: Double { Double(destination) * layout.progressPerSpace }

    mutating func takeOver() {
        anchor = position
        release = nil
    }

    mutating func drag(_ value: Double) {
        guard value.isFinite else { return }
        // The visible position can trail a queued destination by more than one desktop.
        let delta = min(1, max(-1, value / layout.progressPerSpace))
        let lower = Double(-layout.index - 1)
        let upper = Double(layout.count - layout.index)
        position = min(upper, max(lower, anchor + delta))
    }

    func next(_ direction: Int) -> Int? {
        let next = destination + direction
        return layout.spaceIDs.indices.contains(layout.index + next) ? next : nil
    }

    mutating func settle(at target: Int, speed: Double, pacing: WorkspacePacing, returning: Bool,
                         accelerateReturn: Bool, now: TimeInterval) {
        destination = target
        let distance = Double(target) - position
        direction = distance < 0 ? -1 : 1
        let velocity = max(0, speed * direction / layout.progressPerSpace)
        let motion = WorkspaceMotion(from: 1 - abs(distance), speed: velocity, returning: false,
                                     proMotionBlend: pacing.proMotionBlend)
        release = WorkspaceRelease(motion: motion,
                                   scale: pacing.scale(forReturning: returning, accelerateReturn: accelerateReturn),
                                   timing: pacing.timings.timing(forReturning: returning))
        started = now
        lastElapsed = 0
    }

    @discardableResult
    mutating func advance(to time: TimeInterval) -> Bool {
        guard let release else { return false }
        let elapsed = time - started
        guard elapsed.isFinite, elapsed > lastElapsed else { return false }
        lastElapsed = elapsed
        position = Double(destination) + direction * (release.position(at: elapsed) - 1)
        if elapsed >= release.duration {
            position = Double(destination)
            self.release = nil
        }
        return true
    }
}
