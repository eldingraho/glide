import CoreGraphics
import Foundation

extension UITest {
    static func overlay() {
        print("— Overlay")

        var state = EdgeFeedbackState()
        check(!state.update(progress: 0.10) && !state.isActive && state.spring.target == 0,
              "hysteresis: 0.10 below show threshold does not show")
        check(state.update(progress: 0.15) && state.isActive && state.spring.target == 0.15,
              "hysteresis: 0.15 reaches show threshold and activates")
        _ = state.step(0.05) // move value above 0 so retraction is observable
        check(state.update(progress: 0.07) && state.isActive && state.spring.target == 0.07,
              "hysteresis: 0.07 stays active above hide threshold")
        _ = state.update(progress: 0.04)
        check(!state.isActive && state.spring.target == 0,
              "hysteresis: 0.04 below hide threshold deactivates and targets 0")
        for _ in 0..<180 { _ = state.step(1.0 / 120) }
        check(state.isSettledAtRest && !state.isShowing,
              "hysteresis: settles to rest at 0 before ordering out")
        check(!state.update(progress: 0.10) && !state.isActive,
              "hysteresis: after hiding, 0.10 stays hidden until >= 0.15")

        var stale = EdgeFeedbackState()
        _ = stale.update(progress: 0.8)
        for _ in 0..<20 { _ = stale.step(1.0 / 120) }
        let beforeStale = stale.spring.value
        stale.retract()
        check(!stale.isActive && stale.spring.target == 0 && stale.spring.value == beforeStale && stale.isShowing && !stale.isSettledAtRest,
              "stale timeout retracts target to 0 without vanishing immediately")
        for _ in 0..<240 { _ = stale.step(1.0 / 120) }
        check(stale.isSettledAtRest && stale.spring.value == 0,
              "stale timeout settles cleanly to 0")

        var rm = EdgeFeedbackState()
        _ = rm.update(progress: 0.65, reduceMotion: true)
        check(rm.isActive && rm.spring.value == 0.65 && rm.spring.velocity == 0,
              "Reduce Motion snaps spring value straight to target")

        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 120, width: 1920, height: 1080)
        let ds = [primary, secondary]
        var allOnDisplay = true
        for style in [EdgeOverlayStyle.target, EdgeOverlayStyle.source] {
            for d in ds {
                let endPoints: [(Side, [CGPoint])] = [
                    (.left,   [CGPoint(x: d.minX, y: d.minY), CGPoint(x: d.minX, y: d.midY), CGPoint(x: d.minX, y: d.maxY - 1)]),
                    (.right,  [CGPoint(x: d.maxX - 1, y: d.minY), CGPoint(x: d.maxX - 1, y: d.midY), CGPoint(x: d.maxX - 1, y: d.maxY - 1)]),
                    (.top,    [CGPoint(x: d.minX, y: d.minY), CGPoint(x: d.midX, y: d.minY), CGPoint(x: d.maxX - 1, y: d.minY)]),
                    (.bottom, [CGPoint(x: d.minX, y: d.maxY - 1), CGPoint(x: d.midX, y: d.maxY - 1), CGPoint(x: d.maxX - 1, y: d.maxY - 1)]),
                ]
                for (side, pts) in endPoints {
                    for pt in pts {
                        guard let r = EdgeOverlayGeometry.windowRect(at: pt, side: side, style: style, displays: ds) else {
                            allOnDisplay = false
                            continue
                        }
                        let flush: Bool
                        switch side {
                        case .left: flush = r.minX == d.minX
                        case .right: flush = r.maxX == d.maxX
                        case .top: flush = r.minY == d.minY
                        case .bottom: flush = r.maxY == d.maxY
                        }
                        if !d.contains(r) || !flush { allOnDisplay = false }
                    }
                }
            }
        }
        check(allOnDisplay, "overlay window rect stays flush and fully on-display at edge ends for all four sides")

        check(EdgeOverlayGeometry.isEdgeEntry(at: CGPoint(x: 0, y: 450), side: .left, displays: [primary])
              && EdgeOverlayGeometry.isEdgeEntry(at: CGPoint(x: 1439, y: 450), side: .right, displays: [primary])
              && EdgeOverlayGeometry.isEdgeEntry(at: CGPoint(x: 720, y: 0), side: .top, displays: [primary])
              && EdgeOverlayGeometry.isEdgeEntry(at: CGPoint(x: 720, y: 899), side: .bottom, displays: [primary]),
              "edge crossings are classified as edge entries for breakthrough")
        check(!EdgeOverlayGeometry.isEdgeEntry(at: CGPoint(x: 720, y: 450), side: .left, displays: [primary]),
              "mid-screen ⌃⌥⌘L jump is classified as non-edge entry for halo")
    }
}
