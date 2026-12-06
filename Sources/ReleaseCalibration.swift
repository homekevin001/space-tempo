import Foundation

enum ReleaseCalibration {
    static let referenceRate = 60.0

    static func velocity(matching referenceSpeed: Double, progress: Double, refreshRate: Double) -> Double {
        // Fit the native Dock settling time to the fixed 60 Hz samples at several release positions.
        let rate = normalizedRate(refreshRate)
        if rate > referenceRate {
            let boost = max(0, 31.9 - 32 * progress - 0.44 * (referenceSpeed - 6))
            return referenceSpeed + boost * (rate - referenceRate) / (120 - referenceRate)
        }
        let scale = min(1, 0.54 + 0.60 * (max(0.34, progress) - 0.34) + 0.038 * max(0, referenceSpeed - 6))
        return referenceSpeed * (1 - (1 - scale) * (referenceRate - rate) / (referenceRate - 48))
    }

    static func previewDuration(speed: Double, refreshRate: Double) -> Double {
        // Displayed preview samples use a release at 45% of the swipe.
        let rate = normalizedRate(refreshRate)
        let reference = duration(speed, samples: [(0, 0.48), (6, 0.35), (12, 0.17), (18, 0.09), (60, 0.04)])
        if rate > referenceRate {
            let high = duration(speed, samples: [(0, 0.64), (6, 0.56), (18, 0.45), (23.3, 0.35), (26.4, 0.16), (30, 0.09), (60, 0.04)])
            return reference + (high - reference) * (rate - referenceRate) / (120 - referenceRate)
        }
        let low = duration(speed, samples: [(0, 0.44), (3.8, 0.33), (6, 0.26), (10.5, 0.16), (15, 0.10), (60, 0.04)])
        return reference + (low - reference) * (referenceRate - rate) / (referenceRate - 48)
    }

    private static func normalizedRate(_ rate: Double) -> Double {
        guard rate.isFinite, rate > 0, abs(rate - referenceRate) >= 0.25 else { return referenceRate }
        return min(120, max(48, rate))
    }

    private static func duration(_ speed: Double, samples: [(speed: Double, seconds: Double)]) -> Double {
        for (start, end) in zip(samples, samples.dropFirst()) where speed <= end.speed {
            let fraction = (speed - start.speed) / (end.speed - start.speed)
            return start.seconds + (end.seconds - start.seconds) * fraction
        }
        return samples.last?.seconds ?? 0.04
    }
}
