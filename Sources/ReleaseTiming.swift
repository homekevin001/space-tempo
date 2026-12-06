import Foundation

struct ReleaseTiming: Codable, Equatable {
    static let earlyReference = 0.32
    static let lateReference = 0.70
    static let earlyRange = 0.10...0.50
    static let lateRange = 0.53...0.95
    static let durationRange = 0.45...1.85

    var early = Self.earlyReference
    var late = Self.lateReference
    var durationMultiplier = 1.0

    var validated: Self {
        Self(early: Self.clamp(early, to: Self.earlyRange, fallback: Self.earlyReference),
             late: Self.clamp(late, to: Self.lateRange, fallback: Self.lateReference),
             durationMultiplier: Self.clamp(durationMultiplier, to: Self.durationRange, fallback: 1))
    }

    func referenceFraction(at elapsed: Double) -> Double {
        let x = min(1, max(0, elapsed))
        if early == Self.earlyReference && late == Self.lateReference { return x }
        let initial = Self.earlyReference / early
        let middle = (Self.lateReference - Self.earlyReference) / (late - early)
        let final = (1 - Self.lateReference) / (1 - late)
        // Positive harmonic slopes keep the interpolation monotone and the velocity continuous.
        let atEarly = 2 * initial * middle / (initial + middle)
        let atLate = 2 * middle * final / (middle + final)
        let interval: (start: Double, end: Double, from: Double, to: Double, incoming: Double, outgoing: Double)
        if x < early {
            interval = (0, early, 0, Self.earlyReference, initial, atEarly)
        } else if x < late {
            interval = (early, late, Self.earlyReference, Self.lateReference, atEarly, atLate)
        } else {
            interval = (late, 1, Self.lateReference, 1, atLate, final)
        }
        let span = interval.end - interval.start
        let t = (x - interval.start) / span
        let t2 = t * t
        let t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * interval.from
            + (t3 - 2 * t2 + t) * span * interval.incoming
            + (-2 * t3 + 3 * t2) * interval.to
            + (t3 - t2) * span * interval.outgoing
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}

struct ReleaseTimingCurves: Codable, Equatable {
    var finish = ReleaseTiming()
    var returning = ReleaseTiming()

    func timing(forReturning isReturning: Bool) -> ReleaseTiming { isReturning ? returning : finish }
}
