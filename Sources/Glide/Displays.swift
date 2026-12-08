import AppKit
import CoreGraphics

struct DisplayMetadata: Equatable {
    let id: CGDirectDisplayID
    let rect: CGRect
    let name: String
    let isBuiltIn: Bool
    let isAsleep: Bool
    let isMirrored: Bool
    let isAirPlayOrTV: Bool

    var isMain: Bool { rect.origin == .zero }
    var crossingEligible: Bool { !isMirrored && !isAirPlayOrTV }
}

enum Displays {
    private static let nameCacheLock = NSLock()
    private static var cachedNames: [CGDirectDisplayID: String] = [:]

    static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func isAirPlayOrTVName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if lower.contains("airplay") || lower.contains("apple tv") || lower.contains("sidecar") {
            return true
        }
        if lower.contains("samsung tv") || lower.contains("lg tv") || lower.contains("sony tv") {
            return true
        }
        if lower == "tv" || lower.hasSuffix(" tv") || lower.contains(" tv ")
            || lower.contains(" tv(") || lower.contains(" tv (")
        {
            return true
        }
        return false
    }

    /// Real Apple external displays (Studio Display, Pro Display XDR, Cinema/Thunderbolt Display)
    /// also report Apple's vendor ID (0x0610) with non-zero model numbers, so only non-built-in
    /// displays with vendor 0x0610 and model 0 are classified as virtual here.
    static func isVirtualAirPlayVendor(vendor: UInt32, model: UInt32, isBuiltIn: Bool) -> Bool {
        guard !isBuiltIn else { return false }
        return vendor == 0x0610 && model == 0
    }

    /// If every non-mirrored display would be excluded (e.g. an AirPlay display is the sole screen),
    /// falls back to all non-mirrored displays so the user is never stranded with 0 displays.
    static func filterCrossingEligible(_ displays: [DisplayMetadata]) -> [DisplayMetadata] {
        let eligible = displays.filter(\.crossingEligible)
        if !eligible.isEmpty { return eligible }
        return displays.filter { !$0.isMirrored }
    }

    /// Falls back to cached names when `screenNames` is empty (such as when displays are asleep).
    static func resolveNames(
        ids: [CGDirectDisplayID],
        screenNames: [CGDirectDisplayID: String],
        cache: inout [CGDirectDisplayID: String]
    ) -> [CGDirectDisplayID: String] {
        for (id, name) in screenNames {
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cache[id] = name
            }
        }
        var resolved: [CGDirectDisplayID: String] = [:]
        resolved.reserveCapacity(ids.count)
        for id in ids {
            resolved[id] = cache[id] ?? "Display"
        }
        return resolved
    }

    /// `NSScreen.screens` is only read on the main thread; cached names are used off-main or while asleep.
    static func currentMetadata() -> [DisplayMetadata] {
        let ids = onlineDisplayIDs()
        var screenNames: [CGDirectDisplayID: String] = [:]
        if Thread.isMainThread {
            for s in NSScreen.screens {
                if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    screenNames[n.uint32Value] = s.localizedName
                }
            }
        }
        let names: [CGDirectDisplayID: String] = {
            nameCacheLock.lock()
            defer { nameCacheLock.unlock() }
            return resolveNames(ids: ids, screenNames: screenNames, cache: &cachedNames)
        }()
        return ids.map { id in
            let name = names[id] ?? "Display"
            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let isAsleep = CGDisplayIsAsleep(id) != 0
            let isMirrored = CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let isAirPlayOrTV = !isBuiltIn && (
                isAirPlayOrTVName(name) || isVirtualAirPlayVendor(vendor: vendor, model: model, isBuiltIn: isBuiltIn)
            )
            return DisplayMetadata(
                id: id,
                rect: CGDisplayBounds(id),
                name: name,
                isBuiltIn: isBuiltIn,
                isAsleep: isAsleep,
                isMirrored: isMirrored,
                isAirPlayOrTV: isAirPlayOrTV
            )
        }
    }

    static func current() -> [CGRect] {
        filterCrossingEligible(currentMetadata()).map(\.rect)
    }

    static func currentInfo() -> [DisplayInfo] {
        filterCrossingEligible(currentMetadata()).map { DisplayInfo(rect: $0.rect, name: $0.name) }
    }

    static func contains(_ r: CGRect, _ p: CGPoint) -> Bool {
        p.x >= r.minX && p.x < r.maxX && p.y >= r.minY && p.y < r.maxY
    }

    static func display(at p: CGPoint, _ ds: [CGRect]) -> CGRect? { ds.first { contains($0, p) } }

    /// Ties (e.g. two monitors side by side with the other Mac above) go to the main display, then the largest.
    static func outermost(_ side: Side, _ ds: [CGRect]) -> CGRect? {
        func edge(_ r: CGRect) -> CGFloat {
            switch side {
            case .left: return -r.minX
            case .right: return r.maxX
            case .top: return -r.minY
            case .bottom: return r.maxY
            }
        }
        return ds.max { a, b in
            if edge(a) != edge(b) { return edge(a) < edge(b) }
            let aMain = a.origin == .zero, bMain = b.origin == .zero
            if aMain != bMain { return bMain }
            return a.width * a.height < b.width * b.height
        }
    }

    static func frac(_ p: CGPoint, side: Side, on d: CGRect) -> Double {
        let f = side.isHorizontal ? (p.y - d.minY) / d.height : (p.x - d.minX) / d.width
        return min(max(f, 0), 1)
    }

    static func outerEdgeHit(_ p: CGPoint, side: Side, _ ds: [CGRect]) -> Double? {
        guard let d = outermost(side, ds), contains(d, p) else { return nil }
        guard side.isAtEdge(p, of: d) else { return nil }
        let probe: CGPoint
        switch side {
        case .left: probe = CGPoint(x: d.minX - 2, y: p.y)
        case .right: probe = CGPoint(x: d.maxX + 1, y: p.y)
        case .top: probe = CGPoint(x: p.x, y: d.minY - 2)
        case .bottom: probe = CGPoint(x: p.x, y: d.maxY + 1)
        }
        guard display(at: probe, ds) == nil else { return nil }
        return frac(p, side: side, on: d)
    }

    /// Requires crossing `side` itself (not a perpendicular edge near a corner).
    static func crossing(from cur: CGPoint, to raw: CGPoint, side: Side, _ ds: [CGRect]) -> Double? {
        guard let d = outermost(side, ds), contains(d, cur), display(at: raw, ds) == nil else { return nil }
        let crossed: Bool
        switch side {
        case .left: crossed = raw.x < d.minX && raw.y >= d.minY && raw.y < d.maxY
        case .right: crossed = raw.x >= d.maxX && raw.y >= d.minY && raw.y < d.maxY
        case .top: crossed = raw.y < d.minY && raw.x >= d.minX && raw.x < d.maxX
        case .bottom: crossed = raw.y >= d.maxY && raw.x >= d.minX && raw.x < d.maxX
        }
        return crossed ? frac(cur, side: side, on: d) : nil
    }

    /// Nearest point across all displays so sliding along an outer edge still crosses the seam onto an adjacent display.
    static func clamp(_ p: CGPoint, _ ds: [CGRect]) -> CGPoint {
        if display(at: p, ds) != nil || ds.isEmpty { return p }
        var best = p
        var bestDist = CGFloat.infinity
        for d in ds {
            let q = CGPoint(x: min(max(p.x, d.minX), d.maxX - 1), y: min(max(p.y, d.minY), d.maxY - 1))
            let dist = (q.x - p.x) * (q.x - p.x) + (q.y - p.y) * (q.y - p.y)
            if dist < bestDist { bestDist = dist; best = q }
        }
        return best
    }
}
