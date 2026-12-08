import CoreGraphics
import Foundation

enum RelTestInput {
    private static var tally = TestTally()

    private static func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

    static func run() -> Never {
        tally = TestTally()
        testLocalTakeover()
        testCapsLockSync()
        testHeldButtonsOnSwitch()
        testTapRecoveryStateMachine()
        testMouseEventNumbers()
        testMixedSourceModifiers()
        tally.finish("input reliability")
    }

    private static func testLocalTakeover() {
        print("— Local takeover threshold & injected event filtering")

        let pid = Injector.ownPID
        check(Injector.isInjected(userData: glideEventMagic, sourcePID: 0, ownPID: pid),
              "event tagged with glideEventMagic is recognized as injected")
        check(Injector.isInjected(userData: 0, sourcePID: pid, ownPID: pid),
              "event with Glide's own source PID is recognized as injected")
        check(!Injector.isInjected(userData: 0, sourcePID: 0, ownPID: pid),
              "real HID event (userData 0, sourcePID 0) is not treated as injected")
        check(!Injector.isInjected(userData: 0, sourcePID: pid + 1, ownPID: pid),
              "third-party mouse driver event (other PID, no magic) is not treated as injected")

        if let injectedEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                    mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left),
           let unstampedSelfEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                         mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left),
           let realEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left) {
            injectedEv.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            injectedEv.setIntegerValueField(.eventSourceUserData, value: glideEventMagic)
            // Real HID hardware events arrive with sourcePID == 0 and userData == 0.
            realEv.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            realEv.setIntegerValueField(.eventSourceUserData, value: 0)
            check(Injector.isInjected(injectedEv), "CGEvent stamped with glideEventMagic is filtered as injected")
            check(Injector.isInjected(unstampedSelfEv), "unstamped CGEvent from own PID is filtered as injected")
            check(!Injector.isInjected(realEv), "HID CGEvent (PID 0, no magic) passes injected check as local input")
        } else {
            check(false, "constructed in-process mouseMoved CGEvents")
        }

        // Zero-delta events (e.g. warp artifacts) never trigger.
        var det = LocalTakeoverDetector(threshold: 40.0, windowNs: 350_000_000, gapNs: 200_000_000)
        var t: UInt64 = 1_000_000_000
        check(!det.record(dx: 0, dy: 0, nowNs: t), "zero-delta move never triggers takeover")

        check(!det.record(dx: 15, dy: 10, nowNs: t + 10_000_000), "sub-threshold move (~18 pt) does not trigger")

        det.reset()
        var jitterTriggered = false
        for i in 0..<100 {
            t += 5_000_000
            let step = (i % 2 == 0) ? 2.0 : -2.0
            if det.record(dx: step, dy: -step, nowNs: t) { jitterTriggered = true }
        }
        check(!jitterTriggered, "100 oscillating ±2 pt jitter samples never trigger takeover")

        det.reset()
        var gapDriftTriggered = false
        for _ in 0..<20 {
            t += 250_000_000
            if det.record(dx: 10, dy: 0, nowNs: t) { gapDriftTriggered = true }
        }
        check(!gapDriftTriggered, "slow moves separated by >gapNs inactivity reset and never trigger")

        det.reset()
        var slowDriftTriggered = false
        for _ in 0..<10 {
            t += 150_000_000 // 3 events = 30 pt at 300 ms, 4th at 450 ms > 350 ms window resets
            if det.record(dx: 10, dy: 0, nowNs: t) { slowDriftTriggered = true }
        }
        check(!slowDriftTriggered, "slow unidirectional drift exceeding windowNs resets and never triggers")

        det.reset()
        t += 500_000_000
        check(det.record(dx: 40, dy: 0, nowNs: t), "deliberate 40 pt horizontal move triggers immediately")
        check(!det.record(dx: 1, dy: 0, nowNs: t + 10_000_000), "triggering resets accumulator so next 1 pt move does not re-trigger")

        det.reset()
        t += 500_000_000
        check(!det.record(dx: 15, dy: 15, nowNs: t), "first diagonal step (~21.2 pt) stays below threshold")
        check(det.record(dx: 15, dy: 15, nowNs: t + 50_000_000), "second diagonal step (~42.4 pt total) triggers takeover")

        det.reset()
        t += 500_000_000
        check(!det.record(dx: -20, dy: -20, nowNs: t), "negative diagonal step (~28.3 pt) stays below threshold")
        check(det.record(dx: -15, dy: -15, nowNs: t + 40_000_000), "continued negative diagonal (~49.5 pt) triggers takeover")

        det.reset()
        t += 500_000_000
        _ = det.record(dx: 35, dy: 0, nowNs: t)
        det.reset()
        check(!det.record(dx: 10, dy: 0, nowNs: t + 10_000_000), "reset() clears prior accumulated displacement")
    }

    private static func testCapsLockSync() {
        print("— Caps Lock sync (keycode 57, .maskAlphaShift)")

        let alphaFlag = CGEventFlags.maskAlphaShift.rawValue
        let shiftFlag = CGEventFlags.maskShift.rawValue

        check(Injector.modifierMasks[CapsLockSync.keycode] == nil,
              "keycode 57 (Caps Lock) is excluded from momentary modifierMasks")

        // Wire round-trip uses existing .key(kind: 2, keycode: 57, ...) for v0.3.1 compatibility.
        let wireMsg = Msg.key(kind: 2, keycode: CapsLockSync.keycode, flags: alphaFlag, autorepeat: false)
        if case let .key(k, code, fl, rep)? = try? Msg.decode(wireMsg.encode()) {
            check(k == 2 && code == 57 && fl == alphaFlag && !rep,
                  "Caps Lock sync message round-trips via standard v4 .key wire format")
        } else {
            check(false, "Caps Lock sync message decodes cleanly")
        }

        var src = CapsLockSync()
        var dst = CapsLockSync()
        let initFlags1 = src.beginSource(localCapsLock: false)
        dst.beginTarget(localCapsLock: false)
        check(initFlags1 == 0, "source entering with Caps Lock OFF sends flags 0")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: initFlags1) == .none,
              "target already OFF does nothing on initial OFF sync")

        check(src.shouldForwardSourceToggle(flags: alphaFlag), "source forwards Caps Lock OFF -> ON transition")
        check(!src.shouldForwardSourceToggle(flags: alphaFlag), "source suppresses duplicate ON key-up flagsChanged")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: alphaFlag) == .set(true),
              "target sets Caps Lock ON on first ON flagsChanged")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: alphaFlag) == .none,
              "target ignores duplicate ON flagsChanged (no double-toggle drift)")

        check(src.shouldForwardSourceToggle(flags: 0), "source forwards Caps Lock ON -> OFF transition")
        check(!src.shouldForwardSourceToggle(flags: 0), "source suppresses duplicate OFF key-up flagsChanged")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: 0) == .set(false),
              "target sets Caps Lock OFF on OFF flagsChanged")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: 0) == .none,
              "target ignores duplicate OFF flagsChanged")
        check(dst.endTarget() == .none, "target exits with no restore needed when already back at saved OFF state")
        src.endSource()

        let initFlags2 = src.beginSource(localCapsLock: true)
        dst.beginTarget(localCapsLock: false)
        check(initFlags2 == alphaFlag, "source entering with Caps Lock ON sends .maskAlphaShift")
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: initFlags2) == .set(true),
              "target syncs Caps Lock ON immediately on entry")
        check(dst.handleTargetKey(kind: 0, keycode: 0, flags: alphaFlag | shiftFlag) == .none,
              "regular keys with matching .maskAlphaShift cause no redundant Caps Lock writes")
        check(dst.endTarget() == .set(false),
              "leaving target restores its pre-session Caps Lock OFF state")
        src.endSource()

        let initFlags3 = src.beginSource(localCapsLock: false)
        dst.beginTarget(localCapsLock: true)
        check(dst.handleTargetKey(kind: 2, keycode: 57, flags: initFlags3) == .set(false),
              "target with local Caps Lock ON turns OFF while driven by OFF source")
        check(dst.endTarget() == .set(true),
              "leaving target restores its pre-session local Caps Lock ON state")
        src.endSource()

        // Scenario 4: v0.3.1 peer (no initial keycode-57 sync) sends regular keyDown with .maskAlphaShift -> drift reconciled.
        dst.beginTarget(localCapsLock: false)
        check(dst.handleTargetKey(kind: 0, keycode: 0, flags: alphaFlag) == .set(true),
              "v0.3.1 peer regular key with .maskAlphaShift reconciles target Caps Lock ON")
        check(dst.handleTargetKey(kind: 1, keycode: 0, flags: alphaFlag) == .none,
              "subsequent key-up with same .maskAlphaShift is a no-op")
        check(dst.endTarget() == .set(false),
              "exiting after v0.3.1 drift reconciliation restores target pre-session state")

        dst.beginTarget(localCapsLock: true)
        _ = dst.handleTargetKey(kind: 2, keycode: 57, flags: 0)
        let reenterRestore = dst.endTarget()
        check(reenterRestore == .set(true), "re-enter releaseHeld restores savedLocal (true)")
        dst.beginTarget(localCapsLock: dst.savedLocal)
        check(dst.savedLocal && dst.currentTarget, "re-armed target keeps savedLocal (true) baseline")
        _ = dst.handleTargetKey(kind: 2, keycode: 57, flags: 0)
        check(dst.endTarget() == .set(true), "final exit still restores original savedLocal (true)")

        dst.beginTarget(localCapsLock: false)
        check(dst.handleTargetKey(kind: 2, keycode: 56, flags: shiftFlag) == .none,
              "Shift flagsChanged without .maskAlphaShift does not affect Caps Lock")
        check(dst.endTarget() == .none, "exit after Shift-only session needs no Caps Lock restore")
    }

    private static func testHeldButtonsOnSwitch() {
        print("— Held mouse buttons on ⌃⌥⌘L switch")

        var tracker = HeldButtonsTracker()

        tracker.recordLocal(button: 0, down: true)
        check(tracker.localMask == 0b1 && tracker.remoteMask == 0,
              "local left-button press sets localMask bit 0")
        tracker.resetRemote()
        check(tracker.localMask == 0b1 && tracker.remoteMask == 0,
              "entering remote preserves localMask and keeps remoteMask 0")
        check(tracker.handleRemote(button: 0, down: false) == .stayLocal,
              "releasing pre-held button 0 while remote stays on source Mac")
        check(tracker.localMask == 0 && tracker.remoteMask == 0,
              "pre-held release clears localMask bit 0")

        check(tracker.handleRemote(button: 0, down: true) == .forwardToRemote && tracker.remoteMask == 0b1,
              "new button 0 press while remote forwards and sets remoteMask")
        check(tracker.handleRemote(button: 0, down: false) == .forwardToRemote && tracker.remoteMask == 0,
              "releasing remote-pressed button 0 forwards and clears remoteMask")

        tracker.resetAll()
        tracker.recordLocal(button: 0, down: true)
        tracker.recordLocal(button: 1, down: true)
        tracker.recordLocal(button: 2, down: true)
        tracker.resetRemote()
        check(tracker.handleRemote(button: 0, down: false) == .stayLocal,
              "multi-button: releasing pre-held button 0 stays local")
        check(tracker.handleRemote(button: 3, down: true) == .forwardToRemote && tracker.remoteMask == (1 << 3),
              "multi-button: pressing button 3 while remote forwards without disturbing localMask")
        check(tracker.localMask == ((1 << 1) | (1 << 2)),
              "multi-button: localMask still tracks remaining pre-held buttons 1 and 2")
        check(tracker.handleRemote(button: 3, down: false) == .forwardToRemote && tracker.remoteMask == 0,
              "multi-button: releasing remote button 3 forwards and clears remoteMask")
        check(tracker.handleRemote(button: 1, down: false) == .stayLocal,
              "multi-button: releasing pre-held button 1 stays local")
        tracker.resetRemote()
        check(tracker.localMask == (1 << 2),
              "switching back to local preserves still-held button 2 in localMask")
        tracker.recordLocal(button: 2, down: false)
        check(tracker.localMask == 0, "local release of button 2 clears localMask")

        // Self-healing if a button-up was missed locally before switching.
        tracker.recordLocal(button: 0, down: true)
        tracker.resetRemote()
        check(tracker.handleRemote(button: 0, down: true) == .forwardToRemote,
              "fresh press of stale-local button 0 while remote forwards cleanly")
        check(tracker.localMask == 0 && tracker.remoteMask == 0b1,
              "fresh remote press clears stale localMask bit and sets remoteMask")
        check(tracker.handleRemote(button: 0, down: false) == .forwardToRemote && tracker.remoteMask == 0,
              "subsequent release after self-heal forwards to remote")

        // Clamping high button numbers does not overflow bit shifts.
        tracker.resetAll()
        tracker.recordLocal(button: 31, down: true)
        check(tracker.localMask == (UInt32(1) << 31), "button 31 maps to bit 31")
        tracker.recordLocal(button: 255, down: false)
        check(tracker.localMask == 0, "button >31 clamps to bit 31 safely")

        tracker.recordLocal(button: 0, down: true)
        _ = tracker.handleRemote(button: 1, down: true)
        tracker.resetAll()
        check(tracker.localMask == 0 && tracker.remoteMask == 0, "resetAll() clears both localMask and remoteMask")
    }

    private static func testTapRecoveryStateMachine() {
        print("— Accessibility event-tap teardown & recovery state machine")

        var sm = TapRecoveryMachine()
        check(sm.state == .idle, "initial state is idle")
        check(sm.didAttemptStart(succeeded: true) == .none && sm.state == .running,
              "trusted launch transitions idle -> running with no polling")

        check(sm.handleTapDisabled(reEnableSucceeded: true, trusted: true) == .reEnableTap && sm.state == .running,
              "tapDisabledByTimeout with successful re-enable stays running")

        check(sm.handleTapDisabled(reEnableSucceeded: false, trusted: false) == .teardownAndPoll && sm.state == .polling,
              "tapDisabledByUserInput with failed re-enable transitions running -> polling with teardownAndPoll")

        check(sm.handleCaptureFailed() == .none && sm.state == .polling,
              "duplicate captureFailed while polling returns .none")

        check(sm.didAttemptStart(succeeded: false) == .none && sm.state == .polling,
              "untrusted poll tick stays polling without restarting timer")

        check(sm.didAttemptStart(succeeded: true) == .stopPolling && sm.state == .running,
              "poll success after re-grant transitions polling -> running and stops polling")

        check(sm.handleHealthCheck(tapValid: true, tapEnabled: true, trusted: false) == .teardownAndPoll && sm.state == .polling,
              "health check detects silent Accessibility revocation -> teardownAndPoll")
        check(sm.didAttemptStart(succeeded: true) == .stopPolling && sm.state == .running,
              "re-grant after silent revocation recovers cleanly")

        check(sm.handleHealthCheck(tapValid: false, tapEnabled: false, trusted: true) == .teardownAndPoll && sm.state == .polling,
              "health check detects invalidated CFMachPort -> teardownAndPoll")
        check(sm.didAttemptStart(succeeded: true) == .stopPolling && sm.state == .running,
              "re-creation after mach port invalidation recovers cleanly")

        var sm2 = TapRecoveryMachine()
        check(sm2.didAttemptStart(succeeded: false) == .startPolling && sm2.state == .polling,
              "untrusted launch starts permission polling")
    }

    private static func testMouseEventNumbers() {
        print("— Monotonic mouse event numbers")

        var systemSeed: Int64 = 100
        var tracker = MouseEventNumberTracker(seedProvider: { systemSeed })
        let d1 = tracker.numberForDown(button: 0)
        let u1 = tracker.numberForUp(button: 0)
        let d2 = tracker.numberForDown(button: 0)
        let u2 = tracker.numberForUp(button: 0)
        check(d1 == 101 && u1 == 101, "first click allocates seed+1 and matches on up")
        check(d2 == 102 && u2 == 102 && d2 > d1, "sequential clicks increase monotonically")

        // Re-seeding when system down counter jumps ahead (e.g. local physical click occurred).
        systemSeed = 500
        let d3 = tracker.numberForDown(button: 0)
        check(d3 == 501 && tracker.nextNumber == 501,
              "re-seeds above system down counter when physical clicks jump ahead")

        let drag1 = tracker.numberForDrag(heldButtons: [0])
        let drag2 = tracker.numberForDrag(heldButtons: [0])
        let u3 = tracker.numberForUp(button: 0)
        check(drag1 == d3 && drag2 == d3 && u3 == d3,
              "down -> multiple drags -> up share identical event number")
        check(tracker.numberForDrag(heldButtons: [0]) == nil,
              "active number cleared after button up")
        check(tracker.numberForDrag(heldButtons: []) == nil,
              "empty heldButtons yields nil drag event number")

        let leftDown = tracker.numberForDown(button: 0)
        let rightDown = tracker.numberForDown(button: 1)
        check(rightDown > leftDown, "concurrent right-down gets strictly greater event number than held left")
        check(tracker.numberForDrag(heldButtons: [0, 1]) == leftDown,
              "drag priority prefers left button (0) over right button (1)")
        check(tracker.numberForDrag(heldButtons: [1]) == rightDown,
              "drag with only right button held uses right's event number")
        check(tracker.numberForUp(button: 1) == rightDown,
              "releasing right button returns right's event number without disturbing left")
        check(tracker.numberForDrag(heldButtons: [0]) == leftDown,
              "held left button still keeps its original event number after right release")
        check(tracker.numberForUp(button: 0) == leftDown,
              "releasing left button returns left's original event number")

        let b4Down = tracker.numberForDown(button: 4)
        let b2Down = tracker.numberForDown(button: 2)
        check(tracker.numberForDrag(heldButtons: [4, 2]) == b2Down,
              "other-button drag priority deterministically selects lowest button number")
        _ = tracker.numberForUp(button: 2)
        check(tracker.numberForDrag(heldButtons: [4]) == b4Down,
              "remaining other button retains its event number")
        _ = tracker.numberForUp(button: 4)

        // Orphan up (without prior down) allocates a fresh monotonic number.
        let beforeOrphan = tracker.nextNumber
        let orphanUp = tracker.numberForUp(button: 0)
        check(orphanUp == beforeOrphan + 1 && tracker.nextNumber == orphanUp,
              "orphan up without prior down still produces a fresh monotonic number")

        let activeDown = tracker.numberForDown(button: 0)
        tracker.resetActive()
        check(tracker.numberForDrag(heldButtons: [0]) == nil,
              "resetActive() clears active per-button event numbers")
        check(tracker.nextNumber == activeDown,
              "resetActive() preserves monotonic nextNumber")
        let postResetDown = tracker.numberForDown(button: 0)
        check(postResetDown == activeDown + 1,
              "down after resetActive() continues monotonically")
        _ = tracker.numberForUp(button: 0)

        let pos = CGPoint(x: 120, y: 240)
        let seqDown = tracker.numberForDown(button: 0)
        let seqDrag = tracker.numberForDrag(heldButtons: [0])
        let seqUp = tracker.numberForUp(button: 0)
        let flags = CGEventFlags.maskCommand.rawValue

        if let downEv = Injector.makeButtonEvent(
            type: CGEventType.leftMouseDown.rawValue, button: 0, clicks: 1,
            flags: flags, at: pos, eventNumber: seqDown
        ), let dragEv = Injector.makeMoveEvent(
            to: CGPoint(x: 130, y: 245), dx: 10, dy: 5, heldButtons: [0],
            flags: flags, clickState: 1, eventNumber: seqDrag
        ), let moveEv = Injector.makeMoveEvent(
            to: CGPoint(x: 140, y: 250), dx: 10, dy: 5, heldButtons: [],
            flags: 0, clickState: 0, eventNumber: seqDown
        ), let upEv = Injector.makeButtonEvent(
            type: CGEventType.leftMouseUp.rawValue, button: 0, clicks: 1,
            flags: flags, at: CGPoint(x: 130, y: 245), eventNumber: seqUp
        ) {
            check(downEv.getIntegerValueField(.mouseEventNumber) == seqDown,
                  "makeButtonEvent stamps .mouseEventNumber on down CGEvent")
            check(dragEv.getIntegerValueField(.mouseEventNumber) == seqDown
                  && dragEv.type == .leftMouseDragged,
                  "makeMoveEvent stamps matching .mouseEventNumber on drag CGEvent")
            check(moveEv.getIntegerValueField(.mouseEventNumber) == 0
                  && moveEv.type == .mouseMoved,
                  "makeMoveEvent does not stamp .mouseEventNumber on plain mouseMoved")
            check(upEv.getIntegerValueField(.mouseEventNumber) == seqDown,
                  "makeButtonEvent stamps matching .mouseEventNumber on up CGEvent")
            check(downEv.flags.contains(.maskCommand) && dragEv.flags.contains(.maskCommand),
                  "makeButtonEvent and makeMoveEvent preserve flags on in-memory CGEvents")
        } else {
            check(false, "constructed in-memory button/move CGEvents via Injector builders")
        }

        let otherNum = tracker.numberForDown(button: 2)
        if let otherDrag = Injector.makeMoveEvent(
            to: pos, dx: 2, dy: 3, heldButtons: [5, 2, 4],
            flags: 0, clickState: 1, eventNumber: otherNum
        ) {
            check(otherDrag.type == .otherMouseDragged
                  && otherDrag.getIntegerValueField(.mouseEventButtonNumber) == 2
                  && otherDrag.getIntegerValueField(.mouseEventNumber) == otherNum,
                  "makeMoveEvent deterministically picks lowest other button and stamps .mouseEventNumber")
        } else {
            check(false, "constructed in-memory otherMouseDragged CGEvent")
        }
        _ = tracker.numberForUp(button: 2)
    }

    private static func testMixedSourceModifiers() {
        print("— Mixed-source modifier flag merging")

        let shift = CGEventFlags.maskShift.rawValue
        let ctrl = CGEventFlags.maskControl.rawValue
        let alt = CGEventFlags.maskAlternate.rawValue
        let cmd = CGEventFlags.maskCommand.rawValue
        let fn = CGEventFlags.maskSecondaryFn.rawValue
        let caps = CGEventFlags.maskAlphaShift.rawValue

        let shiftMerged = Injector.mergedModifierFlags(sourceFlags: 0, localFlags: shift)
        check(CGEventFlags(rawValue: shiftMerged).contains(.maskShift),
              "target Shift + source click merges .maskShift")

        let cmdAltMerged = Injector.mergedModifierFlags(sourceFlags: alt, localFlags: cmd)
        let cmdAltFlags = CGEventFlags(rawValue: cmdAltMerged)
        check(cmdAltFlags.contains(.maskCommand) && cmdAltFlags.contains(.maskAlternate),
              "target Cmd + source Alt merges both modifiers")

        let localCapsMerged = Injector.mergedModifierFlags(sourceFlags: 0, localFlags: caps)
        check(!CGEventFlags(rawValue: localCapsMerged).contains(.maskAlphaShift) && localCapsMerged == 0,
              "target Caps Lock (.maskAlphaShift) is not leaked into merged flags")

        let localCapsAndShift = Injector.mergedModifierFlags(sourceFlags: ctrl, localFlags: caps | shift)
        let localCapsAndShiftFlags = CGEventFlags(rawValue: localCapsAndShift)
        check(localCapsAndShiftFlags.contains(.maskControl)
              && localCapsAndShiftFlags.contains(.maskShift)
              && !localCapsAndShiftFlags.contains(.maskAlphaShift),
              "target Shift merges while target Caps Lock is filtered out")

        let sourceCapsMerged = Injector.mergedModifierFlags(sourceFlags: caps, localFlags: shift)
        let sourceCapsFlags = CGEventFlags(rawValue: sourceCapsMerged)
        check(sourceCapsFlags.contains(.maskAlphaShift) && sourceCapsFlags.contains(.maskShift),
              "source Caps Lock is preserved while merging target Shift")

        let allMomentary = shift | ctrl | alt | cmd | fn
        check(Injector.mergedModifierFlags(sourceFlags: 0, localFlags: allMomentary | caps) == allMomentary,
              "all five momentary modifiers merge from localFlags while excluding Caps Lock")

        if let clickEv = Injector.makeButtonEvent(
            type: CGEventType.leftMouseDown.rawValue, button: 0, clicks: 1,
            flags: cmdAltMerged, at: CGPoint(x: 50, y: 50), eventNumber: 7
        ) {
            check(clickEv.flags.contains(.maskCommand)
                  && clickEv.flags.contains(.maskAlternate)
                  && clickEv.getIntegerValueField(.mouseEventNumber) == 7,
                  "in-memory button CGEvent carries merged modifier flags and event number")
        } else {
            check(false, "constructed in-memory button CGEvent with merged modifiers")
        }
    }
}
