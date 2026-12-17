import Foundation

enum UITest {
    private static var tally = TestTally()

    static func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

    static func run() -> Never {
        tally = TestTally()
        spring()
        overlay()
        visualAlign()
        tally.finish("UI")
    }

    static func spring() {
        print("— Spring")
        // Exact analytical step so 60 Hz and 120 Hz differ only by floating-point rounding.
        func run(hz: Double, seconds: Double) -> Spring {
            var s = Spring()
            s.target = 1
            for _ in 0..<Int(seconds * hz) { s.step(1 / hz) }
            return s
        }
        let a = run(hz: 60, seconds: 0.1), b = run(hz: 120, seconds: 0.1)
        check(abs(a.value - b.value) < 1e-9, "60 Hz and 120 Hz give the same position (\(a.value) vs \(b.value))")
        let settled = run(hz: 120, seconds: 1)
        check(settled.value == 1 && settled.isSettled, "settles exactly on target within 1 s")

        var s = Spring()
        s.target = 1
        var peak = 0.0
        for _ in 0..<240 { s.step(1 / 120); peak = max(peak, s.value) }
        check(peak <= 1 + 1e-9, "critically damped: no overshoot")

        var big = Spring()
        big.target = 1
        big.step(10)
        check(big.value.isFinite && big.value < 1, "a 10 s frame is clamped (no jump, no blow-up)")

        var z = Spring()
        z.target = 1
        z.step(-1)
        check(z.value == 0, "negative dt is ignored")
    }

    static func visualAlign() {
        print("— Visual alignment geometry")
        let d0 = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let d1 = CGRect(x: 2560, y: 0, width: 1728, height: 1117)
        let single = [d0]
        check(VisualAlignGeometry.availableSides(for: 0, in: single) == Set(Side.allCases),
              "single display exposes all 4 edge zones")

        let sideBySide = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1440, height: 900)]
        check(VisualAlignGeometry.availableSides(for: 0, in: sideBySide) == [.left, .top, .bottom],
              "left display omits interior right seam")
        check(VisualAlignGeometry.availableSides(for: 1, in: sideBySide) == [.right, .top, .bottom],
              "right display omits interior left seam")

        let stacked = [CGRect(x: 0, y: -1080, width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        check(VisualAlignGeometry.availableSides(for: 0, in: stacked) == [.left, .right, .top],
              "upper stacked display omits interior bottom seam")
        check(VisualAlignGeometry.availableSides(for: 1, in: stacked) == [.left, .right, .bottom],
              "lower stacked display omits interior top seam")

        let all = Set(Side.allCases)
        check(VisualAlignGeometry.hoveredSide(at: CGPoint(x: 1280, y: 720), in: d0, availableSides: all, previousSide: nil) == nil,
              "center of display hovers no edge zone")
        check(VisualAlignGeometry.hoveredSide(at: CGPoint(x: 2540, y: 720), in: d0, availableSides: all, previousSide: nil) == .right,
              "cursor inside right strip hovers .right")
        check(VisualAlignGeometry.hoveredSide(at: CGPoint(x: 20, y: 720), in: d0, availableSides: all, previousSide: nil) == .left,
              "cursor inside left strip hovers .left")
        check(VisualAlignGeometry.hoveredSide(at: CGPoint(x: 1280, y: 20), in: d0, availableSides: all, previousSide: nil) == .top,
              "cursor inside top strip hovers .top")
        check(VisualAlignGeometry.hoveredSide(at: CGPoint(x: 1280, y: 1420), in: d0, availableSides: all, previousSide: nil) == .bottom,
              "cursor inside bottom strip hovers .bottom")

        // Sticky corner lock: sliding down the right strip into the bottom-right corner stays .right
        // even when closer to the bottom edge than the right edge!
        let cornerPt = CGPoint(x: 2560 - 30, y: 1440 - 10)
        check(VisualAlignGeometry.hoveredSide(at: cornerPt, in: d0, availableSides: all, previousSide: .right) == .right,
              "sticky corner lock keeps .right active near bottom-right corner")
        check(VisualAlignGeometry.hoveredSide(at: cornerPt, in: d0, availableSides: all, previousSide: nil) == .bottom,
              "entering corner from center picks nearest edge (.bottom)")
        let leftOfRightStrip = CGPoint(x: 2560 - 80, y: 1440 - 10)
        check(VisualAlignGeometry.hoveredSide(at: leftOfRightStrip, in: d0, availableSides: all, previousSide: .right) == .bottom,
              "leaving right strip width into bottom strip switches cleanly to .bottom")

        // Peer highlight axis & multi-display facing selection
        let peerDisplays = [d0, d1]
        let idleHL = VisualAlignGeometry.peerHighlight(for: nil, peerDisplays: peerDisplays)
        check(idleHL.displayIndex == nil && idleHL.axis == .both,
              "idle peer highlight lights both axes on all displays")
        let rightHL = VisualAlignGeometry.peerHighlight(for: .right, peerDisplays: peerDisplays)
        check(rightHL.displayIndex == 0 && rightHL.axis == .horizontal,
              "hovering local .right highlights peer's leftmost display and horizontal axis")
        let leftHL = VisualAlignGeometry.peerHighlight(for: .left, peerDisplays: peerDisplays)
        check(leftHL.displayIndex == 1 && leftHL.axis == .horizontal,
              "hovering local .left highlights peer's rightmost display and horizontal axis")
        let topHL = VisualAlignGeometry.peerHighlight(for: .top, peerDisplays: peerDisplays)
        check(topHL.displayIndex == 0 && topHL.axis == .vertical,
              "hovering local .top highlights peer's bottom-most display and vertical axis")

        // Nudging clamps cleanly inside display bounds
        let nudged = VisualAlignGeometry.nudgedPoint(CGPoint(x: 2550, y: 1435), side: .right, delta: 20, in: d0)
        check(nudged == CGPoint(x: 2550, y: 1439), "nudging past bottom edge clamps to display maxY - 1")
    }
}
