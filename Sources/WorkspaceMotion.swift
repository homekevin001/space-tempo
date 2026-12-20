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
    private static let proMotionStep = 1.0 / 120
    private static let velocityRetention = 0.695
    private static let displacementGain = 2.0

    private let positions: [Double]
    private let step: TimeInterval
    private let returning: Bool
    let duration: TimeInterval

    init(from start: Double, speed: Double, returning: Bool, proMotionBlend: Double = 0,
         width: Double = 1800) {
        self.returning = returning
        let initial = returning ? 1 - start : start
        let blend = min(1, max(0, proMotionBlend))
        step = Self.referenceStep + (Self.proMotionStep - Self.referenceStep) * blend
        var values = [initial]
        duration = Self.integrate(from: initial, speed: speed, step: step,
                                  tolerance: blend > 0 && width > 0 ? 1 / width : 0) { values.append($0) }
        positions = values
    }

    // Both reference displays follow the same spring, evaluated once per display tick.
    private static func integrate(from start: Double, speed: Double, step: TimeInterval,
                                  tolerance: Double, sample: (Double) -> Void) -> TimeInterval {
        var position = start
        var velocity = min(ReleaseProfile.maximumSpeed, max(0, speed))
        var ticks = 0
        repeat {
            velocity = velocityRetention * velocity + displacementGain * (1 - position)
            position += velocity * step
            ticks += 1
            if 1 - position <= tolerance || Double(ticks) * step >= 1.5 { position = 1 }
            sample(position)
        } while position < 1
        return Double(ticks) * step
    }

    // A spring's displacement after a fixed number of ticks is linear in the
    // launch velocity. Track the zero-speed path and the effect of one unit of
    // velocity together, then solve for the speed that reaches the reference.
    static func nativeVelocity(from distance: Double, to target: Double, interval: Double, ticks: Int) -> Double {
        var remaining = SIMD2(distance, 0)
        var velocity = SIMD2(0.0, 1.0)
        for _ in 0..<ticks {
            velocity = velocityRetention * velocity + displacementGain * remaining
            remaining -= velocity * interval
        }
        return remaining.y < 0 ? (target - remaining.x) / remaining.y : 0
    }

    // Use the measured one-point threshold to estimate when Dock commits the new Space.
    static func nativeDuration(from start: Double, speed: Double, interval: TimeInterval, width: Double) -> TimeInterval {
        guard width > 0, interval >= 1.0 / 240, interval < referenceStep else { return 0 }
        return integrate(from: start, speed: speed, step: interval, tolerance: 1 / width) { _ in }
    }

    static let referenceDuration = integrate(from: 0, speed: 0, step: referenceStep, tolerance: 0) { _ in }

    // Expire bookkeeping even when a round trip causes no focus notification.
    static func continuationTime(width: Double) -> TimeInterval {
        referenceDuration + nativeDuration(from: 0, speed: 0, interval: proMotionStep, width: width)
    }

    static let dragScale = 0.94

    static func dragPosition(_ progress: Double) -> Double {
        min(1, dragScale * abs(progress))
    }

    func position(at elapsed: TimeInterval) -> Double {
        if elapsed >= duration { return returning ? 0 : 1 }
        let index = min(Double(positions.count - 1), max(0, elapsed / step))
        let lower = min(positions.count - 2, Int(index))
        let position = positions[lower] + (positions[lower + 1] - positions[lower]) * (index - Double(lower))
        return returning ? 1 - position : position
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

struct SwipeHandoff {
    enum State: Equatable {
        case tracked(remaining: Double)
        case coasting
    }

    let layout: DesktopLayout
    let destination: Int
    let state: State

    var remaining: Double {
        if case .tracked(let distance) = state { return distance }
        return 0
    }

    static func rebound(in layout: DesktopLayout, after prior: Self?, progress: Double) -> Self? {
        var edge = layout
        if let prior, layout.matches(prior.layout) { edge.index = prior.destination }
        guard edge.isPastEdge(progress) else { return nil }
        return Self(layout: edge, destination: edge.index, state: .coasting)
    }
}

struct SwipeMotion {
    let release: WorkspaceRelease
    let phase: SwipePhase
    let layout: DesktopLayout
    let destination: Int
    let needsPositionCheck: Bool
    let handoffTime: TimeInterval
    let followsNativeMotion: Bool
    let endpoint: Double
    private let span: Double
    private(set) var progress: Double
    private(set) var velocity: Double
    private var elapsed: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0

    init?(layout: DesktopLayout, progress: Double, velocity: Double, phase: SwipePhase,
          direction: Int, settings: SwipeSettings, keyboard: Bool = false, interrupted: SwipeHandoff? = nil) {
        guard phase == .ended || phase == .cancelled,
              direction == -1 || direction == 1,
              progress.isFinite, velocity.isFinite, abs(progress) < layout.progressPerSpace,
              keyboard || progress * Double(direction) > 0,
              let pacing = WorkspacePacing(settings: settings, refreshRate: layout.refreshRate, keyboard: keyboard)
        else { return nil }
        let preceding = interrupted.flatMap { layout.matches($0.layout) ? $0 : nil }
        let origin = preceding?.destination ?? layout.index
        guard layout.spaceIDs.indices.contains(origin + direction) else { return nil }
        let carry = preceding?.remaining ?? 0
        let returning = phase == .cancelled
        let unit = layout.progressPerSpace
        // During a native rebound the logical destination is the edge, but its pixels can still move.
        followsNativeMotion = preceding?.state == .coasting && !keyboard
        needsPositionCheck = preceding?.state == .coasting || abs(carry) > unit / max(1, layout.bounds.width)
        self.layout = layout
        self.progress = progress
        self.phase = phase
        destination = returning ? origin : origin + direction
        endpoint = carry + Double(destination - origin) * unit
        let distance = endpoint - progress
        span = copysign(unit, distance)
        let speed = min(ReleaseProfile.maximumSpeed, max(0, velocity * copysign(1, span)))
        self.velocity = copysign(speed, span)
        let start = 1 - abs(distance) / unit
        let curve = WorkspaceMotion(from: start, speed: speed / unit, returning: false,
                                    proMotionBlend: pacing.proMotionBlend, width: layout.bounds.width)
        release = WorkspaceRelease(motion: curve,
                                   scale: pacing.scale(forReturning: returning, accelerateReturn: settings.accelerateCancel),
                                   timing: pacing.timings.timing(forReturning: returning))
        if keyboard || returning {
            handoffTime = 0
        } else if preceding != nil {
            // The visible animation and Dock's handoff window start at the same lift.
            let native = WorkspaceMotion.nativeDuration(from: 0, speed: 0, interval: pacing.interval,
                                                        width: layout.bounds.width)
            handoffTime = max(WorkspaceMotion.referenceDuration, native)
        } else {
            let native = WorkspaceMotion.nativeDuration(from: start, speed: speed / unit,
                                                        interval: pacing.interval, width: layout.bounds.width)
            handoffTime = native * min(1, release.scale * release.timing.durationMultiplier)
        }
    }

    var finished: Bool { elapsed >= release.duration }
    var minimumFrameRate: Double { min(60, max(30, layout.refreshRate)) }

    func needsTick(at time: TimeInterval) -> Bool {
        !finished && time - lastFrameTime >= 1 / minimumFrameRate
    }

    func frameTimedOut(after age: TimeInterval) -> Bool {
        // Measure silence since the last submission, even on the final tick.
        age >= max(release.duration, 2 / minimumFrameRate)
    }

    func shouldCoast(liftDelay: TimeInterval, gestureDuration: TimeInterval) -> Bool {
        followsNativeMotion || (phase == .ended && liftDelay > max(gestureDuration, 4 / minimumFrameRate))
    }

    // Catch up by at most one extra tick at a time after a delayed frame.
    mutating func advanceFrame(to time: TimeInterval) -> Bool {
        guard time.isFinite, time > lastFrameTime, !finished else { return false }
        let tick = min(time - lastFrameTime, 1 / minimumFrameRate)
        lastFrameTime = time
        return advance(to: min(time, elapsed + 2 * tick))
    }

    // Match the midpoint of the remaining animation with one native lift.
    var coastingSpeed: Double {
        let remaining = endpoint - progress
        let speed = min(ReleaseProfile.maximumSpeed, abs(velocity))
        guard phase == .ended, remaining * progress > 0 else { return copysign(speed, remaining) }
        let interval = 1 / min(240, max(30, layout.refreshRate))
        let ticks = max(1, Int(((release.duration - elapsed) / (2 * interval)).rounded()))
        let target = span * (1 - release.position(at: elapsed + Double(ticks) * interval))
        let launch = WorkspaceMotion.nativeVelocity(from: remaining, to: target, interval: interval, ticks: ticks)
        return copysign(min(ReleaseProfile.maximumSpeed, max(speed, launch * copysign(1, remaining))), remaining)
    }

    // Quartz can accept frames that Dock hasn't drawn. If the screen is still
    // a desktop behind, let Dock finish from its own position at the same pace.
    func recoverySpeed(offset: Double?) -> Double? {
        let remaining = endpoint - progress
        let unit = layout.progressPerSpace
        guard needsPositionCheck, phase == .ended, elapsed <= release.duration * release.timing.late,
              let offset, offset.isFinite, abs(offset) <= unit, offset * progress > 0, offset * remaining > 0,
              abs(offset) - abs(remaining) > unit / 2 else { return nil }
        let rate = abs(coastingSpeed / remaining)
        return copysign(min(ReleaseProfile.maximumSpeed, rate * abs(offset)), offset)
    }

    func shouldEndTracking(offset: Double?) -> Bool {
        guard finished, needsPositionCheck else { return false }
        guard let offset, offset.isFinite, layout.bounds.width > 0 else { return true }
        return abs(offset) > 3 * layout.progressPerSpace / layout.bounds.width
    }

    func handoff(at delivered: Double, releaseAge: TimeInterval = .infinity) -> SwipeHandoff {
        // Consecutive lifts can arrive in one batch before Dock has presented the first.
        let early = !finished && releaseAge < 4 / layout.refreshRate
        return SwipeHandoff(layout: layout, destination: destination,
                            state: early ? .coasting : .tracked(remaining: endpoint - delivered))
    }

    // A fast reversal can hit the center at speed. Let Dock settle the last
    // three points so it can still accept an immediate follow-up gesture.
    func nativeFinish(from previous: Double) -> Double? {
        guard needsPositionCheck, phase == .ended, handoffTime <= release.duration,
              layout.bounds.width > 0 else { return nil }
        let margin = 3 * layout.progressPerSpace / layout.bounds.width
        let remaining = endpoint - previous
        guard abs(remaining) >= margin, abs(progress - previous) >= margin / 2,
              abs(endpoint - progress) <= margin else { return nil }
        return endpoint - copysign(margin, remaining)
    }

    mutating func advance(to time: TimeInterval) -> Bool {
        guard time.isFinite, time > elapsed, !finished else { return false }
        let next = min(time, release.duration)
        let position = endpoint - span * (1 - release.position(at: next))
        velocity = (position - progress) / (next - elapsed)
        progress = position
        elapsed = next
        return true
    }
}
