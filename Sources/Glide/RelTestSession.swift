import CoreGraphics
import Foundation

enum RelTestSession: TestGeometry {
    private static var tally = TestTally()

    private static func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

    static func run() -> Never {
        tally = TestTally()
        testCornerDeadZones()
        testCornerDeadZoneSettings()
        testWakeThrottle()
        testSessionTransitions()
        testDragResetsLastClick()
        testCursorLockedAndResetSync()
        testVisualAlignSession()
        tally.finish("reliability session")
    }

    private static func testCornerDeadZones() {
        print("— Corner dead zones: single display (all 4 edges + boundaries)")
        let dz: CGFloat = 36

        var rightLayout = Layout(local: one, peer: laptop, offset: CGPoint(x: 1440, y: 0))
        check(rightLayout.outerCorners == [[.topLeft, .topRight, .bottomLeft, .bottomRight]],
              "single display marks all 4 corners as outer corners")
        check(rightLayout.edgeHops(at: CGPoint(x: 1439, y: 0), cornerDeadZone: dz).isEmpty,
              "single display: right edge top corner (y=0) blocked")
        check(rightLayout.edgeHops(at: CGPoint(x: 1439, y: 35.9), cornerDeadZone: dz).isEmpty,
              "single display: right edge at 35.9 pt from top corner blocked")
        check(!rightLayout.edgeHops(at: CGPoint(x: 1439, y: 36), cornerDeadZone: dz).isEmpty,
              "single display: right edge at exact 36 pt from top corner allowed")
        check(!rightLayout.edgeHops(at: CGPoint(x: 1439, y: 450), cornerDeadZone: dz).isEmpty,
              "single display: right edge midpoint allowed")
        check(!rightLayout.edgeHops(at: CGPoint(x: 1439, y: 864), cornerDeadZone: dz).isEmpty,
              "single display: right edge at exact 36 pt from bottom corner allowed")
        check(rightLayout.edgeHops(at: CGPoint(x: 1439, y: 864.1), cornerDeadZone: dz).isEmpty,
              "single display: right edge within 36 pt of bottom corner blocked")
        check(rightLayout.edgeHops(at: CGPoint(x: 1439, y: 899), cornerDeadZone: dz).isEmpty,
              "single display: right edge bottom corner (y=899) blocked")
        check(!rightLayout.edgeHops(at: CGPoint(x: 1439, y: 0), cornerDeadZone: 0).isEmpty,
              "cornerDeadZone == 0 allows crossing at top-right corner")
        check(!rightLayout.edgeHops(at: CGPoint(x: 1439, y: 899), cornerDeadZone: 0).isEmpty,
              "cornerDeadZone == 0 allows crossing at bottom-right corner")
        // Return crossing (target -> source) respects dead zone too (e.g. Apple menu at top-left)
        let targetLeft = mirror(rightLayout)
        check(targetLeft.crossing(from: CGPoint(x: 0, y: 10), to: CGPoint(x: -5, y: 10), cornerDeadZone: dz) == nil,
              "target return: left edge top-left corner (Apple menu area) blocked")
        check(targetLeft.crossing(from: CGPoint(x: 0, y: 450), to: CGPoint(x: -5, y: 450), cornerDeadZone: dz) != nil,
              "target return: left edge midpoint allowed")
        check(targetLeft.crossing(from: CGPoint(x: 0, y: 10), to: CGPoint(x: -5, y: 10), cornerDeadZone: 0) != nil,
              "target return: cornerDeadZone == 0 allows top-left return")

        let leftLayout = Layout(local: one, peer: laptop, offset: CGPoint(x: -1512, y: 0))
        check(leftLayout.edgeHops(at: CGPoint(x: 0, y: 20), cornerDeadZone: dz).isEmpty
              && !leftLayout.edgeHops(at: CGPoint(x: 0, y: 450), cornerDeadZone: dz).isEmpty
              && leftLayout.edgeHops(at: CGPoint(x: 0, y: 880), cornerDeadZone: dz).isEmpty,
              "single display: left edge outer corners blocked, middle allowed")
        let topLayout = Layout(local: one, peer: laptop, offset: CGPoint(x: 0, y: -982))
        check(topLayout.edgeHops(at: CGPoint(x: 20, y: 0), cornerDeadZone: dz).isEmpty
              && !topLayout.edgeHops(at: CGPoint(x: 720, y: 0), cornerDeadZone: dz).isEmpty
              && topLayout.edgeHops(at: CGPoint(x: 1420, y: 0), cornerDeadZone: dz).isEmpty,
              "single display: top edge outer corners blocked, middle allowed")
        let bottomLayout = Layout(local: one, peer: laptop, offset: CGPoint(x: 0, y: 900))
        check(bottomLayout.edgeHops(at: CGPoint(x: 20, y: 899), cornerDeadZone: dz).isEmpty
              && !bottomLayout.edgeHops(at: CGPoint(x: 720, y: 899), cornerDeadZone: dz).isEmpty
              && bottomLayout.edgeHops(at: CGPoint(x: 1420, y: 899), cornerDeadZone: dz).isEmpty,
              "single display: bottom edge outer corners blocked, middle allowed")

        print("— Corner dead zones: multi-display outer vs interior corners")
        let widePeer = [r(0, 0, 2880, 900)]
        let sbsAbove = Layout(local: sideBySide, peer: widePeer, offset: CGPoint(x: 0, y: -900))
        check(sbsAbove.outerCorners == [[.topLeft, .bottomLeft], [.topRight, .bottomRight]],
              "sideBySide marks only the 4 outer corners, not the interior seam")
        check(sbsAbove.edgeHops(at: CGPoint(x: 20, y: 0), cornerDeadZone: dz).isEmpty,
              "sideBySide top: outer top-left corner blocked")
        check(sbsAbove.edgeHops(at: CGPoint(x: 2860, y: 0), cornerDeadZone: dz).isEmpty,
              "sideBySide top: outer top-right corner blocked")
        check(!sbsAbove.edgeHops(at: CGPoint(x: 1430, y: 0), cornerDeadZone: dz).isEmpty
              && !sbsAbove.edgeHops(at: CGPoint(x: 1439, y: 0), cornerDeadZone: dz).isEmpty
              && !sbsAbove.edgeHops(at: CGPoint(x: 1440, y: 0), cornerDeadZone: dz).isEmpty
              && !sbsAbove.edgeHops(at: CGPoint(x: 1450, y: 0), cornerDeadZone: dz).isEmpty,
              "sideBySide top: interior seam at x=1440 is NOT a dead zone on either side")
        check(sbsAbove.crossing(from: CGPoint(x: 1439, y: 0), to: CGPoint(x: 1439, y: -5), cornerDeadZone: dz) != nil
              && sbsAbove.crossing(from: CGPoint(x: 1440, y: 0), to: CGPoint(x: 1440, y: -5), cornerDeadZone: dz) != nil,
              "sideBySide top: crossing through interior seam is allowed")
        check(sbsAbove.crossing(from: CGPoint(x: 10, y: 0), to: CGPoint(x: 10, y: -5), cornerDeadZone: dz) == nil
              && sbsAbove.crossing(from: CGPoint(x: 2870, y: 0), to: CGPoint(x: 2870, y: -5), cornerDeadZone: dz) == nil,
              "sideBySide top: crossing through outer corners is blocked")

        let vertStack = [r(0, 0, 1440, 900), r(0, 900, 1440, 900)]
        let tallPeer = [r(0, 0, 1440, 1800)]
        let vsRight = Layout(local: vertStack, peer: tallPeer, offset: CGPoint(x: 1440, y: 0))
        check(vsRight.outerCorners == [[.topLeft, .topRight], [.bottomLeft, .bottomRight]],
              "vertical stack marks only outer top and bottom corners")
        check(vsRight.edgeHops(at: CGPoint(x: 1439, y: 10), cornerDeadZone: dz).isEmpty
              && vsRight.edgeHops(at: CGPoint(x: 1439, y: 1790), cornerDeadZone: dz).isEmpty,
              "vertical stack right: outer top-right and bottom-right corners blocked")
        check(!vsRight.edgeHops(at: CGPoint(x: 1439, y: 890), cornerDeadZone: dz).isEmpty
              && !vsRight.edgeHops(at: CGPoint(x: 1439, y: 910), cornerDeadZone: dz).isEmpty,
              "vertical stack right: interior seam at y=900 is NOT a dead zone")

        let steppedRight = Layout(local: stepped, peer: laptop, offset: CGPoint(x: 4072, y: 458))
        check(steppedRight.outerCorners == [[.topLeft, .topRight, .bottomLeft], [.topRight, .bottomRight]],
              "stepped marks exposed outer corners (including laptop top-right) and excludes interior/seam corners")
        check(steppedRight.edgeHops(at: CGPoint(x: 4071, y: 468), cornerDeadZone: dz).isEmpty
              && steppedRight.edgeHops(at: CGPoint(x: 4071, y: 1430), cornerDeadZone: dz).isEmpty
              && !steppedRight.edgeHops(at: CGPoint(x: 4071, y: 950), cornerDeadZone: dz).isEmpty,
              "stepped right: laptop's outer top-right and bottom-right corners blocked, middle allowed")
        let steppedNotch = Layout(local: stepped, peer: [r(0, 0, 1512, 458)], offset: CGPoint(x: 2560, y: 0))
        check(steppedNotch.edgeHops(at: CGPoint(x: 2559, y: 15), cornerDeadZone: dz).isEmpty,
              "stepped notch: big monitor's outer top-right corner (2560,0) blocked")
        check(!steppedNotch.edgeHops(at: CGPoint(x: 2559, y: 445), cornerDeadZone: dz).isEmpty,
              "stepped notch: concave interior corner (2560,458) on monitor right edge is NOT blocked")
        check(!steppedNotch.edgeHops(at: CGPoint(x: 2575, y: 458), cornerDeadZone: dz).isEmpty,
              "stepped notch: concave interior corner (2560,458) on laptop top edge is NOT blocked")
        check(steppedNotch.edgeHops(at: CGPoint(x: 4060, y: 458), cornerDeadZone: dz).isEmpty,
              "stepped notch: laptop's outer top-right corner (4072,458) on top edge blocked")
        let steppedBelow = Layout(local: stepped, peer: [r(0, 0, 4072, 900)], offset: CGPoint(x: 0, y: 1440))
        check(steppedBelow.edgeHops(at: CGPoint(x: 15, y: 1439), cornerDeadZone: dz).isEmpty
              && steppedBelow.edgeHops(at: CGPoint(x: 4060, y: 1439), cornerDeadZone: dz).isEmpty,
              "stepped below: outer bottom-left and bottom-right corners blocked")
        check(!steppedBelow.edgeHops(at: CGPoint(x: 2550, y: 1439), cornerDeadZone: dz).isEmpty
              && !steppedBelow.edgeHops(at: CGPoint(x: 2570, y: 1439), cornerDeadZone: dz).isEmpty,
              "stepped below: interior bottom seam at x=2560 is NOT blocked")

        let stackedLayout = Layout(local: stacked, peer: [r(0, 0, 1440, 2000)], offset: CGPoint(x: 1720, y: -1080))
        check(stackedLayout.outerCorners == [[.bottomLeft, .bottomRight], [.topLeft, .topRight, .bottomLeft, .bottomRight]],
              "stacked marks monitor's 4 outer corners and laptop's 2 bottom outer corners, excluding interior corners at (0,0)/(1512,0)")
        check(stackedLayout.edgeHops(at: CGPoint(x: 1719, y: -1065), cornerDeadZone: dz).isEmpty
              && stackedLayout.edgeHops(at: CGPoint(x: 1719, y: -15), cornerDeadZone: dz).isEmpty
              && !stackedLayout.edgeHops(at: CGPoint(x: 1719, y: -500), cornerDeadZone: dz).isEmpty,
              "stacked right: overhanging upper monitor's top-right and bottom-right outer corners blocked, middle allowed")
        let stackedTucked = Layout(local: stacked, peer: laptop, offset: CGPoint(x: 1512, y: 0))
        check(!stackedTucked.edgeHops(at: CGPoint(x: 1511, y: 10), cornerDeadZone: dz).isEmpty,
              "stacked tucked: interior concave corner (1512,0) on laptop right edge is NOT blocked")
        check(stackedTucked.edgeHops(at: CGPoint(x: 1511, y: 970), cornerDeadZone: dz).isEmpty,
              "stacked tucked: laptop outer bottom-right corner (1512,982) blocked")
        check(!stackedTucked.edgeHops(at: CGPoint(x: 1525, y: -1), cornerDeadZone: dz).isEmpty,
              "stacked tucked: interior concave corner (1512,0) on monitor bottom edge is NOT blocked")
        check(stackedTucked.edgeHops(at: CGPoint(x: 1705, y: -1), cornerDeadZone: dz).isEmpty,
              "stacked tucked: monitor outer bottom-right corner (1720,0) on bottom edge blocked")

        print("— Corner dead zones: flipped / negative-coordinate layouts & cache updates")
        let flippedSideBySide = [r(-1440, 0, 1440, 900), r(0, 0, 1440, 900)]
        let flippedTop = Layout(local: flippedSideBySide, peer: [r(0, 0, 2880, 900)], offset: CGPoint(x: -1440, y: -900))
        check(flippedTop.outerCorners == [[.topLeft, .bottomLeft], [.topRight, .bottomRight]],
              "flipped negative-x sideBySide marks only outer corners")
        check(flippedTop.edgeHops(at: CGPoint(x: -1425, y: 0), cornerDeadZone: dz).isEmpty
              && flippedTop.edgeHops(at: CGPoint(x: 1425, y: 0), cornerDeadZone: dz).isEmpty,
              "flipped sideBySide top: negative outer top-left and positive outer top-right blocked")
        check(!flippedTop.edgeHops(at: CGPoint(x: -10, y: 0), cornerDeadZone: dz).isEmpty
              && !flippedTop.edgeHops(at: CGPoint(x: 10, y: 0), cornerDeadZone: dz).isEmpty,
              "flipped sideBySide top: interior seam at x=0 is NOT blocked")

        let peerTwoLocal = Layout(local: peerTwo, peer: laptop, offset: CGPoint(x: -1920 - 1512, y: -100))
        check(peerTwoLocal.edgeHops(at: CGPoint(x: -1920, y: -85), cornerDeadZone: dz).isEmpty
              && peerTwoLocal.edgeHops(at: CGPoint(x: -1920, y: 965), cornerDeadZone: dz).isEmpty
              && !peerTwoLocal.edgeHops(at: CGPoint(x: -1920, y: 400), cornerDeadZone: dz).isEmpty,
              "peerTwo as local: left monitor's negative outer corners blocked, middle allowed")
        check(!peerTwoLocal.outerCorners[0].contains(.topLeft) && !peerTwoLocal.outerCorners[1].contains(.bottomRight),
              "peerTwo as local: interior concave corners at x=0 are excluded from outerCorners")

        rightLayout.local = sideBySide
        check(rightLayout.outerCorners == [[.topLeft, .bottomLeft], [.topRight, .bottomRight]],
              "mutating layout.local updates cached outerCorners immediately")
        rightLayout.local = one
        check(rightLayout.outerCorners == [[.topLeft, .topRight, .bottomLeft, .bottomRight]],
              "unplugging display restores all 4 outerCorners in cache")
    }

    private static func testCornerDeadZoneSettings() {
        print("— Settings: cornerDeadZone persistence & defaults")
        let suiteName = "com.personal.glide.reltest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = NullPairingStore()
        let s1 = Settings(defaults: defaults, pairingStore: store)
        check(s1.cornerDeadZone == Settings.defaultCornerDeadZone,
              "default cornerDeadZone matches defaultCornerDeadZone")

        s1.cornerDeadZone = 0
        check(s1.cornerDeadZone == 0, "cornerDeadZone accepts 0 (off)")
        defaults.set(0.0, forKey: "cornerDeadZone")
        let sOff = Settings(defaults: defaults, pairingStore: store)
        check(sOff.cornerDeadZone == 0, "cornerDeadZone == 0 persists across reload (does not revert to default)")

        sOff.cornerDeadZone = -12
        check(sOff.cornerDeadZone == 0, "negative cornerDeadZone clamps to 0")
        sOff.cornerDeadZone = .nan
        check(sOff.cornerDeadZone == Settings.defaultCornerDeadZone, "NaN cornerDeadZone falls back to default")
    }

    private static func testWakeThrottle() {
        print("— Display wake throttle (pure + Controller)")
        let sec: UInt64 = 1_000_000_000
        var th = DisplayWakeThrottle()
        check(th.shouldWakeOnEnter(now: 0), "first enter at t=0 wakes")
        check(!th.shouldWakeOnEnter(now: 100_000_000), "enter at +100 ms is throttled")
        check(!th.shouldWakeOnEnter(now: sec - 1), "enter at +999.999 ms is still throttled")
        check(th.shouldWakeOnEnter(now: sec), "enter at +1.000 s wakes again")
        check(!th.shouldWakeOnNudge(progress: 0.0, now: 3 * sec), "nudge progress=0.0 never wakes")
        check(!th.shouldWakeOnNudge(progress: 0.49, now: 3 * sec), "low-progress nudge (0.49) never wakes")
        check(!th.shouldWakeOnNudge(progress: .nan, now: 3 * sec), "NaN nudge never wakes")
        check(th.lastWakeNs == sec, "rejected nudges do not advance lastWakeNs")
        check(th.shouldWakeOnNudge(progress: 0.5, now: 3 * sec), "high-progress nudge (0.5) wakes once interval elapsed")
        check(!th.shouldWakeOnNudge(progress: 0.9, now: 3 * sec + 12_000_000), "rapid follow-up nudge (+12 ms) is throttled")
        check(!th.shouldWakeOnEnter(now: 3 * sec + 150_000_000), "enter shortly after high-progress nudge is throttled")
        check(th.shouldWakeOnEnter(now: 4 * sec), "enter 1 s after high-progress nudge wakes")

        let suiteName = "com.personal.glide.reltest.wake.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite for wake test")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, pairingStore: NullPairingStore())
        var fakeNow: UInt64 = 10 * sec
        var wakeCount = 0
        var sent: [Msg] = []
        let ctl = makeTestController(settings, asSource: false, now: { fakeNow },
                                     wakeDisplay: { wakeCount += 1 }, onSendControl: { sent.append($0) })

        ctl.testReceive(.nudge(at: CGPoint(x: 0, y: 400), side: .left, progress: 0.2))
        ctl.testReceive(.nudge(at: CGPoint(x: 0, y: 400), side: .left, progress: 0.49))
        check(wakeCount == 0, "Controller: low-progress nudges do not wake target display")

        for i in 0..<20 {
            fakeNow += 12_000_000
            ctl.testReceive(.nudge(at: CGPoint(x: 0, y: 400), side: .left, progress: 0.55 + Double(i) * 0.02))
        }
        check(wakeCount == 1, "Controller: burst of 20 high-progress nudges wakes display exactly once (got \(wakeCount))")

        fakeNow += 50_000_000
        ctl.testReceive(.enter(at: CGPoint(x: 0, y: 400), side: .left, epoch: 1))
        check(ctl.isDriven && wakeCount == 1, "Controller: enter 50 ms after nudge enters driven state without double-waking")

        for i in 1...500 {
            fakeNow += 10_000_000
            let x = 20.0 + Double(i % 200)
            ctl.testReceive(.move(epoch: 1, seq: UInt32(i), sumX: x, sumY: 0, flags: 0, buttons: 0))
        }
        check(ctl.isDriven && wakeCount == 1, "Controller: 500 move events spanning 5 s never trigger a display wake")

        sent.removeAll()
        ctl.testReceive(.releaseAll(epoch: 1))
        fakeNow += 2 * sec
        ctl.testReceive(.enter(at: CGPoint(x: 0, y: 10), side: .left, epoch: 2))
        check(ctl.isDriven && wakeCount == 2, "Controller: enter >= 1 s later wakes display (got \(wakeCount))")
        ctl.testReceive(.move(epoch: 2, seq: 1, sumX: -50, sumY: 0, flags: 0, buttons: 0))
        check(ctl.isDriven && sent.isEmpty, "Controller target exitHit: moving off edge in top-left corner dead zone does not leave")
        ctl.testReceive(.move(epoch: 2, seq: 2, sumX: -50, sumY: 390, flags: 0, buttons: 0))
        ctl.testReceive(.move(epoch: 2, seq: 3, sumX: -100, sumY: 390, flags: 0, buttons: 0))
        let leftCleanly = !ctl.isDriven && sent.contains { if case .leave = $0 { return true }; return false }
        check(leftCleanly, "Controller target exitHit: moving off edge outside corner dead zone sends .leave")

        fakeNow += 200_000_000
        ctl.testReceive(.enter(at: CGPoint(x: 0, y: 400), side: .left, epoch: 3))
        check(ctl.isDriven && wakeCount == 2, "Controller: re-enter 200 ms later is throttled")
        ctl.testReceive(.releaseAll(epoch: 3))
    }

    private static func testSessionTransitions() {
        print("— SessionState transitions (lock, fast user switching, screensaver)")
        var st = SessionState()
        check(!st.isBlocked, "initial SessionState is not blocked")

        check(st.setSessionActive(false) && st.isBlocked, "session resign blocks and requests release")
        check(!st.setSessionActive(true) && !st.isBlocked, "session become-active unblocks")

        check(st.setScreenSaverActive(true) && st.isBlocked, "screensaver didstart blocks and requests release")
        check(!st.setScreenSaverActive(false) && !st.isBlocked, "screensaver didstop unblocks")

        _ = st.setScreenSaverActive(true)
        _ = st.setScreenLocked(true)
        _ = st.setScreenSaverActive(false)
        check(st.isBlocked, "screensaver didstop does NOT unblock while screen is still locked")
        _ = st.setScreenLocked(false)
        check(!st.isBlocked, "screen unlock unblocks after screensaver already stopped")

        // Overlapping Sonoma/Touch-ID quirk: screensaver -> lock -> unlock WITHOUT didstop
        _ = st.setScreenSaverActive(true)
        _ = st.setScreenLocked(true)
        _ = st.setScreenLocked(false)
        check(!st.isBlocked, "screen unlock clears stale screensaver blocker if didstop was omitted")

        _ = st.setSessionActive(false)
        _ = st.setScreenLocked(true)
        _ = st.setScreenLocked(false)
        check(st.isBlocked, "screen unlock does NOT unblock while session is still resigned")
        _ = st.setSessionActive(true)
        check(!st.isBlocked, "session become-active unblocks once lock is also cleared")

        print("— Controller release on session resign & screensaver (both sides)")
        let suiteName = "com.personal.glide.reltest.session.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite for session test")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults, pairingStore: NullPairingStore())
        let sec: UInt64 = 1_000_000_000
        var fakeNow: UInt64 = 100 * sec

        var sourceSent: [Msg] = []
        var targetSent: [Msg] = []
        var targetWakes = 0

        let source = makeTestController(settings, asSource: true, now: { fakeNow },
                                        onSendControl: { sourceSent.append($0) })
        let target = makeTestController(settings, asSource: false, now: { fakeNow },
                                        wakeDisplay: { targetWakes += 1 }, onSendControl: { targetSent.append($0) })

        func deliverSourceToTarget() {
            let batch = sourceSent
            sourceSent.removeAll()
            for m in batch { target.testReceive(m) }
        }
        func deliverTargetToSource() {
            let batch = targetSent
            targetSent.removeAll()
            for m in batch { source.testReceive(m) }
        }

        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        target.testReceive(.key(kind: 0, keycode: 0, flags: 0, autorepeat: false))
        target.testReceive(.key(kind: 2, keycode: 55, flags: CGEventFlags.maskCommand.rawValue, autorepeat: false))
        target.testReceive(.button(type: CGEventType.leftMouseDown.rawValue, button: 0, flags: 0, seq: 1, sumX: 10, sumY: 0))
        check(source.isControllingRemote && target.isDriven && target.testHeldInputCount == 3,
              "both sides active with 3 held inputs on target before session resign")

        target.testSetSessionActive(false)
        let targetSentLeaveOnResign = targetSent.contains { if case .leave(at: nil, side: _, epoch: _) = $0 { return true }; return false }
        check(!target.isDriven && target.testHeldInputCount == 0 && targetSentLeaveOnResign,
              "target session resign drops driven state, releases all held inputs, and sends .leave")
        deliverTargetToSource()
        check(!source.isControllingRemote,
              "source receives target's .leave and cleanly exits remote control")

        let wakesBefore = targetWakes
        fakeNow += 5 * sec
        target.testReceive(.nudge(at: CGPoint(x: 0, y: 450), side: .left, progress: 0.9))
        check(targetWakes == wakesBefore, "target ignores high-progress nudge (no wake) while session resigned")
        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        check(!target.isDriven && targetWakes == wakesBefore,
              "target refuses .enter without waking display while session resigned")
        deliverTargetToSource()
        check(!source.isControllingRemote, "source exits remote after refused .enter")

        target.testSetSessionActive(true)
        fakeNow += 2 * sec
        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        check(source.isControllingRemote && target.isDriven && targetWakes == wakesBefore + 1,
              "after session becomes active again, target accepts .enter and wakes display")

        target.testReceive(.key(kind: 0, keycode: 12, flags: 0, autorepeat: false))
        source.testSetScreenSaverActive(true)
        let sourceSentReleaseOnSaver = sourceSent.contains { if case .releaseAll = $0 { return true }; return false }
        check(!source.isControllingRemote && sourceSentReleaseOnSaver && !source.testCanStartRemote(),
              "source screensaver start exits remote, blocks canStartRemote, and sends .releaseAll")
        deliverSourceToTarget()
        check(!target.isDriven && target.testHeldInputCount == 0,
              "target receives source's .releaseAll, stops being driven, and releases held keys")

        source.testSetScreenSaverActive(false)
        check(source.testCanStartRemote(), "source screensaver stop restores canStartRemote")

        fakeNow += 2 * sec
        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        check(source.isControllingRemote && target.isDriven, "active session before source session resign")
        source.testSetSessionActive(false)
        check(!source.isControllingRemote && !source.testCanStartRemote(),
              "source session resign exits remote and blocks canStartRemote")
        deliverSourceToTarget()
        check(!target.isDriven, "target stops being driven after source session resign")
        source.testSetSessionActive(true)
        check(source.testCanStartRemote(), "source session become-active restores canStartRemote")

        fakeNow += 2 * sec
        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        target.testReceive(.button(type: CGEventType.rightMouseDown.rawValue, button: 1, flags: 0, seq: 1, sumX: 5, sumY: 0))
        target.testSetScreenSaverActive(true)
        check(!target.isDriven && target.testHeldInputCount == 0 && !target.testCanStartRemote(),
              "target screensaver start releases held inputs, exits driven, and blocks canStartRemote")
        deliverTargetToSource()
        check(!source.isControllingRemote, "source exits remote cleanly when target starts screensaver")

        let wakesBeforeSaver = targetWakes
        fakeNow += 2 * sec
        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        deliverSourceToTarget()
        check(!target.isDriven && targetWakes == wakesBeforeSaver,
              "target refuses .enter without waking while screensaver is active")
        deliverTargetToSource()
        check(!source.isControllingRemote, "source exits remote after screensaver-refused .enter")
        target.testSetScreenSaverActive(false)
        check(target.testCanStartRemote(), "target screensaver stop restores eligibility")
    }

    private static func testDragResetsLastClick() {
        print("— Drag past doubleClickSlop resets lastClick")
        let suiteName = "com.personal.glide.reltest.drag.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite for drag test")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, pairingStore: NullPairingStore())
        let sec: UInt64 = 1_000_000_000
        var fakeNow: UInt64 = 50 * sec
        let target = makeTestController(settings, asSource: false, now: { fakeNow }, onSendControl: { _ in })

        target.testReceive(.enter(at: CGPoint(x: 0, y: 400), side: .left, epoch: 1))
        target.testReceive(.button(type: CGEventType.leftMouseDown.rawValue, button: 0, flags: 0,
                                   seq: 1, sumX: 100, sumY: 0))
        check(target.testLastClickCount == 1, "initial mouse down starts at clickCount 1")

        fakeNow += 50_000_000
        target.testReceive(.button(type: CGEventType.leftMouseUp.rawValue, button: 0, flags: 0,
                                   seq: 2, sumX: 100, sumY: 0))
        fakeNow += 50_000_000
        target.testReceive(.button(type: CGEventType.leftMouseDown.rawValue, button: 0, flags: 0,
                                   seq: 3, sumX: 102, sumY: 1))
        check(target.testLastClickCount == 2, "second click within doubleClickSlop increments clickCount to 2")

        fakeNow += 20_000_000
        target.testReceive(.move(epoch: 1, seq: 4, sumX: 140, sumY: 0, flags: 0, buttons: 1))
        check(target.testLastClickCount == nil, "dragging past doubleClickSlop resets lastClick to nil")

        fakeNow += 20_000_000
        target.testReceive(.button(type: CGEventType.leftMouseUp.rawValue, button: 0, flags: 0,
                                   seq: 5, sumX: 140, sumY: 0))
        fakeNow += 20_000_000
        target.testReceive(.button(type: CGEventType.leftMouseDown.rawValue, button: 0, flags: 0,
                                   seq: 6, sumX: 102, sumY: 1))
        check(target.testLastClickCount == 1, "click immediately after drag starts at clickCount 1 instead of double-clicking")
    }

    private static func testCursorLockedAndResetSync() {
        print("— cursorLocked & resetSync")
        check(Controller.canStartRemote(enabled: true, connected: true, driven: false, screenLocked: false,
                                        hasPeerDisplays: true, cursorLocked: false),
              "canStartRemote returns true when cursorLocked is false")
        check(!Controller.canStartRemote(enabled: true, connected: true, driven: false, screenLocked: false,
                                         hasPeerDisplays: true, cursorLocked: true),
              "canStartRemote returns false when cursorLocked is true")

        let suiteName = "com.personal.glide.reltest.lock.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite for cursorLocked test")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, pairingStore: NullPairingStore())
        check(!settings.cursorLocked, "Settings.cursorLocked defaults to false")

        let fakeNow: UInt64 = 10_000_000_000
        var sourceSent: [Msg] = []
        var targetSent: [Msg] = []
        let source = makeTestController(settings, asSource: true, now: { fakeNow },
                                        onSendControl: { sourceSent.append($0) })
        let target = makeTestController(settings, asSource: false, now: { fakeNow },
                                        onSendControl: { targetSent.append($0) })

        check(source.testCanStartRemote(), "source can start remote before cursorLocked")
        settings.cursorLocked = true
        check(!source.testCanStartRemote(), "cursorLocked blocks Controller.testCanStartRemote")
        check(settings.crossingSettings.cursorLocked, "crossingSettings exposes cursorLocked")
        settings.cursorLocked = false
        check(source.testCanStartRemote(), "clearing cursorLocked restores testCanStartRemote")

        source.testEnterRemote(side: .right, at: CGPoint(x: 0, y: 450))
        for m in sourceSent { target.testReceive(m) }
        sourceSent.removeAll()
        targetSent.removeAll()
        check(source.isControllingRemote && target.isDriven, "active remote and driven states before resetSync")

        source.resetSync()
        check(!source.isControllingRemote, "resetSync synchronously exits remote state")
        let sentRelease = sourceSent.contains { if case .releaseAll = $0 { return true }; return false }
        check(sentRelease, "resetSync sends .releaseAll when exiting remote state")

        target.resetSync()
        check(!target.isDriven, "resetSync synchronously exits driven state")
        let sentLeave = targetSent.contains { if case .leave = $0 { return true }; return false }
        check(sentLeave, "resetSync sends .leave when exiting driven state")
    }

    private static func testVisualAlignSession() {
        print("— Visual alignment session state machine")
        check(!Controller.canStartRemote(enabled: true, connected: true, driven: false, screenLocked: false,
                                         hasPeerDisplays: true, cursorLocked: false, aligning: true),
              "canStartRemote returns false while aligning")

        let suiteName = "com.personal.glide.reltest.align.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite for visual align test")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults, pairingStore: NullPairingStore())
        let fakeNow: UInt64 = 20_000_000_000
        var sourceSent: [Msg] = []
        var targetSent: [Msg] = []
        var targetWakes = 0

        let source = makeTestController(settings, asSource: true, now: { fakeNow },
                                        onSendControl: { sourceSent.append($0) })
        let target = makeTestController(settings, asSource: false, now: { fakeNow },
                                        wakeDisplay: { targetWakes += 1 },
                                        onSendControl: { targetSent.append($0) })
        source.testSetPeerSupportsVisualAlign(true)
        target.testSetPeerSupportsVisualAlign(true)

        // Start visual align on source: exits remote/driven, enters .initiator, sends .align(true, nil)
        source.testStartVisualAlign()
        check(source.isAligning && source.visualAlignRole == .initiator, "initiator enters .initiator align role")
        check(!source.testCanStartRemote(), "initiator blocks remote crossing while aligning")
        check(sourceSent.count == 1 && {
            if case .align(active: true, side: nil) = sourceSent[0] { return true }
            return false
        }(), "initiator sends .align(active: true, side: nil)")

        // Deliver to target: enters .target, wakes display, blocks crossing
        for m in sourceSent { target.testReceive(m) }
        sourceSent.removeAll()
        check(target.isAligning && target.visualAlignRole == .target, "peer enters .target align role")
        check(targetWakes == 1, "peer wakes display when entering visual align target mode")
        check(!target.testCanStartRemote(), "peer blocks remote crossing while aligning")

        // Hover updates deduplicate identical sides and forward changes
        source.testUpdateVisualAlignHover(side: .right)
        source.testUpdateVisualAlignHover(side: .right)
        check(sourceSent.count == 1 && {
            if case .align(active: true, side: .right) = sourceSent[0] { return true }
            return false
        }(), "initiator sends .align(true, .right) once per side change")
        for m in sourceSent { target.testReceive(m) }
        sourceSent.removeAll()
        check(target.testAlignHoveredSide == .right && targetWakes == 1,
              "peer updates hovered side to .right without re-waking display")

        // Commit alignment: sends .layout + .align(false, nil), both Macs adopt exact mirrored offset and exit align
        source.testCommitVisualAlign(side: .right, at: CGPoint(x: 1439, y: 650))
        check(!source.isAligning && source.testCanStartRemote(), "commit exits align mode and restores crossing on initiator")
        let expectedOffset = CGPoint(x: 1440, y: (650 - 982.0 / 2.0).rounded()) // (1440, 159)
        check(source.arrangement.layout.offset == expectedOffset,
              "initiator adopts exact visually aligned offset (got \(String(describing: source.arrangement.layout.offset)))")
        let sentLayout = sourceSent.contains { if case .layout = $0 { return true }; return false }
        let sentAlignOff = sourceSent.contains { if case .align(active: false, side: nil) = $0 { return true }; return false }
        check(sentLayout && sentAlignOff, "commit sends both .layout and .align(false, nil)")

        for m in sourceSent { target.testReceive(m) }
        sourceSent.removeAll()
        check(!target.isAligning && target.testCanStartRemote(), "peer exits align mode on .align(false, nil)")
        check(target.arrangement.layout.offset == CGPoint(x: -expectedOffset.x, y: -expectedOffset.y),
              "peer adopts exact mirrored offset (got \(String(describing: target.arrangement.layout.offset)))")

        // Cancel from peer side notifies initiator and dismisses both
        source.testStartVisualAlign()
        for m in sourceSent { target.testReceive(m) }
        sourceSent.removeAll()
        targetSent.removeAll()
        target.testCancelVisualAlign(notifyPeer: true)
        check(!target.isAligning, "peer cancel clears target align role")
        for m in targetSent { source.testReceive(m) }
        check(!source.isAligning, "peer cancel propagates .align(false, nil) and clears initiator")

        // Legacy peer without PeerCaps.visualAlign: initiator still aligns locally without sending .align
        source.testSetPeerSupportsVisualAlign(false)
        sourceSent.removeAll()
        source.testStartVisualAlign()
        source.testUpdateVisualAlignHover(side: .left)
        let anyAlignSent = sourceSent.contains { if case .align = $0 { return true }; return false }
        check(source.isAligning && !anyAlignSent, "legacy peer without visualAlign cap never receives .align messages")
        source.testCancelVisualAlign(notifyPeer: true)
        let anyAlignCancelSent = sourceSent.contains { if case .align = $0 { return true }; return false }
        check(!source.isAligning && !anyAlignCancelSent, "cancelling against legacy peer never sends .align")
    }

    private static func makeTestController(_ settings: Settings, asSource: Bool, now: @escaping () -> UInt64,
                                           wakeDisplay: @escaping () -> Void = {},
                                           onSendControl: @escaping (Msg) -> Void) -> Controller {
        let small = r(0, 0, 1440, 900), big = r(0, 0, 1512, 982)
        return Controller.makeForTesting(
            settings: settings, local: [asSource ? small : big], peer: [asSource ? big : small],
            offset: CGPoint(x: asSource ? 1440 : -1440, y: 0),
            wakeDisplay: wakeDisplay, now: now, onSendControl: onSendControl)
    }

    private final class NullPairingStore: PairingStoring {
        func read() throws -> String? { nil }
        func write(_ code: String) throws {}
        func delete() throws {}
    }
}
