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
            var done = false
            var layout: DesktopLayout?
            reader.read(at: CGDisplayBounds(CGMainDisplayID()).center) { result in
                layout = result
                done = true
            }
            let deadline = Date(timeIntervalSinceNow: 2)
            while !done && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            eventTap.stop()
            require(layout.map { $0.count >= 2 } == true, "the built-in display's desktop layout was unavailable")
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
        verifyWorkspaceHandoff()
        verifyWorkspaceVisibility()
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
        let layout = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), index: 1,
                                   spaceIDs: [2, 3, 4], refreshRate: 120,
                                   workspace: WorkspaceDisplay(identifier: "Main", supportedSpaces: [3, 4], displayID: 123))
        require(layout.route(direction: 1) == WorkspaceRoute(display: "Main", origin: 3, destination: 4, width: 100, displayID: 123),
                "ordinary adjacent desktops use the screen attached to their route")
        require(layout.route(direction: -1) == nil, "an unsupported neighbor stays native")
    }

    private static func verifyWorkspaceHandoff() {
        enum Operation: Equatable {
            case position(UInt64, Double)
            case show(UInt64, Bool)
            case select(UInt64)
        }

        let route = WorkspaceRoute(display: "Main", origin: 1, destination: 2, width: 100)
        let otherRoute = WorkspaceRoute(display: "Other", origin: 10, destination: 11, width: 100)
        var current: UInt64? = route.origin
        var otherCurrent = otherRoute.origin
        var operations: [Operation] = []
        var completed = 0
        var confirmedSelections: [UInt64] = []
        var selectionObserver: (() -> Void)?
        var snapshots: [String: WorkspaceVisibility] = [:]
        let animator = WorkspaceAnimator(
            currentSpace: { $0 == otherRoute.display ? otherCurrent : current },
            settledVisibility: { snapshots[$0] },
            positionSpace: { space, offset in
                operations.append(.position(space, offset))
                return true
            },
            showSpace: { space, visible in
                operations.append(.show(space, visible))
                return true
            },
            selectSpace: { _, space in
                operations.append(.select(space))
                selectionObserver?()
                return true
            },
            didSelectSpace: { _, space in
                confirmedSelections.append(space)
            }
        )
        animator.handoffFinished = { completed += 1 }
        let pacing = WorkspacePacing(settings: SwipeSettings(), refreshRate: 120)!
        func waitForHandoffs(_ count: Int) {
            let deadline = Date(timeIntervalSinceNow: 0.5)
            while completed < count && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
        }

        require(animator.drag(route, to: 0.5), "an eligible desktop can stage a swipe")
        require(Array(operations.suffix(2)) == [.position(2, 50), .position(1, -50)],
                "progress fills the display from the destination before moving the origin")
        require(animator.drag(route, to: 0.25), "a swipe can reverse direction before release")
        require(Array(operations.suffix(2)) == [.position(1, -25), .position(2, 75)],
                "reversing fills the display from the origin first")

        animator.settle(speed: 4, committing: true, pacing: pacing, accelerateReturn: true)
        require(!animator.prepareForInput() && !animator.prepareForInput() && completed == 0,
                "successive input waits for the one outstanding selection")
        require(confirmedSelections.isEmpty, "application activation waits for confirmed selection")
        require(operations.filter { $0 == .select(2) }.count == 1 &&
                !operations.contains(.show(1, false)) && !operations.contains(.show(2, false)),
                "while the destination is unconfirmed neither desktop is hidden")
        current = route.destination
        require(animator.activeSpaceDidChange() && completed == 1 && animator.prepareForInput(),
                "the display hands off to the next input after selection")
        require(confirmedSelections == [route.destination], "confirmed selection is reported once")
        require(Array(operations.suffix(3)) == [.position(2, 0), .show(2, true), .show(1, false)] &&
                !operations.contains(.position(1, 0)),
                "a hide request cannot move the departing desktop back over the selected one")

        operations.removeAll()
        require(!animator.drag(route, to: 0.2) && operations.isEmpty,
                "a gesture based on a stale active desktop cannot stage")

        current = route.origin
        require(animator.drag(route, to: 0.5), "the original desktop can start another transition")
        animator.settle(speed: 2, committing: true, pacing: pacing, accelerateReturn: true)
        require(!animator.prepareForInput(), "a second selection can remain unconfirmed")
        waitForHandoffs(2)
        require(completed == 2 && animator.prepareForInput(),
                "a missing confirmation cannot block later input indefinitely")
        require(confirmedSelections == [route.destination], "a selection timeout does not report a confirmation")
        require(operations.contains(.position(1, -100)) && operations.contains(.position(2, 0)) &&
                !operations.contains(.position(1, 0)) && !operations.contains(.show(2, false)),
                "a timeout keeps the destination in place without recentering the origin over it")
        require(!animator.drag(route, to: 0.3), "further input stays native while selection is unconfirmed")

        require(animator.drag(otherRoute, to: 0.5), "an unresolved selection does not block a different display")
        animator.settle(speed: 2, committing: true, pacing: pacing, accelerateReturn: true)
        require(!animator.prepareForInput(), "the other display can have an outstanding selection too")
        waitForHandoffs(3)
        require(completed == 3 && !animator.drag(otherRoute, to: 0.3) && !animator.drag(route, to: 0.3),
                "both displays stay native when both selections are unconfirmed")

        current = 3
        _ = animator.activeSpaceDidChange()
        require(!animator.canStageMotion(on: route.display), "a pending external transition stays native")
        current = route.destination
        snapshots[route.display] = WorkspaceVisibility(current: route.destination, visible: [1, 2])
        let reverse = WorkspaceRoute(display: "Main", origin: 2, destination: 1, width: -100)
        require(animator.drag(reverse, to: 0.3),
                "a late selection permits a reverse swipe even when the change notification was missed")
        animator.reset()
        require(!animator.drag(otherRoute, to: 0.3), "one display's confirmation does not clear the other")
        otherCurrent = otherRoute.destination
        snapshots[otherRoute.display] = WorkspaceVisibility(current: otherCurrent, visible: [10, 11])
        _ = animator.activeSpaceDidChange()
        let otherReverse = WorkspaceRoute(display: "Other", origin: 11, destination: 10, width: -100)
        require(animator.drag(otherReverse, to: 0.3), "the second display can animate after its own confirmation")
        animator.reset()

        current = route.origin
        operations.removeAll()
        completed = 0
        selectionObserver = {
            current = route.destination
            _ = animator.activeSpaceDidChange()
        }
        require(animator.drag(route, to: 0.3), "a new transition can be staged after recovery")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        require(animator.prepareForInput() && completed == 1 && !animator.isSettling,
                "a selection confirmed during submission completes the handoff once")
        require(confirmedSelections == [route.destination, route.destination],
                "a synchronous confirmation is reported once")
        require(operations.filter { $0 == .show(1, false) }.count == 1,
                "an acknowledgement received during selection only hides the origin once")
        selectionObserver = nil

        let layout = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), index: 0,
                                   spaceIDs: [1, 2], refreshRate: 120,
                                   workspace: WorkspaceDisplay(identifier: "Main", supportedSpaces: [1, 2]))
        current = route.origin
        operations.removeAll()
        require(animator.drag(route, to: 0.5), "a desktop can start a transition for a quick reversal")
        animator.settle(speed: 2, committing: true, pacing: pacing, accelerateReturn: true)
        let beforeReversal = operations
        require(animator.continueMotion(in: layout, direction: 1) == nil, "a continuation beyond the final desktop stays native")
        guard let reversal = animator.continueMotion(in: layout, direction: -1) else {
            fatalError("opposite input must take over an active release")
        }
        require(reversal.previousTarget == 1 && reversal.target == 0 && reversal.position > 0.5 && reversal.position < 1,
                "the next input starts at the visible position in the previous release")
        require(operations == beforeReversal && !animator.isSettling,
                "taking over the release issues no transform, hide or selection")
        require(reversal.position(for: -0.01) < reversal.position, "the first reverse movement has no second drag threshold")
        animator.drag(reversal, progress: -0.2)
        require(operations.count == beforeReversal.count + 2 &&
                !operations.contains(.select(2)), "an opposite drag moves the existing pair")
        animator.settle(reversal, speed: 1, completing: true, pacing: pacing, accelerateReturn: true)
        guard let secondReversal = animator.continueMotion(in: layout, direction: 1) else {
            fatalError("an animation returning to the origin can be interrupted too")
        }
        require(secondReversal.previousTarget == 0 && secondReversal.target == 1 && secondReversal.position > 0 &&
                secondReversal.position < reversal.position && !operations.contains(.select(2)),
                "a second reversal retains the current position without committing the previous direction")
        animator.reset()

        let row = DesktopLayout(bounds: layout.bounds, index: 0, spaceIDs: [1, 2, 3, 4], refreshRate: 120,
                                workspace: WorkspaceDisplay(identifier: "Main", supportedSpaces: [1, 2, 3, 4]))
        for completes in [true, false] {
            current = route.origin
            operations.removeAll()
            require(animator.drag(route, to: 0.55), "stage the first swipe before a second in the same direction")
            animator.settle(speed: 2, committing: true, pacing: pacing, accelerateReturn: true)
            let beforeContinuation = operations
            guard let second = animator.continueMotion(in: row, direction: 1) else {
                fatalError("same-direction input must take over when another desktop is available")
            }
            require(second.previousTarget == 1 && second.target == 2 && operations == beforeContinuation,
                    "the next desktop is chosen from the previous intended destination without a visual jump")
            if let redirected = animator.redirect(second, in: row, direction: -1) {
                require(redirected.position == second.position && redirected.target == 0 &&
                        redirected.previousTarget == 1, "a small initial movement cannot lock a continued gesture")
            } else {
                fatalError("the second swipe can reverse while still in contact")
            }
            animator.drag(second, progress: 0.55)
            require(operations.contains(.show(3, true)) && !operations.contains(.select(2)),
                    "the second swipe can draw the third desktop within the same gesture callback")
            animator.settle(second, speed: 2, completing: completes, pacing: pacing, accelerateReturn: true)

            let target: UInt64
            if completes {
                guard let third = animator.continueMotion(in: row, direction: 1) else {
                    fatalError("a third swipe must be able to extend the same transition")
                }
                animator.drag(third, progress: 0.55)
                animator.settle(third, speed: 2, completing: true, pacing: pacing, accelerateReturn: true)
                target = 4
            } else {
                target = 2
            }
            selectionObserver = {
                current = target
                _ = animator.activeSpaceDidChange()
            }
            require(animator.prepareForInput() && operations.filter {
                if case .select = $0 { return true }
                return false
            } == [.select(target)], "a burst commits the last accepted desktop and a cancellation returns to the intended one")
            require(operations.contains(.show(1, false)) && operations.contains(.position(target, 0)),
                    "the original desktop is hidden only after the destination covers the display")
            selectionObserver = nil
        }
    }

    private static func verifyWorkspaceVisibility() {
        let route = WorkspaceRoute(display: "Main", origin: 1, destination: 2, width: 100)
        let pacing = WorkspacePacing(settings: SwipeSettings(), refreshRate: 120)!
        var current: UInt64 = 1
        var visible: Set<UInt64> = [1]
        var busy = false
        var dropHide = false
        var offsets: [UInt64: Double] = [:]
        var confirmations: [UInt64] = []
        let animator = WorkspaceAnimator(
            currentSpace: { _ in current },
            settledVisibility: { _ in busy ? nil : WorkspaceVisibility(current: current, visible: visible) },
            positionSpace: { id, x in offsets[id] = x; return true },
            showSpace: { space, show in
                if show {
                    visible.insert(space)
                } else {
                    require(visible.contains(current), "the selected Space must cover the display before hiding any layer")
                    require(space != current && space != 99, "the current and unrelated Spaces stay visible")
                    if !dropHide { visible.remove(space) }
                }
                return true
            },
            selectSpace: { _, _ in true },
            didSelectSpace: { _, selected in confirmations.append(selected) }
        )

        require(animator.drag(route, to: 0.4), "stage a transition before a late selection")
        animator.settle(speed: 4, committing: true, pacing: pacing, accelerateReturn: true)
        require(!animator.prepareForInput(), "selection is still pending")
        animator.reset()
        busy = true
        animator.checkVisibility()
        require(visible == [1, 2], "leave layers alone during a native transition")
        current = 2
        _ = animator.activeSpaceDidChange()
        busy = false
        visible.insert(99)
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [1, 2, 99], "leave all Spaces alone while macOS exposes unrelated desktops")
        visible.remove(99)
        animator.checkVisibility()
        require(visible == [1, 2], "a transient observation cannot trigger a hide")
        animator.checkVisibility()
        require(visible == [2] && confirmations.isEmpty, "a late selection retires the origin without taking focus")

        let reverse = WorkspaceRoute(display: "Main", origin: 2, destination: 1, width: -100)
        require(animator.drag(reverse, to: 0.5), "a reverse swipe can start before visibility is rechecked")
        animator.checkVisibility()
        require(visible == [1, 2], "a pending check cannot hide either side of a new swipe")
        current = 3
        visible.insert(current)
        require(animator.activeSpaceDidChange(), "a third Space interrupts the swipe")
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [3], "an external switch retires both sides of the interrupted swipe")

        current = 1
        visible = [1]
        require(animator.drag(route, to: 0.6), "stage a confirmed selection")
        dropHide = true
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        _ = animator.prepareForInput()
        current = 2
        _ = animator.activeSpaceDidChange()
        require(visible == [1, 2] && offsets[1] == -100 && offsets[2] == 0,
                "a pending hide keeps the outgoing desktop fully offscreen")
        dropHide = false
        let deadline = Date(timeIntervalSinceNow: 0.6)
        while visible.contains(1) && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        require(visible == [2] && confirmations == [2] && offsets[1] == -100,
                "a repeated hide does not recenter the old desktop before confirmation")
        animator.checkVisibility()
        require(offsets[1] == 0, "a hidden desktop has its transform restored")

        require(animator.drag(reverse, to: 0.6), "stage an interrupted selection")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        require(!animator.prepareForInput(), "a selection is awaiting acknowledgement")
        current = 3
        visible.insert(current)
        require(animator.activeSpaceDidChange(), "a different Space wins the pending selection")
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [3] && confirmations == [2], "only the selected third Space remains visible")

        current = 1
        visible = [1]
        require(animator.drag(route, to: 0.5), "stage the first of two successive swipes")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        let layout = DesktopLayout(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), index: 0,
                                   spaceIDs: [1, 2, 3], refreshRate: 120,
                                   workspace: WorkspaceDisplay(identifier: "Main", supportedSpaces: [1, 2, 3]))
        guard let next = animator.continueMotion(in: layout, direction: 1) else {
            fatalError("a second swipe can extend the transition")
        }
        animator.drag(next, progress: 0.85)
        animator.settle(next, speed: 3, completing: true, pacing: pacing, accelerateReturn: true)
        dropHide = true
        _ = animator.prepareForInput()
        current = 3
        _ = animator.activeSpaceDidChange()
        require(visible == [1, 2, 3] && offsets[1] == -100 && offsets[2] == -100,
                "a missed hide leaves both earlier desktops outside the display")
        dropHide = false
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [3], "intermediate desktops are retired after a burst")

        current = 1
        visible = [1]
        require(animator.drag(route, to: 0.6), "stage a selection with a very late acknowledgement")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        _ = animator.prepareForInput()
        animator.reset()
        for _ in 0..<3 { animator.checkVisibility() }
        require(visible == [1] && animator.canStageMotion(on: "Main"), "a clean origin no longer blocks input")
        let row = DesktopLayout(bounds: layout.bounds, index: 1, spaceIDs: [3, 1, 2], refreshRate: 120,
                                workspace: layout.workspace)
        guard let initial = animator.beginMotion(in: row, direction: 1) else {
            fatalError("a new gesture can start after a timeout")
        }
        animator.drag(initial, progress: 0.1)
        guard let opposite = animator.redirect(initial, in: row, direction: -1) else {
            fatalError("a single gesture can cross the origin")
        }
        animator.drag(opposite, progress: -0.2)
        animator.drag(opposite, progress: 0)
        require(opposite.swipeDirection == -1 && opposite.target == -1,
                "a zero displacement retains the last direction")
        animator.drag(opposite, progress: -0.2 / WorkspaceMotion.dragScale)
        require(visible == [1, 2, 3] && offsets[2] == 100 && offsets[1] == 20 && offsets[3] == -80,
                "reversing parks the unused neighbor without a hide and re-show race")
        animator.reset()
        animator.prepareForNativeInput(on: "Main")
        require(visible == [1] && offsets[2] == 0 && offsets[3] == 0,
                "the system receives both neighbors at their original positions after cancellation")
        current = 2
        _ = animator.activeSpaceDidChange()
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [1, 2], "an earlier selection can still arrive after a later cancelled drag")
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [2], "a very late selection still leaves one visible desktop")
        animator.checkVisibility()

        require(animator.drag(reverse, to: 0.4), "start a selection whose notification is lost")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        _ = animator.prepareForInput()
        animator.reset()
        animator.checkVisibility()
        animator.checkVisibility()
        require(visible == [2], "the rejected destination was hidden")
        current = 1
        require(animator.drag(route, to: 0.1) && visible == [1, 2] && offsets[1] == -10 && offsets[2] == 90,
                "a late destination must cover the display before a reverse swipe moves the old desktop")
        animator.reset()
        animator.checkVisibility()
        require(animator.drag(route, to: 0.4), "start a forward sequence before a missed acknowledgement")
        animator.settle(speed: 3, committing: true, pacing: pacing, accelerateReturn: true)
        _ = animator.prepareForInput()
        animator.reset()
        animator.checkVisibility()
        animator.checkVisibility()
        current = 2
        let nextRoute = WorkspaceRoute(display: "Main", origin: 2, destination: 3, width: 100)
        require(animator.drag(nextRoute, to: 0.1) && offsets[1] == -100 && offsets[2] == -10 && offsets[3] == 90,
                "a forward gesture after a late selection keeps the previous desktop offscreen")
        animator.reset()
        animator.stopCheckingVisibility()
        visible.insert(1)
        _ = animator.activeSpaceDidChange()
        for _ in 0..<3 { animator.checkVisibility() }
        require(visible == [1, 2], "stopping cancels pending work before native input resumes")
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
