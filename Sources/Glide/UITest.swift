import Foundation

enum UITest {
    private static var tally = TestTally()

    static func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

    static func run() -> Never {
        tally = TestTally()
        spring()
        overlay()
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
}
