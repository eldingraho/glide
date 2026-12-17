import AppKit
import Carbon.HIToolbox
import CoreGraphics
import IOKit.pwr_mgt
import Network

struct DisplayWakeThrottle: Equatable {
    static let defaultIntervalNs: UInt64 = 1_000_000_000
    static let defaultNudgeThreshold: Double = 0.5

    let intervalNs: UInt64
    let nudgeThreshold: Double
    private(set) var lastWakeNs: UInt64?

    init(intervalNs: UInt64 = defaultIntervalNs, nudgeThreshold: Double = defaultNudgeThreshold) {
        self.intervalNs = intervalNs
        self.nudgeThreshold = nudgeThreshold
    }

    mutating func shouldWakeOnEnter(now: UInt64) -> Bool {
        if let last = lastWakeNs, now >= last, now - last < intervalNs { return false }
        lastWakeNs = now
        return true
    }

    mutating func shouldWakeOnNudge(progress: Double, now: UInt64) -> Bool {
        guard progress >= nudgeThreshold else { return false }
        return shouldWakeOnEnter(now: now)
    }
}

/// Runs on its own serial queue so `powerd` IPC never stalls `glide.link` and the assertion ID stays serialized.
enum DisplayWaker {
    private static let queue = DispatchQueue(label: "glide.wake", qos: .userInitiated)
    private static var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private static let assertionName = "Glide remote input" as CFString

    static func wake() {
        queue.async {
            _ = declareUserActivity(&assertionID)
        }
    }

    @discardableResult
    static func declareUserActivity(_ id: inout IOPMAssertionID) -> IOReturn {
        IOPMAssertionDeclareUserActivity(assertionName, kIOPMUserActiveLocal, &id)
    }
}

struct SessionState: Equatable {
    struct Blockers: OptionSet, Equatable {
        let rawValue: UInt8
        static let screenLocked    = Blockers(rawValue: 1 << 0)
        static let sessionInactive = Blockers(rawValue: 1 << 1)
        static let screenSaver     = Blockers(rawValue: 1 << 2)
    }

    private(set) var blockers: Blockers = []

    var isBlocked: Bool { !blockers.isEmpty }

    /// Unlocking also clears `.screenSaver` in case macOS omits `com.apple.screensaver.didstop` on unlock.
    mutating func setScreenLocked(_ locked: Bool) -> Bool {
        if locked {
            blockers.insert(.screenLocked)
            return true
        }
        blockers.remove([.screenLocked, .screenSaver])
        return false
    }

    mutating func setSessionActive(_ active: Bool) -> Bool {
        if !active {
            blockers.insert(.sessionInactive)
            return true
        }
        blockers.remove(.sessionInactive)
        return false
    }

    mutating func setScreenSaverActive(_ active: Bool) -> Bool {
        if active {
            blockers.insert(.screenSaver)
            return true
        }
        blockers.remove(.screenSaver)
        return false
    }
}

struct UDPFallback {
    /// Leaves generous margin below the 1.5 s source watchdog.
    static let deadThresholdNs: UInt64 = 750_000_000
    static let tcpPingIntervalNs: UInt64 = 100_000_000
    static let udpProbeIntervalNs: UInt64 = 500_000_000
    static let idleProbeIntervalNs: UInt64 = 2_000_000_000

    private(set) var udpBlocked = false
    private(set) var usingTCP = false
    private(set) var waitingSinceNs: UInt64 = 0
    private(set) var lastUDPPingNs: UInt64 = 0
    private(set) var lastUDPPongNs: UInt64 = 0
    private(set) var lastTCPPingNs: UInt64 = 0
    private(set) var lastUDPProbeNs: UInt64 = 0
    private(set) var verified = false

    struct TickAction: Equatable {
        var sendUDPPing = false
        var sendTCPPing = false
        var stateChanged = false
    }

    mutating func reset() {
        udpBlocked = false
        usingTCP = false
        waitingSinceNs = 0
        lastUDPPingNs = 0
        lastUDPPongNs = 0
        lastTCPPingNs = 0
        lastUDPProbeNs = 0
        verified = false
    }

    mutating func stopWaiting() {
        if !udpBlocked {
            waitingSinceNs = 0
            lastUDPPingNs = 0
        }
    }

    mutating func tick(now: UInt64, active: Bool, peerSupportsTCPFallback: Bool) -> TickAction {
        var out = TickAction()

        if !udpBlocked {
            if waitingSinceNs == 0
                || (lastUDPPingNs != 0 && Controller.elapsed(now, since: lastUDPPingNs) > Self.deadThresholdNs) {
                waitingSinceNs = now
            } else if Controller.elapsed(now, since: waitingSinceNs) >= Self.deadThresholdNs {
                udpBlocked = true
                usingTCP = peerSupportsTCPFallback
                lastUDPProbeNs = now
                out.stateChanged = true
                if usingTCP {
                    lastTCPPingNs = now
                    out.sendTCPPing = true
                }
                return out
            }
            lastUDPPingNs = now
            out.sendUDPPing = true
            return out
        }

        let wantTCP = peerSupportsTCPFallback
        if usingTCP != wantTCP {
            usingTCP = wantTCP
            out.stateChanged = true
        }
        if active, usingTCP,
           (lastTCPPingNs == 0 || Controller.elapsed(now, since: lastTCPPingNs) >= Self.tcpPingIntervalNs) {
            lastTCPPingNs = now
            out.sendTCPPing = true
        }
        let probeInterval = active ? Self.udpProbeIntervalNs : Self.idleProbeIntervalNs
        if lastUDPProbeNs == 0 || Controller.elapsed(now, since: lastUDPProbeNs) >= probeInterval {
            lastUDPProbeNs = now
            out.sendUDPPing = true
        }
        return out
    }

    mutating func notePong(via channel: LinkChannel, now: UInt64) -> Bool {
        guard channel == .udp else { return false }
        lastUDPPongNs = now
        waitingSinceNs = 0
        lastUDPPingNs = 0
        verified = true
        if udpBlocked || usingTCP {
            udpBlocked = false
            usingTCP = false
            return true
        }
        return false
    }

    mutating func notePeerTCPFallback(now: UInt64, peerSupportsTCPFallback: Bool) -> Bool {
        guard peerSupportsTCPFallback else { return false }
        if !udpBlocked || !usingTCP {
            udpBlocked = true
            usingTCP = true
            lastUDPProbeNs = now
            return true
        }
        return false
    }
}

/// Threads: the event tap (source side) and the link queue (target side, network) share state
/// under `lock`. Nothing slow happens under the lock: WindowServer calls (inject, warp, cursor
/// association) are collected as `effects` and run after unlocking, still on the same thread,
/// so their order is preserved. All target-side injection happens on the serial link queue.
final class Controller: CaptureHandler, LinkDelegate {
    static let shared = Controller()

    let link: Link
    let ble: BLEDiscovery
    let capture = Capture()
    let stats = LatencyStats()
    lazy var overlay = EdgeOverlay(style: .target) // main thread only
    lazy var sourceOverlay = EdgeOverlay(style: .source) // main thread only
    lazy var visualAlign: VisualAlignOverlayController = makeVisualAlignController() // main thread only
    var onStateChange: (() -> Void)?
    var onSecureInputChange: ((Bool) -> Void)?
    var onCaptureFailed: (() -> Void)?

    typealias Effects = [() -> Void]
    private let lock = NSLock()
    private let settings: Settings
    private let headless: Bool
    private let wakeDisplay: () -> Void
    private let now: () -> UInt64
    private var sendControlHook: ((Msg) -> Void)?
    private var sendDatagramHook: ((Msg) -> Void)?
    private var captureActiveOverride: Bool?
    private var peerSupportsVisualAlignOverride: Bool?
    private var alignRole: VisualAlignRole?
    private var alignHoveredSide: Side?
    private var layout: Layout
    private var layoutStamp: UInt64
    private var localInfo: [DisplayInfo]
    private var peerInfo: [DisplayInfo] = []
    private var displays: [CGRect] { layout.local }
    private var session = SessionState()
    private var isSessionBlocked: Bool { session.isBlocked }
    private var wakeThrottle = DisplayWakeThrottle()
    /// macOS Secure Event Input (`IsSecureEventInputEnabled()`): while a password field or Secure
    /// Keyboard Entry is active anywhere, macOS withholds keystrokes from event taps (mouse events
    /// still arrive), so keys typed while controlling the other Mac land on this one.
    /// Policy: never block crossing. The flag is system-wide and some apps leave it stuck on, and
    /// the ⌃⌥⌘L hotkey can't be seen while it's on, so blocking would strand the user. Instead the
    /// menu and the status item say the keyboard stays on this Mac. Polled every 500 ms on the
    /// main thread (Carbon's API isn't thread-safe) only while connected; never per event.
    private var _secureInputInfo = SecureInputInspector.Info(active: false, pid: nil, appName: nil)
    private var secureInputTimer: DispatchSourceTimer? // main thread only
    private var autoP2PEscalated = false
    private var bleDialFailures = 0
    private var doubleClickNs = Controller.currentDoubleClickNs()
    private var watchdog: DispatchSourceTimer?
    private var watchdogCurrentIntervalNs: UInt64 = Controller.watchdogActiveIntervalNs
    private var activityToken: NSObjectProtocol?
    private var crossingLog = CrossingLog()

    private var remoteSide: Side?
    private var epoch = UInt32.random(in: 0...UInt32.max)
    private var pushSide: Side?
    private var pushAccum = 0.0
    private var lastPushNs: UInt64 = 0
    private var lastNudgeNs: UInt64 = 0
    private var lastSourceGlowNs: UInt64 = 0
    private var lastSourceGlowProgress = 0.0
    private var sumX = 0.0, sumY = 0.0
    private var moveSeq: UInt32 = 0
    private var heldButtonsTracker = HeldButtonsTracker()
    private var localKeysDown = Set<UInt16>() // pressed before crossing: their release stays local
    private var capsLockSync = CapsLockSync()
    private var cursorGuard = RemoteCursorGuard()
    private var lastPongNs: UInt64 = 0
    private var keepalive: DispatchSourceTimer?
    private var pingSeq: UInt32 = 0
    private var udpFallback = UDPFallback()

    static let sourceWatchdogNs: UInt64 = 1_500_000_000
    static let targetWatchdogNs: UInt64 = 2_000_000_000
    private static let keepaliveLingerNs: UInt64 = 1_500_000_000
    private static let keepaliveInterval: DispatchTimeInterval = .milliseconds(20)
    private static let keepaliveLeeway: DispatchTimeInterval = .milliseconds(2)
    private static let watchdogStartDelay: Double = 1
    static let watchdogActiveIntervalNs: UInt64 = 250_000_000
    static let watchdogIdleIntervalNs: UInt64 = 2_000_000_000
    private static let tapCheckIntervalNs: UInt64 = 1_900_000_000
    private static let secureInputPollInterval: DispatchTimeInterval = .milliseconds(500)
    private static let secureInputPollLeeway: DispatchTimeInterval = .milliseconds(100)
    private static let nudgeIntervalNs: UInt64 = 12_000_000
    private static let sourceGlowIntervalNs: UInt64 = 8_000_000
    private static let doubleClickSlop: CGFloat = 4

    private static func currentDoubleClickNs() -> UInt64 { UInt64(NSEvent.doubleClickInterval * 1e9) }

    @inline(__always)
    static func elapsed(_ now: UInt64, since ref: UInt64) -> UInt64 {
        now > ref ? now - ref : 0
    }

    private var driven = false
    private var drivenSide: Side = .left
    private var drivenEpoch: UInt32 = 0
    private var lastSeq: UInt32 = 0
    private var lastSumX = 0.0, lastSumY = 0.0
    private var cursor = CGPoint.zero // authoritative position while driven (WindowServer lags behind)
    private var pendingMove: (seq: UInt32, sumX: Double, sumY: Double, flags: UInt64, buttons: UInt32)?
    private var returnAccum = 0.0
    private var takeover = LocalTakeoverDetector()
    private var lastPingNs: UInt64 = 0
    private var heldButtons = Set<UInt8>()
    private var heldKeys = Set<UInt16>()
    private var heldModifiers = Set<UInt16>()
    private var lastClick: (button: UInt8, at: CGPoint, ns: UInt64, count: Int64)?
    private var mouseEventNumbers: MouseEventNumberTracker

    private let pushThresholdKnown = 60.0
    private let pushThresholdLearning = 140.0 // higher while the layout is unknown, to avoid accidents
    private let pushWindowNs: UInt64 = 300_000_000
    /// Overshoot needed to return through the edge, so jitter right after entering doesn't bounce back.
    private let returnThreshold = 4.0
    private let entryInset: CGFloat = 6

    init() {
        let s = Settings.shared
        settings = s
        headless = false
        wakeDisplay = { DisplayWaker.wake() }
        now = nowNs
        mouseEventNumbers = MouseEventNumberTracker()
        localInfo = Displays.currentInfo()
        let saved = s.layout
        layout = Layout(local: localInfo.map(\.rect), peer: [], offset: saved.offset)
        layoutStamp = saved.stamp
        let hostName = Host.current().localizedName ?? "Mac"
        link = Link(id: s.deviceID, name: hostName)
        ble = BLEDiscovery(deviceID: s.deviceID, name: hostName, settings: s)
        link.peerToPeer = { [weak self] in
            let mode = Settings.shared.peerToPeerMode
            return mode == .on || (mode == .auto && (self?.isAutoP2PActive ?? false))
        }
        link.pairedPeerIDProvider = { Settings.shared.pairedPeerID }
        link.onSessionBeaconKey = { key in
            Settings.shared.beaconKeyStore.rotate(to: key)
        }
        link.onPeerConnected = { peerID, ip in
            Settings.shared.pairedPeerID = peerID
            if let ip, !ip.isEmpty {
                var addrs = Settings.shared.lastPeerAddresses.filter { $0 != ip }
                addrs.insert(ip, at: 0)
                Settings.shared.lastPeerAddresses = addrs
            }
        }
        link.onCandidateDialFailed = { [weak self] in
            self?.handleBLECandidateDialFailed()
        }
        ble.onPeerBeacon = { [weak self] ipv4, flags in
            self?.handleBLEPeerBeacon(ipv4: ipv4, flags: flags)
        }
        ble.onStateChange = { [weak self] in self?.notify() }
        ble.onPairingCompleted = { [weak self] result in
            self?.completeBLEPairing(result)
        }
        link.delegate = self
        capture.handler = self
        startWatchdog()
    }

    static func makeForTesting(
        settings: Settings,
        local: [CGRect],
        peer: [CGRect],
        offset: CGPoint?,
        wakeDisplay: @escaping () -> Void,
        now: @escaping () -> UInt64,
        onSendControl: @escaping (Msg) -> Void,
        onSendDatagram: @escaping (Msg) -> Void = { _ in }
    ) -> Controller {
        Controller(settings: settings, local: local, peer: peer, offset: offset,
                   wakeDisplay: wakeDisplay, now: now,
                   onSendControl: onSendControl, onSendDatagram: onSendDatagram)
    }

    private init(
        settings: Settings,
        local: [CGRect],
        peer: [CGRect],
        offset: CGPoint?,
        wakeDisplay: @escaping () -> Void,
        now: @escaping () -> UInt64,
        onSendControl: @escaping (Msg) -> Void,
        onSendDatagram: @escaping (Msg) -> Void
    ) {
        self.settings = settings
        self.headless = true
        self.wakeDisplay = wakeDisplay
        self.now = now
        self.mouseEventNumbers = MouseEventNumberTracker(seedProvider: { 0 })
        self.sendControlHook = onSendControl
        self.sendDatagramHook = onSendDatagram
        self.captureActiveOverride = true
        self.localInfo = local.enumerated().map { DisplayInfo(rect: $0.element, name: "D\($0.offset)") }
        self.peerInfo = peer.enumerated().map { DisplayInfo(rect: $0.element, name: "P\($0.offset)") }
        self.layout = Layout(local: local, peer: peer, offset: offset)
        self.layoutStamp = 0
        self.link = Link(id: settings.deviceID, name: "TestMac")
        self.ble = BLEDiscovery(deviceID: settings.deviceID, name: "TestMac", settings: settings)
    }

    deinit {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    var isControllingRemote: Bool { lock.withLock { remoteSide != nil } }
    var isDriven: Bool { lock.withLock { driven } }
    var isAligning: Bool { lock.withLock { alignRole != nil } }
    var visualAlignRole: VisualAlignRole? { lock.withLock { alignRole } }
    var secureInputActive: Bool { lock.withLock { _secureInputInfo.active } }
    var secureInputInfo: SecureInputInspector.Info { lock.withLock { _secureInputInfo } }
    var usingTCPFallback: Bool { lock.withLock { udpFallback.usingTCP } }
    var udpBlockedWithoutFallback: Bool { lock.withLock { udpFallback.udpBlocked && !udpFallback.usingTCP } }
    var isAutoP2PActive: Bool { lock.withLock { autoP2PEscalated } }
    var blePeerBlockedByNetwork: Bool {
        lock.withLock { bleDialFailures >= 3 && !link.isConnected && ble.lastPeerBeaconAt != nil }
    }

    static func watchdogIntervalNs(isActiveSession: Bool, needsUDPProbe: Bool) -> UInt64 {
        (isActiveSession || needsUDPProbe) ? watchdogActiveIntervalNs : watchdogIdleIntervalNs
    }

    @inline(__always)
    static func canStartRemote(enabled: Bool, connected: Bool, driven: Bool, screenLocked: Bool,
                               hasPeerDisplays: Bool, cursorLocked: Bool = false, aligning: Bool = false) -> Bool {
        enabled && connected && !driven && !screenLocked && hasPeerDisplays && !cursorLocked && !aligning
    }

    @inline(__always)
    private func canStartRemoteNow(enabled: Bool, connected: Bool, cursorLocked: Bool) -> Bool {
        Self.canStartRemote(enabled: enabled, connected: connected, driven: driven,
                            screenLocked: isSessionBlocked, hasPeerDisplays: !layout.peer.isEmpty,
                            cursorLocked: cursorLocked, aligning: alignRole != nil)
    }

    func refreshSecureInput() {
        dispatchPrecondition(condition: .onQueue(.main))
        updateSecureInput(SecureInputInspector.current(active: IsSecureEventInputEnabled()))
    }

    func updateSecureInput(_ active: Bool) {
        updateSecureInput(SecureInputInspector.Info(active: active, pid: nil, appName: nil))
    }

    func updateSecureInput(_ info: SecureInputInspector.Info) {
        let (changed, activeChanged): (Bool, Bool) = lock.withLock {
            guard _secureInputInfo != info else { return (false, false) }
            let wasActive = _secureInputInfo.active
            _secureInputInfo = info
            return (true, wasActive != info.active)
        }
        guard changed else { return }
        if activeChanged, !headless {
            Log.input.info("Secure Input changed active=\(info.active) app=\(info.appName ?? "unknown", privacy: .public)")
        }
        let onSec = onSecureInputChange
        let onState = onStateChange
        DispatchQueue.main.async {
            if activeChanged { onSec?(info.active) }
            onState?()
        }
    }

    func startLink() {
        ble.setEnabled(Settings.shared.bleDiscovery)
        guard let code = Settings.shared.pairingCode, !code.isEmpty else {
            link.stop()
            ble.setLinkConnected(false)
            return
        }
        link.start(psk: code, manualHost: Settings.shared.manualAddress)
        let remembered = Settings.shared.lastPeerAddresses.map { NWEndpoint.Host($0) }
        if !remembered.isEmpty {
            link.addCandidates(remembered, source: .remembered, ttl: 300)
        }
        ble.setLinkConnected(false)
    }

    func handleBLEWake() {
        ble.wakeOrRefresh()
    }

    func handleBLESleep() {
        ble.sleep()
    }

    private func handleBLEPeerBeacon(ipv4: String?, flags: BLEBeacon.Flags) {
        if let ip = ipv4 {
            link.addCandidates([NWEndpoint.Host(ip)], source: .ble, ttl: 120)
        }
        if flags.contains(.wantP2P), Settings.shared.peerToPeerMode == .auto {
            let shouldRestart: Bool = lock.withLock {
                guard !autoP2PEscalated else { return false }
                autoP2PEscalated = true
                return true
            }
            if shouldRestart {
                escalateToP2P()
                notify()
            }
        }
    }

    private func handleBLECandidateDialFailed() {
        let shouldEscalate: Bool = lock.withLock {
            bleDialFailures += 1
            if bleDialFailures >= 3, Settings.shared.peerToPeerMode == .auto, !autoP2PEscalated {
                autoP2PEscalated = true
                return true
            }
            return false
        }
        if shouldEscalate { escalateToP2P() }
        notify()
    }

    private func escalateToP2P() {
        ble.setBeaconFlags(wantP2P: true, lanUnreachable: true)
        startLink()
    }

    private func completeBLEPairing(_ result: BLEPairing.Result) {
        Settings.shared.pairingCode = result.pairingCode
        Settings.shared.beaconKeyStore.seed(result.initialBeaconKey)
        Settings.shared.pairedPeerID = result.peerDeviceID
        if !result.peerAddresses.isEmpty {
            Settings.shared.lastPeerAddresses = result.peerAddresses
        }
        lock.withLock {
            autoP2PEscalated = false
            bleDialFailures = 0
        }
        startLink()
        let hosts = result.peerAddresses.map { NWEndpoint.Host($0) }
        if !hosts.isEmpty {
            link.addCandidates(hosts, source: .ble, ttl: 120)
        }
        notify()
    }

    func startCapture(prompt: Bool) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opts) else {
            if capture.isRunning { capture.stop() }
            return false
        }
        return capture.start()
    }

    func refreshDisplays() {
        let info = Displays.currentInfo()
        let interval = Self.currentDoubleClickNs()
        perform { _ in
            self.doubleClickNs = interval
            guard info != self.localInfo else { return }
            let side = self.layout.flushSide()
            self.localInfo = info
            self.layout.local = info.map(\.rect)
            if !self.headless {
                Log.displays.info("Local displays changed count=\(info.count)")
            }
            self.link.send(.displays(info))
            if let o = self.layout.offset, let s = self.layout.resettled(wasOn: side), s != o { self.commitLayout(s) }
            if self.alignRole != nil, !self.headless {
                DispatchQueue.main.async { self.visualAlign.refreshDisplaysIfShowing() }
            }
            self.notify()
        }
    }

    func handleScreensDidSleep() {
        if !headless { Log.displays.info("Screens did sleep; releasing active control") }
        resetSync()
        refreshDisplays()
    }

    func handleScreensDidWake() {
        if !headless { Log.displays.info("Screens did wake; refreshing displays") }
        refreshDisplays()
    }

    struct Arrangement {
        var layout: Layout
        var local: [DisplayInfo]
        var peer: [DisplayInfo]
    }

    var arrangement: Arrangement {
        lock.withLock { Arrangement(layout: layout, local: localInfo, peer: peerInfo) }
    }

    func arrange(_ offset: CGPoint?) {
        perform { _ in
            let o = offset.flatMap { self.layout.snapped($0) }
            guard offset == nil || o != nil else { return }
            self.commitLayout(o)
        }
    }

    private func commitLayout(_ o: CGPoint?) {
        var sync = LayoutSync(offset: layout.offset, stamp: layoutStamp)
        sync.set(o, now: UInt64(Date().timeIntervalSince1970 * 1000))
        adoptLayout(sync)
        sendLayout()
        notify()
    }

    private func adoptLayout(_ sync: LayoutSync) {
        layout.offset = sync.offset
        layoutStamp = sync.stamp
        settings.layout = (layout.offset, layoutStamp)
        if !headless {
            Log.layout.info("Adopted layout stamp=\(self.layoutStamp) hasOffset=\(self.layout.offset != nil)")
        }
    }

    private func sendLayout() {
        sendControl(.layout(offset: layout.offset.map { CGPoint(x: -$0.x, y: -$0.y) }, stamp: layoutStamp))
    }

    private func makeVisualAlignController() -> VisualAlignOverlayController {
        let overlay = VisualAlignOverlayController()
        overlay.onHoverSideChange = { [weak self] side in self?.updateVisualAlignHover(side: side) }
        overlay.onCommit = { [weak self] side, point in self?.commitVisualAlign(side: side, at: point) }
        overlay.onCancel = { [weak self] in self?.cancelVisualAlign(notifyPeer: true) }
        return overlay
    }

    private var peerSupportsVisualAlign: Bool {
        peerSupportsVisualAlignOverride ?? link.peerSupportsVisualAlign
    }

    func startVisualAlign() {
        perform { e in self.startVisualAlignLocked(&e) }
    }

    func updateVisualAlignHover(side: Side?) {
        perform { _ in self.updateVisualAlignHoverLocked(side: side) }
    }

    func commitVisualAlign(side: Side, at point: CGPoint) {
        perform { e in self.commitVisualAlignLocked(side: side, at: point, &e) }
    }

    func cancelVisualAlign(notifyPeer: Bool = true) {
        perform { e in self.endVisualAlignLocked(notifyPeer: notifyPeer, &e) }
    }

    private func startVisualAlignLocked(_ e: inout Effects) {
        let connected = sendControlHook != nil || link.isConnected
        guard connected, !layout.peer.isEmpty, settings.enabled, !isSessionBlocked, !displays.isEmpty else { return }
        endRemoteAndDrivenLocked(&e, reason: "visual_align")
        alignRole = .initiator
        alignHoveredSide = nil
        let hasCrosshair = peerSupportsVisualAlign
        if hasCrosshair {
            sendControl(.align(active: true, side: nil))
        }
        if !headless {
            let peerName = link.peerName ?? "Other Mac"
            Log.layout.info("Starting visual display alignment peerHasCrosshair=\(hasCrosshair)")
            e.append {
                DispatchQueue.main.async {
                    self.visualAlign.showInitiator(peerName: peerName, peerHasCrosshair: hasCrosshair)
                }
            }
        }
        notify()
    }

    private func updateVisualAlignHoverLocked(side: Side?) {
        guard alignRole == .initiator, alignHoveredSide != side else { return }
        alignHoveredSide = side
        if peerSupportsVisualAlign {
            sendControl(.align(active: true, side: side))
        }
    }

    private func commitVisualAlignLocked(side: Side, at point: CGPoint, _ e: inout Effects) {
        guard alignRole == .initiator else { return }
        let aligned = layout.visuallyAligned(side: side, at: point)
        alignRole = nil
        alignHoveredSide = nil
        if let o = aligned {
            commitLayout(o)
        }
        if peerSupportsVisualAlign {
            sendControl(.align(active: false, side: nil))
        }
        if !headless {
            Log.layout.info("Committed visual display alignment side=\(self.sideName(side), privacy: .public) success=\(aligned != nil)")
        }
        notify()
    }

    private func endVisualAlignLocked(notifyPeer: Bool, _ e: inout Effects) {
        guard alignRole != nil else { return }
        alignRole = nil
        alignHoveredSide = nil
        if notifyPeer, peerSupportsVisualAlign {
            sendControl(.align(active: false, side: nil))
        }
        if !headless {
            e.append { DispatchQueue.main.async { self.visualAlign.dismiss() } }
        }
        notify()
    }

    func setScreenLocked(_ locked: Bool) {
        perform { e in self.applySession({ $0.setScreenLocked(locked) }, &e) }
    }

    func setSessionActive(_ active: Bool) {
        perform { e in self.applySession({ $0.setSessionActive(active) }, &e) }
    }

    func setScreenSaverActive(_ active: Bool) {
        perform { e in self.applySession({ $0.setScreenSaverActive(active) }, &e) }
    }

    private func applySession(_ transition: (inout SessionState) -> Bool, _ e: inout Effects) {
        if transition(&session) { endEverything(&e, reason: "session_blocked") }
    }

    func switchMacs() { perform { e in _ = self.toggleMacs(&e) } }

    func reset() { perform { e in self.endEverything(&e, reason: "reset") } }

    func resetSync() {
        var e: Effects = []
        lock.withLock { endEverything(&e, reason: "reset_sync") }
        e.forEach { $0() }
        if !headless && Thread.isMainThread {
            CursorHider.showSync()
        }
    }

    func diagnosticsSnapshot() -> DiagnosticsSnapshot {
        let state = lock.withLock {
            (
                isRemote: remoteSide != nil,
                isDriven: driven,
                udpBlocked: udpFallback.udpBlocked,
                usingTCP: udpFallback.usingTCP,
                secureInfo: _secureInputInfo,
                localInfo: localInfo,
                peerInfo: peerInfo,
                layoutOffset: layout.offset,
                layoutStamp: layoutStamp,
                recentCrossings: crossingLog.entries
            )
        }
        let cursorCounts = CursorHider.diagnosticCounts
        let localDisplays: [DiagnosticsSnapshot.DisplayDiagnostic]
        if headless {
            localDisplays = state.localInfo.enumerated().map { idx, info in
                DiagnosticsSnapshot.DisplayDiagnostic(
                    id: UInt32(idx),
                    name: info.name,
                    x: Double(info.rect.origin.x),
                    y: Double(info.rect.origin.y),
                    width: Double(info.rect.size.width),
                    height: Double(info.rect.size.height),
                    isMain: info.isMain,
                    isBuiltIn: false,
                    isAsleep: false,
                    isMirrored: false,
                    isAirPlayOrTV: false,
                    crossingEligible: true
                )
            }
        } else {
            localDisplays = Displays.currentMetadata().map { meta in
                DiagnosticsSnapshot.DisplayDiagnostic(
                    id: meta.id,
                    name: meta.name,
                    x: Double(meta.rect.origin.x),
                    y: Double(meta.rect.origin.y),
                    width: Double(meta.rect.size.width),
                    height: Double(meta.rect.size.height),
                    isMain: meta.isMain,
                    isBuiltIn: meta.isBuiltIn,
                    isAsleep: meta.isAsleep,
                    isMirrored: meta.isMirrored,
                    isAirPlayOrTV: meta.isAirPlayOrTV,
                    crossingEligible: meta.crossingEligible
                )
            }
        }
        let peerDisplays = state.peerInfo.map { info in
            DiagnosticsSnapshot.PeerDisplayDiagnostic(
                name: info.name,
                x: Double(info.rect.origin.x),
                y: Double(info.rect.origin.y),
                width: Double(info.rect.size.width),
                height: Double(info.rect.size.height),
                isMain: info.isMain
            )
        }
        let buildNumber = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        let bleStateLabel: String
        switch ble.bluetoothState {
        case .inactive: bleStateLabel = "inactive"
        case .unauthorized: bleStateLabel = "unauthorized"
        case .poweredOff: bleStateLabel = "poweredOff"
        case .unsupported: bleStateLabel = "unsupported"
        case .ready: bleStateLabel = "ready"
        }
        return DiagnosticsSnapshot(
            app: DiagnosticsSnapshot.AppInfo(
                version: Updater.currentVersion,
                build: buildNumber,
                protocolVersion: Link.protocolVersion,
                macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString
            ),
            connection: DiagnosticsSnapshot.ConnectionInfo(
                connected: link.isConnected,
                status: link.status,
                peerName: link.peerName,
                forwardSecret: link.isForwardSecret,
                udpBlocked: state.udpBlocked,
                usingTCPFallback: state.usingTCP,
                rttSummary: stats.summary(),
                peerToPeerMode: settings.peerToPeerMode.rawValue,
                bleEnabled: settings.bleDiscovery,
                bleState: bleStateLabel
            ),
            permissions: DiagnosticsSnapshot.PermissionsInfo(
                axTrusted: headless ? true : AXIsProcessTrusted(),
                tapRunning: capture.isRunning,
                tapActive: captureActiveOverride ?? capture.isActive,
                secureInput: state.secureInfo,
                universalControl: UniversalControlDetector.detect()
            ),
            cursor: DiagnosticsSnapshot.CursorInfo(
                isControllingRemote: state.isRemote,
                isDriven: state.isDriven,
                cursorLocked: settings.cursorLocked,
                hideCalls: cursorCounts.hideCalls,
                reassertCalls: cursorCounts.reassertCalls,
                lastDockOverrideStatus: cursorCounts.lastDockOverrideStatus
            ),
            displays: DiagnosticsSnapshot.DisplaysInfo(
                local: localDisplays,
                peer: peerDisplays,
                layoutOffset: state.layoutOffset.map(DiagnosticsSnapshot.PointDiagnostic.init),
                layoutStamp: state.layoutStamp
            ),
            recentCrossings: state.recentCrossings
        )
    }

    func diagnosticsJSON() -> String {
        diagnosticsSnapshot().prettyJSON()
    }

    @inline(__always)
    private func sendControl(_ m: Msg) {
        if let hook = sendControlHook { hook(m) } else { link.send(m) }
    }

    @inline(__always)
    private func sendControlDatagram(_ m: Msg) {
        if let hook = sendDatagramHook { hook(m) } else { link.sendDatagram(m) }
    }

    private func perform(_ body: @escaping (inout Effects) -> Void) {
        link.queue.async {
            var e: Effects = []
            self.lock.withLock { body(&e) }
            e.forEach { $0() }
        }
    }

    private func endRemoteAndDrivenLocked(_ e: inout Effects, reason: String) {
        cancelPush()
        exitRemote(landing: nil, notifyPeer: true, reason: reason, &e)
        stopBeingDriven(notifyPeer: true, reason: reason, &e)
        if !headless { e.append { self.hideOverlays() } }
    }

    private func endEverything(_ e: inout Effects, reason: String = "reset") {
        endVisualAlignLocked(notifyPeer: true, &e)
        endRemoteAndDrivenLocked(&e, reason: reason)
    }

    private func cancelPush() {
        guard let side = pushSide else { return }
        pushAccum = 0
        pushSide = nil
        lastSourceGlowProgress = 0
        sendNudge(.nudge(at: .zero, side: side.opposite, progress: 0))
    }

    private func hideOverlays() {
        DispatchQueue.main.async {
            self.overlay.hide()
            self.sourceOverlay.hide()
        }
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        var e: Effects = []
        let swallow: Bool = lock.withLock {
            if remoteSide != nil { return forward(type, event, &e) }
            if alignRole != nil {
                if type == .keyDown, keycode(event) == UInt16(kVK_Escape) {
                    endVisualAlignLocked(notifyPeer: true, &e)
                    return true
                }
                return false
            }
            switch type {
            case .keyDown:
                let code = keycode(event)
                if isSwitchShortcut(code, event) {
                    // Repeats from holding it down never switch back and forth.
                    if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
                    guard toggleMacs(&e) else { return false } // nowhere to go: let apps have it
                    localKeysDown.insert(code) // its key-up stays on this Mac
                    return true
                }
                localKeysDown.insert(code)
            case .keyUp: localKeysDown.remove(keycode(event))
            case .flagsChanged:
                // Modifiers held when we cross (e.g. ⌃⌥⌘ of the shortcut) are released here, not there.
                let code = keycode(event)
                if let mask = Injector.modifierMasks[code] {
                    if event.flags.contains(mask) { localKeysDown.insert(code) } else { localKeysDown.remove(code) }
                }
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                if driven {
                    if !Injector.isInjected(event) {
                        let dx = event.getDoubleValueField(.mouseEventDeltaX)
                        let dy = event.getDoubleValueField(.mouseEventDeltaY)
                        if takeover.record(dx: dx, dy: dy, nowNs: nowNs()) {
                            cursor = event.location
                            stopBeingDriven(notifyPeer: true, reason: "local_takeover", &e)
                        }
                    }
                } else if type == .mouseMoved {
                    checkPush(event, &e)
                }
            case _ where type.isMouseButton:
                // Mouse buttons held before ⌃⌥⌘L switches Macs stay tracked like `localKeysDown`
                // so their release stays on this Mac.
                heldButtonsTracker.recordLocal(button: buttonNumber(event),
                                               down: CGEventType.isMouseButtonDown(type.rawValue))
            default: break
            }
            return false
        }
        e.forEach { $0() }
        return swallow
    }

    func captureFailed() {
        if !headless { Log.input.error("Event tap failed or Accessibility permission revoked") }
        capture.stop()
        perform { e in
            self.localKeysDown.removeAll()
            self.heldButtonsTracker.resetAll()
            self.endEverything(&e, reason: "capture_failed")
        }
        let onFail = onCaptureFailed
        DispatchQueue.main.async { onFail?() }
        notify()
    }

    @inline(__always)
    private func keycode(_ ev: CGEvent) -> UInt16 {
        UInt16(clamping: ev.getIntegerValueField(.keyboardEventKeycode))
    }

    @inline(__always)
    private func buttonNumber(_ ev: CGEvent) -> UInt8 {
        UInt8(clamping: min(ev.getIntegerValueField(.mouseEventButtonNumber),
                            Int64(HeldButtonsTracker.maxButtonNumber)))
    }

    private func forward(_ type: CGEventType, _ ev: CGEvent, _ e: inout Effects) -> Bool {
        let t = type.rawValue
        switch t {
        case CGEventType.mouseMoved.rawValue, CGEventType.leftMouseDragged.rawValue,
             CGEventType.rightMouseDragged.rawValue, CGEventType.otherMouseDragged.rawValue:
            sumX += ev.getDoubleValueField(.mouseEventDeltaX)
            sumY += ev.getDoubleValueField(.mouseEventDeltaY)
            moveSeq &+= 1
            let m = Msg.move(epoch: epoch, seq: moveSeq, sumX: sumX, sumY: sumY,
                             flags: ev.flags.rawValue, buttons: heldButtonsTracker.remoteMask)
            if udpFallback.usingTCP { link.sendCoalescedMove(m) } else { link.sendDatagram(m) }
            if !headless, cursorGuard.shouldReassert(eventLocation: ev.location, nowNs: now()) {
                let expectedEpoch = epoch
                crossingLog.recordDrift(epoch: expectedEpoch)
                e.append {
                    guard self.isRemoteEpochActive(expectedEpoch) else { return }
                    CGAssociateMouseAndMouseCursorPosition(0)
                    DispatchQueue.main.async {
                        guard self.isRemoteEpochActive(expectedEpoch) else { return }
                        CursorHider.reassertHidden()
                        self.syncCrossingCursorCounts(epoch: expectedEpoch)
                    }
                }
            }

        case _ where type.isMouseButton:
            let b = buttonNumber(ev)
            let down = CGEventType.isMouseButtonDown(t)
            if heldButtonsTracker.handleRemote(button: b, down: down) == .stayLocal { return false }
            link.send(.button(type: t, button: b, flags: ev.flags.rawValue, seq: moveSeq, sumX: sumX, sumY: sumY))

        case CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue:
            let code = keycode(ev)
            // A key pressed before we crossed: let its release reach this Mac, not the other one.
            if type == .keyUp, localKeysDown.remove(code) != nil { return false }
            if type == .flagsChanged, localKeysDown.contains(code), let mask = Injector.modifierMasks[code],
               !ev.flags.contains(mask) {
                localKeysDown.remove(code)
                return false
            }
            // Caps Lock (keycode 57) is a latched lock state, never a held modifier; only forward
            // actual state transitions so macOS's key-up flagsChanged duplicate cannot cause drift.
            if type == .flagsChanged, code == CapsLockSync.keycode {
                if capsLockSync.shouldForwardSourceToggle(flags: ev.flags.rawValue) {
                    link.send(.key(kind: 2, keycode: code, flags: ev.flags.rawValue, autorepeat: false))
                }
                return true
            }
            if type == .keyDown, isSwitchShortcut(code, ev) {
                if ev.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    exitRemote(landing: nil, notifyPeer: true, showJumpHalo: true, reason: "shortcut", &e)
                    localKeysDown.insert(code) // its key-up (and repeats) now belong to this Mac
                }
                return true
            }
            capsLockSync.syncSource(flags: ev.flags.rawValue)
            let kind: UInt8 = type == .keyDown ? 0 : type == .keyUp ? 1 : 2
            link.send(.key(kind: kind, keycode: code, flags: ev.flags.rawValue,
                           autorepeat: ev.getIntegerValueField(.keyboardEventAutorepeat) != 0))

        case CGEventType.scrollWheel.rawValue:
            sendEvent(ev)

        case ExtraEventType.systemDefined:
            // Only media/brightness keys; everything else (power button etc.) stays local.
            let isMediaKey = autoreleasepool { NSEvent(cgEvent: ev)?.subtype.rawValue == ExtraEventType.mediaKeySubtype }
            guard isMediaKey else { return false }
            sendEvent(ev)

        default:
            guard ExtraEventType.isGesture(t) else { return false }
            if Settings.shared.forwardGestures { sendEvent(ev) }
        }
        return true
    }

    @inline(__always)
    private func sendEvent(_ ev: CGEvent) {
        if let d = ev.data as Data? { link.send(.event(d, seq: moveSeq, sumX: sumX, sumY: sumY)) }
    }

    private func isSwitchShortcut(_ code: UInt16, _ ev: CGEvent) -> Bool {
        code == 37 && ev.flags.contains([.maskControl, .maskAlternate, .maskCommand])
    }

    private func toggleMacs(_ e: inout Effects) -> Bool {
        if remoteSide != nil { exitRemote(landing: nil, notifyPeer: true, showJumpHalo: true, reason: "shortcut", &e); return true }
        if driven { stopBeingDriven(notifyPeer: true, reason: "shortcut", &e); return true }
        let (enabled, _, cursorLocked) = settings.crossingSettings
        guard canStartRemoteNow(enabled: enabled, connected: link.isConnected, cursorLocked: cursorLocked),
              let main = layout.peer.first(where: { $0.origin == .zero }) ?? layout.peer.first else { return false }
        cancelPush()
        enterRemote(side: layout.flushSide() ?? .right, at: CGPoint(x: main.midX, y: main.midY), reason: "shortcut", &e)
        return true
    }

    private func sendNudge(_ m: Msg) {
        if udpFallback.usingTCP { sendControl(m) } else { sendControlDatagram(m) }
    }

    private func checkPush(_ ev: CGEvent, _ e: inout Effects) {
        let (enabled, deadZone, cursorLocked) = settings.crossingSettings
        guard canStartRemoteNow(enabled: enabled, connected: link.isConnected, cursorLocked: cursorLocked) else { return }
        let p = ev.location
        let dx = ev.getDoubleValueField(.mouseEventDeltaX)
        let dy = ev.getDoubleValueField(.mouseEventDeltaY)
        let now = nowNs()
        let learning = layout.offset == nil
        var hits: [(side: Side, to: CGPoint, learned: CGPoint?)] = []
        if learning {
            for side in Side.allCases where Displays.outerEdgeHit(p, side: side, displays) != nil {
                guard !layout.isInCornerDeadZone(at: p, side: side, deadZone: deadZone),
                      let o = layout.learned(side: side, at: p) else { continue }
                var trial = layout
                trial.offset = o
                if let h = trial.edgeHops(at: p, cornerDeadZone: deadZone).first(where: { $0.side == side }) {
                    hits.append((side, h.to, o))
                }
            }
        } else {
            hits = layout.edgeHops(at: p, cornerDeadZone: deadZone).map { ($0.side, $0.to, nil) }
        }
        for hit in hits {
            let side = hit.side
            let push = side.outward(dx: dx, dy: dy)
            guard push > 0 else { continue }
            if pushSide != side || now - lastPushNs > pushWindowNs {
                pushAccum = 0
                lastSourceGlowProgress = 0
            }
            pushSide = side
            lastPushNs = now
            pushAccum += push
            startKeepalive() // wake both Wi-Fi radios before we cross
            let threshold = learning ? pushThresholdLearning : pushThresholdKnown
            if pushAccum >= threshold {
                if let o = hit.learned { commitLayout(o) } // sent before `enter`, same ordered channel
                enterRemote(side: side, at: hit.to, departure: p, reason: "edge", &e)
            } else {
                let progress = pushAccum / threshold
                if now - lastNudgeNs > Self.nudgeIntervalNs {
                    lastNudgeNs = now
                    sendNudge(.nudge(at: hit.to, side: side.opposite, progress: progress))
                }
                let crossedShow = progress >= EdgeFeedbackState.showThreshold
                    && lastSourceGlowProgress < EdgeFeedbackState.showThreshold
                if !headless, (crossedShow || now - lastSourceGlowNs > Self.sourceGlowIntervalNs),
                   EdgeFeedbackState.allowsSourceGlow(at: p, side: side, layout: layout, deadZone: deadZone) {
                    lastSourceGlowNs = now
                    lastSourceGlowProgress = progress
                    e.append {
                        DispatchQueue.main.async {
                            self.sourceOverlay.update(at: p, side: side, progress: progress)
                        }
                    }
                }
            }
            return
        }
        if pushAccum > 0, pushSide != nil {
            cancelPush()
            if !headless {
                e.append { DispatchQueue.main.async { self.sourceOverlay.retract() } }
            }
        }
    }

    private func isRemoteEpochActive(_ expected: UInt32) -> Bool {
        lock.withLock { remoteSide != nil && epoch == expected }
    }

    private func sideName(_ side: Side) -> String {
        switch side {
        case .left: return "left"
        case .right: return "right"
        case .top: return "top"
        case .bottom: return "bottom"
        }
    }

    private func recordCrossingLocked(direction: String, side: Side, epoch: UInt32, reason: String) {
        let counts = CursorHider.diagnosticCounts
        let ts = UInt64(Date().timeIntervalSince1970 * 1000)
        crossingLog.append(CrossingLog.Entry(
            timestampMs: ts,
            direction: direction,
            side: sideName(side),
            epoch: epoch,
            reason: reason,
            cursorHideCalls: counts.hideCalls,
            cursorReassertCalls: counts.reassertCalls,
            driftEvents: 0
        ))
    }

    private func syncCrossingCursorCounts(epoch: UInt32) {
        let counts = CursorHider.diagnosticCounts
        lock.withLock {
            crossingLog.updateCursorCounts(epoch: epoch, hideCalls: counts.hideCalls, reassertCalls: counts.reassertCalls)
        }
    }

    private func syncActivityAssertionLocked() {
        guard !headless else { return }
        let active = (remoteSide != nil) || driven
        if active {
            if activityToken == nil {
                activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "Glide active remote control"
                )
            }
        } else if let token = activityToken {
            activityToken = nil
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    private func desiredWatchdogIntervalNsLocked() -> UInt64 {
        let active = (remoteSide != nil) || driven
        let connected = link.isConnected
        let needsProbe = connected && keepalive == nil && (!udpFallback.verified || udpFallback.udpBlocked)
        return Self.watchdogIntervalNs(isActiveSession: active, needsUDPProbe: needsProbe)
    }

    private func syncWatchdogCadenceLocked() {
        guard !headless, let t = watchdog else { return }
        let desired = desiredWatchdogIntervalNsLocked()
        guard desired != watchdogCurrentIntervalNs else { return }
        watchdogCurrentIntervalNs = desired
        let interval = DispatchTimeInterval.nanoseconds(Int(desired))
        let leeway: DispatchTimeInterval = desired == Self.watchdogActiveIntervalNs
            ? .milliseconds(25) : .milliseconds(200)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    }

    private func enterRemote(side: Side, at p: CGPoint, departure: CGPoint? = nil,
                             reason: String = "edge", _ e: inout Effects) {
        remoteSide = side
        pushAccum = 0
        pushSide = nil
        lastSourceGlowProgress = 0
        sumX = 0; sumY = 0; moveSeq = 0
        heldButtonsTracker.resetRemote()
        epoch &+= 1
        let t = now()
        lastPongNs = t
        let anchor = departure ?? (headless ? nil : CGEvent(source: nil)?.location)
        cursorGuard.begin(anchor: anchor, nowNs: t)
        let capsFlags = capsLockSync.beginSource(localCapsLock: headless ? false : Injector.capsLockState())
        recordCrossingLocked(direction: "enter_remote", side: side, epoch: epoch, reason: reason)
        if !headless {
            Log.cursor.info("enterRemote side=\(self.sideName(side), privacy: .public) epoch=\(self.epoch) reason=\(reason, privacy: .public)")
        }
        sendControl(.enter(at: p, side: side.opposite, epoch: epoch))
        sendControl(.key(kind: 2, keycode: CapsLockSync.keycode, flags: capsFlags, autorepeat: false))
        syncActivityAssertionLocked()
        if !headless {
            let expectedEpoch = epoch
            e.append {
                guard self.isRemoteEpochActive(expectedEpoch) else { return }
                CGAssociateMouseAndMouseCursorPosition(0) // freeze our cursor; deltas keep coming
                DispatchQueue.main.async {
                    self.sourceOverlay.retract()
                    guard self.isRemoteEpochActive(expectedEpoch) else { return }
                    CursorHider.hide()
                    self.syncCrossingCursorCounts(epoch: expectedEpoch)
                }
            }
            startKeepalive()
        }
        syncWatchdogCadenceLocked()
        notify()
    }

    private func exitRemote(landing: (CGPoint, Side)?, notifyPeer: Bool, showJumpHalo: Bool = false,
                            reason: String = "exit", _ e: inout Effects) {
        guard let prevSide = remoteSide else { return }
        remoteSide = nil
        heldButtonsTracker.resetRemote()
        capsLockSync.endSource()
        cursorGuard.end()
        recordCrossingLocked(direction: "exit_remote", side: prevSide, epoch: epoch, reason: reason)
        if !headless {
            Log.cursor.info("exitRemote side=\(self.sideName(prevSide), privacy: .public) epoch=\(self.epoch) reason=\(reason, privacy: .public)")
        }
        if notifyPeer { sendControl(.releaseAll(epoch: epoch)) }
        syncActivityAssertionLocked()
        syncWatchdogCadenceLocked()
        let p = landing.map { Layout.landing($0.0, side: $0.1, displays, inset: entryInset) }
        if !headless {
            e.append {
                guard !self.isControllingRemote else { return }
                if let p { CGWarpMouseCursorPosition(p) }
                CGAssociateMouseAndMouseCursorPosition(1) // also cancels the post-warp event suppression
                let haloPoint = showJumpHalo ? (p ?? CGEvent(source: nil)?.location) : nil
                DispatchQueue.main.async {
                    guard !self.isControllingRemote else { return }
                    CursorHider.show()
                    CGAssociateMouseAndMouseCursorPosition(1) // guarantees association after any queued main-thread reassert
                    if let haloPoint, EdgeOverlayGeometry.shouldShowJumpHalo(crossedMac: true, crossedDisplay: false) {
                        self.overlay.jumpHalo(at: haloPoint)
                    }
                }
            }
        }
        notify()
    }

    /// Keeps both Wi-Fi radios out of power-save (the biggest latency spike on Wi-Fi).
    private func startKeepalive() {
        guard keepalive == nil else { return }
        // The handler takes the lock we hold, so it can't see `keepalive` before it's assigned.
        keepalive = makeRepeatingTimer(queue: link.queue, interval: Self.keepaliveInterval,
                                       leeway: Self.keepaliveLeeway) { [weak self] in
            guard let self else { return }
            let now = nowNs()
            let connected = self.link.isConnected
            let peerFallback = self.link.peerSupportsTCPFallback
            let result: (udpSeq: UInt32?, tcpSeq: UInt32?, changed: Bool) = self.lock.withLock {
                let active = self.remoteSide != nil
                    || Controller.elapsed(now, since: self.lastPushNs) < Controller.keepaliveLingerNs
                guard active, connected else {
                    self.keepalive?.cancel(); self.keepalive = nil
                    self.udpFallback.stopWaiting()
                    self.syncWatchdogCadenceLocked()
                    return (nil, nil, false)
                }
                let action = self.udpFallback.tick(now: now, active: true, peerSupportsTCPFallback: peerFallback)
                var udpSeq: UInt32?
                var tcpSeq: UInt32?
                if action.sendUDPPing { self.pingSeq &+= 1; udpSeq = self.pingSeq }
                if action.sendTCPPing { self.pingSeq &+= 1; tcpSeq = self.pingSeq }
                return (udpSeq, tcpSeq, action.stateChanged)
            }
            if let seq = result.udpSeq { self.link.sendDatagram(.ping(seq: seq, t: nowNs())) }
            if let seq = result.tcpSeq { self.link.send(.ping(seq: seq, t: nowNs())) }
            if result.changed { self.notify() }
        }
    }

    private func startWatchdog() {
        // Not `makeRepeatingTimer`: the first tick comes after `watchdogStartDelay`, not one interval.
        let t = DispatchSource.makeTimerSource(queue: link.queue)
        let initialNs = lock.withLock { () -> UInt64 in
            let desired = desiredWatchdogIntervalNsLocked()
            watchdogCurrentIntervalNs = desired
            return desired
        }
        let initialInterval = DispatchTimeInterval.nanoseconds(Int(initialNs))
        let initialLeeway: DispatchTimeInterval = initialNs == Self.watchdogActiveIntervalNs
            ? .milliseconds(25) : .milliseconds(200)
        t.schedule(deadline: .now() + Self.watchdogStartDelay, repeating: initialInterval, leeway: initialLeeway)
        var lastTapCheckNs: UInt64 = 0
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = nowNs()
            let connected = self.link.isConnected
            let peerFallback = self.link.peerSupportsTCPFallback
            var e: Effects = []
            let probe: (udpSeq: UInt32?, changed: Bool) = self.lock.withLock {
                if self.remoteSide != nil, Controller.elapsed(now, since: self.lastPongNs) > Controller.sourceWatchdogNs {
                    self.exitRemote(landing: nil, notifyPeer: true, reason: "watchdog", &e)
                }
                if self.driven, Controller.elapsed(now, since: self.lastPingNs) > Controller.targetWatchdogNs {
                    self.stopBeingDriven(notifyPeer: true, reason: "watchdog", &e)
                }
                var out: (UInt32?, Bool) = (nil, false)
                if connected, self.keepalive == nil, (!self.udpFallback.verified || self.udpFallback.udpBlocked) {
                    let action = self.udpFallback.tick(now: now, active: false, peerSupportsTCPFallback: peerFallback)
                    var udpSeq: UInt32?
                    if action.sendUDPPing { self.pingSeq &+= 1; udpSeq = self.pingSeq }
                    out = (udpSeq, action.stateChanged)
                }
                self.syncWatchdogCadenceLocked()
                return out
            }
            e.forEach { $0() }
            if let seq = probe.udpSeq { self.link.sendDatagram(.ping(seq: seq, t: nowNs())) }
            if probe.changed { self.notify() }
            if !self.headless, self.capture.isRunning,
               lastTapCheckNs == 0 || Controller.elapsed(now, since: lastTapCheckNs) >= Controller.tapCheckIntervalNs {
                lastTapCheckNs = now
                if !self.capture.isActive {
                    self.captureFailed()
                }
            }
        }
        watchdog = t
        t.resume()
    }

    private func startSecureInputMonitor() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.secureInputTimer == nil,
                  self.link.isConnected || self.isControllingRemote else { return }
            // Main queue: the first tick can't run before `secureInputTimer` is assigned.
            self.secureInputTimer = makeRepeatingTimer(queue: .main, interval: Self.secureInputPollInterval,
                                                       leeway: Self.secureInputPollLeeway) { [weak self] in
                guard let self else { return }
                guard self.link.isConnected || self.isControllingRemote else {
                    self.stopSecureInputMonitorOnMain()
                    return
                }
                self.refreshSecureInput()
            }
        }
    }

    private func stopSecureInputMonitor() {
        DispatchQueue.main.async { [weak self] in
            self?.stopSecureInputMonitorOnMain()
        }
    }

    private func stopSecureInputMonitorOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        secureInputTimer?.cancel()
        secureInputTimer = nil
        updateSecureInput(false)
    }

    func linkDidChange() { notify() }

    func linkDidConnect() {
        if !headless {
            Log.connection.info("Peer connected forwardSecret=\(self.link.isForwardSecret)")
        }
        lock.withLock {
            udpFallback.reset()
            bleDialFailures = 0
            link.send(.displays(localInfo))
            if layoutStamp > 0 { sendLayout() }
            syncWatchdogCadenceLocked()
        }
        ble.setLinkConnected(true)
        startSecureInputMonitor()
        notify()
    }

    func linkDidDisconnect() {
        if !headless {
            Log.connection.info("Peer disconnected")
        }
        var e: Effects = []
        lock.withLock {
            udpFallback.reset()
            endVisualAlignLocked(notifyPeer: false, &e)
            exitRemote(landing: nil, notifyPeer: false, reason: "disconnect", &e)
            stopBeingDriven(notifyPeer: false, reason: "disconnect", &e)
            syncActivityAssertionLocked()
            syncWatchdogCadenceLocked()
        }
        e.forEach { $0() }
        ble.setLinkConnected(false)
        stopSecureInputMonitor()
        if !headless { hideOverlays() }
        notify()
    }

    func linkReceived(_ m: Msg, via channel: LinkChannel) {
        switch m {
        case let .ping(seq, t):
            if channel == .udp {
                link.sendDatagram(.pong(seq: seq, t: t))
            } else {
                link.send(.pong(seq: seq, t: t))
            }
            let now = nowNs()
            let peerFallback = channel == .tcp ? link.peerSupportsTCPFallback : false
            let changed: Bool = lock.withLock {
                lastPingNs = now
                return channel == .tcp
                    ? udpFallback.notePeerTCPFallback(now: now, peerSupportsTCPFallback: peerFallback)
                    : false
            }
            if changed { notify() }
            return
        case let .pong(_, t):
            let now = nowNs()
            stats.add(rttNs: now &- t)
            let changed: Bool = lock.withLock {
                lastPongNs = now
                let c = udpFallback.notePong(via: channel, now: now)
                syncWatchdogCadenceLocked()
                return c
            }
            if changed { notify() }
            return
        default:
            break
        }
        let peerFallback = channel == .tcp ? link.peerSupportsTCPFallback : false
        var e: Effects = []
        let changed: Bool = lock.withLock {
            var c = false
            if channel == .tcp, case .move = m {
                c = udpFallback.notePeerTCPFallback(now: nowNs(), peerSupportsTCPFallback: peerFallback)
            }
            process(m, &e)
            return c
        }
        e.forEach { $0() }
        if changed { notify() }
    }

    private func process(_ m: Msg, _ e: inout Effects) {
        switch m {
        case let .displays(ds):
            receiveDisplays(ds)
        case let .layout(offset, stamp):
            receiveLayout(offset, stamp: stamp)
        case let .align(active, side):
            receiveAlign(active: active, side: side, &e)
        case let .enter(at, side, newEpoch):
            receiveEnter(at: at, side: side, epoch: newEpoch, &e)
        case let .move(moveEpoch, seq, sx, sy, flags, buttons):
            receiveMove(epoch: moveEpoch, seq: seq, sumX: sx, sumY: sy, flags: flags, buttons: buttons, &e)
        case let .button(type, button, flags, seq, sx, sy):
            receiveButton(type: type, button: button, flags: flags, seq: seq, sumX: sx, sumY: sy, &e)
        case let .key(kind, keycode, flags, autorepeat):
            receiveKey(kind: kind, keycode: keycode, flags: flags, autorepeat: autorepeat, &e)
        case let .event(data, seq, sx, sy):
            guard driven else { return }
            if isNewer(seq) { applyMove(seq: seq, sumX: sx, sumY: sy, flags: 0, allowExit: false, &e) }
            let p = cursor
            if !headless { e.append { Injector.replay(data, at: p) } }
        case let .releaseAll(endedEpoch):
            guard endedEpoch == drivenEpoch else { return }
            stopBeingDriven(notifyPeer: false, reason: "peer_release", &e)
        case let .leave(at, side, endedEpoch):
            guard endedEpoch == epoch else { return } // a stale leave from an earlier crossing
            exitRemote(landing: at.map { ($0, side) }, notifyPeer: false, reason: "peer_leave", &e)
        case let .nudge(at, side, progress):
            receiveNudge(at: at, side: side, progress: progress, &e)
        case .hello, .ping, .pong:
            break
        }
    }

    private func receiveDisplays(_ ds: [DisplayInfo]) {
        // No re-snapping here: if the other Mac's displays changed, it re-arranges and sends
        // the result itself, so there's exactly one source for every change.
        peerInfo = ds
        layout.peer = ds.map(\.rect)
        if layout.offset == nil, layoutStamp == 0, let side = Settings.shared.peerSide,
           let o = layout.placed(on: side) {
            Settings.shared.peerSide = nil // migrate the pre-arrangement setting once
            commitLayout(o)
        }
        notify()
    }

    private func receiveLayout(_ offset: CGPoint?, stamp: UInt64) {
        var sync = LayoutSync(offset: layout.offset, stamp: layoutStamp)
        switch sync.receive(offset, stamp: stamp, theyWinTies: (link.peerID ?? "") < link.myID) {
        case .adopted:
            adoptLayout(sync)
            notify()
        case .replyWithOurs:
            sendLayout()
        case .same:
            break
        }
    }

    private func receiveAlign(active: Bool, side: Side?, _ e: inout Effects) {
        guard active else {
            endVisualAlignLocked(notifyPeer: false, &e)
            return
        }
        if alignRole == .initiator {
            // Simultaneous start: smaller device ID remains initiator; larger yields to target.
            if let peer = link.peerID, link.myID < peer { return }
        }
        guard settings.enabled, !isSessionBlocked, !displays.isEmpty else {
            sendControl(.align(active: false, side: nil))
            return
        }
        endRemoteAndDrivenLocked(&e, reason: "visual_align")
        let wasTarget = (alignRole == .target)
        alignRole = .target
        alignHoveredSide = side
        if !wasTarget {
            let wake = wakeDisplay
            e.append { wake() }
        }
        if !headless {
            let peerName = link.peerName ?? "Other Mac"
            e.append {
                DispatchQueue.main.async {
                    self.visualAlign.showOrUpdateTarget(peerName: peerName, hoveredSide: side)
                }
            }
        }
        if !wasTarget { notify() }
    }

    private func receiveEnter(at: CGPoint, side: Side, epoch newEpoch: UInt32, _ e: inout Effects) {
        if remoteSide != nil {
            // Both Macs pushed through at once. The smaller device ID wins and keeps control;
            // the other yields when the winner's `enter` reaches it.
            if let peer = link.peerID, link.myID < peer { return }
            exitRemote(landing: nil, notifyPeer: false, reason: "simultaneous_enter", &e)
        }
        let capActive = captureActiveOverride ?? capture.isActive
        guard settings.enabled, !isSessionBlocked, capActive, !displays.isEmpty else {
            let tapDead = !headless && capture.isRunning && !capture.isActive
            sendControl(.leave(at: nil, side: side, epoch: newEpoch))
            if !headless {
                e.append {
                    DispatchQueue.main.async { self.overlay.hide() }
                    if tapDead { self.captureFailed() }
                }
            }
            return
        }
        let edgeEntry = EdgeOverlayGeometry.isEdgeEntry(at: at, side: side, displays: displays)
        let p = Layout.landing(at, side: side, displays, inset: entryInset)
        let wasDriven = driven
        let oldCursor = cursor
        if wasDriven { releaseHeld(&e) }
        mouseEventNumbers.resetActive()
        let t = now()
        driven = true
        drivenSide = side
        drivenEpoch = newEpoch
        lastSeq = 0; lastSumX = 0; lastSumY = 0
        pendingMove = nil
        returnAccum = 0
        takeover.reset()
        lastClick = nil
        lastPingNs = t
        cursor = p
        capsLockSync.beginTarget(localCapsLock: wasDriven ? capsLockSync.savedLocal
                                              : (headless ? false : Injector.capsLockState()))
        recordCrossingLocked(direction: "enter_driven", side: side, epoch: newEpoch,
                             reason: edgeEntry ? "edge" : "shortcut")
        if !headless {
            Log.cursor.info("receiveEnter side=\(self.sideName(side), privacy: .public) epoch=\(newEpoch)")
        }
        syncActivityAssertionLocked()
        syncWatchdogCadenceLocked()
        if wakeThrottle.shouldWakeOnEnter(now: t) {
            let wake = wakeDisplay
            e.append { wake() }
        }
        if !headless {
            let crossedMac = !wasDriven
            let crossedDisplay = Displays.display(at: oldCursor, displays) != Displays.display(at: p, displays)
            let showHalo = !edgeEntry
                && EdgeOverlayGeometry.shouldShowJumpHalo(crossedMac: crossedMac, crossedDisplay: crossedDisplay)
            e.append {
                CGWarpMouseCursorPosition(p)
                CGAssociateMouseAndMouseCursorPosition(1)
                Injector.move(to: p, dx: 0, dy: 0, heldButtons: [], flags: 0)
                DispatchQueue.main.async {
                    if edgeEntry {
                        self.overlay.breakthrough(at: p)
                    } else if showHalo {
                        self.overlay.jumpHalo(at: p)
                    } else {
                        self.overlay.retract()
                    }
                }
            }
        }
        notify()
    }

    private func receiveMove(epoch moveEpoch: UInt32, seq: UInt32, sumX sx: Double, sumY sy: Double,
                             flags: UInt64, buttons: UInt32, _ e: inout Effects) {
        guard driven, moveEpoch == drivenEpoch, isNewer(seq) else { return }
        if buttons != heldMask {
            // The matching button event (TCP) hasn't arrived yet; apply this once it has.
            pendingMove = (seq, sx, sy, flags, buttons)
            return
        }
        pendingMove = nil
        applyMove(seq: seq, sumX: sx, sumY: sy, flags: flags, allowExit: true, &e)
    }

    private func receiveButton(type: UInt32, button: UInt8, flags: UInt64, seq: UInt32,
                               sumX sx: Double, sumY sy: Double, _ e: inout Effects) {
        guard driven else { return }
        if isNewer(seq) { applyMove(seq: seq, sumX: sx, sumY: sy, flags: flags, allowExit: false, &e) }
        let down = CGEventType.isMouseButtonDown(type)
        let clicks = clickCount(button: button, down: down)
        let eventNum = down ? mouseEventNumbers.numberForDown(button: button)
                            : mouseEventNumbers.numberForUp(button: button)
        if down { heldButtons.insert(button) } else { heldButtons.remove(button) }
        let p = cursor
        if !headless {
            e.append {
                let merged = Injector.mergedModifierFlags(sourceFlags: flags, localFlags: Injector.localModifierFlags())
                Injector.button(type: type, button: button, clicks: clicks, flags: merged, at: p, eventNumber: eventNum)
            }
        }
        if let pm = pendingMove, pm.buttons == heldMask {
            pendingMove = nil
            if isNewer(pm.seq) {
                applyMove(seq: pm.seq, sumX: pm.sumX, sumY: pm.sumY, flags: pm.flags, allowExit: true, &e)
            }
        }
    }

    private func receiveKey(kind: UInt8, keycode: UInt16, flags: UInt64, autorepeat: Bool, _ e: inout Effects) {
        guard driven else { return }
        let capsAction = capsLockSync.handleTargetKey(kind: kind, keycode: keycode, flags: flags)
        if kind == 2 && keycode == CapsLockSync.keycode {
            if case let .set(enabled) = capsAction, !headless {
                e.append {
                    Injector.setCapsLock(enabled)
                    Injector.key(kind: 2, keycode: CapsLockSync.keycode, flags: flags, autorepeat: false)
                }
            }
            return
        }
        if case let .set(enabled) = capsAction, !headless {
            e.append { Injector.setCapsLock(enabled) }
        }
        switch kind {
        case 0: heldKeys.insert(keycode)
        case 1: heldKeys.remove(keycode)
        default:
            if let mask = Injector.modifierMasks[keycode] {
                if CGEventFlags(rawValue: flags).contains(mask) {
                    heldModifiers.insert(keycode)
                } else {
                    // Left and right keys share one flag: it's clear, so neither is held.
                    heldModifiers = heldModifiers.filter { Injector.modifierMasks[$0] != mask }
                }
            }
        }
        if !headless { e.append { Injector.key(kind: kind, keycode: keycode, flags: flags, autorepeat: autorepeat) } }
    }

    private func receiveNudge(at: CGPoint, side: Side, progress: Double, _ e: inout Effects) {
        let capRunning = captureActiveOverride ?? capture.isRunning
        guard !driven, remoteSide == nil, settings.enabled, !isSessionBlocked, capRunning else { return }
        if wakeThrottle.shouldWakeOnNudge(progress: progress, now: now()) {
            let wake = wakeDisplay
            e.append { wake() }
        }
        if !headless {
            e.append { DispatchQueue.main.async { self.overlay.update(at: at, side: side, progress: progress) } }
        }
    }

    private func exitHit(from cur: CGPoint, to raw: CGPoint) -> (side: Side, to: CGPoint?)? {
        guard Displays.display(at: raw, displays) == nil else { return nil }
        let dz = settings.cornerDeadZone
        if layout.offset != nil { return layout.crossing(from: cur, to: raw, cornerDeadZone: dz).map { ($0.side, $0.to) } }
        // No arrangement here yet: the edge we were entered through leads back.
        guard Displays.crossing(from: cur, to: raw, side: drivenSide, displays) != nil else { return nil }
        let along = drivenSide.along(raw)
        guard !layout.isInCornerDeadZone(at: cur, side: drivenSide, along: along, deadZone: dz) else { return nil }
        return (drivenSide, nil)
    }

    private var heldMask: UInt32 {
        heldButtons.reduce(0) { $0 | (UInt32(1) << UInt32(min($1, HeldButtonsTracker.maxButtonNumber))) }
    }

    private func isNewer(_ seq: UInt32) -> Bool { Int32(bitPattern: seq &- lastSeq) > 0 }

    private func applyMove(seq: UInt32, sumX sx: Double, sumY sy: Double, flags: UInt64,
                           allowExit: Bool, _ e: inout Effects) {
        let dx = sx - lastSumX, dy = sy - lastSumY
        lastSeq = seq; lastSumX = sx; lastSumY = sy
        let cur = cursor
        let raw = CGPoint(x: cur.x + dx, y: cur.y + dy)
        if allowExit, heldButtons.isEmpty, let hit = exitHit(from: cur, to: raw) {
            returnAccum += hit.side.outward(dx: dx, dy: dy)
            if returnAccum >= returnThreshold {
                releaseHeld(&e)
                mouseEventNumbers.resetActive()
                driven = false
                takeover.reset()
                recordCrossingLocked(direction: "exit_driven", side: hit.side, epoch: drivenEpoch, reason: "edge_return")
                if !headless {
                    Log.cursor.info("edgeReturn side=\(self.sideName(hit.side), privacy: .public) epoch=\(self.drivenEpoch)")
                }
                sendControl(.leave(at: hit.to, side: hit.side.opposite, epoch: drivenEpoch))
                syncActivityAssertionLocked()
                syncWatchdogCadenceLocked()
                notify()
                return
            }
        } else {
            returnAccum = 0
        }
        let p = Displays.clamp(raw, displays)
        cursor = p
        if !heldButtons.isEmpty, let c = lastClick,
           abs(p.x - c.at.x) > Self.doubleClickSlop || abs(p.y - c.at.y) > Self.doubleClickSlop {
            lastClick = nil
        }
        let held = heldButtons
        let clicks = lastClick?.count ?? 0
        let eventNum = mouseEventNumbers.numberForDrag(heldButtons: held)
        if !headless {
            e.append {
                let effectiveFlags = held.isEmpty
                    ? flags
                    : Injector.mergedModifierFlags(sourceFlags: flags, localFlags: Injector.localModifierFlags())
                Injector.move(to: p, dx: dx, dy: dy, heldButtons: held, flags: effectiveFlags,
                              clickState: clicks, eventNumber: eventNum)
            }
        }
    }

    /// Double/triple clicks are decided here from the target cursor (the source's frozen cursor
    /// would make every click look like it's in the same spot).
    private func clickCount(button: UInt8, down: Bool) -> Int64 {
        let t = now()
        guard down else { return lastClick?.button == button ? lastClick!.count : 1 }
        var count: Int64 = 1
        if let c = lastClick, c.button == button, Self.elapsed(t, since: c.ns) <= doubleClickNs,
           abs(c.at.x - cursor.x) <= Self.doubleClickSlop, abs(c.at.y - cursor.y) <= Self.doubleClickSlop {
            count = c.count + 1
        }
        lastClick = (button, cursor, t, count)
        return count
    }

    private func stopBeingDriven(notifyPeer: Bool, reason: String = "stop", _ e: inout Effects) {
        guard driven else { return }
        releaseHeld(&e)
        mouseEventNumbers.resetActive()
        driven = false
        pendingMove = nil
        takeover.reset()
        recordCrossingLocked(direction: "exit_driven", side: drivenSide, epoch: drivenEpoch, reason: reason)
        if !headless {
            Log.cursor.info("stopBeingDriven side=\(self.sideName(self.drivenSide), privacy: .public) epoch=\(self.drivenEpoch) reason=\(reason, privacy: .public)")
        }
        if notifyPeer { sendControl(.leave(at: nil, side: drivenSide.opposite, epoch: drivenEpoch)) }
        syncActivityAssertionLocked()
        syncWatchdogCadenceLocked()
        notify()
    }

    private func releaseHeld(_ e: inout Effects) {
        let p = cursor
        let buttons = heldButtons, keys = heldKeys, mods = heldModifiers
        heldButtons = []; heldKeys = []; heldModifiers = []
        let buttonUps: [(UInt8, Int64)] = buttons.map { ($0, mouseEventNumbers.numberForUp(button: $0)) }
        let restoreCaps: Bool?
        if case let .set(enabled) = capsLockSync.endTarget() {
            restoreCaps = enabled
        } else {
            restoreCaps = nil
        }
        guard !(buttonUps.isEmpty && keys.isEmpty && mods.isEmpty && restoreCaps == nil), !headless else { return }
        e.append {
            for (b, eventNum) in buttonUps {
                Injector.button(type: CGEventType.mouseUp(button: b).rawValue, button: b, clicks: 1,
                                flags: 0, at: p, eventNumber: eventNum)
            }
            for k in keys { Injector.key(kind: 1, keycode: k, flags: 0, autorepeat: false) }
            for k in mods { Injector.key(kind: 2, keycode: k, flags: 0, autorepeat: false) }
            if let enabled = restoreCaps {
                Injector.setCapsLock(enabled)
                let flags: UInt64 = enabled ? CGEventFlags.maskAlphaShift.rawValue : 0
                Injector.key(kind: 2, keycode: CapsLockSync.keycode, flags: flags, autorepeat: false)
            }
        }
    }

    private func notify() {
        guard let cb = onStateChange else { return }
        DispatchQueue.main.async { cb() }
    }

    private func testRun(_ body: (inout Effects) -> Void) {
        precondition(headless)
        var e: Effects = []
        lock.withLock { body(&e) }
        e.forEach { $0() }
    }

    func testReceive(_ m: Msg) { testRun { process(m, &$0) } }

    func testEnterRemote(side: Side, at p: CGPoint) { testRun { enterRemote(side: side, at: p, reason: "test", &$0) } }

    func testSetSessionActive(_ active: Bool) {
        testRun { applySession({ $0.setSessionActive(active) }, &$0) }
    }

    func testSetScreenSaverActive(_ active: Bool) {
        testRun { applySession({ $0.setScreenSaverActive(active) }, &$0) }
    }

    func testCanStartRemote(connected: Bool = true) -> Bool {
        precondition(headless)
        let (enabled, _, cursorLocked) = settings.crossingSettings
        return lock.withLock { canStartRemoteNow(enabled: enabled, connected: connected, cursorLocked: cursorLocked) }
    }

    var testHeldInputCount: Int {
        precondition(headless)
        return lock.withLock { heldButtons.count + heldKeys.count + heldModifiers.count }
    }

    var testLastClickCount: Int64? {
        precondition(headless)
        return lock.withLock { lastClick?.count }
    }

    func testSetPeerSupportsVisualAlign(_ supported: Bool) {
        precondition(headless)
        lock.withLock { peerSupportsVisualAlignOverride = supported }
    }

    func testStartVisualAlign() { testRun { startVisualAlignLocked(&$0) } }

    func testUpdateVisualAlignHover(side: Side?) { testRun { _ in updateVisualAlignHoverLocked(side: side) } }

    func testCommitVisualAlign(side: Side, at p: CGPoint) { testRun { commitVisualAlignLocked(side: side, at: p, &$0) } }

    func testCancelVisualAlign(notifyPeer: Bool = true) { testRun { endVisualAlignLocked(notifyPeer: notifyPeer, &$0) } }

    var testAlignHoveredSide: Side? {
        precondition(headless)
        return lock.withLock { alignHoveredSide }
    }
}
