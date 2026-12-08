import AppKit
import CoreGraphics
import Foundation

extension SecTest {
    static func events() {
        print("— Event allow-list")
        check(Injector.isAllowed(type: CGEventType.scrollWheel.rawValue), "scrollWheel is allowed")
        check(Injector.isAllowed(type: ExtraEventType.systemDefined, subtype: ExtraEventType.mediaKeySubtype),
              "systemDefined with NX_SUBTYPE_AUX_CONTROL_BUTTONS (8) is allowed")
        check(!Injector.isAllowed(type: ExtraEventType.systemDefined, subtype: nil),
              "systemDefined with missing subtype is rejected")
        for badSubtype: Int16 in [-1, 0, 1, 7, 9, 100] {
            check(!Injector.isAllowed(type: ExtraEventType.systemDefined, subtype: badSubtype),
                  "systemDefined with subtype \(badSubtype) is rejected")
        }
        let allGesturesAllowed = ExtraEventType.gestureTypes.allSatisfy { Injector.isAllowed(type: $0) }
        check(allGesturesAllowed && !ExtraEventType.gestureTypes.isEmpty, "all gesture types are allowed")

        let disallowedTypes: [UInt32] = [
            CGEventType.null.rawValue,
            CGEventType.leftMouseDown.rawValue, CGEventType.leftMouseUp.rawValue,
            CGEventType.rightMouseDown.rawValue, CGEventType.rightMouseUp.rawValue,
            CGEventType.mouseMoved.rawValue,
            CGEventType.leftMouseDragged.rawValue, CGEventType.rightMouseDragged.rawValue,
            CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue,
            CGEventType.tabletPointer.rawValue, CGEventType.tabletProximity.rawValue,
            CGEventType.otherMouseDown.rawValue, CGEventType.otherMouseUp.rawValue, CGEventType.otherMouseDragged.rawValue,
            CGEventType.tapDisabledByTimeout.rawValue, CGEventType.tapDisabledByUserInput.rawValue,
            15, 21, 33, 64, 999, UInt32.max,
        ]
        check(disallowedTypes.allSatisfy { !Injector.isAllowed(type: $0) },
              "non-allow-listed event types (keys, mouse, clicks, tap-disabled, unknown) are rejected")

        print("— Event size cap")
        let cap = Injector.maxEventBytes
        check(cap <= 32 * 1024 && cap > 0, "event size cap (\(cap) B) is within 32 KB")
        check(!Injector.isAllowedEventSize(-1), "negative event size is rejected")
        check(!Injector.isAllowedEventSize(0), "empty event size (0 B) is rejected")
        check(Injector.isAllowedEventSize(1), "1 B event size is accepted")
        check(Injector.isAllowedEventSize(cap), "exact boundary (\(cap) B) is accepted")
        check(!Injector.isAllowedEventSize(cap + 1), "cap + 1 (\(cap + 1) B) is rejected")

        let atCap = Msg.event(Data(repeating: 0xAA, count: cap), seq: 1, sumX: 0, sumY: 0).encode()
        if case let .event(decoded, _, _, _)? = try? Msg.decode(atCap) {
            check(decoded.count == cap, "wire decode accepts .event payload at exact cap (\(cap) B)")
            check(Injector.decodeAllowedEvent(decoded) == nil, "garbage blob at cap fails CGEvent validation")
        } else {
            check(false, "wire decode accepts .event payload at exact cap (\(cap) B)")
        }

        let overCap = Msg.event(Data(repeating: 0xAA, count: cap + 1), seq: 1, sumX: 0, sumY: 0).encode()
        do {
            _ = try Msg.decode(overCap)
            check(false, "wire decode rejects .event payload over cap (\(cap + 1) B)")
        } catch WireError.tooLarge {
            check(true, "wire decode rejects .event payload over cap (\(cap + 1) B) with WireError.tooLarge")
        } catch {
            check(false, "wire decode threw unexpected error for over-cap .event: \(error)")
        }

        let emptyWire = Msg.event(Data(), seq: 1, sumX: 0, sumY: 0).encode()
        check((try? Msg.decode(emptyWire)) == nil, "wire decode rejects empty .event payload")

        // Truncated wire frame claiming length = cap + 1 must fail with tooLarge immediately.
        var forged = Writer()
        forged.u8(7)
        forged.int(UInt32(cap + 1))
        do {
            _ = try Msg.decode(forged.data)
            check(false, "forged oversized .event length header is rejected")
        } catch WireError.tooLarge {
            check(true, "forged oversized .event length header fails immediately with WireError.tooLarge")
        } catch {
            check(false, "forged oversized .event threw unexpected error: \(error)")
        }

        print("— Real serialized CGEvent round-trip (wire decode → allow-list)")
        func roundTrip(_ data: Data) -> CGEvent? {
            let wire = Msg.event(data, seq: 42, sumX: 12.5, sumY: -3.5).encode()
            guard case let .event(payload, seq, sx, sy)? = try? Msg.decode(wire),
                  seq == 42, sx == 12.5, sy == -3.5 else { return nil }
            return Injector.decodeAllowedEvent(payload)
        }

        if let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 10, wheel2: -5, wheel3: 0),
           let data = scroll.data as Data? {
            check(data.count * 2 <= cap, "scrollWheel serialized size (\(data.count) B) has ≥2x headroom under cap")
            let decoded = roundTrip(data)
            check(decoded?.type == .scrollWheel, "real scrollWheel event passes wire decode → allow-list")
        } else {
            check(false, "constructed in-process scrollWheel CGEvent")
        }

        if let mediaNS = NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: ExtraEventType.mediaKeySubtype,
            data1: (0 << 16) | (0xa << 8), data2: -1
        ), let data = mediaNS.cgEvent?.data as Data? {
            check(data.count * 2 <= cap, "media key serialized size (\(data.count) B) has ≥2x headroom under cap")
            let decoded = roundTrip(data)
            let sub = decoded.flatMap { e in autoreleasepool { NSEvent(cgEvent: e)?.subtype.rawValue } }
            check(decoded?.type.rawValue == ExtraEventType.systemDefined && sub == ExtraEventType.mediaKeySubtype,
                  "real systemDefined NX_SUBTYPE_AUX_CONTROL_BUTTONS (8) event passes wire decode → allow-list")
        } else {
            check(false, "constructed in-process systemDefined media key event")
        }

        if let otherSysNS = NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 7, data1: 0, data2: 0
        ), let data = otherSysNS.cgEvent?.data as Data? {
            check(roundTrip(data) == nil,
                  "real systemDefined event with non-media subtype (7) is rejected through decode → allow-list")
        } else {
            check(false, "constructed in-process systemDefined non-media event")
        }

        if let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
           let data = keyDown.data as Data? {
            check(roundTrip(data) == nil, "real keyDown event is rejected through wire decode → allow-list")
            let before = Injector.droppedReplayCount
            Injector.replay(data, at: .zero) // rejected before posting; verifies drop counter
            check(Injector.droppedReplayCount == before + 1, "Injector.replay drops disallowed keyDown and increments drop counter")
        } else {
            check(false, "constructed in-process keyDown CGEvent")
        }

        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: CGPoint(x: 100, y: 200), mouseButton: .left),
           let data = move.data as Data? {
            check(roundTrip(data) == nil, "real mouseMoved event is rejected through wire decode → allow-list")
        } else {
            check(false, "constructed in-process mouseMoved CGEvent")
        }
    }
}
