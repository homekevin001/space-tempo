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
        verifyGestureHandoff()
        verifyWorkspaceMotion()
        verifySwipeReleaseDecision()
        verifyNativeGestures()
        verifyRapidReversals()
        verifyReboundAndFrameDelivery()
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
            for direction in [-1, 1] {
                let sign = Double(direction)
                let layout = DesktopLayout(bounds: .zero, index: direction > 0 ? 0 : count - 1,
                                           spaceIDs: (1...count).map { UInt64($0) }, refreshRate: 120, displayID: 1)
                let unit = layout.progressPerSpace
                let settings = SwipeSettings()
                func swipe(_ direction: Int, _ progress: Double, after prior: SwipeMotion? = nil,
                           phase: SwipePhase = .ended) -> SwipeMotion? {
                    SwipeMotion(layout: layout, progress: Double(direction) * progress, velocity: Double(direction) * 6,
                                phase: phase, direction: direction, settings: settings,
                                interrupted: prior.map { $0.handoff(at: $0.progress) })
                }
                require(swipe(-direction, 0.3) == nil, "the outer edge stays native")
                require(swipe(direction, .nan) == nil && swipe(direction, unit) == nil, "invalid releases pass through")
                var first = swipe(direction, 0.31)!
                require(first.progress == 0.31 * sign, "keep the finger's final position")
                _ = first.advance(to: 1 / 120)
                let previous = first.progress
                require(previous * sign > 0.31, "first display tick moves toward the target")
                require(!first.advance(to: 0.001) && first.progress == previous, "old display ticks are ignored")
                _ = first.advance(to: 0.12)
                let atLift = first.progress
                var reverse = swipe(-direction, 0.21, after: first)!
                _ = reverse.advance(to: 2)
                require(reverse.finished && abs(atLift + reverse.progress) < 1e-9, "reverse from an unfinished switch")
                var cancel = swipe(direction, 0.15, phase: .cancelled)!
                _ = cancel.advance(to: 2)
                require(cancel.finished && cancel.progress == 0, "a native cancellation returns to the start")
                if count == 2 {
                    require(swipe(direction, 0.22, after: first) == nil, "a second outward swipe keeps edge bounce")
                } else {
                    var second = swipe(direction, 0.22, after: first)!
                    require(second.progress == 0.22 * sign, "new gesture has its own origin")
                    _ = second.advance(to: 2)
                    require(second.finished && abs(atLift + second.progress - sign * 2 * unit) < 1e-9,
                            "two quick swipes finish exactly two desktops away")
                    var back = swipe(direction, 0.22, after: first, phase: .cancelled)!
                    _ = back.advance(to: 2)
                    require(abs(atLift + back.progress - sign * unit) < 1e-9, "cancelling the second gesture keeps the first")
                }
                let other = DesktopLayout(bounds: .zero, index: layout.index, spaceIDs: layout.spaceIDs,
                                          refreshRate: 120, displayID: 2)
                let separate = SwipeMotion(layout: other, progress: sign * 0.22, velocity: sign * 5,
                                           phase: .ended, direction: direction, settings: settings,
                                           interrupted: first.handoff(at: first.progress))
                require(separate?.endpoint == sign * unit, "successive displays have separate coordinates")
            }
        }
        for phase in [SwipePhase.began, .changed, .ended, .cancelled] {
            for natural in [true, false] {
                guard let frame = DockFrame(phase: phase, progress: -0.123, delta: -0.05, velocity: -3, at: .zero,
                                            natural: natural, sender: 0x100000123)
                else { require(false, "native frame generation"); return }
                if #available(macOS 27.0, *), let data = frame.event.data {
                    require(SwipePayload(data as Data)?.sender == 0x100000123, "continuations keep the full device identifier")
                }
                require(frame.event.type.rawValue == 30 && frame.companion.type.rawValue == 29, "gesture event types")
                require(frame.event.getIntegerValueField(CGEventField(rawValue: 132)!) == phase.rawValue, "gesture phase")
                require(frame.event.getIntegerValueField(.eventSourceUserData) == DockSwipe.forwardedEvent,
                        "forwarded frames are marked")
            }
        }
        require(DockFrame(phase: .changed, progress: .infinity, delta: 0, at: .zero, natural: true) == nil,
                "invalid input is never posted")
    }

    private static func verifyReboundAndFrameDelivery() {
        let display = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 1800, height: 1120),
                                    index: 2, spaceIDs: [1, 2, 3, 4, 5], refreshRate: 120, displayID: 1)
        for direction in [-1, 1] {
            let sign = Double(direction)
            let edge = display.index + 2 * direction
            let interrupted = SwipeHandoff(layout: display, destination: edge, state: .tracked(remaining: sign * 0.09))
            guard let bounce = SwipeHandoff.rebound(in: display, after: interrupted, progress: sign * 0.3) else {
                require(false, "an outward drag can reach the edge ahead of the focus change")
                return
            }
            require(bounce.destination == edge && bounce.remaining == 0 && bounce.state == .coasting,
                    "native rubber band has no extra desktop of travel")
            require(SwipeHandoff.rebound(in: display, after: bounce, progress: -sign * 0.15) == nil,
                    "an inward drag ends the rebound")
            require(SwipeHandoff.rebound(in: display, after: bounce, progress: sign * 0.2)?.destination == edge,
                    "successive outward drags stay at the same edge")
            var other = display
            other.displayID = 2
            require(SwipeHandoff.rebound(in: other, after: bounce, progress: sign * 0.3) == nil,
                    "edge motion belongs to one display")
            var inwardSpeed = 4.0
            for level in [0.5, 1.0] {
                var settings = SwipeSettings()
                settings.setTempo(level)
                let inward = SwipeMotion(layout: display, progress: -sign * 0.18, velocity: -sign * 4,
                                         phase: .ended, direction: -direction, settings: settings, interrupted: bounce)!
                let fresh = SwipeMotion(layout: display, progress: -sign * 0.18, velocity: -sign * 4,
                                        phase: .ended, direction: -direction, settings: settings)!
                require(inward.shouldCoast(liftDelay: 0, gestureDuration: 0.06) &&
                        inward.destination == edge - direction && inward.release.duration == fresh.release.duration,
                        "use the live rebound position on the first inward drag")
                require(-sign * inward.coastingSpeed > inwardSpeed, "the inward lift follows the selected speed")
                inwardSpeed = -sign * inward.coastingSpeed
                var run = fresh
                for rate in [60.0, 120.0] {
                    var paced = fresh
                    var reference = fresh
                    for tick in 1...90 where !paced.finished {
                        let time = Double(tick) / rate
                        require(paced.advanceFrame(to: time) && reference.advance(to: time),
                                "each on-time frame advances")
                        require(abs(paced.progress - reference.progress) < 1e-9,
                                "on-time frames follow the unmodified release curve")
                    }
                    require(paced.finished && paced.progress == paced.endpoint, "regular frames reach the endpoint")
                }
                for tick in 1...6 { _ = run.advanceFrame(to: Double(tick) / 120) }
                require(!run.needsTick(at: 0.058) && run.needsTick(at: 0.07), "only advance a missed tick")
                let end = run.release.duration
                require(!run.frameTimedOut(after: 0.045),
                        "a delayed acknowledgement cannot cut the release short")
                require(!run.frameTimedOut(after: 0.058),
                        "the last frame still has time to arrive")
                require(run.frameTimedOut(after: end + 0.05),
                        "a missing frame cannot keep the gesture open indefinitely")
                var resumed = fresh
                _ = resumed.advance(to: 0.05 + 2 / 60)
                _ = run.advanceFrame(to: 0.425)
                require(abs(run.progress - resumed.progress) < 1e-9, "a 375 ms stall cannot skip the release")
                require(!run.advanceFrame(to: 0.424) && !run.needsTick(at: 0.43), "a delayed frame is never replayed")
                _ = resumed.advance(to: 0.05 + 2 / 60 + 2 / 120)
                _ = run.advanceFrame(to: 0.425 + 1 / 120)
                require(abs(run.progress - resumed.progress) < 1e-9, "recovery can add only one extra tick")
                let speed = run.coastingSpeed
                require(speed * sign < 0 && abs(speed) <= ReleaseProfile.maximumSpeed,
                        "a delayed frame hands off toward the selected desktop")
                for t in stride(from: 0.46, through: 1.5, by: 0.02) where run.needsTick(at: t) {
                    require(run.advanceFrame(to: t), "advance the release during a missed display tick")
                }
                require(!run.needsTick(at: 2) && run.progress == run.endpoint,
                        "a release still finishes when the display link stops")
            }
        }
    }

    private static func verifyRapidReversals() {
        let layout = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 1800, height: 1100), index: 4,
                                   spaceIDs: (1...9).map(UInt64.init), refreshRate: 120, displayID: 1)
        let unit = layout.progressPerSpace
        for i in [0, 4, 8] {
            let distance = layout.remainingDistance(to: i) { (Double(i) - Double($0 - 1) - 0.35) * 1864 }
            require(abs((distance ?? 0) - 0.35 * unit) < 1e-8, "measure the remaining pitch at either edge")
        }
        require(layout.remainingDistance(to: 4) { _ in .nan } == nil, "unavailable position")
        require(layout.remainingDistance(to: 4) { _ in 0 } == nil, "no active translation")
        for sign in [-1, 1] {
            let axis = Double(sign)
            var priorLift: SwipeHandoff?
            var offset = 0.0
            for (distance, speed, gap) in [(0.477, 8.03, 0.215), (0.304, 5.45, 0.212), (0.198, 5.70, 1.246)] {
                var swipe = SwipeMotion(layout: layout, progress: distance * axis, velocity: speed * axis,
                                        phase: .ended, direction: sign, settings: SwipeSettings(), interrupted: priorLift)!
                require(!swipe.followsNativeMotion, "a delivered swipe retains the selected curve")
                require(!swipe.shouldCoast(liftDelay: 0.051, gestureDuration: 0.042) &&
                        !swipe.shouldCoast(liftDelay: 0.13, gestureDuration: 0.32) &&
                        swipe.shouldCoast(liftDelay: 0.13, gestureDuration: 0.07),
                        "only a backlogged flick needs a native launch")
                if gap < 1 {
                    require(swipe.handoffTime > gap, "rapid gestures remain interruptible while moving")
                } else {
                    let native = WorkspaceMotion.nativeDuration(from: 0, speed: 0,
                                                                interval: 1 / layout.refreshRate, width: layout.bounds.width)
                    require(swipe.handoffTime == native && native < gap && native > swipe.release.duration,
                            "a completed sequence hands off on the native clock")
                }
                _ = swipe.advance(to: gap)
                offset += swipe.progress
                priorLift = swipe.handoff(at: swipe.progress, releaseAge: gap)
            }
            require(abs(offset - 3 * axis * unit) < 1e-9 && priorLift?.remaining == 0,
                    "the desktop settles before reversal")
            var back = SwipeMotion(layout: layout, progress: -0.247 * axis, velocity: -4.49 * axis,
                                   phase: .ended, direction: -sign, settings: SwipeSettings(), interrupted: priorLift)!
            require(back.destination == layout.index + 2 * sign, "a reversal starts from the settled desktop")
            require(!back.needsPositionCheck, "a centered handoff needs no position query")
            require(back.endpoint == -axis * unit, "a centered reversal spans exactly one desktop")
            var fast = SwipeSettings()
            fast.setTempo(1)
            let stronger = SwipeMotion(layout: layout, progress: -0.51 * axis, velocity: -7.83 * axis,
                                       phase: .ended, direction: -sign, settings: fast, interrupted: priorLift)!
            require(stronger.release.duration < back.release.duration &&
                    stronger.handoffTime == back.handoffTime,
                    "faster animation preserves the same reversal window")
            let canceled = SwipeMotion(layout: layout, progress: -0.12 * axis, velocity: 0,
                                       phase: .cancelled, direction: -sign, settings: fast, interrupted: priorLift)!
            require(canceled.handoffTime == 0 && canceled.destination == priorLift?.destination &&
                    !canceled.shouldCoast(liftDelay: 0.2, gestureDuration: 0.08),
                    "holding then releasing a partial drag returns without extending the sequence")
            _ = back.advance(to: 1 / layout.refreshRate)
            require(axis * back.progress < -0.247, "the first reversal frame moves with the fingers")
            _ = back.advance(to: 2)
            require(abs(offset + back.progress - 2 * axis * unit) < 1e-9, "one reversal moves exactly one desktop")
            let backlog = SwipeHandoff(layout: layout, destination: layout.index + sign * 2, state: .coasting)
            for direction in [-sign, sign] {
                let s = Double(direction)
                let next = SwipeMotion(layout: layout, progress: s * 0.19, velocity: s * 4.1, phase: .ended,
                                       direction: direction, settings: SwipeSettings(), interrupted: backlog)!
                require(next.followsNativeMotion && next.destination == backlog.destination + direction &&
                        next.endpoint == s * unit, "native inertia never reuses a stale displacement")
                let key = SwipeMotion(layout: layout, progress: 0, velocity: 0, phase: .ended, direction: direction,
                                      settings: SwipeSettings(), keyboard: true, interrupted: backlog)!
                require(key.destination == next.destination && key.endpoint == next.endpoint && !key.followsNativeMotion,
                        "a shortcut continues toward the same neighbor after native inertia")
                let launch = s * next.coastingSpeed
                require(launch > 4.1 && launch < ReleaseProfile.maximumSpeed, "a moving swipe retains its pace")
                let native = WorkspaceMotion(from: 0.19 / unit, speed: launch / unit,
                                             returning: false, proMotionBlend: 1, width: layout.bounds.width)
                let halfway = (next.release.duration * layout.refreshRate / 2).rounded() / layout.refreshRate
                require(abs(native.position(at: halfway) - next.release.position(at: halfway)) < 0.0001,
                        "the native release crosses the reference curve halfway through")
                let faster = SwipeMotion(layout: layout, progress: s * 0.19, velocity: s * 4.1, phase: .ended,
                                         direction: direction, settings: fast, interrupted: backlog)!
                require(faster.coastingSpeed * s > launch, "fast retains its advantage during consecutive swipes")
            }
            let arriving = SwipeHandoff(layout: layout, destination: layout.index + sign,
                                        state: .tracked(remaining: -axis * 0.134))
            var near = SwipeMotion(layout: layout, progress: -axis * 0.21, velocity: -axis * 4.7,
                                   phase: .ended, direction: -sign, settings: SwipeSettings(), interrupted: arriving)!
            let selected = near.endpoint
            _ = near.advance(to: near.release.duration / 2)
            let expected = selected - near.progress
            for missing in [0.60, 0.87] {
                let offset = expected - axis * missing * unit
                guard let speed = near.recoverySpeed(offset: offset) else {
                    fatalError("a missed release in a rapid swipe needs a native finish")
                }
                require(speed * axis < 0 && abs(speed) <= ReleaseProfile.maximumSpeed,
                        "a missing frame can only accelerate in the original direction")
                require(abs(speed / offset - near.coastingSpeed / expected) < 1e-8,
                        "recovery follows the same normalized release speed")
                require(near.endpoint == selected && near.progress == selected - expected,
                        "a delayed position sample cannot move the current frame or endpoint")
            }
            for offset: Double? in [expected, expected - axis * unit * 0.106, axis * unit * 0.9,
                                    -axis * unit * 1.1, 0, .nan, nil] {
                require(near.recoverySpeed(offset: offset) == nil, "ignore small, reversed or ambiguous offsets")
            }
            _ = near.advance(to: near.release.duration * ReleaseTiming.lateReference)
            require(!near.shouldEndTracking(offset: 0.106 * unit), "a position sample cannot cut a moving release short")
            _ = near.advance(to: near.release.duration)
            require(near.recoverySpeed(offset: -axis * unit * 0.87) == nil, "a completed swipe cannot restart")
            require(!near.shouldEndTracking(offset: 2 * unit / layout.bounds.width), "a centered release stays interruptible")
            for offset: Double? in [axis * 0.106 * unit, -axis * 0.997 * unit, .nan, nil] {
                require(near.shouldEndTracking(offset: offset), "only a confirmed center may wait for handoff")
                require(near.endpoint == selected && near.progress == selected, "a late reading cannot redirect a release")
            }
            var separate = layout
            separate.displayID = 2
            let independent = SwipeMotion(layout: separate, progress: axis * 0.2, velocity: axis * 5,
                                          phase: .ended, direction: sign, settings: SwipeSettings(), interrupted: backlog)!
            require(!independent.followsNativeMotion && independent.destination == layout.index + sign,
                    "a native handoff is local to its display")

            for pattern in ["++++----", "+-+-+-", "+++--++---", "++r--", "++l--", "++--++--"] {
                var prior: SwipeHandoff?
                var offset = 0.0
                var target = layout.index
                for (i, symbol) in pattern.enumerated() {
                    let direction = ("+r".contains(symbol) ? sign : -sign)
                    let cancel = "lr".contains(symbol)
                    if !cancel { target += direction }
                    guard var motion = SwipeMotion(layout: layout, progress: Double(direction) * 0.18,
                                                   velocity: cancel ? 0 : Double(direction) * 4.7,
                                                   phase: cancel ? .cancelled : .ended, direction: direction,
                                                   settings: SwipeSettings(), interrupted: prior)
                    else { require(false, "valid gesture chain"); return }
                    require(motion.destination == target, "one target per completed swipe")
                    _ = motion.advance(to: 0.09)
                    let delivered = motion.progress
                    if i == pattern.count - 1 {
                        _ = motion.advance(to: 3)
                        require(abs(offset + motion.progress) < 1e-7, "a round trip settles on its original desktop")
                    } else {
                        _ = motion.advance(to: 0.12)
                        prior = motion.handoff(at: delivered)
                        offset += delivered
                        require(abs(offset + prior!.remaining - Double(target - layout.index) * unit) < 1e-7,
                                "skip undelivered frames on interruption")
                    }
                }
            }
        }
    }

    private static func verifyReleasePace() {
        // Fixed 60 Hz display positions at 50 ms intervals, normalized by the desktop pitch.
        let references: [(Double, Double, [Double])] = [
            (0.453, 6.036, [0.6310, 0.7844, 0.8815, 0.9394, 0.9716, 0.9882, 0.9968, 1]),
            (0.217, 8.190, [0.4986, 0.7067, 0.8392, 0.9175, 0.9615, 0.9845, 0.9962, 1]),
            (0.409, 5.616, [0.5882, 0.7499, 0.8572, 0.9232, 0.9619, 0.9828, 0.9935, 0.9984]),
            (0.421, 8.777, [0.6654, 0.8330, 0.9248, 0.9716, 0.9930, 1, 1, 1])
        ]
        for rate in [48.0, 59.94, 60, 75, 90, 120, 144] {
            let layout = DesktopLayout(bounds: .zero, index: 5, spaceIDs: (1...10).map(UInt64.init), refreshRate: rate)
            for direction in [-1, 1] {
                let sign = Double(direction)
                for (progress, velocity, positions) in references {
                    func release(at level: Double) -> SwipeMotion? {
                        var settings = SwipeSettings()
                        settings.setTempo(level)
                        return SwipeMotion(layout: layout, progress: sign * progress, velocity: sign * velocity,
                                           phase: .ended, direction: direction, settings: settings)
                    }
                    var regular = release(at: 0.5)
                    if (59...61).contains(rate) {
                        require(regular == nil, "60 Hz uses Dock at normal pace")
                    } else {
                        require(regular != nil, "normal pace uses the 60 Hz reference")
                        for (i, position) in positions.enumerated() {
                            _ = regular!.advance(to: Double(i + 1) * 0.05)
                            let sampled = regular!.progress * sign / layout.progressPerSpace
                            require(abs(sampled - position) < 0.002, "measured 60 Hz position at sample \(i + 1)")
                        }
                    }
                    let fast = release(at: 1)!
                    let native = WorkspaceMotion(from: progress / layout.progressPerSpace,
                                                 speed: velocity / layout.progressPerSpace, returning: false)
                    require(fast.release.duration < native.duration, "fast is quicker on every display")
                }
            }
        }
    }

    private static func verifyGestureHandoff() {
        let display = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 1800, height: 1169),
                                    index: 5, spaceIDs: (1...10).map(UInt64.init), refreshRate: 120)
        // Native ProMotion frames at 50, 100, 200, 300 and 500 ms after release.
        let traces: [(Double, Double, [Double], Double)] = [
            (0.453, 6.036, [0.6115, 0.7413, 0.8847, 0.9485, 0.9898], 0.867),
            (0.680, 10.50, [0.8341, 0.9050, 0.9598, 0.9823, 0.9962], 0.725),
            (0.180, 9.500, [0.4633, 0.6453, 0.8423, 0.9292, 0.9861], 0.900)
        ]
        for (progress, speed, samples, end) in traces {
            let native = WorkspaceMotion(from: progress / display.progressPerSpace,
                                         speed: speed / display.progressPerSpace, returning: false,
                                         proMotionBlend: 1, width: display.bounds.width)
            for (t, x) in zip([0.05, 0.1, 0.2, 0.3, 0.5], samples) {
                require(abs(native.position(at: t) - x) < 0.002, "native ProMotion release at \(t)")
            }
            for sign in [-1, 1] {
                let axis = Double(sign)
                func make(_ phase: SwipePhase = .ended, keyboard: Bool = false, level: Double = 0.5) -> SwipeMotion {
                    var settings = SwipeSettings()
                    settings.setTempo(level)
                    return SwipeMotion(layout: display, progress: keyboard ? 0 : axis * progress,
                                       velocity: keyboard ? 0 : axis * speed, phase: phase,
                                       direction: sign, settings: settings, keyboard: keyboard)!
                }
                var motion = make()
                require(abs(motion.handoffTime - end) <= 2 / display.refreshRate, "native handoff time")
                require(motion.release.duration < motion.handoffTime, "visual arrival precedes handoff")
                require(motion.handoff(at: 0, releaseAge: 0).state == .coasting, "queued native release")
                _ = motion.advance(to: 1 / display.refreshRate)
                require(motion.handoff(at: motion.progress, releaseAge: 0.019).state == .coasting,
                        "a second drag during batched input stays in native coordinates")
                require(motion.handoff(at: motion.progress, releaseAge: 0.07).state == .tracked(remaining: motion.endpoint - motion.progress),
                        "a normal continuation uses the last delivered frame")
                _ = motion.advance(to: motion.release.duration)
                let next = motion.handoff(at: motion.progress, releaseAge: motion.release.duration)
                require(motion.finished && next.state == .tracked(remaining: 0), "a new drag starts from the visible center")
                require(!motion.advance(to: motion.handoffTime), "no display updates after arrival")
                require(make(.cancelled).handoffTime == 0 && make(keyboard: true).handoffTime == 0,
                        "cancellation and keyboard gestures finish on arrival")
                require(make(level: 1).handoffTime < motion.handoffTime, "fast gestures hand off earlier")
            }
        }
        let arriving = SwipeHandoff(layout: display, destination: display.index + 1, state: .tracked(remaining: 0.55))
        var reverse = SwipeMotion(layout: display, progress: -0.47, velocity: -6.4, phase: .ended,
                                  direction: -1, settings: SwipeSettings(), interrupted: arriving)!
        let previous = reverse.progress
        _ = reverse.advance(to: reverse.release.duration)
        require(reverse.destination == display.index && reverse.handoffTime > reverse.release.duration,
                "a short reversal keeps the next gesture interruptible")
        require(reverse.nativeFinish(from: previous) == nil && reverse.progress == reverse.endpoint,
                "a completed reversal can resume without a second settle")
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
                let direction = swipe.progress > 0 ? 1 : -1
                func motion(_ rate: Double) -> SwipeMotion? {
                    let layout = DesktopLayout(bounds: .zero, index: 1, spaceIDs: [1, 2, 3], refreshRate: rate)
                    return SwipeMotion(layout: layout, progress: swipe.progress, velocity: swipe.velocity,
                                       phase: swipe.phase, direction: direction, settings: standardSettings)
                }
                require(motion(60) == nil, "the archived 60 Hz event remains untouched")
                if var release = motion(120) {
                    require(release.progress == swipe.progress, "the release starts at the original position")
                    _ = release.advance(to: 2)
                    require(release.finished && release.destination == 1 + direction, "physical completion retains its direction")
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
