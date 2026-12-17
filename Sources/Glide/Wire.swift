import CoreGraphics
import Foundation

enum Side: UInt8, CaseIterable {
    case left = 0, right, top, bottom

    var opposite: Side {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    func outward(dx: Double, dy: Double) -> Double {
        switch self {
        case .left: return -dx
        case .right: return dx
        case .top: return -dy
        case .bottom: return dy
        }
    }
}

/// v0.3.1 peers ignore trailing bytes in `.hello` and omit this field (decoded as 0).
enum PeerCaps {
    static let tcpFallback: UInt32 = 1 << 0
    static let bleBeacon: UInt32 = 1 << 1
    static let visualAlign: UInt32 = 1 << 2
}

enum Msg {
    case hello(id: String, name: String, version: UInt16, udpPort: UInt16, caps: UInt32 = 0)
    case displays([DisplayInfo])
    case layout(offset: CGPoint?, stamp: UInt64)
    /// Visual display alignment overlay state. `side` is the initiator's currently hovered edge.
    case align(active: Bool, side: Side?)
    case enter(at: CGPoint, side: Side, epoch: UInt32)
    case leave(at: CGPoint?, side: Side, epoch: UInt32)
    case nudge(at: CGPoint, side: Side, progress: Double)
    /// kind: 0 down, 1 up, 2 flagsChanged
    case key(kind: UInt8, keycode: UInt16, flags: UInt64, autorepeat: Bool)
    /// `seq/sumX/sumY` = the pointer position (as in `move`) at the moment of the click, so the
    /// target can catch up on motion that UDP hasn't delivered yet. Click count is computed by the target.
    case button(type: UInt32, button: UInt8, flags: UInt64, seq: UInt32, sumX: Double, sumY: Double)
    case event(Data, seq: UInt32, sumX: Double, sumY: Double)
    case releaseAll(epoch: UInt32)
    /// Cumulative deltas since `enter`, so a lost datagram never loses movement.
    /// `epoch` matches the `enter` it belongs to, so late packets from an earlier crossing are ignored.
    /// `buttons` = bitmask of buttons held on the source, so the target can wait for the matching
    /// (TCP) button event before injecting a drag.
    case move(epoch: UInt32, seq: UInt32, sumX: Double, sumY: Double, flags: UInt64, buttons: UInt32)
    case ping(seq: UInt32, t: UInt64)
    case pong(seq: UInt32, t: UInt64)

    static let maxDisplays = 16
    static let maxDisplayNameLength = 64

    func encode() -> Data {
        var w = Writer()
        switch self {
        case let .hello(id, name, version, udpPort, caps):
            w.tag(.hello); w.str(id); w.str(name); w.int(version); w.int(udpPort)
            if caps != 0 { w.int(caps) }
        case let .enter(at, side, epoch):
            w.tag(.enter); w.point(at); w.u8(side.rawValue); w.int(epoch)
        case let .leave(at, side, epoch):
            w.tag(.leave); w.optionalPoint(at); w.u8(side.rawValue); w.int(epoch)
        case let .nudge(at, side, progress):
            w.tag(.nudge); w.point(at); w.u8(side.rawValue); w.f64(progress)
        case let .displays(ds):
            w.tag(.displays); w.u8(UInt8(min(ds.count, Msg.maxDisplays)))
            for d in ds.prefix(Msg.maxDisplays) {
                w.point(d.rect.origin); w.f64(d.rect.width); w.f64(d.rect.height)
                w.str(String(d.name.prefix(Msg.maxDisplayNameLength)))
            }
        case let .layout(offset, stamp):
            w.tag(.layout); w.optionalPoint(offset); w.int(stamp)
        case let .align(active, side):
            w.tag(.align); w.bool(active); w.u8(side.map { $0.rawValue + 1 } ?? 0)
        case let .key(kind, keycode, flags, autorepeat):
            w.tag(.key); w.u8(kind); w.int(keycode); w.int(flags); w.bool(autorepeat)
        case let .button(type, button, flags, seq, sumX, sumY):
            w.tag(.button); w.int(type); w.u8(button); w.int(flags); w.int(seq); w.f64(sumX); w.f64(sumY)
        case let .event(data, seq, sumX, sumY):
            w.tag(.event); w.blob(data); w.int(seq); w.f64(sumX); w.f64(sumY)
        case let .releaseAll(epoch):
            w.tag(.releaseAll); w.int(epoch)
        case let .move(epoch, seq, sumX, sumY, flags, buttons):
            w.tag(.move); w.int(epoch); w.int(seq); w.f64(sumX); w.f64(sumY); w.int(flags); w.int(buttons)
        case let .ping(seq, t):
            w.tag(.ping); w.int(seq); w.int(t)
        case let .pong(seq, t):
            w.tag(.pong); w.int(seq); w.int(t)
        }
        return w.data
    }

    static func decode(_ data: Data) throws -> Msg {
        var r = Reader(data)
        guard let tag = Tag(rawValue: try r.u8()) else { throw WireError.unknownType }
        switch tag {
        case .hello:
            let id = try r.str(), name = try r.str(), version: UInt16 = try r.int(), udpPort: UInt16 = try r.int()
            let caps: UInt32 = (try? r.int()) ?? 0
            return .hello(id: id, name: name, version: version, udpPort: udpPort, caps: caps)
        case .enter: return .enter(at: try r.point(), side: try r.side(), epoch: try r.int())
        case .leave: return .leave(at: try r.optionalPoint(), side: try r.side(), epoch: try r.int())
        case .nudge: return .nudge(at: try r.point(), side: try r.side(), progress: try r.unit())
        case .displays:
            let n = Int(try r.u8())
            guard n <= Msg.maxDisplays else { throw WireError.badNumber }
            var ds: [DisplayInfo] = []
            for _ in 0..<n {
                let o = try r.point(), w = try r.f64(), h = try r.f64()
                guard w >= 1, h >= 1 else { throw WireError.badNumber }
                ds.append(DisplayInfo(rect: CGRect(origin: o, size: CGSize(width: w, height: h)), name: try r.str()))
            }
            return .displays(ds)
        case .layout: return .layout(offset: try r.optionalPoint(), stamp: try r.int())
        case .align:
            let active = try r.bool()
            let rawSide = try r.u8()
            let side: Side?
            if rawSide == 0 {
                side = nil
            } else {
                guard let s = Side(rawValue: rawSide - 1) else { throw WireError.badSide }
                side = s
            }
            return .align(active: active, side: side)
        case .key: return .key(kind: try r.u8(), keycode: try r.int(), flags: try r.int(), autorepeat: try r.bool())
        case .button: return .button(type: try r.int(), button: try r.u8(), flags: try r.int(),
                                     seq: try r.int(), sumX: try r.f64(), sumY: try r.f64())
        case .event:
            let data = try r.blob(maxBytes: Injector.maxEventBytes)
            guard Injector.isAllowedEventSize(data.count) else { throw WireError.badNumber }
            return .event(data, seq: try r.int(), sumX: try r.f64(), sumY: try r.f64())
        case .releaseAll: return .releaseAll(epoch: try r.int())
        case .move: return .move(epoch: try r.int(), seq: try r.int(), sumX: try r.f64(), sumY: try r.f64(),
                                 flags: try r.int(), buttons: try r.int())
        case .ping: return .ping(seq: try r.int(), t: try r.int())
        case .pong: return .pong(seq: try r.int(), t: try r.int())
        }
    }
}

/// The first byte of every encoded `Msg`. Raw values are the wire format: never change them.
private enum Tag: UInt8 {
    case hello = 1, enter = 2, leave = 3, nudge = 4, key = 5, button = 6, event = 7, releaseAll = 8
    case displays = 9, layout = 10, align = 11
    case move = 20, ping = 21, pong = 22
}

private extension Writer {
    mutating func tag(_ t: Tag) { u8(t.rawValue) }
}

extension Msg {
    var isDatagramKind: Bool {
        switch self {
        case .move, .ping, .pong, .nudge: return true
        default: return false
        }
    }

    var isReliableKind: Bool {
        switch self {
        case .hello, .move, .ping, .pong: return false
        default: return true
        }
    }
}

enum WireError: Error { case short, unknownType, badSide, badNumber, tooLarge }

struct Writer {
    var data = Data()
    mutating func int<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
    }
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func f64(_ v: Double) { int(v.bitPattern) }
    mutating func point(_ p: CGPoint) { f64(p.x); f64(p.y) }
    mutating func blob(_ d: Data) { int(UInt32(d.count)); data.append(d) }
    mutating func str(_ s: String) { blob(Data(s.utf8)) }
    mutating func bool(_ v: Bool) { u8(v ? 1 : 0) }
    mutating func optionalPoint(_ p: CGPoint?) { bool(p != nil); point(p ?? .zero) }
}

struct Reader {
    private let b: [UInt8]
    private var i = 0
    init(_ d: Data) { b = [UInt8](d) }

    mutating func int<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        let n = MemoryLayout<T>.size
        guard i + n <= b.count else { throw WireError.short }
        var v: T = 0
        for k in 0..<n { v |= T(truncatingIfNeeded: b[i + k]) << (8 * k) }
        i += n
        return v
    }
    mutating func u8() throws -> UInt8 { try int(UInt8.self) }
    /// Finite doubles only, within ±1e9 (no screen coordinate is anywhere near that).
    mutating func f64() throws -> Double {
        let v = Double(bitPattern: try int(UInt64.self))
        guard v.isFinite, abs(v) < 1e9 else { throw WireError.badNumber }
        return v
    }
    mutating func point() throws -> CGPoint { CGPoint(x: try f64(), y: try f64()) }
    mutating func bool() throws -> Bool { try u8() != 0 }
    /// A presence byte, then a point that is always read (and validated) even when absent.
    mutating func optionalPoint() throws -> CGPoint? {
        let has = try bool(), p = try point()
        return has ? p : nil
    }
    mutating func unit() throws -> Double {
        let v = try f64()
        guard v >= 0, v <= 1 else { throw WireError.badNumber }
        return v
    }
    mutating func side() throws -> Side {
        guard let s = Side(rawValue: try u8()) else { throw WireError.badSide }
        return s
    }
    mutating func blob(maxBytes: Int = Int.max) throws -> Data {
        let n = Int(try int(UInt32.self))
        guard n <= maxBytes else { throw WireError.tooLarge }
        guard i + n <= b.count else { throw WireError.short }
        defer { i += n }
        return Data(b[i..<i + n])
    }
    mutating func str() throws -> String { String(decoding: try blob(), as: UTF8.self) }
}

@inline(__always) func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
