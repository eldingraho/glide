import CoreGraphics

/// Keeps both Macs on one arrangement. Each change gets a stamp newer than anything this Mac has
/// seen (so a Mac whose clock runs behind can still make changes), the newer stamp wins, and a
/// Mac that receives an older arrangement answers with its own so the other one catches up.
/// Arrangements are adopted exactly as received, never re-snapped, so the two can't drift apart.
struct LayoutSync: Equatable {
    var offset: CGPoint?
    var stamp: UInt64

    enum Outcome: Equatable { case adopted, same, replyWithOurs }

    mutating func set(_ o: CGPoint?, now: UInt64) {
        offset = o
        stamp = max(now, stamp &+ 1)
    }

    /// Equal stamps with different arrangements break ties via `theyWinTies` (smaller device ID).
    mutating func receive(_ o: CGPoint?, stamp s: UInt64, theyWinTies: Bool) -> Outcome {
        if s == stamp && o == offset { return .same }
        if s > stamp || (s == stamp && theyWinTies) {
            offset = o
            stamp = s
            return .adopted
        }
        return .replyWithOurs
    }
}

struct DisplayInfo: Equatable {
    var rect: CGRect
    var name: String

    var isMain: Bool { rect.origin == .zero }
}

struct Layout: Equatable {
    /// Cached bitmask of convex (90°) outer corners of the local display union. Corners where two
    /// local displays meet (flat seams or concave interior corners) are excluded from dead zones.
    struct OuterCorners: OptionSet, Equatable {
        let rawValue: UInt8
        static let topLeft     = OuterCorners(rawValue: 1 << 0)
        static let topRight    = OuterCorners(rawValue: 1 << 1)
        static let bottomLeft  = OuterCorners(rawValue: 1 << 2)
        static let bottomRight = OuterCorners(rawValue: 1 << 3)
    }

    var local: [CGRect] {
        didSet { outerCorners = Self.computeOuterCorners(local) }
    }
    var peer: [CGRect]
    var offset: CGPoint?
    private(set) var outerCorners: [OuterCorners]

    init(local: [CGRect], peer: [CGRect], offset: CGPoint?) {
        self.local = local
        self.peer = peer
        self.offset = offset
        self.outerCorners = Self.computeOuterCorners(local)
    }

    static func computeOuterCorners(_ ds: [CGRect]) -> [OuterCorners] {
        func hasDisplay(_ x: CGFloat, _ y: CGFloat) -> Bool {
            Displays.display(at: CGPoint(x: x, y: y), ds) != nil
        }
        return ds.map { d in
            var c: OuterCorners = []
            if !hasDisplay(d.minX - 1, d.minY)
                && !hasDisplay(d.minX, d.minY - 1)
                && !hasDisplay(d.minX - 1, d.minY - 1) {
                c.insert(.topLeft)
            }
            if !hasDisplay(d.maxX, d.minY)
                && !hasDisplay(d.maxX - 1, d.minY - 1)
                && !hasDisplay(d.maxX, d.minY - 1) {
                c.insert(.topRight)
            }
            if !hasDisplay(d.minX - 1, d.maxY - 1)
                && !hasDisplay(d.minX, d.maxY)
                && !hasDisplay(d.minX - 1, d.maxY) {
                c.insert(.bottomLeft)
            }
            if !hasDisplay(d.maxX, d.maxY - 1)
                && !hasDisplay(d.maxX - 1, d.maxY)
                && !hasDisplay(d.maxX, d.maxY) {
                c.insert(.bottomRight)
            }
            return c
        }
    }

    @inline(__always)
    func displayIndex(at p: CGPoint) -> Int? {
        for i in local.indices where Displays.contains(local[i], p) { return i }
        return nil
    }

    @inline(__always)
    func isInCornerDeadZone(displayIndex i: Int, side: Side, along: CGFloat, deadZone: CGFloat) -> Bool {
        guard deadZone > 0 else { return false }
        let d = local[i]
        let c = outerCorners[i]
        switch side {
        case .left:
            return (c.contains(.topLeft) && along < d.minY + deadZone)
                || (c.contains(.bottomLeft) && along > d.maxY - deadZone)
        case .right:
            return (c.contains(.topRight) && along < d.minY + deadZone)
                || (c.contains(.bottomRight) && along > d.maxY - deadZone)
        case .top:
            return (c.contains(.topLeft) && along < d.minX + deadZone)
                || (c.contains(.topRight) && along > d.maxX - deadZone)
        case .bottom:
            return (c.contains(.bottomLeft) && along < d.minX + deadZone)
                || (c.contains(.bottomRight) && along > d.maxX - deadZone)
        }
    }

    @inline(__always)
    func isInCornerDeadZone(at p: CGPoint, side: Side, along: CGFloat? = nil, deadZone: CGFloat) -> Bool {
        guard deadZone > 0, let i = displayIndex(at: p) else { return false }
        let a = along ?? side.along(p)
        return isInCornerDeadZone(displayIndex: i, side: side, along: a, deadZone: deadZone)
    }

    func peerRects(at o: CGPoint) -> [CGRect] { peer.map { $0.offsetBy(dx: o.x, dy: o.y) } }
    var placedPeer: [CGRect] { offset.map(peerRects(at:)) ?? [] }

    static func bounds(_ rs: [CGRect]) -> CGRect { rs.reduce(CGRect.null) { $0.union($1) } }

    private static let tieTolerance: CGFloat = 0.5

    func hop(from d: CGRect, side: Side, along: CGFloat) -> CGPoint? {
        guard let o = offset else { return nil }
        let probe: CGPoint
        switch side {
        case .left: probe = CGPoint(x: d.minX - 1, y: along)
        case .right: probe = CGPoint(x: d.maxX, y: along)
        case .top: probe = CGPoint(x: along, y: d.minY - 1)
        case .bottom: probe = CGPoint(x: along, y: d.maxY)
        }
        if Displays.display(at: probe, local) != nil { return nil }
        for raw in peer {
            let minX = raw.minX + o.x, maxX = raw.maxX + o.x
            let minY = raw.minY + o.y, maxY = raw.maxY + o.y
            let v: CGPoint?
            switch side {
            case .left:
                v = abs(maxX - d.minX) <= EdgeTolerance.seam && along >= minY && along < maxY ? CGPoint(x: maxX - 1, y: along) : nil
            case .right:
                v = abs(minX - d.maxX) <= EdgeTolerance.seam && along >= minY && along < maxY ? CGPoint(x: minX, y: along) : nil
            case .top:
                v = abs(maxY - d.minY) <= EdgeTolerance.seam && along >= minX && along < maxX ? CGPoint(x: along, y: maxY - 1) : nil
            case .bottom:
                v = abs(minY - d.maxY) <= EdgeTolerance.seam && along >= minX && along < maxX ? CGPoint(x: along, y: minY) : nil
            }
            if let v { return CGPoint(x: v.x - o.x, y: v.y - o.y) }
        }
        return nil
    }

    func edgeHops(at p: CGPoint, cornerDeadZone: CGFloat = 0) -> [(side: Side, to: CGPoint)] {
        guard let i = displayIndex(at: p) else { return [] }
        let d = local[i]
        var out: [(Side, CGPoint)] = []
        for side in Side.allCases where side.isAtEdge(p, of: d) {
            let along = side.along(p)
            if !isInCornerDeadZone(displayIndex: i, side: side, along: along, deadZone: cornerDeadZone),
               let q = hop(from: d, side: side, along: along) { out.append((side, q)) }
        }
        return out
    }

    /// Crossing two edges at once at a corner returns nil.
    func crossing(from cur: CGPoint, to raw: CGPoint, cornerDeadZone: CGFloat = 0) -> (side: Side, to: CGPoint)? {
        guard let i = displayIndex(at: cur), Displays.display(at: raw, local) == nil else { return nil }
        let d = local[i]
        let inX = raw.x >= d.minX && raw.x < d.maxX
        let inY = raw.y >= d.minY && raw.y < d.maxY
        let side: Side
        if raw.x < d.minX && inY { side = .left }
        else if raw.x >= d.maxX && inY { side = .right }
        else if raw.y < d.minY && inX { side = .top }
        else if raw.y >= d.maxY && inX { side = .bottom }
        else { return nil }
        let along = side.along(raw)
        if isInCornerDeadZone(displayIndex: i, side: side, along: along, deadZone: cornerDeadZone) { return nil }
        return hop(from: d, side: side, along: along).map { (side, $0) }
    }

    static func landing(_ p: CGPoint, side: Side, _ ds: [CGRect], inset: CGFloat) -> CGPoint {
        let q = Displays.clamp(p, ds)
        guard let d = Displays.display(at: q, ds) else { return q }
        var r = q
        switch side {
        case .left: r.x = min(q.x + inset, d.maxX - 1)
        case .right: r.x = max(q.x - inset, d.minX)
        case .top: r.y = min(q.y + inset, d.maxY - 1)
        case .bottom: r.y = max(q.y - inset, d.minY)
        }
        return r
    }

    func linkEdges() -> [(CGPoint, CGPoint)] {
        guard offset != nil else { return [] }
        var out: [(CGPoint, CGPoint)] = []
        for d in local {
            for r in placedPeer {
                if abs(r.minX - d.maxX) <= EdgeTolerance.seam || abs(r.maxX - d.minX) <= EdgeTolerance.seam {
                    let lo = max(d.minY, r.minY), hi = min(d.maxY, r.maxY)
                    let x = abs(r.minX - d.maxX) <= EdgeTolerance.seam ? d.maxX : d.minX
                    if hi > lo { out.append((CGPoint(x: x, y: lo), CGPoint(x: x, y: hi))) }
                }
                if abs(r.minY - d.maxY) <= EdgeTolerance.seam || abs(r.maxY - d.minY) <= EdgeTolerance.seam {
                    let lo = max(d.minX, r.minX), hi = min(d.maxX, r.maxX)
                    let y = abs(r.minY - d.maxY) <= EdgeTolerance.seam ? d.maxY : d.minY
                    if hi > lo { out.append((CGPoint(x: lo, y: y), CGPoint(x: hi, y: y))) }
                }
            }
        }
        return out
    }

    func candidate(_ side: Side, near o: CGPoint) -> CGPoint? {
        guard let c = flush(side, near: o) else { return nil }
        let horizontal = side.isHorizontal
        let L = Layout.bounds(local), B = Layout.bounds(peer)
        let along = horizontal ? c.y : c.x
        let pull = max(40, 0.06 * (horizontal ? min(L.height, B.height) : min(L.width, B.width)))
        var best: (p: CGPoint, dist: CGFloat, pullDist: CGFloat)?
        for l in local {
            for r in peer {
                let (l0, l1, r0, r1) = horizontal ? (l.minY, l.maxY, r.minY, r.maxY) : (l.minX, l.maxX, r.minX, r.maxX)
                for t in [l0 - r0, l1 - r1, l1 - r0, l0 - r1] {
                    let pd = abs(t - along)
                    guard pd <= pull else { continue }
                    let target = horizontal ? CGPoint(x: c.x, y: t) : CGPoint(x: t, y: c.y)
                    guard let aligned = flush(side, near: target),
                          (horizontal ? aligned.y : aligned.x) == t.rounded() else { continue }
                    let d = hypot(aligned.x - o.x, aligned.y - o.y)
                    if let b = best {
                        if d > b.dist + Self.tieTolerance { continue }
                        if abs(d - b.dist) <= Self.tieTolerance && pd >= b.pullDist { continue }
                    }
                    best = (aligned, d, pd)
                }
            }
        }
        return best?.p ?? c
    }

    private func flush(_ side: Side, near o: CGPoint) -> CGPoint? {
        let L = Layout.bounds(local), B = Layout.bounds(peer)
        guard !L.isNull, !B.isNull else { return nil }
        let horizontal = side.isHorizontal
        var p = o
        if horizontal {
            let m = min(64, B.height, L.height)
            p.y = min(max(o.y, L.minY + m - B.maxY), L.maxY - m - B.minY).rounded()
        } else {
            let m = min(64, B.width, L.width)
            p.x = min(max(o.x, L.minX + m - B.maxX), L.maxX - m - B.minX).rounded()
        }
        var best: CGFloat?
        for l in local {
            for r in peer {
                let s = r.offsetBy(dx: horizontal ? 0 : p.x, dy: horizontal ? p.y : 0)
                let overlaps = horizontal ? min(l.maxY, s.maxY) > max(l.minY, s.minY)
                                          : min(l.maxX, s.maxX) > max(l.minX, s.minX)
                guard overlaps else { continue }
                switch side {
                case .right: best = max(best ?? -.infinity, l.maxX - s.minX)
                case .left: best = min(best ?? .infinity, l.minX - s.maxX)
                case .bottom: best = max(best ?? -.infinity, l.maxY - s.minY)
                case .top: best = min(best ?? .infinity, l.minY - s.maxY)
                }
            }
        }
        guard let b = best else { return nil }
        if horizontal { p.x = b.rounded() } else { p.y = b.rounded() }
        return p
    }

    /// The nearest valid arrangement to a proposed (e.g. dragged) position. Both Macs must pick
    /// the same one from their own point of view, so ties (a drop exactly at a corner) are broken
    /// by axis, which looks the same from either Mac, not by side, which is mirrored.
    func snapped(_ o: CGPoint) -> CGPoint? {
        var best: (p: CGPoint, dist: CGFloat, horizontal: Bool)?
        for side in Side.allCases {
            guard let c = candidate(side, near: o) else { continue }
            let dist = hypot(c.x - o.x, c.y - o.y)
            let horizontal = side.isHorizontal
            if let b = best {
                if dist > b.dist + Self.tieTolerance { continue }
                if abs(dist - b.dist) <= Self.tieTolerance && (b.horizontal || !horizontal) { continue }
            }
            best = (c, dist, horizontal)
        }
        return best?.p
    }

    func flushSide() -> Side? {
        guard let o = offset else { return nil }
        return Side.allCases.first { flush($0, near: o) == o }
    }

    func resettled(wasOn side: Side?) -> CGPoint? {
        guard let o = offset else { return nil }
        if let side, let c = flush(side, near: o) { return c }
        return snapped(o)
    }

    func learned(side: Side, at p: CGPoint) -> CGPoint? {
        guard let facing = Displays.outermost(side.opposite, peer) else { return nil }
        let o = side.isHorizontal
            ? CGPoint(x: 0, y: p.y - facing.midY)
            : CGPoint(x: p.x - facing.midX, y: 0)
        return candidate(side, near: o)
    }

    /// Exact flush placement that aligns the peer's facing display centerline with `p` along
    /// `side`, without magnetic edge-pull snapping so laser-aligned offsets stay true.
    func visuallyAligned(side: Side, at p: CGPoint) -> CGPoint? {
        guard let facing = Displays.outermost(side.opposite, peer) else { return nil }
        let o = side.isHorizontal
            ? CGPoint(x: 0, y: p.y - facing.midY)
            : CGPoint(x: p.x - facing.midX, y: 0)
        return flush(side, near: o) ?? candidate(side, near: o)
    }

    func placed(on side: Side) -> CGPoint? {
        guard let d = Displays.outermost(side, local) else { return nil }
        return learned(side: side, at: CGPoint(x: d.midX, y: d.midY))
    }
}
