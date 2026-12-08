import AppKit
import CoreGraphics
import IOKit
import IOKit.hidsystem

/// Marks events Glide injects so its own tap lets them through untouched.
let glideEventMagic: Int64 = 0x474C_4944

struct TapRecoveryMachine: Equatable {
    enum State: Equatable {
        case idle
        case polling
        case running
    }

    enum Action: Equatable {
        case none
        case startPolling
        case stopPolling
        case teardownAndPoll
        case reEnableTap
    }

    private(set) var state: State = .idle

    mutating func didAttemptStart(succeeded: Bool) -> Action {
        if succeeded {
            let wasPolling = (state == .polling)
            state = .running
            return wasPolling ? .stopPolling : .none
        } else {
            let wasPolling = (state == .polling)
            state = .polling
            return wasPolling ? .none : .startPolling
        }
    }

    mutating func handleTapDisabled(reEnableSucceeded: Bool, trusted: Bool) -> Action {
        guard state == .running else { return .none }
        if reEnableSucceeded && trusted {
            return .reEnableTap
        }
        state = .polling
        return .teardownAndPoll
    }

    /// Catches silent Accessibility revocation or `CFMachPort` invalidation when no tap-disabled event is delivered.
    mutating func handleHealthCheck(tapValid: Bool, tapEnabled: Bool, trusted: Bool) -> Action {
        switch state {
        case .running:
            if tapValid && tapEnabled && trusted {
                return .none
            }
            state = .polling
            return .teardownAndPoll
        case .idle:
            state = .polling
            return .startPolling
        case .polling:
            return .none
        }
    }

    mutating func handleCaptureFailed() -> Action {
        let wasPolling = (state == .polling)
        state = .polling
        return wasPolling ? .none : .teardownAndPoll
    }
}

struct LocalTakeoverDetector {
    let threshold: Double
    /// Maximum continuous accumulation window before resetting (prevents slow sensor drift).
    let windowNs: UInt64
    let gapNs: UInt64

    private var netDx = 0.0
    private var netDy = 0.0
    private var windowStartNs: UInt64 = 0
    private var lastMoveNs: UInt64 = 0

    init(threshold: Double = 40.0, windowNs: UInt64 = 350_000_000, gapNs: UInt64 = 200_000_000) {
        self.threshold = threshold
        self.windowNs = windowNs
        self.gapNs = gapNs
    }

    @inline(__always)
    mutating func reset() {
        netDx = 0
        netDy = 0
        windowStartNs = 0
        lastMoveNs = 0
    }

    @inline(__always)
    mutating func record(dx: Double, dy: Double, nowNs: UInt64) -> Bool {
        guard dx != 0 || dy != 0 else { return false }
        if windowStartNs == 0 || nowNs &- lastMoveNs > gapNs || nowNs &- windowStartNs > windowNs {
            windowStartNs = nowNs
            netDx = 0
            netDy = 0
        }
        lastMoveNs = nowNs
        netDx += dx
        netDy += dy
        if netDx * netDx + netDy * netDy >= threshold * threshold {
            reset()
            return true
        }
        return false
    }
}

/// Caps Lock is a latched lock state, NOT a momentary held modifier (so it never enters
/// `localKeysDown` or `heldModifiers`). On entry, the source sends its current Caps Lock
/// state as a standard `.key(kind: 2, keycode: 57, ...)` (backward-compatible with v0.3.1).
/// While driven, the target saves its pre-session state, applies absolute desired state
/// (ignoring macOS's duplicate key-up `flagsChanged` with unchanged `.maskAlphaShift`),
/// reconciles any drift observed on regular key events, and restores its pre-session state
/// on exit so neither Mac's physical keyboard LED drifts out of sync.
struct CapsLockSync: Equatable {
    static let keycode: UInt16 = 57

    private(set) var active = false
    private(set) var savedLocal = false
    private(set) var currentTarget = false
    private(set) var lastSentRemote: Bool?

    enum TargetAction: Equatable {
        case none
        case set(Bool)
    }

    mutating func beginSource(localCapsLock: Bool) -> UInt64 {
        lastSentRemote = localCapsLock
        return localCapsLock ? CGEventFlags.maskAlphaShift.rawValue : 0
    }

    mutating func endSource() {
        lastSentRemote = nil
    }

    @inline(__always)
    mutating func shouldForwardSourceToggle(flags: UInt64) -> Bool {
        let on = CGEventFlags(rawValue: flags).contains(.maskAlphaShift)
        if lastSentRemote == on { return false }
        lastSentRemote = on
        return true
    }

    @inline(__always)
    mutating func syncSource(flags: UInt64) {
        lastSentRemote = CGEventFlags(rawValue: flags).contains(.maskAlphaShift)
    }

    mutating func beginTarget(localCapsLock: Bool) {
        if !active {
            savedLocal = localCapsLock
            currentTarget = localCapsLock
            active = true
        }
    }

    @inline(__always)
    mutating func handleTargetKey(kind: UInt8, keycode: UInt16, flags: UInt64) -> TargetAction {
        guard active else { return .none }
        let desired = CGEventFlags(rawValue: flags).contains(.maskAlphaShift)
        guard desired != currentTarget else { return .none }
        currentTarget = desired
        return .set(desired)
    }

    mutating func endTarget() -> TargetAction {
        guard active else { return .none }
        active = false
        let action: TargetAction = (currentTarget != savedLocal) ? .set(savedLocal) : .none
        currentTarget = savedLocal
        return action
    }
}

struct HeldButtonsTracker: Equatable {
    private(set) var localMask: UInt32 = 0
    private(set) var remoteMask: UInt32 = 0

    enum RemoteAction: Equatable {
        case stayLocal
        case forwardToRemote
    }

    /// Highest button number that fits a `UInt32` bitmask; larger numbers share this bit.
    static let maxButtonNumber: UInt8 = 31

    @inline(__always)
    private static func bit(_ button: UInt8) -> UInt32 {
        UInt32(1) << UInt32(min(button, maxButtonNumber))
    }

    @inline(__always)
    mutating func recordLocal(button: UInt8, down: Bool) {
        let mask = Self.bit(button)
        if down { localMask |= mask } else { localMask &= ~mask }
    }

    /// Preserves `localMask` so buttons held across the switch still release locally.
    @inline(__always)
    mutating func resetRemote() {
        remoteMask = 0
    }

    @inline(__always)
    mutating func resetAll() {
        localMask = 0
        remoteMask = 0
    }

    @inline(__always)
    mutating func handleRemote(button: UInt8, down: Bool) -> RemoteAction {
        let mask = Self.bit(button)
        if down {
            // A fresh press while remote always targets the remote Mac; clear any stale local bit.
            localMask &= ~mask
            remoteMask |= mask
            return .forwardToRemote
        } else {
            if (localMask & mask) != 0 {
                localMask &= ~mask
                return .stayLocal
            }
            remoteMask &= ~mask
            return .forwardToRemote
        }
    }
}

/// Assigns monotonic `.mouseEventNumber` values to injected mouse button press/drag/release
/// sequences so AppKit / macOS 27 window servers correlate drags and releases with their
/// originating down event even when local physical clicks advance the HID counter concurrently.
struct MouseEventNumberTracker {
    private var activeByButton: [UInt8: Int64] = [:]
    private(set) var nextNumber: Int64 = 0
    private let seedProvider: () -> Int64

    init(seedProvider: @escaping () -> Int64 = MouseEventNumberTracker.defaultSystemDownSeed) {
        self.seedProvider = seedProvider
    }

    static func defaultSystemDownSeed() -> Int64 {
        let left = Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown))
        let right = Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown))
        let other = Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown))
        return max(left, max(right, other))
    }

    mutating func numberForDown(button: UInt8) -> Int64 {
        let n = max(nextNumber, seedProvider()) + 1
        nextNumber = n
        activeByButton[button] = n
        return n
    }

    func numberForDrag(heldButtons: Set<UInt8>) -> Int64? {
        guard !heldButtons.isEmpty else { return nil }
        if heldButtons.contains(0) {
            return activeByButton[0]
        } else if heldButtons.contains(1) {
            return activeByButton[1]
        } else if let b = heldButtons.min() {
            return activeByButton[b]
        } else {
            return nil
        }
    }

    mutating func numberForUp(button: UInt8) -> Int64 {
        if let n = activeByButton.removeValue(forKey: button) {
            return n
        }
        nextNumber = max(nextNumber, seedProvider()) + 1
        return nextNumber
    }

    /// Clears active button tracking while keeping `nextNumber` monotonic across sessions.
    mutating func resetActive() {
        activeByButton.removeAll(keepingCapacity: true)
    }
}

extension CGEventType {
    static let mouseButtonTypes: [CGEventType] = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
    ]

    @inline(__always)
    var isMouseButton: Bool {
        switch self {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func isMouseButtonDown(_ t: UInt32) -> Bool {
        t == CGEventType.leftMouseDown.rawValue || t == CGEventType.rightMouseDown.rawValue
            || t == CGEventType.otherMouseDown.rawValue
    }

    @inline(__always)
    static func mouseUp(button: UInt8) -> CGEventType {
        button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
    }
}

extension CGMouseButton {
    @inline(__always)
    init(number: UInt8) {
        self = number == 0 ? .left : number == 1 ? .right : .center
    }
}

// Event types CGEventType doesn't name.
enum ExtraEventType {
    static let systemDefined: UInt32 = 14 // media keys (subtype 8)
    static let mediaKeySubtype: Int16 = 8 // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    static let gestureTypes: Set<UInt32> = [18, 19, 20, 29, 30, 31, 32, 34] // rotate, begin/end, gesture, magnify, swipe, smart-magnify, pressure
    static let gestureMask: UInt64 = gestureTypes.reduce(0) { $0 | (UInt64(1) << UInt64($1)) }

    @inline(__always)
    static func isGesture(_ rawType: UInt32) -> Bool {
        rawType < 64 && (gestureMask & (UInt64(1) << UInt64(rawType))) != 0
    }
}

protocol CaptureHandler: AnyObject {
    func handle(type: CGEventType, event: CGEvent) -> Bool
    func captureFailed()
}

final class Capture {
    weak var handler: CaptureHandler?
    private let stateLock = NSLock()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var generation: UInt64 = 0

    var isProcessTrusted: () -> Bool = { AXIsProcessTrusted() }

    var isRunning: Bool { stateLock.withLock { tap != nil } }

    var isActive: Bool {
        guard let tap = stateLock.withLock({ self.tap }) else { return false }
        return isHealthy(tap)
    }

    private func isHealthy(_ tap: CFMachPort) -> Bool {
        CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap) && isProcessTrusted()
    }

    /// Tap-disabled notices arrive automatically without being included in this mask.
    static let eventMask: CGEventMask = {
        let types: [UInt32] = (CGEventType.mouseButtonTypes + [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .keyDown, .keyUp, .flagsChanged, .scrollWheel,
        ]).map(\.rawValue) + [ExtraEventType.systemDefined] + Array(ExtraEventType.gestureTypes)
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
    }()

    func start() -> Bool {
        let alreadyActive: Bool = stateLock.withLock {
            guard let tap else { return false }
            return isHealthy(tap)
        }
        if alreadyActive { return true }
        stop()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Capture.eventMask,
            callback: glideTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        guard let src = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        let gen: UInt64 = stateLock.withLock {
            generation &+= 1
            self.tap = tap
            self.runLoopSource = src
            self.runLoop = nil
            return generation
        }

        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            guard let self else {
                ready.signal()
                return
            }
            let cancelled: Bool = self.stateLock.withLock {
                guard self.generation == gen else { return true }
                self.runLoop = rl
                return false
            }
            if cancelled {
                ready.signal()
                return
            }
            CFRunLoopAddSource(rl, src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "glide.capture"
        t.qualityOfService = .userInteractive
        stateLock.withLock {
            if self.generation == gen { self.thread = t }
        }
        t.start()
        ready.wait()
        return stateLock.withLock { self.generation == gen && self.tap != nil }
    }

    /// Safe and idempotent from any thread (including inside `glideTapCallback`).
    func stop() {
        let resources: (tap: CFMachPort, src: CFRunLoopSource?, rl: CFRunLoop?)? = stateLock.withLock {
            guard let tap else { return nil }
            generation &+= 1
            let src = runLoopSource
            let rl = runLoop
            self.tap = nil
            self.runLoopSource = nil
            self.runLoop = nil
            self.thread = nil
            return (tap, src, rl)
        }
        guard let (tap, src, rl) = resources else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let src, let rl {
            CFRunLoopRemoveSource(rl, src, .commonModes)
        }
        if let src {
            CFRunLoopSourceInvalidate(src)
        }
        CFMachPortInvalidate(tap)
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    fileprivate func handleTapDisabled() {
        let snapshot: (tap: CFMachPort, gen: UInt64)? = stateLock.withLock {
            guard let tap else { return nil }
            return (tap, generation)
        }
        guard let (t, gen) = snapshot else { return }
        CGEvent.tapEnable(tap: t, enable: true)
        if !isHealthy(t) {
            let stillSame: Bool = stateLock.withLock { self.generation == gen && self.tap != nil }
            if stillSame {
                stop()
                handler?.captureFailed()
            }
        }
    }
}

private func glideTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    let cap = Unmanaged<Capture>.fromOpaque(refcon!).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        cap.handleTapDisabled()
        return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == glideEventMagic {
        return Unmanaged.passUnretained(event)
    }
    if cap.handler?.handle(type: type, event: event) == true { return nil }
    return Unmanaged.passUnretained(event)
}

enum Injector {
    static let ownPID: Int64 = Int64(getpid())

    @inline(__always)
    static func isInjected(userData: Int64, sourcePID: Int64, ownPID: Int64 = Injector.ownPID) -> Bool {
        userData == glideEventMagic || (ownPID != 0 && sourcePID == ownPID)
    }

    @inline(__always)
    static func isInjected(_ event: CGEvent) -> Bool {
        isInjected(
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)
        )
    }

    static func post(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: glideEventMagic)
        e.post(tap: .cghidEventTap)
    }

    static func capsLockState() -> Bool {
        CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
    }

    @discardableResult
    static func setCapsLock(_ enabled: Bool) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect)
        guard kr == KERN_SUCCESS, connect != IO_OBJECT_NULL else { return false }
        defer { IOServiceClose(connect) }
        return IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), enabled) == KERN_SUCCESS
    }

    /// Deliberately excludes `.maskAlphaShift` because `CapsLockSync` owns Caps Lock.
    static let momentaryModifierMask: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn,
    ]

    @inline(__always)
    static func mergedModifierFlags(sourceFlags: UInt64, localFlags: UInt64) -> UInt64 {
        let localMomentary = CGEventFlags(rawValue: localFlags).intersection(momentaryModifierMask).rawValue
        return sourceFlags | localMomentary
    }

    static func localModifierFlags() -> UInt64 {
        CGEventSource.flagsState(.hidSystemState).rawValue
    }

    static func makeMoveEvent(to p: CGPoint, dx: Double, dy: Double, heldButtons: Set<UInt8>,
                              flags: UInt64, clickState: Int64 = 0, eventNumber: Int64? = nil) -> CGEvent? {
        let type: CGEventType
        let button: CGMouseButton
        let otherButton: UInt8?
        if heldButtons.contains(0) {
            type = .leftMouseDragged; button = .left; otherButton = nil
        } else if heldButtons.contains(1) {
            type = .rightMouseDragged; button = .right; otherButton = nil
        } else if let b = heldButtons.min() {
            type = .otherMouseDragged; button = .center; otherButton = b
        } else {
            type = .mouseMoved; button = .left; otherButton = nil
        }
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return nil }
        // Deltas are integer fields; values are bounded by the wire decoder, clamp anyway.
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(max(-1e6, min(1e6, dx)).rounded()))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(max(-1e6, min(1e6, dy)).rounded()))
        if !heldButtons.isEmpty, clickState > 0 { e.setIntegerValueField(.mouseEventClickState, value: clickState) }
        if let b = otherButton {
            e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
        }
        if !heldButtons.isEmpty, let num = eventNumber {
            e.setIntegerValueField(.mouseEventNumber, value: num)
        }
        e.flags = CGEventFlags(rawValue: flags)
        return e
    }

    static func move(to p: CGPoint, dx: Double, dy: Double, heldButtons: Set<UInt8>,
                     flags: UInt64, clickState: Int64 = 0, eventNumber: Int64? = nil) {
        guard let e = makeMoveEvent(to: p, dx: dx, dy: dy, heldButtons: heldButtons,
                                    flags: flags, clickState: clickState, eventNumber: eventNumber) else { return }
        post(e)
    }

    static func makeButtonEvent(type raw: UInt32, button: UInt8, clicks: Int64,
                                flags: UInt64, at p: CGPoint, eventNumber: Int64? = nil) -> CGEvent? {
        guard let type = CGEventType(rawValue: raw) else { return nil }
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p,
                              mouseButton: CGMouseButton(number: button)) else { return nil }
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        e.setIntegerValueField(.mouseEventClickState, value: max(clicks, 1))
        if let num = eventNumber {
            e.setIntegerValueField(.mouseEventNumber, value: num)
        }
        e.flags = CGEventFlags(rawValue: flags)
        return e
    }

    static func button(type raw: UInt32, button: UInt8, clicks: Int64, flags: UInt64,
                       at p: CGPoint, eventNumber: Int64? = nil) {
        guard let e = makeButtonEvent(type: raw, button: button, clicks: clicks,
                                      flags: flags, at: p, eventNumber: eventNumber) else { return }
        post(e)
    }

    static func key(kind: UInt8, keycode: UInt16, flags: UInt64, autorepeat: Bool) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keycode), keyDown: kind == 0) else { return }
        if kind == 2 { e.type = .flagsChanged }
        e.flags = CGEventFlags(rawValue: flags)
        if autorepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        post(e)
    }

    /// Maximum serialized CGEvent size accepted for `.event` payloads (32 KB, vs. the 1 MB frame cap).
    /// Measured: scrollWheel 248 B, media key (systemDefined subtype 8) 176 B. Trackpad gestures
    /// carry a variable-length HID payload that hasn't been measured on real hardware, so the cap
    /// leaves generous headroom; the type allow-list below is what stops injection.
    static let maxEventBytes = 32 * 1024

    @inline(__always)
    static func isAllowedEventSize(_ byteCount: Int) -> Bool {
        byteCount > 0 && byteCount <= maxEventBytes
    }

    @inline(__always)
    static func isAllowed(type: UInt32, subtype: Int16? = nil) -> Bool {
        if type == CGEventType.scrollWheel.rawValue { return true }
        if ExtraEventType.isGesture(type) { return true }
        if type == ExtraEventType.systemDefined { return subtype == ExtraEventType.mediaKeySubtype }
        return false
    }

    private enum EventValidation {
        case allowed(CGEvent)
        case rejected(type: UInt32?)
    }

    private static func validateEvent(_ data: Data) -> EventValidation {
        guard isAllowedEventSize(data.count),
              let e = CGEvent(withDataAllocator: nil, data: data as CFData) else {
            return .rejected(type: nil)
        }
        let rawType = e.type.rawValue
        let subtype: Int16? = rawType == ExtraEventType.systemDefined
            ? autoreleasepool { NSEvent(cgEvent: e)?.subtype.rawValue }
            : nil
        guard isAllowed(type: rawType, subtype: subtype) else {
            return .rejected(type: rawType)
        }
        return .allowed(e)
    }

    static func decodeAllowedEvent(_ data: Data) -> CGEvent? {
        switch validateEvent(data) {
        case let .allowed(e): return e
        case .rejected: return nil
        }
    }

    // Only touched on the rejected-event path (serialised on the link queue at runtime).
    private static var _droppedReplayCount: UInt64 = 0
    private static var lastDropLogNs: UInt64 = 0
    private static let dropLogIntervalNs: UInt64 = 10_000_000_000
    static var droppedReplayCount: UInt64 { _droppedReplayCount }

    private static func recordDrop(type: UInt32?, byteCount: Int) {
        _droppedReplayCount &+= 1
        let now = nowNs()
        if lastDropLogNs == 0 || now &- lastDropLogNs >= dropLogIntervalNs {
            lastDropLogNs = now
            NSLog("Glide: dropped disallowed .event payload (type=%@, bytes=%d, totalDropped=%llu)",
                  type.map(String.init) ?? "invalid", byteCount, _droppedReplayCount)
        }
    }

    static func replay(_ data: Data, at p: CGPoint) {
        switch validateEvent(data) {
        case let .allowed(e):
            e.location = p
            e.timestamp = CGEventTimestamp(nowNs())
            post(e)
        case let .rejected(type):
            recordDrop(type: type, byteCount: data.count)
        }
    }

    /// Intentionally excludes Caps Lock keycode 57, which is a latched lock state owned by `CapsLockSync`.
    static let modifierMasks: [UInt16: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand,
        56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn,
    ]
}

/// If macOS (e.g. the Dock or a foreground app) breaks mouse disassociation while controlling
/// the remote Mac, `shouldReassert` fires (rate-limited, without warping) so capture/hiding is restored.
struct RemoteCursorGuard: Equatable {
    /// Brief window after `enterRemote` to ignore in-flight HID events queued before freeze.
    static let settleNs: UInt64 = 50_000_000
    static let reassertIntervalNs: UInt64 = 100_000_000
    /// Tolerance (points) around the frozen anchor for sub-pixel rounding.
    static let driftTolerance: CGFloat = 1.5

    private(set) var anchor: CGPoint?
    private(set) var enteredNs: UInt64 = 0
    private(set) var lastReassertNs: UInt64 = 0

    mutating func begin(anchor: CGPoint?, nowNs: UInt64) {
        self.anchor = anchor
        self.enteredNs = nowNs
        self.lastReassertNs = 0
    }

    @inline(__always)
    mutating func shouldReassert(eventLocation: CGPoint, nowNs: UInt64) -> Bool {
        guard let anchor else { return false }
        guard abs(eventLocation.x - anchor.x) > Self.driftTolerance
            || abs(eventLocation.y - anchor.y) > Self.driftTolerance else { return false }
        guard nowNs >= enteredNs, nowNs - enteredNs >= Self.settleNs else { return false }
        if lastReassertNs != 0, nowNs >= lastReassertNs, nowNs - lastReassertNs < Self.reassertIntervalNs {
            return false
        }
        self.anchor = eventLocation
        lastReassertNs = nowNs
        return true
    }

    mutating func end() {
        anchor = nil
        enteredNs = 0
        lastReassertNs = 0
    }
}

/// Uses private CoreGraphics/SkyLight calls (`SetsCursorInBackground` + `CGSSetDockCursorOverride` /
/// `SLSSetDockCursorOverride`) so a background app can hide the cursor even across Dock edges.
enum CursorHider {
    private typealias DefaultConnFn = @convention(c) () -> Int32
    private typealias SetPropFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private typealias SetDockOverrideFn = @convention(c) (Int32, Int32) -> Int32
    private static var defaultConnFn: DefaultConnFn?
    private static var setPropFn: SetPropFn?
    private static var setDockOverrideFn: SetDockOverrideFn?
    private static var initialized = false
    private static var hidden = false
    private static var hideCount = 0

    private static let diagLock = NSLock()
    private static var _hideCalls = 0
    private static var _reassertCalls = 0
    private static var _lastDockOverrideStatus: Int32?

    static var diagnosticCounts: (hideCalls: Int, reassertCalls: Int, lastDockOverrideStatus: Int32?) {
        diagLock.withLock { (_hideCalls, _reassertCalls, _lastDockOverrideStatus) }
    }

    static func setup() {
        guard !initialized else { return }
        initialized = true
        let h = dlopen(nil, RTLD_NOW)
        guard let c = dlsym(h, "_CGSDefaultConnection"), let s = dlsym(h, "CGSSetConnectionProperty") else {
            NSLog("Glide: private cursor API not found; cursor may stay visible while controlling the other Mac")
            return
        }
        defaultConnFn = unsafeBitCast(c, to: DefaultConnFn.self)
        setPropFn = unsafeBitCast(s, to: SetPropFn.self)
        if let d = dlsym(h, "CGSSetDockCursorOverride") ?? dlsym(h, "SLSSetDockCursorOverride") {
            setDockOverrideFn = unsafeBitCast(d, to: SetDockOverrideFn.self)
        }
        enableBackgroundCursor()
    }

    private static func enableBackgroundCursor() {
        guard let c = defaultConnFn, let s = setPropFn else { return }
        let conn = c()
        _ = s(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    private static func setDockCursorOverride(_ enabled: Bool) {
        guard let c = defaultConnFn, let d = setDockOverrideFn else { return }
        let status = d(c(), enabled ? 1 : 0)
        diagLock.withLock { _lastDockOverrideStatus = status }
    }

    /// Main thread only.
    static func hide() {
        guard !hidden else { return }
        hidden = true
        diagLock.withLock { _hideCalls += 1 }
        enableBackgroundCursor()
        setDockCursorOverride(true)
        CGDisplayHideCursor(CGMainDisplayID())
        hideCount += 1
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    /// Main thread only. Toggles show → hide so WindowServer re-applies hiding if the Dock forced it visible.
    static func reassertHidden() {
        guard hidden else { return }
        diagLock.withLock { _reassertCalls += 1 }
        enableBackgroundCursor()
        setDockCursorOverride(true)
        if hideCount > 0 {
            CGDisplayShowCursor(CGMainDisplayID())
            hideCount -= 1
        }
        CGDisplayHideCursor(CGMainDisplayID())
        hideCount += 1
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    /// Main thread only.
    static func show() {
        guard hidden else { return }
        hidden = false
        while hideCount > 0 {
            CGDisplayShowCursor(CGMainDisplayID())
            hideCount -= 1
        }
        setDockCursorOverride(false)
    }

    /// Main thread only.
    static func showSync() {
        show()
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
