import CoreGraphics
import Foundation

enum GeoTest: TestGeometry {
    static func run() -> Never {
        var tally = TestTally()
        func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

        print("— Before arranging (learning from the edge pushed)")
        check(Displays.outerEdgeHit(CGPoint(x: 1439, y: 450), side: .right, one) != nil, "right edge of a single display is a link edge")
        check(Displays.outerEdgeHit(CGPoint(x: 1439, y: 450), side: .right, sideBySide) == nil, "seam between two displays is not a link edge")
        check(Displays.outerEdgeHit(CGPoint(x: 2559, y: 100), side: .right, stepped) == nil,
              "the step beside a taller monitor is not a link edge (only the outermost display is)")
        check(Displays.outerEdgeHit(CGPoint(x: 4071, y: 900), side: .right, stepped) != nil, "outermost display's edge is the link edge")
        check(Displays.crossing(from: CGPoint(x: 1438.6, y: 0), to: CGPoint(x: 1438.8, y: -2), side: .right, one) == nil,
              "moving up in the top-right corner doesn't cross the right edge")
        check(Displays.crossing(from: CGPoint(x: 1439, y: 450), to: CGPoint(x: 1443, y: 450), side: .right, one) != nil,
              "moving right through the right edge crosses it")
        let slid = Displays.clamp(CGPoint(x: 1448, y: -1), sideBySide)
        check(slid.x == 1448 && slid.y == 0, "sliding along the top edge crosses the display seam (got \(slid))")
        check(Displays.outermost(.top, sideBySide) == sideBySide[0], "ties pick the main display deterministically")

        print("— Arrangement: one display each")
        var a = Layout(local: one, peer: laptop, offset: nil)
        a.offset = a.learned(side: .right, at: CGPoint(x: 1439, y: 300))
        check(a.offset != nil && !overlaps(a), "learning from the right edge places the other Mac flush on the right")
        if let h = a.edgeHops(at: CGPoint(x: 1439, y: 300)).first {
            check(h.side == .right && h.to.x == 0, "pushing right lands on the other Mac's left edge (got \(h.to))")
            check(abs(h.to.y - 491) < 2, "the facing display is centred where you pushed (landed y \(h.to.y))")
            let back = mirror(a).crossing(from: CGPoint(x: 0, y: h.to.y), to: CGPoint(x: -3, y: h.to.y))
            check(back?.side == .left && back.map { abs($0.to.y - 300) < 1 && $0.to.x == 1439 } == true,
                  "going back left returns to the same spot (got \(String(describing: back?.to)))")
        } else { check(false, "pushing right reaches the other Mac") }
        check(a.edgeHops(at: CGPoint(x: 0, y: 300)).isEmpty, "the far (left) edge leads nowhere")
        check(a.edgeHops(at: CGPoint(x: 1439, y: 0)).count <= 1, "top-right corner hops through at most one edge")

        print("— Arrangement: stacked monitors on this Mac")
        var s = Layout(local: stacked, peer: [r(0, 0, 1440, 2000)], offset: nil)
        s.offset = s.snapped(CGPoint(x: 1800, y: -1000))
        if let o = s.offset {
            check(!overlaps(s), "tall Mac on the right doesn't overlap the stack (offset \(o))")
            check(o.x == 1720, "it sits flush against the wider (upper) monitor")
            check(!s.edgeHops(at: CGPoint(x: 1719, y: -500)).isEmpty, "upper monitor's right edge leads to it")
            check(s.edgeHops(at: CGPoint(x: 1511, y: 500)).isEmpty,
                  "lower laptop's right edge doesn't (there's a gap, like between your own displays)")
            check(!s.linkEdges().isEmpty, "the link edge is drawn")
        } else { check(false, "snapping beside a stack") }

        print("— Arrangement: stepped monitor + laptop on this Mac")
        var st = Layout(local: stepped, peer: laptop, offset: nil)
        st.offset = st.placed(on: .right)
        check(st.offset?.x == 4072, "placed right of the laptop, the outermost display")
        check(st.edgeHops(at: CGPoint(x: 2559, y: 100)).isEmpty, "the big monitor's exposed step doesn't lead to it")
        check(!st.edgeHops(at: CGPoint(x: 4071, y: 950)).isEmpty, "the laptop's right edge does")

        print("— Arrangement: two displays on the other Mac")
        var t = Layout(local: one, peer: peerTwo, offset: nil)
        t.offset = t.learned(side: .right, at: CGPoint(x: 1439, y: 450))
        if let h = t.edgeHops(at: CGPoint(x: 1439, y: 450)).first {
            check(h.to.x == -1920, "pushing right enters the other Mac's left-hand monitor, not its main display (x \(h.to.x))")
            let m = mirror(t)
            check(m.crossing(from: CGPoint(x: -1920, y: h.to.y), to: CGPoint(x: -1925, y: h.to.y)) != nil,
                  "and leaving that monitor's left edge comes back")
            check(m.crossing(from: CGPoint(x: 0, y: 400), to: CGPoint(x: -3, y: 400)) == nil,
                  "the other Mac's seam between its own displays stays a seam")
        } else { check(false, "entering a two-display Mac") }

        print("— Snapping")
        var anyAsym = false
        for o in [CGPoint(x: 1500, y: 40), CGPoint(x: 200, y: -700), CGPoint(x: -1300, y: 600), CGPoint(x: 700, y: 950),
                  CGPoint(x: 900, y: 300), CGPoint(x: 1437, y: 897)] {
            for local in [one, stacked, stepped] {
                for peer in [laptop, peerTwo] {
                    let l = Layout(local: local, peer: peer, offset: nil)
                    guard let snap = l.snapped(o) else { check(false, "snapped \(o)"); continue }
                    var placed = l; placed.offset = snap
                    if overlaps(placed) || placed.linkEdges().isEmpty { check(false, "snap of \(o) is flush and reachable"); continue }
                    if mirror(l).snapped(neg(o)) != neg(snap) { anyAsym = true }
                }
            }
        }
        check(!anyAsym, "both Macs snap a drag to the same arrangement")
        var moved = Layout(local: one, peer: laptop, offset: nil)
        moved.offset = moved.placed(on: .right)
        let wasOn = moved.flushSide()
        check(wasOn == .right, "the arrangement knows which side the other Mac is on")
        moved.local = sideBySide
        if let fixed = moved.resettled(wasOn: wasOn) {
            moved.offset = fixed
            check(!overlaps(moved) && fixed.x == 2880, "plugging in a monitor pushes the other Mac out beyond it (got \(fixed))")
        } else { check(false, "re-settling after a display change") }
        var unplug = Layout(local: sideBySide, peer: laptop, offset: nil)
        unplug.offset = unplug.placed(on: .right)
        let side2 = unplug.flushSide()
        unplug.local = one
        check(unplug.resettled(wasOn: side2)?.x == 1440, "unplugging it pulls the other Mac back in")

        print("— Landing")
        let land = Layout.landing(CGPoint(x: 0, y: 5000), side: .left, laptop, inset: 6)
        check(land == CGPoint(x: 6, y: 981), "arrivals are clamped onto a display and inset from the edge (got \(land))")

        print("— Wire")
        let msgs: [Msg] = [
            .displays([DisplayInfo(rect: r(-1920, -100, 1920, 1080), name: "LG UltraFine"), DisplayInfo(rect: r(0, 0, 1512, 982), name: "Built-in")]),
            .layout(offset: CGPoint(x: -1440, y: 12), stamp: 1_765_000_000_123), .layout(offset: nil, stamp: 7),
            .align(active: true, side: nil), .align(active: true, side: .left), .align(active: true, side: .right),
            .align(active: true, side: .top), .align(active: true, side: .bottom), .align(active: false, side: nil),
            .enter(at: CGPoint(x: 0, y: 491), side: .left, epoch: 9), .leave(at: nil, side: .right, epoch: 9),
            .leave(at: CGPoint(x: 1433, y: 300), side: .right, epoch: 10),
        ]
        let same = msgs.allSatisfy { m in (try? Msg.decode(m.encode())).map { "\($0)" == "\(m)" } ?? false }
        check(same, "display, arrangement, and align messages round-trip exactly")
        let badAlign = Data([11, 1, 9]) // tag=align, active=true, invalid side=9
        check((try? Msg.decode(badAlign)) == nil, "align message with invalid side byte is rejected")

        print("— Visual alignment (exact flush without magnetic pull)")
        let bigMon = [r(0, 0, 2560, 1440)]
        let mbp16 = [r(0, 0, 1728, 1117)]
        var va = Layout(local: bigMon, peer: mbp16, offset: nil)
        // Aim 30pt above bottom-flush (within magnetic pull of 67pt): visuallyAligned must NOT snap it away.
        let aimY: CGFloat = 1440 - 1117 - 30 + 1117 / 2.0 // 851.5 -> expected o.y = 293 (bottom-flush would be 323)
        if let o = va.visuallyAligned(side: .right, at: CGPoint(x: 2559, y: aimY)) {
            va.offset = o
            check(o == CGPoint(x: 2560, y: 293), "visual align preserves exact offset without magnetic edge snap (got \(o))")
            check(!overlaps(va) && !va.linkEdges().isEmpty, "visually aligned layout is non-overlapping with a valid crossing edge")
            check(va.flushSide() == .right, "flushSide recognizes exact visually aligned offset")
            if let hop = va.edgeHops(at: CGPoint(x: 2559, y: aimY)).first {
                check(abs(hop.to.y - 1117 / 2.0) <= 1, "crossing at the laser line lands right on the peer centerline (got \(hop.to))")
            } else { check(false, "crossing at the visually aligned laser line succeeds") }
        } else { check(false, "visuallyAligned right side returns an offset") }
        // Low laptop near bottom-right corner (like a laptop on a desk beside a tall raised monitor)
        if let oLow = va.visuallyAligned(side: .right, at: CGPoint(x: 2559, y: 1320)) {
            va.offset = oLow
            check(oLow.x == 2560 && abs(oLow.y - (1320 - 558.5).rounded()) <= 1,
                  "low laptop beside tall monitor aligns cleanly near bottom edge (got \(oLow))")
            if let hop = va.edgeHops(at: CGPoint(x: 2559, y: 1320)).first {
                check(abs(hop.to.y - 558.5) <= 1, "low laptop crossing hits peer midY (got \(hop.to))")
            } else { check(false, "low laptop crossing succeeds") }
        } else { check(false, "low laptop visual alignment") }
        // Vertical (top/bottom) visual alignment
        if let oTop = va.visuallyAligned(side: .top, at: CGPoint(x: 1100, y: 0)) {
            va.offset = oTop
            check(oTop == CGPoint(x: 236, y: -1117), "top visual alignment centers peer X on laser (got \(oTop))")
            check(va.flushSide() == .top, "flushSide recognizes top visual alignment")
        } else { check(false, "top visual alignment") }
        // Multi-display peer: aligns against facing (outermost opposite) display
        var vaPeer2 = Layout(local: bigMon, peer: peerTwo, offset: nil)
        if let o = vaPeer2.visuallyAligned(side: .right, at: CGPoint(x: 2559, y: 700)) {
            vaPeer2.offset = o
            // peerTwo leftmost display is (-1920, -100, 1920, 1080) with midY = 440 -> o.y = 700 - 440 = 260, o.x = 2560 - (-1920) = 4480
            check(o == CGPoint(x: 4480, y: 260), "multi-display peer visual align targets facing display centerline (got \(o))")
        } else { check(false, "multi-display peer visual align") }

        // A laptop with a big monitor above it, and a second laptop dropped just to the
        // right of the first with a small gap. Both built-in displays should end up touching.
        let air = [r(0, 0, 1470, 956), r(-500, -1440, 2560, 1440)]
        let pro = Layout(local: one.map { _ in r(0, 0, 1512, 982) }, peer: air, offset: nil)
        if let s = pro.snapped(CGPoint(x: -1530, y: 0)) {
            var placed = pro; placed.offset = s
            check(s == CGPoint(x: -1470, y: 0), "a near-miss drop pulls the two laptops together (got \(s))")
            check(placed.linkEdges().count == 2, "then both the monitor's bottom and the laptops' shared side are crossing edges")
            check(mirror(pro).snapped(CGPoint(x: 1530, y: 0)) == neg(s), "and the other Mac snaps it the same way")
        } else { check(false, "snapping beside a laptop under a monitor") }
        // Dropping slightly low beside the other laptop under an overhanging monitor should tuck
        // the two laptops together at y=0 instead of shoving the second Mac past the monitor.
        if let s = pro.snapped(CGPoint(x: 1412, y: 50)) {
            var placed = pro; placed.offset = s
            check(s == CGPoint(x: 1512, y: 0), "a slightly low drop tucks the laptops side by side (got \(s))")
            check(placed.linkEdges().count == 2, "and shares both the laptops' side and the monitor's bottom")
            check(mirror(pro).snapped(CGPoint(x: -1412, y: -50)) == neg(s), "and mirrors identically on the other Mac")
        } else { check(false, "snapping on the left of a laptop under a monitor") }

        print("— Keeping both Macs on one arrangement")
        // Two Macs exchange arrangements; `aClock`/`bClock` model wall clocks that disagree.
        func converge(aClock: UInt64, bClock: UInt64, aEdits: CGPoint?, bEdits: CGPoint?,
                      aStart: LayoutSync, bStart: LayoutSync) -> (LayoutSync, LayoutSync) {
            var a = aStart, b = bStart
            var toB: [LayoutSync] = [], toA: [LayoutSync] = []
            if let o = aEdits { a.set(o, now: aClock); toB.append(a) }
            if let o = bEdits { b.set(o, now: bClock); toA.append(b) }
            for _ in 0..<6 {
                let inB = toB, inA = toA
                toB = []; toA = []
                for m in inB where b.receive(m.offset.map(neg), stamp: m.stamp, theyWinTies: true) == .replyWithOurs {
                    toA.append(b)
                }
                for m in inA where a.receive(m.offset.map(neg), stamp: m.stamp, theyWinTies: false) == .replyWithOurs {
                    toB.append(a)
                }
            }
            return (a, b)
        }
        func agree(_ p: (LayoutSync, LayoutSync)) -> Bool { p.0.offset.map(neg) == p.1.offset && p.0.stamp == p.1.stamp }
        let old = LayoutSync(offset: CGPoint(x: 1512, y: 0), stamp: 5_000)
        let oldB = LayoutSync(offset: CGPoint(x: -1512, y: 0), stamp: 5_000)
        var res = converge(aClock: 1_000, bClock: 9_000, aEdits: CGPoint(x: 0, y: -982), bEdits: nil, aStart: old, bStart: oldB)
        check(agree(res) && res.1.offset == CGPoint(x: 0, y: 982),
              "a change on the Mac whose clock is behind still reaches the other Mac")
        res = converge(aClock: 7_000, bClock: 7_000, aEdits: CGPoint(x: 0, y: -982), bEdits: CGPoint(x: 0, y: -982),
                       aStart: old, bStart: oldB)
        check(agree(res), "simultaneous changes at the same millisecond end up the same on both Macs")
        res = converge(aClock: 7_000, bClock: 7_400, aEdits: CGPoint(x: 0, y: -982), bEdits: CGPoint(x: -1440, y: 10),
                       aStart: old, bStart: oldB)
        check(agree(res) && res.1.offset == CGPoint(x: -1440, y: 10), "of two changes, the later one wins on both Macs")
        var stale = LayoutSync(offset: CGPoint(x: 1512, y: 0), stamp: 9_000)
        check(stale.receive(CGPoint(x: 1, y: 1), stamp: 3_000, theyWinTies: true) == .replyWithOurs,
              "a Mac that gets an older arrangement answers with its own")
        // A corner drop that's equally close to two sides snaps the same way from both Macs.
        let cornerA = Layout(local: one, peer: one, offset: nil)
        if let s = cornerA.snapped(CGPoint(x: 1440 + 300, y: 900 + 300)) {
            check(mirror(cornerA).snapped(CGPoint(x: -1740, y: -1200)) == neg(s), "corner drops snap the same way on both Macs")
        } else { check(false, "corner drop snaps") }

        print("— Display metadata, name cache, and AirPlay/TV filtering")
        var nameCache: [CGDirectDisplayID: String] = [:]
        let awakeNames = Displays.resolveNames(
            ids: [1, 2],
            screenNames: [1: "Built-in Retina Display", 2: "Studio Display"],
            cache: &nameCache
        )
        check(awakeNames[1] == "Built-in Retina Display" && awakeNames[2] == "Studio Display",
              "resolveNames caches display names when NSScreen provides them")
        let asleepNames = Displays.resolveNames(ids: [1, 2, 3], screenNames: [:], cache: &nameCache)
        check(asleepNames[1] == "Built-in Retina Display" && asleepNames[2] == "Studio Display",
              "resolveNames retains cached names when NSScreen is empty (display sleep)")
        check(asleepNames[3] == "Display", "resolveNames falls back to \"Display\" for unseen IDs")

        let builtInMeta = DisplayMetadata(
            id: 1, rect: r(0, 0, 1512, 982), name: "Built-in Retina Display",
            isBuiltIn: true, isAsleep: false, isMirrored: false, isAirPlayOrTV: false
        )
        let lgMeta = DisplayMetadata(
            id: 2, rect: r(-2560, 0, 2560, 1440), name: "LG UltraFine",
            isBuiltIn: false, isAsleep: false, isMirrored: false, isAirPlayOrTV: false
        )
        let studioMeta = DisplayMetadata(
            id: 3, rect: r(1512, 0, 2560, 1440), name: "Studio Display",
            isBuiltIn: false, isAsleep: false, isMirrored: false, isAirPlayOrTV: false
        )
        let mirroredMeta = DisplayMetadata(
            id: 4, rect: r(0, 0, 1512, 982), name: "External Mirror",
            isBuiltIn: false, isAsleep: false, isMirrored: true, isAirPlayOrTV: false
        )
        let airPlayMeta = DisplayMetadata(
            id: 5, rect: r(4072, 0, 1920, 1080), name: "Living Room Apple TV",
            isBuiltIn: false, isAsleep: false, isMirrored: false, isAirPlayOrTV: true
        )
        let filtered = Displays.filterCrossingEligible([builtInMeta, lgMeta, studioMeta, mirroredMeta, airPlayMeta])
        check(filtered == [builtInMeta, lgMeta, studioMeta],
              "filterCrossingEligible excludes mirrored and AirPlay/TV displays while keeping desktop monitors")
        let fallbackOnly = Displays.filterCrossingEligible([airPlayMeta, mirroredMeta])
        check(fallbackOnly == [airPlayMeta],
              "filterCrossingEligible falls back to non-mirrored displays if all would be excluded")

        check(Displays.isAirPlayOrTVName("AirPlay")
              && Displays.isAirPlayOrTVName("Living Room Apple TV")
              && Displays.isAirPlayOrTVName("iPad (Sidecar)"),
              "isAirPlayOrTVName identifies AirPlay, Apple TV, and Sidecar displays")
        check(!Displays.isAirPlayOrTVName("Built-in Retina Display")
              && !Displays.isAirPlayOrTVName("Studio Display")
              && !Displays.isAirPlayOrTVName("LG UltraFine")
              && !Displays.isAirPlayOrTVName("DELL U2723QE"),
              "isAirPlayOrTVName never excludes normal desktop or built-in monitors")
        check(Displays.isVirtualAirPlayVendor(vendor: 0x0610, model: 0, isBuiltIn: false)
              && !Displays.isVirtualAirPlayVendor(vendor: 0x0610, model: 0xAE35, isBuiltIn: false)
              && !Displays.isVirtualAirPlayVendor(vendor: 0x0610, model: 0, isBuiltIn: true),
              "isVirtualAirPlayVendor is conservative for real Apple monitors and built-in displays")

        print("— Update versions")
        check(Updater.isNewer("0.2.1", than: "0.2.0") && Updater.isNewer("0.10.0", than: "0.9.9")
              && Updater.isNewer("1.0", than: "0.9") && !Updater.isNewer("0.2", than: "0.2.0")
              && !Updater.isNewer("0.1.9", than: "0.2.0"), "release versions compare numerically")
        check(!Updater.isNewer("1.0.4", than: "1.0.5-beta.1")
              && Updater.isNewer("1.0.5-beta.1", than: "1.0.4")
              && Updater.isNewer("1.0.5", than: "1.0.5-beta.1")
              && !Updater.isNewer("1.0.5-beta.1", than: "1.0.5")
              && Updater.isNewer("1.0.5-beta.2", than: "1.0.5-beta.1")
              && Updater.isNewer("1.0.5-beta.10", than: "1.0.5-beta.2")
              && Updater.isNewer("1.0.5-rc.1", than: "1.0.5-beta.9")
              && !Updater.isNewer("1.0.5-beta.1", than: "1.0.5-beta.1"),
              "prerelease versions follow SemVer 2.0.0 and never auto-downgrade to previous stable")

        tally.finish("geometry")
    }
}
