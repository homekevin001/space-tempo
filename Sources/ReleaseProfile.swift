import Foundation

enum SwipePhase: Int64 {
    case began = 1
    case changed = 2
    case ended = 4
    case cancelled = 8

    func completes(progressTowardDestination: Double) -> Bool {
        self == .ended && progressTowardDestination.isFinite && progressTowardDestination > 0
    }
}

struct ReleaseProfile: Codable, Equatable {
    static let maximumSpeed = 60.0
    static let pointCount = 4
    static let standard = ReleaseProfile(points: [44.2, 31, 17.8, 4.6])
    static let standardReturn = ReleaseProfile()

    var points = Array(repeating: 50.0, count: pointCount)
    var strength = 1.0

    var isValid: Bool {
        points.count == Self.pointCount && points.allSatisfy { (0...Self.maximumSpeed).contains($0) }
            && (0...1.25).contains(strength)
    }

    func floor(at progress: Double) -> Double {
        let position = min(1, max(0, progress)) * Double(Self.pointCount - 1)
        let lower = min(Int(position), Self.pointCount - 2)
        let fraction = position - Double(lower)
        return points[lower] + (points[lower + 1] - points[lower]) * fraction
    }

    func velocity(phase: SwipePhase, progress: Double, original: Double) -> Double? {
        guard phase == .ended || phase == .cancelled,
              progress.isFinite, (0.05..<1).contains(abs(progress)),
              original.isFinite, abs(original) >= 0.08,
              (phase == .ended ? progress * original > 0 : progress * original < 0) else { return nil }

        let nativeSpeed = abs(original)
        let boost = max(0, floor(at: abs(progress)) - nativeSpeed)
        let magnitude = min(Self.maximumSpeed, nativeSpeed + boost * strength)
        let quantized = (magnitude * 65_536).rounded(.down) / 65_536
        guard quantized > abs(original) + 1 / 65_536 else { return nil }
        return original > 0 ? quantized : -quantized
    }
}

struct TempoSelection: Codable, Equatable {
    static let standard = 0.5

    var level = standard
    var custom = false
    var hasCustomProfile = false

    func velocity(progress: Double, original: Double, refreshRate: Double) -> Double? {
        let distance = abs(progress)
        let natural = abs(original)
        guard level > 0, (0.12..<1).contains(distance), (0.08..<ReleaseProfile.maximumSpeed).contains(natural),
              progress * original > 0, distance >= 0.33 || distance + 0.036 * natural >= 0.35
        else { return nil }

        let reference = min(ReleaseProfile.maximumSpeed,
                            ReleaseCalibration.velocity(matching: natural, progress: distance, refreshRate: refreshRate))
        let speed: Double
        if level <= Self.standard {
            let fraction = level / Self.standard
            speed = natural + (reference - natural) * fraction * (2 - fraction)
        } else {
            let fraction = (level - Self.standard) / (1 - Self.standard)
            let fastest = max(reference, 50)
            speed = reference + (fastest - reference) * fraction * fraction * fraction
        }
        // Leave tentative swipes alone if matching a lower refresh rate would reduce their momentum.
        guard abs(speed - natural) > 1 / 65_536, speed > natural || distance >= 0.34 else { return nil }
        return original > 0 ? speed : -speed
    }

    func profile(for phase: SwipePhase) -> ReleaseProfile {
        let returning = phase == .cancelled
        let center = returning ? ReleaseProfile.standardReturn : .standard
        let slower = level < Self.standard
        let distance = slower ? (Self.standard - level) / Self.standard : (level - Self.standard) / (1 - Self.standard)
        // Small adjustments near the midpoint need finer control over the Dock's settling time.
        let amount = returning ? distance : distance * distance * distance
        let end = slower ? 0 : (returning ? 55 : ReleaseProfile.maximumSpeed)
        let points = center.points.map { $0 + (end - $0) * amount }
        return ReleaseProfile(points: points)
    }
}

struct SwipeSettings: Codable, Equatable {
    var enabled = false
    var finish = ReleaseProfile.standard
    var cancel = ReleaseProfile.standardReturn
    var accelerateCancel = true
    var tempo: TempoSelection? = TempoSelection()
    var timingCurves: ReleaseTimingCurves?

    var tempoLevel: Double { tempo?.level ?? TempoSelection.standard }
    var usesCustomProfile: Bool { tempo?.custom ?? true }
    var usesLegacyProfile: Bool { usesCustomProfile && timingCurves == nil }
    var activeTimings: ReleaseTimingCurves {
        guard usesCustomProfile, var timingCurves else { return ReleaseTimingCurves() }
        if !accelerateCancel { timingCurves.returning = ReleaseTiming() }
        return timingCurves
    }
    var canAdjustWorkspace: Bool { !usesLegacyProfile }

    var validated: Self {
        var copy = self
        if !finish.isValid { copy.finish = .standard }
        if !cancel.isValid { copy.cancel = .standardReturn; copy.accelerateCancel = false }
        if let level = copy.tempo?.level, !(0...1).contains(level) {
            copy.tempo?.level = TempoSelection.standard
        }
        if let curves = timingCurves {
            copy.timingCurves = ReleaseTimingCurves(finish: curves.finish.validated, returning: curves.returning.validated)
        }
        if copy.tempo == nil, !copy.accelerateCancel {
            if copy.finish.strength == 0 || copy.finish.points.allSatisfy({ $0 <= 0.08 }) {
                copy.tempo = TempoSelection(level: 0, hasCustomProfile: true)
            } else if copy.finish == .standard || copy.finish == .standardReturn {
                copy.tempo = TempoSelection(hasCustomProfile: true)
            }
        }
        return copy
    }

    mutating func setTempo(_ level: Double) {
        guard (0...1).contains(level) else { return }
        var selection = tempo ?? TempoSelection(custom: true, hasCustomProfile: true)
        selection.level = level
        selection.custom = false
        tempo = selection
    }

    mutating func setCustomProfile(_ enabled: Bool) {
        var selection = tempo ?? TempoSelection(custom: true, hasCustomProfile: true)
        if enabled && !selection.hasCustomProfile {
            finish = selection.profile(for: .ended)
            cancel = selection.profile(for: .cancelled)
            selection.hasCustomProfile = true
        }
        if enabled && !selection.custom && timingCurves == nil { timingCurves = ReleaseTimingCurves() }
        selection.custom = enabled
        tempo = selection
    }

    func profile(for phase: SwipePhase) -> ReleaseProfile? {
        guard phase == .ended || (phase == .cancelled && accelerateCancel) else { return nil }
        if let tempo, !usesLegacyProfile { return tempo.profile(for: phase) }
        return phase == .ended ? finish : cancel
    }

    func releaseVelocity(phase: SwipePhase, progress: Double, original: Double, refreshRate: Double) -> Double? {
        if phase == .ended, let tempo, !usesLegacyProfile {
            return tempo.velocity(progress: progress, original: original, refreshRate: refreshRate)
        }
        return profile(for: phase)?.velocity(phase: phase, progress: progress, original: original)
    }
}
