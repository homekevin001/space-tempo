import AppKit
import CoreGraphics
import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ detail: String) {
    guard condition() else {
        fputs("Verification failed: \(detail)\n", stderr)
        exit(1)
    }
}

@main
struct Verify {
    static func main() {
        if CommandLine.arguments.contains("--tap") {
            _ = NSApplication.shared
            let eventTap = SwipeTap()
            require(eventTap.start(), "the session could not attach a gesture event tap")
            let reader = DesktopLayoutReader()
            reader.refresh()
            let deadline = Date(timeIntervalSinceNow: 3)
            while reader.layouts.isEmpty && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            eventTap.stop()
            require(!reader.layouts.isEmpty, "desktop layout unavailable")
            print("Session event tap attached and removed; desktop layout read.")
            return
        }
        verifyProfiles()
        if CommandLine.arguments.contains("--profiles-only") {
            print("Release profiles, timing curves, and desktop routing passed.")
            return
        }
        verifyCapture()
    }

    private static func verifyProfiles() {
        let custom = ReleaseProfile(points: [0, 20, 40, 60], strength: 1)
        require(custom.floor(at: 0.5) == 30, "curve interpolation")
        require(custom.velocity(phase: .ended, progress: 0.5, original: 2) == 30, "forward strength")
        require(custom.velocity(phase: .ended, progress: -0.5, original: -2) == -30, "reverse strength")
        require(custom.velocity(phase: .cancelled, progress: -0.5, original: 2) == 30, "return strength")
        require(custom.velocity(phase: .cancelled, progress: 0.5, original: -2) == -30, "mirrored return strength")
        let strongest = ReleaseProfile(points: [60, 60, 60, 60], strength: 1.25)
        require(strongest.velocity(phase: .ended, progress: 0.5, original: 59) == 60, "velocity cap")
        let reduced = ReleaseProfile(strength: 0.5)
        require(reduced.velocity(phase: .ended, progress: 0.5, original: 6) == 28, "strength scales the additional speed")
        require(ReleaseProfile(strength: 0).velocity(phase: .ended, progress: 0.5, original: 6) == nil, "zero strength passes through")
        require(custom.velocity(phase: .ended, progress: 0.5, original: 65) == nil, "a faster native release passes through")
        require(custom.velocity(phase: .ended, progress: 0.02, original: 2) == nil, "ambiguous progress passes through")
        require(custom.velocity(phase: .ended, progress: 0.5, original: -2) == nil, "reversing release passes through")
        require(custom.velocity(phase: .ended, progress: .infinity, original: 2) == nil, "nonfinite progress passes through")
        require(SwipeSettings().profile(for: .cancelled) == .standardReturn, "cancel acceleration defaults to on")
        verifyTempo()
        verifyReleasePace()
        verifyWorkspaceMotion()
        verifySwipeReleaseDecision()
        verifyNativeGestures()
        verifyCustomTiming()
        verifyDisplayRouting()
        let middle = DesktopLayout(bounds: .zero, index: 1, spaceIDs: [2, 3, 4], refreshRate: 60)
        require(middle.neighbor(for: 0.5) == 4 && middle.neighbor(for: -0.5) == 2, "middle desktop neighbors")
        let edge = DesktopLayout(bounds: .zero, index: 0, spaceIDs: [2, 3, 4], refreshRate: 60)
        require(edge.neighbor(for: -0.5) == nil && edge.neighbor(for: 0.5) == 3, "desktop boundary")
        let rightEdge = DesktopLayout(bounds: .zero, index: 2, spaceIDs: [2, 3, 4], refreshRate: 120)
        require(edge.isPastEdge(-0.5) && !edge.isPastEdge(0.5), "outward and inward motion at the left edge")
        require(rightEdge.isPastEdge(0.5) && !rightEdge.isPastEdge(-0.5), "outward and inward motion at the right edge")
        require(!rightEdge.isPastEdge(0) && !rightEdge.isPastEdge(.infinity) &&
                !middle.isPastEdge(0.5), "only real outward movement at an edge is constrained")
    }

    private static func verifySwipeReleaseDecision() {
        require(SwipePhase.ended.completes(progressTowardDestination: 0.109),
                "macOS can complete a brief swipe with little travel")
        require(!SwipePhase.cancelled.completes(progressTowardDestination: 0.173),
                "a short held swipe follows the native cancellation")
        require(!SwipePhase.cancelled.completes(progressTowardDestination: 0.70),
                "a native cancellation returns even after a longer drag")
        require(!SwipePhase.ended.completes(progressTowardDestination: -0.117) &&
                !SwipePhase.ended.completes(progressTowardDestination: 0) &&
                !SwipePhase.ended.completes(progressTowardDestination: .infinity),
                "a completed gesture must lead to the staged desktop")
    }

    private static func verifyDisplayRouting() {
        let mirrorSource: (CGDirectDisplayID) -> CGDirectDisplayID = { $0 == 2 ? 1 : kCGNullDirectDisplay }
        require(SpaceInventory.workspaceDisplay(in: [2, 1], mirrorSource: mirrorSource) == 1,
                "the built-in display and its mirror share the source workspace")
        require(SpaceInventory.workspaceDisplay(in: [2], mirrorSource: mirrorSource) == 1,
                "a hit on only the mirror still selects its source workspace")
        require(SpaceInventory.workspaceDisplay(in: [5], mirrorSource: mirrorSource) == 5,
                "an extended display keeps its own workspace")
        require(SpaceInventory.workspaceDisplay(in: [1, 2, 5], mirrorSource: mirrorSource) == nil,
                "overlap between distinct workspaces remains ambiguous")
    }

    private static func verifyCustomTiming() {
        for level in [0.0, 0.39, 0.5, 0.85, 1.0] {
            var settings = SwipeSettings()
            settings.setTempo(level)
            let preset = settings
            settings.setCustomProfile(true)
            require(!settings.usesLegacyProfile && settings.activeTimings == ReleaseTimingCurves(),
                    "a new curve starts at the active preset")
            for rate in [48.0, 60, 120] {
                let base = WorkspacePacing(settings: preset, refreshRate: rate)
                let custom = WorkspacePacing(settings: settings, refreshRate: rate)
                require(base?.durationScale == custom?.durationScale && base?.timings == custom?.timings,
                        "turning on customization preserves stock timing")
            }
        }

        var settings = SwipeSettings()
        settings.setCustomProfile(true)
        settings.timingCurves?.returning.durationMultiplier = 0.65
        require(WorkspacePacing(settings: settings, refreshRate: 60) != nil &&
                WorkspacePacing(settings: settings, refreshRate: 60, keyboard: true) == nil,
                "editing return timing leaves the fixed 60 Hz keyboard shortcut native")
        settings.timingCurves?.finish.durationMultiplier = 0.80
        let pacing = WorkspacePacing(settings: settings, refreshRate: 60)
        require(pacing?.timings.finish.durationMultiplier == 0.80, "custom completion also applies at fixed 60 Hz")
        settings.setTempo(0.85)
        require(settings.activeTimings == ReleaseTimingCurves(), "choosing a preset uses its stock curve")
        settings.setCustomProfile(true)
        require(settings.activeTimings.finish.durationMultiplier == 0.80, "manual edits remain available")

        for early in [ReleaseTiming.earlyRange.lowerBound, ReleaseTiming.earlyRange.upperBound] {
            for late in [ReleaseTiming.lateRange.lowerBound, ReleaseTiming.lateRange.upperBound] {
                let timing = ReleaseTiming(early: early, late: late, durationMultiplier: 1)
                var previous = 0.0
                for tick in 0...200 {
                    let current = timing.referenceFraction(at: Double(tick) / 200)
                    require(current >= previous && (0...1).contains(current), "custom timing remains monotone")
                    previous = current
                }
                require(previous == 1, "custom timing settles exactly")
                require(timing.referenceFraction(at: early) == ReleaseTiming.earlyReference &&
                        timing.referenceFraction(at: late) == ReleaseTiming.lateReference,
                        "the chart handles move the requested points in time")
            }
        }
    }

    private static func verifyWorkspaceMotion() {
        var settings = SwipeSettings()
        let reference = WorkspacePacing(settings: settings, refreshRate: 120)
        require(reference?.durationScale == 1, "the midpoint follows the reference clock")
        require(WorkspacePacing(settings: settings, refreshRate: 60) == nil, "fixed 60 Hz keeps native motion at the midpoint")
        settings.setTempo(0)
        require(WorkspacePacing(settings: settings, refreshRate: 120) == nil, "the slow preset keeps native ProMotion timing")
        require(WorkspacePacing(settings: settings, refreshRate: 60)?.proMotionBlend == 1,
                "the slow preset also selects ProMotion timing on a fixed display")
        settings.setTempo(0.25)
        require(WorkspacePacing(settings: settings, refreshRate: 60)?.proMotionBlend == 0.5 &&
                WorkspacePacing(settings: settings, refreshRate: 120)?.proMotionBlend == 0.5,
                "the lower half of the slider blends both references continuously")
        settings.setTempo(1)
        for rate in [48.0, 60, 120] {
            let fast = WorkspacePacing(settings: settings, refreshRate: rate)
            require(abs((fast?.durationScale ?? 1) - 0.44) < 1e-9,
                    "faster pacing uses the same clock scale across displays")
            require(fast?.scale(forReturning: true, accelerateReturn: false) == 1,
                    "disabling faster return keeps the reference clock for cancellation")
        }
        let first = WorkspaceMotion.dragPosition(0.01)
        require(first > 0 && first == WorkspaceMotion.dragPosition(-0.01),
                "the first small drag moves the desktop equally in either direction")
        let held = WorkspaceMotion.dragPosition(0.45)
        let finish = WorkspaceMotion(from: held, speed: 5.64, returning: false)
        let cancel = WorkspaceMotion(from: held, speed: 1.88, returning: true)
        let slow = WorkspaceMotion(from: held, speed: 5.64, returning: false, proMotionBlend: 1)
        require(slow.duration > finish.duration && slow.position(at: slow.duration) == 1,
                "the ProMotion reference has its measured tail and a stable endpoint")
        require(finish.position(at: 1 / 120) > held && cancel.position(at: 1 / 120) < held,
                "both release directions move on the first display tick")
        require(finish.position(at: finish.duration) == 1 && cancel.position(at: cancel.duration) == 0,
                "both release directions settle on their desktop")
    }

    private static func verifyNativeGestures() {
        for count in [2, 3, 7, 11] {
            for rate in [60.0, 120.0] {
                for direction in [-1, 1] {
                    let layout = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 1800, height: 1100),
                                               index: direction > 0 ? 0 : count - 1, spaceIDs: (1...count).map { UInt64($0) },
                                               refreshRate: rate, displayID: 1)
                    let unit = layout.progressPerSpace
                    let sign = Double(direction)
                    var settings = SwipeSettings()
                    settings.setTempo(rate == 60 ? 0.85 : 0.5)
                    let pacing = WorkspacePacing(settings: settings, refreshRate: rate)!
                    var motion = SwipeMotion(layout: layout)
                    require(motion.next(-direction) == nil, "desktop edges remain in range")
                    motion.drag(0.016 * sign)
                    require(abs(motion.progress - 0.016 * sign) < 1e-8, "first finger position")
                    motion.drag(0.03 * sign)
                    motion.drag(0.31 * sign)
                    let dest = motion.next(direction)!
                    motion.settle(at: dest, speed: 5.2 * sign, pacing: pacing, returning: false,
                                  accelerateReturn: true, now: 1)
                    motion.advance(to: 1 + pacing.interval)
                    let previous = motion.progress
                    require(previous * sign > 0.31, "the first release frame advances")
                    require(!motion.advance(to: 1.0001) && motion.progress == previous, "old display ticks are ignored")
                    motion.takeOver()
                    motion.drag(-0.02 * sign)
                    require(abs(motion.progress - (previous - 0.02 * sign)) < 1e-8, "reverse from in-flight position")
                    require(motion.next(-direction) == 0, "opposite swipe returns to the start")
                    motion.drag(-0.045 * sign)
                    motion.settle(at: 0, speed: -3 * sign, pacing: pacing, returning: false,
                                  accelerateReturn: true, now: 2)
                    motion.advance(to: 4)
                    require(!motion.isReleasing && motion.progress == 0, "single release reverses")
                    motion.takeOver()
                    motion.drag(sign * 0.109)
                    motion.settle(at: direction, speed: 3.36 * sign, pacing: pacing, returning: false,
                                  accelerateReturn: true, now: 4)
                    motion.advance(to: 4.07)
                    if count > 2 {
                        motion.takeOver()
                        motion.drag(sign * 0.10)
                        motion.settle(at: motion.next(direction)!, speed: 5 * sign, pacing: pacing, returning: false,
                                      accelerateReturn: true, now: 4.2)
                    }
                    motion.advance(to: 7)
                    let expected = sign * (count > 2 ? 2 : 1) * unit
                    require(!motion.isReleasing && abs(motion.progress - expected) < 1e-8,
                            "repeated swipes target the correct desktop")
                }
            }
        }
        let middle = DesktopLayout(bounds: .zero, index: 3, spaceIDs: [1,2,3,4,5,6,7,8], refreshRate: 120)
        for level in [0.15, 0.5, 1.0] {
            var settings = SwipeSettings()
            settings.setTempo(level)
            let pacing = WorkspacePacing(settings: settings, refreshRate: 120)!
            for sign in [-1, 1] {
                var motion = SwipeMotion(layout: middle)
                for step in 1...2 {
                    motion.drag(0.22 * Double(sign))
                    motion.settle(at: step * sign, speed: 3.6 * Double(sign), pacing: pacing, returning: false,
                                  accelerateReturn: true, now: Double(step))
                    motion.advance(to: Double(step) + 0.045)
                    motion.takeOver()
                }
                let anchor = motion.progress
                for delta in [0.02, 0.10, 0.20] {
                    motion.drag(-delta * Double(sign))
                    require(abs(motion.progress - (anchor - delta * Double(sign))) < 1e-8,
                            "the first reverse movement after successive swipes follows the finger")
                }
                require(motion.next(-sign) == sign, "a reverse swipe retreats one destination")
            }
        }
        for phase in [SwipePhase.began, .changed, .ended, .cancelled] {
            for natural in [true, false] {
                guard let frame = DockFrame(phase: phase, progress: -0.123, delta: -0.05, velocity: -3, at: .zero, natural: natural)
                else { require(false, "native frame generation"); return }
                require(frame.event.type.rawValue == 30 && frame.companion.type.rawValue == 29, "gesture event types")
                require(frame.event.getIntegerValueField(CGEventField(rawValue: 132)!) == phase.rawValue, "gesture phase")
            }
        }
        require(DockFrame(phase: .changed, progress: .infinity, delta: 0, at: .zero, natural: true) == nil,
                "invalid input is never posted")
    }

    private static func verifyReleasePace() {
        let middle = TempoSelection()
        require(middle.velocity(progress: 0.45, original: 6, refreshRate: 60) == nil,
                "the 60 Hz midpoint keeps the original event")
        require(middle.velocity(progress: 0.45, original: 6, refreshRate: 59.94) == nil,
                "59.94 Hz is equivalent to 60 Hz")
        let high = middle.velocity(progress: 0.45, original: 6, refreshRate: 120) ?? 0
        require((23...24).contains(high), "120 Hz uses the measured midpoint calibration")
        let low = middle.velocity(progress: 0.45, original: 6, refreshRate: 48) ?? 0
        require((3...4).contains(low), "48 Hz uses the measured midpoint calibration")
        let standardDuration = ReleaseCalibration.previewDuration(speed: 6, refreshRate: 60)
        require(abs(ReleaseCalibration.previewDuration(speed: high, refreshRate: 120) - standardDuration) < 0.02,
                "preview uses the release calibration")

        for rate in [0.0, 48, 60, 75, 120, 144] {
            for progress in [0.34, 0.45, 0.62] {
                let origin = TempoSelection(level: 0)
                require(origin.velocity(progress: progress, original: 6, refreshRate: rate) == nil,
                        "system pace preserves the event at \(rate) Hz")
                var previous = middle.velocity(progress: progress, original: 6, refreshRate: rate) ?? 6
                for percent in 51...100 {
                    let preset = TempoSelection(level: Double(percent) / 100)
                    let forward = preset.velocity(progress: progress, original: 6, refreshRate: rate) ?? 6
                    let reverse = preset.velocity(progress: -progress, original: -6, refreshRate: rate) ?? -6
                    require(forward == -reverse && forward >= previous && forward <= 60,
                            "faster settings increase native velocity in both directions at \(rate) Hz")
                    previous = forward
                }
                require(previous == 50, "maximum pace uses the established native velocity")
            }
        }
        require(middle.velocity(progress: 0.15, original: 0.4, refreshRate: 120) == nil, "tentative swipes pass through")
        require(middle.velocity(progress: -0.45, original: 6, refreshRate: 120) == nil, "reversing releases pass through")
        require(middle.velocity(progress: 0.32, original: 6, refreshRate: 48) == nil, "uncertain swipes are never weakened")
    }

    private static func verifyTempo() {
        var settings = SwipeSettings()
        require(settings.profile(for: .ended) == .standard, "the midpoint uses the calibrated release profile")
        require(abs(ReleaseProfile.standard.floor(at: 0.34) - 30.736) < 0.0001, "early-release calibration")
        require(abs(ReleaseProfile.standard.floor(at: 0.45) - 26.38) < 0.0001, "typical-release calibration")
        require(abs(ReleaseProfile.standard.floor(at: 0.62) - 19.648) < 0.0001, "late-release calibration")
        settings.setTempo(0.39)
        let adjusted = settings.profile(for: .ended)?.velocity(phase: .ended, progress: 0.55, original: 6) ?? 0
        let standard = ReleaseProfile.standard.floor(at: 0.55)
        require(adjusted < standard && standard - adjusted < 0.3, "fine adjustment near the midpoint")
        settings.accelerateCancel = true
        settings.setTempo(TempoSelection.standard)
        require(settings.profile(for: .cancelled) == .standardReturn, "the return profile has its own midpoint")

        for phase: SwipePhase in [.ended, .cancelled] {
            for progress in [0.06, 0.35, 0.65, 0.99] {
                let original = phase == .ended ? 6.0 : -6.0
                var previous = abs(original)
                for percent in 0...100 {
                    settings.setTempo(Double(percent) / 100)
                    let profile = settings.profile(for: phase)!
                    let velocity = abs(profile.velocity(phase: phase, progress: progress, original: original) ?? original)
                    require(profile.isValid && velocity >= previous && velocity <= 60, "pace is monotonic and bounded")
                    previous = velocity
                }
            }
        }
        settings.setTempo(0)
        require(settings.profile(for: .ended)?.velocity(phase: .ended, progress: 0.35, original: 6) == nil, "system pace leaves the swipe unchanged")
        settings.setTempo(0.83)
        let startingCurve = settings.profile(for: .ended)
        settings.setCustomProfile(true)
        require(settings.finish == startingCurve, "first manual use starts with the active preset")
        settings.finish.points[0] = 23
        settings.setTempo(0.4)
        settings.setCustomProfile(true)
        require(settings.finish.points[0] == 23, "switching modes retains a custom curve")

        let legacy = Data(#"{"enabled":true,"finish":{"points":[0,0,0,0],"strength":1.25},"cancel":{"points":[50,50,50,50],"strength":1},"accelerateCancel":false}"#.utf8)
        guard var legacySettings = try? JSONDecoder().decode(SwipeSettings.self, from: legacy).validated else {
            require(false, "existing preferences decode without a tempo field")
            return
        }
        require(legacySettings.enabled && !legacySettings.usesCustomProfile && legacySettings.tempoLevel == 0,
                "an older inactive curve retains native speed")
        legacySettings.setTempo(TempoSelection.standard)
        require(legacySettings.profile(for: .ended) == .standard, "the slider replaces an ineffective legacy curve")
        legacySettings.setCustomProfile(true)
        require(legacySettings.usesLegacyProfile && legacySettings.profile(for: .ended)?.points == [0, 0, 0, 0],
                "turning customization back on restores the active legacy curve")
    }

    private static func verifyCapture() {
        var beginnings = 0
        var ended = 0
        var canceled = 0
        var calibrated = 0
        var timings = [Double]()
        var standardSettings = SwipeSettings()
        standardSettings.enabled = true
        var dataset = [UInt64: UInt64]()
        while let line = readLine() {
            guard let raw = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let sample = raw["serialized_base64"] as? String, let data = Data(base64Encoded: sample),
                  let gesture = (raw["gesture_id"] as? NSNumber)?.uint64Value,
                  let event = CGEvent(withDataAllocator: nil, data: data as CFData) else { continue }
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceUserData, value: 981)
            guard let swipe = DockSwipe(event), let payload = swipe.payload() else {
                require(false, "event structure for sample \(gesture)")
                return
            }
            if swipe.phase == .began {
                beginnings += 1
                dataset[gesture] = payload.sender
                continue
            }
            require(payload.sender == dataset[gesture], "sender continuity for sample \(gesture)")
            let profile: ReleaseProfile = swipe.phase == .cancelled ? .standardReturn : .standard
            guard let expected = profile.velocity(phase: swipe.phase, progress: swipe.progress, original: swipe.velocity),
                  let modified = swipe.replacingVelocity(with: expected, payload: payload),
                  let updated = DockSwipe(modified), let updatedPayload = updated.payload(),
                  let dataAfter = modified.data as Data? else {
                require(false, "rebuilt sample \(gesture)")
                return
            }
            require(updated.phase == swipe.phase, "phase preserved for sample \(gesture)")
            require(updated.progress == swipe.progress, "progress preserved for sample \(gesture)")
            require(updatedPayload.sender == payload.sender, "device preserved for sample \(gesture)")
            require(updated.velocity == expected && updated.velocity.sign == swipe.velocity.sign, "velocity for sample \(gesture)")
            require(dataAfter.count == data.count, "event size for sample \(gesture)")
            require(modified.timestamp == event.timestamp && modified.location == event.location, "position and time for sample \(gesture)")
            require(modified.getIntegerValueField(.eventSourceUserData) == 981, "identity for sample \(gesture)")

            let allowed = velocityBytes(in: [UInt8](data))
            let differences = zip(data, dataAfter).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
            require(!differences.isEmpty && Set(differences).isSubset(of: allowed), "changed bytes confined to velocity in sample \(gesture)")

            if swipe.phase == .ended {
                ended += 1
                let position = swipe.progress
                let speed = swipe.velocity
                require(standardSettings.releaseVelocity(phase: .ended, progress: position, original: speed, refreshRate: 60) == nil,
                        "the archived 60 Hz event remains untouched")
                if let target = standardSettings.releaseVelocity(phase: .ended, progress: position, original: speed,
                                                                     refreshRate: 120) {
                    guard let event = swipe.replacingVelocity(with: target, payload: payload),
                          let adjusted = DockSwipe(event), let output = event.data as Data? else {
                        require(false, "calibrated release \(gesture) retains native event structure")
                        return
                    }
                    require(adjusted.phase == .ended && adjusted.progress == position, "one native release preserves phase and progress")
                    let changed = zip(data, output).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
                    require(!changed.isEmpty && Set(changed).isSubset(of: allowed), "calibration touches only velocity")
                    calibrated += 1
                }
            }
            if swipe.phase == .cancelled { canceled += 1 }
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 123)
            require(DockSwipe(event) == nil, "synthetic events pass through")
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            require(SwipePayload(data.dropLast()) == nil, "malformed event passes through")

            for _ in 0..<50 {
                let start = DispatchTime.now().uptimeNanoseconds
                require(swipe.payload().flatMap { swipe.replacingVelocity(with: expected, payload: $0) } != nil,
                        "repeatable replacement")
                timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            }
        }
        require(beginnings == 11 && ended == 9 && canceled == 2, "all physical samples from the handoff were verified")
        require(calibrated > 0, "archived physical samples exercise the calibrated release")
        let ordered = timings.sorted()
        let ninetyFifth = ordered[Int(Double(ordered.count - 1) * 0.95)]
        print("Archived samples: \(beginnings) began, \(ended) completed, \(canceled) canceled. "
              + "Native midpoint calibration validated for \(calibrated) completed swipes. "
              + "Terminal decode and replacement p95 \(String(format: "%.3f", ninetyFifth)) ms.")
    }

    private static func velocityBytes(in bytes: [UInt8]) -> Set<Int> {
        var result = Set<Int>()
        var cursor = 4
        while cursor + 4 <= bytes.count {
            let count = Int(bytes[cursor]) * 256 + Int(bytes[cursor + 1])
            let name = Int(bytes[cursor + 2]) * 256 + Int(bytes[cursor + 3])
            let size = name >> 14 == 0 ? (count == 1 ? 8 : count) : count * 4
            cursor += 4
            let id = name & 0x3FFF
            if id == 129 || id == 130 { result.formUnion(cursor..<(cursor + size)) }
            if id == 4205 {
                let attributes = littleEndian(bytes, cursor + 20)
                let eventCount = littleEndian(bytes, cursor + 24)
                var event = cursor + 28 + attributes
                for _ in 0..<eventCount {
                    if littleEndian(bytes, event + 4) == 9 { result.formUnion((event + 16)..<(event + 24)) }
                    event += littleEndian(bytes, event)
                }
            }
            cursor += size
        }
        return result
    }

    private static func littleEndian(_ bytes: [UInt8], _ index: Int) -> Int {
        (0..<4).reduce(0) { $0 | (Int(bytes[index + $1]) << ($1 * 8)) }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
