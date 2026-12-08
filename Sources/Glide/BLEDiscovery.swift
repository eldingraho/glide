import CoreBluetooth
import Foundation
import Network

enum BLEPolicy {
    struct Input: Equatable {
        var enabled: Bool
        var bluetoothPoweredOn: Bool
        var bluetoothAuthorized: Bool
        var linkConnected: Bool
        var pairingWindowOpen: Bool
        var hasBeaconKeyAndPeerID: Bool
        var disconnectedSince: TimeInterval?
        var now: TimeInterval
    }

    struct Action: Equatable {
        var advertiseBeacon: Bool
        var advertisePairing: Bool
        var scan: Bool
        var nextTransitionIn: TimeInterval?

        static let idle = Action(advertiseBeacon: false, advertisePairing: false, scan: false, nextTransitionIn: nil)
    }

    static let bonjourHeadStart: TimeInterval = 8
    static let activeBurstWindow: TimeInterval = 600
    static let scanBurstOn: TimeInterval = 10
    static let activeBurstCycle: TimeInterval = 30
    static let idleBurstCycle: TimeInterval = 120

    static func evaluate(_ input: Input) -> Action {
        guard input.bluetoothPoweredOn && input.bluetoothAuthorized else { return .idle }
        if input.pairingWindowOpen {
            let advBeacon = input.enabled && !input.linkConnected && input.hasBeaconKeyAndPeerID
            return Action(advertiseBeacon: advBeacon, advertisePairing: true, scan: true, nextTransitionIn: nil)
        }
        guard input.enabled, !input.linkConnected else { return .idle }
        let advBeacon = input.hasBeaconKeyAndPeerID
        let start = input.disconnectedSince ?? input.now
        let elapsed = max(0, input.now - start)
        if elapsed < bonjourHeadStart {
            return Action(advertiseBeacon: advBeacon, advertisePairing: false, scan: false,
                          nextTransitionIn: bonjourHeadStart - elapsed)
        }
        let (scan, next) = elapsed < activeBurstWindow
            ? burstPhase(sinceBurstStart: elapsed - bonjourHeadStart, cycle: activeBurstCycle)
            : burstPhase(sinceBurstStart: elapsed - activeBurstWindow, cycle: idleBurstCycle)
        return Action(advertiseBeacon: advBeacon, advertisePairing: false, scan: scan, nextTransitionIn: next)
    }

    static func burstPhase(sinceBurstStart t: TimeInterval, cycle: TimeInterval) -> (scan: Bool, next: TimeInterval) {
        let pos = t.truncatingRemainder(dividingBy: cycle)
        let scan = pos < scanBurstOn
        return (scan, scan ? (scanBurstOn - pos) : (cycle - pos))
    }
}

/// Runs entirely on its own serial queue (`glide.ble`). Never instantiates `CBCentralManager` or
/// `CBPeripheralManager` until the user opts in to BLE discovery or opens Pair Nearby, so launch
/// and auto-updates never trigger an unexpected Bluetooth TCC prompt.
final class BLEDiscovery: NSObject {
    static let pairServiceUUID = CBUUID(string: "6E400001-7B2C-4F9A-9D3E-8A1C5E3B4F10")
    static let infoCharUUID = CBUUID(string: "6E400002-7B2C-4F9A-9D3E-8A1C5E3B4F10")
    static let ctrlCharUUID = CBUUID(string: "6E400003-7B2C-4F9A-9D3E-8A1C5E3B4F10")
    static let evtCharUUID = CBUUID(string: "6E400004-7B2C-4F9A-9D3E-8A1C5E3B4F10")

    static let rssiCutoff = -75
    static let maxNearbyPeers = 8
    static let beaconRotationSeconds: TimeInterval = 60
    static let dialRateLimitSeconds: TimeInterval = 5
    static let minPolicyRecheckSeconds: TimeInterval = 0.25
    static let completedCloseDelaySeconds: TimeInterval = 0.5
    static let sessionTimeoutGraceSeconds: TimeInterval = 0.5
    static let nearbyPeerFreshSeconds: TimeInterval = 30
    static let maxNegativeCacheEntries = 256
    /// CoreBluetooth reports RSSI 127 when it is unavailable.
    static let rssiUnavailable = 127
    /// Smallest GATT chunk (default ATT MTU 23 minus the 3-byte header).
    static let minChunkBytes = 20

    struct NearbyPeer: Equatable {
        let id: UUID
        let name: String
        let rssi: Int
        let lastSeen: TimeInterval
    }

    enum PairingUIState: Equatable {
        case closed
        case scanning([NearbyPeer])
        case connecting(peerName: String)
        case comparing(sas: String, peerName: String)
        case waitingPeerConfirm(sas: String, peerName: String)
        case completed(peerName: String)
        case failed(String)
    }

    enum BluetoothState: Equatable {
        case inactive
        case unauthorized
        case poweredOff
        case unsupported
        case ready
    }

    let queue = DispatchQueue(label: "glide.ble", qos: .utility)

    private let myDeviceID: String
    private let myName: String
    private let settings: Settings

    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    private var physicalPathMonitor: NWPathMonitor?
    private var preferredPhysicalInterfaces: [String] = []

    private var enabled = false
    private var linkConnected = false
    private var disconnectedSince: TimeInterval?
    private var wantP2PFlag = false
    private var lanUnreachableFlag = false
    private lazy var policyTimer = DelayedAction(queue: queue)
    private lazy var rotateTimer = DelayedAction(queue: queue)
    private var currentBeaconUUID: CBUUID?
    private var isAdvertising = false
    private var isScanning = false
    private var scanFilterPairingOnly: Bool?
    private var pairServicePublished = false
    private var negativeCache: Set<Data> = []
    private var negativeCacheClearedAt: TimeInterval = 0
    private var lastDialedIP: [String: TimeInterval] = [:]

    private let pairingGate = BLEPairingGate()
    private lazy var pairingWindowTimer = DelayedAction(queue: queue)
    private lazy var pairingSessionTimer = DelayedAction(queue: queue)
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var nearbyPeers: [UUID: NearbyPeer] = [:]
    private var probingPeripherals: Set<UUID> = []

    private var centralPeer: CBPeripheral?
    private var centralCtrlChar: CBCharacteristic?
    private var centralEvtChar: CBCharacteristic?
    private var centralSession: BLEPairingSession?
    private var centralReassembler = BLEReassembler()

    private var evtChar: CBMutableCharacteristic?
    private var subscribedCentral: CBCentral?
    private var responderSession: BLEPairingSession?
    private var responderReassembler = BLEReassembler()
    private var pendingNotifyChunks: [Data] = []

    private let stateLock = NSLock()
    private var _btState: BluetoothState = .inactive
    private var _pairingUIState: PairingUIState = .closed
    private var _lastPeerBeaconAt: TimeInterval?
    private var _lastPeerIPv4: String?

    var bluetoothState: BluetoothState { stateLock.withLock { _btState } }
    var pairingUIState: PairingUIState { stateLock.withLock { _pairingUIState } }
    var lastPeerBeaconAt: TimeInterval? { stateLock.withLock { _lastPeerBeaconAt } }
    var lastPeerIPv4: String? { stateLock.withLock { _lastPeerIPv4 } }

    /// Called on `queue`.
    var onPeerBeacon: ((_ ipv4: String?, _ flags: BLEBeacon.Flags) -> Void)?
    /// Called on `main`.
    var onStateChange: (() -> Void)?
    /// Called on `main`.
    var onPairingUIUpdate: ((PairingUIState) -> Void)?
    /// Called on `main`.
    var onPairingCompleted: ((BLEPairing.Result) -> Void)?

    /// Safe to call without instantiating CoreBluetooth managers (never triggers TCC prompt).
    static var authorization: CBManagerAuthorization {
        CBManager.authorization
    }

    init(deviceID: String, name: String, settings: Settings = .shared) {
        self.myDeviceID = deviceID
        self.myName = BLEPairing.clampName(name)
        self.settings = settings
        super.init()
    }

    private var now: TimeInterval { Date().timeIntervalSince1970 }

    private var activeSession: (session: BLEPairingSession, isCentral: Bool)? {
        if let s = centralSession { return (s, true) }
        if let s = responderSession { return (s, false) }
        return nil
    }

    private var hasActivePairingSession: Bool { centralSession != nil || responderSession != nil }

    func setEnabled(_ on: Bool) {
        queue.async {
            self.enabled = on
            if on {
                self.ensureManagers()
                self.startPhysicalPathMonitor()
            } else if !self.pairingGate.isOpen {
                self.stopPhysicalPathMonitor()
            }
            self.reconcilePolicy()
            self.publishState()
        }
    }

    func setLinkConnected(_ connected: Bool) {
        queue.async {
            let wasConnected = self.linkConnected
            self.linkConnected = connected
            if connected {
                self.disconnectedSince = nil
                self.wantP2PFlag = false
                self.lanUnreachableFlag = false
            } else if wasConnected || self.disconnectedSince == nil {
                self.disconnectedSince = self.now
            }
            self.reconcilePolicy()
        }
    }

    func setBeaconFlags(wantP2P: Bool, lanUnreachable: Bool) {
        queue.async {
            let changed = (self.wantP2PFlag != wantP2P || self.lanUnreachableFlag != lanUnreachable)
            self.wantP2PFlag = wantP2P
            self.lanUnreachableFlag = lanUnreachable
            if changed { self.reconcilePolicy() }
        }
    }

    func wakeOrRefresh() {
        queue.async {
            if !self.linkConnected {
                self.disconnectedSince = self.now - BLEPolicy.bonjourHeadStart
            }
            self.negativeCache.removeAll()
            self.lastDialedIP.removeAll()
            self.reconcilePolicy()
        }
    }

    func sleep() {
        queue.async {
            self.policyTimer.cancel()
            self.rotateTimer.cancel()
            if self.isScanning {
                self.central?.stopScan()
                self.isScanning = false
                self.scanFilterPairingOnly = nil
            }
            if self.isAdvertising { self.peripheral?.stopAdvertising(); self.isAdvertising = false }
            self.closePairingWindowOnQueue()
        }
    }

    func openPairingWindow() {
        queue.async {
            self.ensureManagers()
            self.startPhysicalPathMonitor()
            self.pairingGate.open(now: self.now)
            self.clearNearbyPeers()
            self.schedulePairingWindowTimeout()
            self.publishPairingUI(.scanning([]))
            self.reconcilePolicy()
        }
    }

    func closePairingWindow() {
        queue.async {
            self.closePairingWindowOnQueue()
        }
    }

    func startPairing(with peerID: UUID) {
        queue.async {
            let now = self.now
            guard self.pairingGate.beginSession(now: now),
                  let periph = self.discoveredPeripherals[peerID],
                  let info = self.nearbyPeers[peerID] else {
                return
            }
            self.centralPeer = periph
            self.centralCtrlChar = nil
            self.centralEvtChar = nil
            self.centralReassembler.reset()
            self.centralSession = self.makeSession(role: .initiator, now: now)
            self.schedulePairingSessionTimeout()
            self.publishPairingUI(.connecting(peerName: info.name))
            periph.delegate = self
            self.central?.connect(periph, options: nil)
        }
    }

    func confirmPairingCodeMatch() {
        queue.async {
            guard let (session, isCentral) = self.activeSession else { return }
            if let msg = session.userConfirmed(now: self.now) {
                self.send(msg, isCentral: isCentral)
            }
            self.handleSessionState(session, isCentral: isCentral)
        }
    }

    func rejectPairingCodeMatch() {
        queue.async {
            guard let (session, isCentral) = self.activeSession else { return }
            if let msg = session.userRejected(reason: .codeMismatch) {
                self.send(msg, isCentral: isCentral)
            }
            self.teardownActivePairingSession(failed: true, uiMessage: Self.codeMismatchText)
        }
    }

    private func ensureManagers() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: queue,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
        if peripheral == nil {
            peripheral = CBPeripheralManager(delegate: self, queue: queue,
                                             options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        }
    }

    private func startPhysicalPathMonitor() {
        guard physicalPathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let physical = path.availableInterfaces
                .filter { $0.type == .wifi || $0.type == .wiredEthernet }
                .map(\.name)
            self.preferredPhysicalInterfaces = physical
            if self.isAdvertising { self.reconcilePolicy() }
        }
        m.start(queue: queue)
        physicalPathMonitor = m
    }

    private func stopPhysicalPathMonitor() {
        physicalPathMonitor?.cancel()
        physicalPathMonitor = nil
    }

    private func currentBeaconKeys() -> [Data] {
        var keys = settings.beaconKeyStore.load().all
        if keys.isEmpty, let code = settings.pairingCode, let boot = BLEBeacon.bootstrapKey(fromPairingCode: code) {
            keys.append(boot)
        }
        return keys
    }

    private func currentBluetoothState() -> BluetoothState {
        guard central != nil || peripheral != nil else { return .inactive }
        switch CBManager.authorization {
        case .denied, .restricted:
            return .unauthorized
        default:
            break
        }
        let cState = central?.state ?? .unknown
        let pState = peripheral?.state ?? .unknown
        if cState == .unsupported || pState == .unsupported { return .unsupported }
        if cState == .poweredOff || pState == .poweredOff { return .poweredOff }
        if cState == .poweredOn && pState == .poweredOn { return .ready }
        return .inactive
    }

    private func managerStateChanged() {
        reconcilePolicy()
        publishState()
    }

    private func publishState() {
        let bt = currentBluetoothState()
        stateLock.withLock { _btState = bt }
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    private func publishPairingUI(_ ui: PairingUIState) {
        stateLock.withLock { _pairingUIState = ui }
        DispatchQueue.main.async { [weak self] in self?.onPairingUIUpdate?(ui) }
    }

    private func reconcilePolicy() {
        policyTimer.cancel()
        let btState = currentBluetoothState()
        let hasKeyAndPeer = !currentBeaconKeys().isEmpty && (settings.pairedPeerID?.isEmpty == false)
        let action = BLEPolicy.evaluate(BLEPolicy.Input(
            enabled: enabled,
            bluetoothPoweredOn: btState == .ready,
            bluetoothAuthorized: CBManager.authorization == .allowedAlways || CBManager.authorization == .notDetermined,
            linkConnected: linkConnected,
            pairingWindowOpen: pairingGate.isOpen,
            hasBeaconKeyAndPeerID: hasKeyAndPeer,
            disconnectedSince: disconnectedSince,
            now: now
        ))

        if action.advertisePairing {
            ensurePairServicePublished()
        } else if pairServicePublished {
            peripheral?.removeAllServices()
            pairServicePublished = false
            evtChar = nil
            subscribedCentral = nil
        }

        if action.advertiseBeacon || action.advertisePairing {
            startOrRefreshAdvertising(beacon: action.advertiseBeacon, pairing: action.advertisePairing)
            if action.advertiseBeacon {
                scheduleBeaconRotation()
            } else {
                rotateTimer.cancel()
            }
        } else {
            rotateTimer.cancel()
            if isAdvertising {
                peripheral?.stopAdvertising()
                isAdvertising = false
                currentBeaconUUID = nil
            }
        }

        if action.scan {
            let pairingOnly = !action.advertiseBeacon && pairingGate.isOpen
            if let c = central, c.state == .poweredOn, !isScanning || scanFilterPairingOnly != pairingOnly {
                if isScanning { c.stopScan() }
                // Flow A needs nil serviceUUIDs because beacons are rotating 128-bit UUIDs.
                // When only pairing is active, filter by G_pair to minimize wakeups.
                let filter: [CBUUID]? = pairingOnly ? [Self.pairServiceUUID] : nil
                c.scanForPeripherals(withServices: filter, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                isScanning = true
                scanFilterPairingOnly = pairingOnly
            }
        } else if isScanning {
            central?.stopScan()
            isScanning = false
            scanFilterPairingOnly = nil
        }

        if let next = action.nextTransitionIn {
            policyTimer.schedule(after: max(Self.minPolicyRecheckSeconds, next)) { [weak self] in self?.reconcilePolicy() }
        }
    }

    private func ensurePairServicePublished() {
        guard !pairServicePublished, let p = peripheral, p.state == .poweredOn else { return }
        let infoData = encodeInfoCharacteristic()
        let infoChar = CBMutableCharacteristic(type: Self.infoCharUUID, properties: [.read], value: infoData, permissions: [.readable])
        let ctrlChar = CBMutableCharacteristic(type: Self.ctrlCharUUID, properties: [.write], value: nil, permissions: [.writeable])
        let notifyChar = CBMutableCharacteristic(type: Self.evtCharUUID, properties: [.notify], value: nil, permissions: [.readable])
        let service = CBMutableService(type: Self.pairServiceUUID, primary: true)
        service.characteristics = [infoChar, ctrlChar, notifyChar]
        evtChar = notifyChar
        p.add(service)
        pairServicePublished = true
    }

    private func encodeInfoCharacteristic() -> Data {
        var out = Data()
        out.append(BLEPairing.version)
        let nameBytes = Data(myName.utf8).prefix(BLEPairing.maxNameBytes)
        out.append(UInt8(nameBytes.count))
        out.append(nameBytes)
        return out
    }

    private static func decodeInfoCharacteristic(_ data: Data) -> String? {
        guard data.count >= 2, data[0] == BLEPairing.version else { return nil }
        let len = Int(data[1])
        guard len > 0, len <= BLEPairing.maxNameBytes, data.count >= 2 + len else { return nil }
        return String(decoding: data.subdata(in: 2..<(2 + len)), as: UTF8.self)
    }

    private func startOrRefreshAdvertising(beacon: Bool, pairing: Bool) {
        guard let p = peripheral, p.state == .poweredOn else { return }
        var uuids: [CBUUID] = []
        if pairing {
            uuids.append(Self.pairServiceUUID)
        }
        if beacon, let key = currentBeaconKeys().first {
            let choice = LocalEndpoints.select(
                interfaces: LocalEndpoints.snapshotInterfaces(),
                preferredInterfaces: preferredPhysicalInterfaces
            )
            var flags: BLEBeacon.Flags = []
            if wantP2PFlag { flags.insert(.wantP2P) }
            if lanUnreachableFlag { flags.insert(.lanUnreachable) }
            let payload = BLEBeacon.Payload(ipv4: choice?.ipv4, flags: flags)
            let bytes = BLEBeacon.seal(
                payload: payload,
                sessionKey: key,
                senderDeviceID: myDeviceID,
                unixTime: now
            )
            if let uuidStr = BLEBeacon.uuidString(from: bytes) {
                let u = CBUUID(string: uuidStr)
                currentBeaconUUID = u
                uuids.append(u)
            }
        }
        guard !uuids.isEmpty else { return }
        if isAdvertising { p.stopAdvertising() }
        // Intentionally omit CBAdvertisementDataLocalNameKey so hostnames are never broadcast.
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: uuids])
        isAdvertising = true
    }

    private func scheduleBeaconRotation() {
        rotateTimer.schedule(after: Self.beaconRotationSeconds) { [weak self] in self?.reconcilePolicy() }
    }

    private func closePairingWindowOnQueue() {
        pairingWindowTimer.cancel()
        pairingSessionTimer.cancel()
        for id in probingPeripherals {
            if let p = discoveredPeripherals[id] { central?.cancelPeripheralConnection(p) }
        }
        resetPairingSessions()
        clearNearbyPeers()
        pairingGate.close()
        publishPairingUI(.closed)
        if !enabled { stopPhysicalPathMonitor() }
        reconcilePolicy()
    }

    private func schedulePairingWindowTimeout() {
        pairingWindowTimer.schedule(after: BLEPairing.windowTimeoutSeconds) { [weak self] in
            guard let self, self.pairingGate.isOpen else { return }
            self.teardownActivePairingSession(failed: false, uiMessage: "Pairing timed out — open Pair Nearby again to retry.")
            self.pairingGate.close()
            self.reconcilePolicy()
        }
    }

    private func schedulePairingSessionTimeout() {
        let delay = BLEPairing.sessionTimeoutSeconds + Self.sessionTimeoutGraceSeconds
        pairingSessionTimer.schedule(after: delay) { [weak self] in
            guard let self else { return }
            let now = self.now
            // Central first, then responder (a central that hasn't timed out doesn't hide the responder).
            for (session, isCentral) in [(self.centralSession, true), (self.responderSession, false)] {
                guard let session, let abort = session.checkTimeout(now: now) else { continue }
                self.send(abort, isCentral: isCentral)
                self.teardownActivePairingSession(failed: true, uiMessage: "Pairing timed out.")
                return
            }
        }
    }

    private func resetCentralSession() {
        if let p = centralPeer { central?.cancelPeripheralConnection(p) }
        centralPeer = nil
        centralCtrlChar = nil
        centralEvtChar = nil
        centralSession = nil
        centralReassembler.reset()
    }

    private func resetResponderSession() {
        responderSession = nil
        responderReassembler.reset()
    }

    private func resetPairingSessions() {
        resetCentralSession()
        resetResponderSession()
        pendingNotifyChunks.removeAll()
    }

    private func clearNearbyPeers() {
        nearbyPeers.removeAll()
        discoveredPeripherals.removeAll()
        probingPeripherals.removeAll()
    }

    private func makeSession(role: BLEPairing.Role, now: TimeInterval) -> BLEPairingSession {
        let addrs = LocalEndpoints.selectAll(interfaces: LocalEndpoints.snapshotInterfaces(),
                                             preferredInterfaces: preferredPhysicalInterfaces)
        return BLEPairingSession(role: role, localDeviceID: myDeviceID, localName: myName,
                                 localAddresses: addrs, now: now)
    }

    private func teardownActivePairingSession(failed: Bool, uiMessage: String?) {
        pairingSessionTimer.cancel()
        resetPairingSessions()
        pairingGate.endSession(failed: failed)
        if let msg = uiMessage {
            publishPairingUI(.failed(msg))
        } else if pairingGate.isOpen {
            publishPairingUI(.scanning(sortedNearbyPeers()))
        } else {
            publishPairingUI(.closed)
        }
        reconcilePolicy()
    }

    private func sortedNearbyPeers() -> [NearbyPeer] {
        let now = self.now
        let fresh = nearbyPeers.values.filter { now - $0.lastSeen < Self.nearbyPeerFreshSeconds && $0.rssi >= Self.rssiCutoff }
        return Array(fresh.sorted { $0.rssi > $1.rssi }.prefix(Self.maxNearbyPeers))
    }

    private func send(_ msg: BLEPairing.WireMessage, isCentral: Bool) {
        if isCentral { sendCentralMessage(msg) } else { sendResponderMessage(msg) }
    }

    private func sendCentralMessage(_ msg: BLEPairing.WireMessage) {
        guard let p = centralPeer, let ctrl = centralCtrlChar else { return }
        let mtu = max(Self.minChunkBytes, p.maximumWriteValueLength(for: .withResponse))
        for chunk in BLEFragmenter.fragment(msg.encode(), maxChunkBytes: mtu) {
            p.writeValue(chunk, for: ctrl, type: .withResponse)
        }
    }

    private func sendResponderMessage(_ msg: BLEPairing.WireMessage) {
        guard let p = peripheral, let char = evtChar else { return }
        let mtu = max(Self.minChunkBytes, subscribedCentral?.maximumUpdateValueLength ?? Self.minChunkBytes)
        let chunks = BLEFragmenter.fragment(msg.encode(), maxChunkBytes: mtu)
        pendingNotifyChunks.append(contentsOf: chunks)
        drainPendingNotifications(peripheral: p, characteristic: char)
    }

    private func drainPendingNotifications(peripheral p: CBPeripheralManager, characteristic char: CBMutableCharacteristic) {
        while !pendingNotifyChunks.isEmpty {
            let next = pendingNotifyChunks[0]
            let targets = subscribedCentral.map { [$0] }
            if p.updateValue(next, for: char, onSubscribedCentrals: targets) {
                pendingNotifyChunks.removeFirst()
            } else {
                break // wait for peripheralManagerIsReady(toUpdateSubscribers:)
            }
        }
    }

    private static let codeMismatchText = "Codes did not match — pairing cancelled."

    private func handleSessionState(_ session: BLEPairingSession, isCentral: Bool) {
        switch session.state {
        case let .awaitingUserCompare(sas, peerName):
            publishPairingUI(.comparing(sas: sas, peerName: peerName))
        case let .awaitingPeerConfirm(sas, peerName):
            publishPairingUI(.waitingPeerConfirm(sas: sas, peerName: peerName))
        case let .completed(result):
            publishPairingUI(.completed(peerName: result.peerName))
            queue.asyncAfter(deadline: .now() + Self.completedCloseDelaySeconds) { [weak self] in
                self?.closePairingWindowOnQueue()
            }
            DispatchQueue.main.async { [weak self] in
                self?.onPairingCompleted?(result)
            }
        case .yielded:
            // Keep the winning direction; drop only this yielding direction.
            if isCentral { resetCentralSession() } else { resetResponderSession() }
        case let .failed(reason):
            let text: String
            switch reason {
            case .codeMismatch: text = Self.codeMismatchText
            case .commitmentFailed, .invalidConfirm: text = "Security verification failed — pairing aborted."
            case .timeout: text = "Pairing timed out."
            case .userCancelled: text = "Pairing cancelled."
            case .busy: text = "The other Mac is busy pairing."
            case .protocolError: text = "Pairing failed due to a protocol error."
            }
            teardownActivePairingSession(failed: true, uiMessage: text)
        default:
            break
        }
    }
}

extension BLEDiscovery: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .resetting {
            isScanning = false
            scanFilterPairingOnly = nil
            probingPeripherals.removeAll()
        }
        managerStateChanged()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let now = self.now
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []

        if pairingGate.isOpen, serviceUUIDs.contains(Self.pairServiceUUID) {
            let rssiVal = RSSI.intValue
            if rssiVal >= Self.rssiCutoff && rssiVal < Self.rssiUnavailable {
                discoveredPeripherals[peripheral.identifier] = peripheral
                if let existing = nearbyPeers[peripheral.identifier] {
                    nearbyPeers[peripheral.identifier] = NearbyPeer(
                        id: existing.id, name: existing.name, rssi: rssiVal, lastSeen: now
                    )
                } else {
                    nearbyPeers[peripheral.identifier] = NearbyPeer(
                        id: peripheral.identifier, name: "Nearby Mac", rssi: rssiVal, lastSeen: now
                    )
                    // Briefly read INFO characteristic to fetch the peer's display name (not in ad packet).
                    if !hasActivePairingSession && !probingPeripherals.contains(peripheral.identifier) {
                        probingPeripherals.insert(peripheral.identifier)
                        peripheral.delegate = self
                        central.connect(peripheral, options: nil)
                    }
                }
                if !hasActivePairingSession {
                    publishPairingUI(.scanning(sortedNearbyPeers()))
                }
            }
        }

        guard enabled, !linkConnected, let peerID = settings.pairedPeerID, !peerID.isEmpty else { return }
        let keys = currentBeaconKeys()
        guard !keys.isEmpty else { return }

        if now - negativeCacheClearedAt > BLEBeacon.epochSeconds {
            negativeCache.removeAll()
            negativeCacheClearedAt = now
        }

        for uuid in serviceUUIDs where uuid != Self.pairServiceUUID {
            guard let bytes = BLEBeacon.bytes(fromUUIDString: uuid.uuidString) else { continue }
            if negativeCache.contains(bytes) { continue }
            guard let payload = BLEBeacon.open(beacon: bytes, keys: keys, expectedSenderID: peerID, unixTime: now) else {
                if negativeCache.count < Self.maxNegativeCacheEntries { negativeCache.insert(bytes) }
                continue
            }
            // Drop self-addresses as defense in depth.
            var ipv4 = payload.ipv4String
            if let ip = ipv4, LocalEndpoints.localIPv4Strings().contains(ip) {
                ipv4 = nil
            }
            stateLock.withLock {
                _lastPeerBeaconAt = now
                if let ip = ipv4 { _lastPeerIPv4 = ip }
            }
            if let ip = ipv4 {
                let lastDial = lastDialedIP[ip] ?? 0
                if now - lastDial < Self.dialRateLimitSeconds {
                    onPeerBeacon?(nil, payload.flags)
                    return
                }
                lastDialedIP[ip] = now
            }
            onPeerBeacon?(ipv4, payload.flags)
            publishState()
            return
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.pairServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if probingPeripherals.remove(peripheral.identifier) != nil { return }
        if peripheral === centralPeer {
            teardownActivePairingSession(failed: true, uiMessage: "Couldn't connect over Bluetooth.")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if probingPeripherals.remove(peripheral.identifier) != nil { return }
        if peripheral === centralPeer, let session = centralSession, !session.isSettled {
            teardownActivePairingSession(failed: true, uiMessage: "Bluetooth connection dropped.")
        }
    }
}

extension BLEDiscovery: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svc = peripheral.services?.first(where: { $0.uuid == Self.pairServiceUUID }) else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        if probingPeripherals.contains(peripheral.identifier) {
            peripheral.discoverCharacteristics([Self.infoCharUUID], for: svc)
        } else {
            peripheral.discoverCharacteristics([Self.infoCharUUID, Self.ctrlCharUUID, Self.evtCharUUID], for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        if probingPeripherals.contains(peripheral.identifier) {
            if let info = chars.first(where: { $0.uuid == Self.infoCharUUID }) {
                peripheral.readValue(for: info)
            } else {
                probingPeripherals.remove(peripheral.identifier)
                central?.cancelPeripheralConnection(peripheral)
            }
            return
        }
        guard peripheral === centralPeer else { return }
        centralCtrlChar = chars.first(where: { $0.uuid == Self.ctrlCharUUID })
        centralEvtChar = chars.first(where: { $0.uuid == Self.evtCharUUID })
        guard let evt = centralEvtChar, centralCtrlChar != nil else {
            teardownActivePairingSession(failed: true, uiMessage: "Incompatible Bluetooth pairing service.")
            return
        }
        peripheral.setNotifyValue(true, for: evt)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == Self.infoCharUUID, probingPeripherals.remove(peripheral.identifier) != nil {
            if error == nil, let data = characteristic.value,
               let name = Self.decodeInfoCharacteristic(data),
               let existing = nearbyPeers[peripheral.identifier] {
                nearbyPeers[peripheral.identifier] = NearbyPeer(
                    id: existing.id, name: name, rssi: existing.rssi, lastSeen: now
                )
                if !hasActivePairingSession {
                    publishPairingUI(.scanning(sortedNearbyPeers()))
                }
            }
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        guard error == nil, let data = characteristic.value else { return }
        guard peripheral === centralPeer, characteristic.uuid == Self.evtCharUUID, let session = centralSession else { return }
        do {
            guard let full = try centralReassembler.push(data) else { return }
            let msg = try BLEPairing.WireMessage.decode(full)
            if let reply = session.receive(msg, now: now) {
                sendCentralMessage(reply)
            }
            handleSessionState(session, isCentral: true)
        } catch {
            sendCentralMessage(.abort(reason: .protocolError))
            teardownActivePairingSession(failed: true, uiMessage: "Malformed Bluetooth pairing message.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === centralPeer, characteristic.uuid == Self.evtCharUUID else { return }
        guard error == nil, characteristic.isNotifying, let session = centralSession else {
            teardownActivePairingSession(failed: true, uiMessage: "Failed to subscribe to pairing events.")
            return
        }
        if let pair1 = session.startInitiator() {
            sendCentralMessage(pair1)
        }
    }
}

extension BLEDiscovery: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .resetting {
            isAdvertising = false
            pairServicePublished = false
            evtChar = nil
            subscribedCentral = nil
            pendingNotifyChunks.removeAll()
        }
        managerStateChanged()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.evtCharUUID else { return }
        if subscribedCentral == nil {
            subscribedCentral = central
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.evtCharUUID, subscribedCentral?.identifier == central.identifier else { return }
        subscribedCentral = nil
        pendingNotifyChunks.removeAll()
        if let session = responderSession, !session.isSettled {
            teardownActivePairingSession(failed: true, uiMessage: "The other Mac disconnected.")
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let char = evtChar else { return }
        drainPendingNotifications(peripheral: peripheral, characteristic: char)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        var chunks: [Data] = []
        for req in requests {
            guard req.characteristic.uuid == Self.ctrlCharUUID, let chunk = req.value else {
                peripheral.respond(to: first, withResult: .requestNotSupported)
                return
            }
            guard pairingGate.isOpen else {
                peripheral.respond(to: first, withResult: .unlikelyError)
                return
            }
            if subscribedCentral == nil { subscribedCentral = req.central }
            guard subscribedCentral?.identifier == req.central.identifier else {
                peripheral.respond(to: first, withResult: .unlikelyError)
                return
            }
            chunks.append(chunk)
        }
        // CoreBluetooth requires calling respond(to:withResult:) once with requests[0] per batch.
        peripheral.respond(to: first, withResult: .success)

        for chunk in chunks {
            do {
                guard let full = try responderReassembler.push(chunk) else { continue }
                let msg = try BLEPairing.WireMessage.decode(full)
                let now = self.now
                guard let session = responderSession ?? startResponderSession(for: msg, now: now) else { continue }
                if let reply = session.receive(msg, now: now) {
                    sendResponderMessage(reply)
                }
                handleSessionState(session, isCentral: false)
            } catch {
                sendResponderMessage(.abort(reason: .protocolError))
                teardownActivePairingSession(failed: true, uiMessage: "Malformed Bluetooth pairing request.")
                return
            }
        }
    }

    private func startResponderSession(for msg: BLEPairing.WireMessage, now: TimeInterval) -> BLEPairingSession? {
        guard case let .pair1(theirSID, _, _, _) = msg else {
            sendResponderMessage(.abort(reason: .protocolError))
            return nil
        }
        if let activeCentral = centralSession {
            guard BLEPairing.shouldYield(ourInitiatorSID: activeCentral.ourSessionID, theirInitiatorSID: theirSID) else {
                sendResponderMessage(.yield(winningSID: activeCentral.ourSessionID))
                return nil
            }
            sendCentralMessage(.yield(winningSID: theirSID))
            resetCentralSession()
        } else if !pairingGate.beginSession(now: now) {
            sendResponderMessage(.abort(reason: .busy))
            return nil
        }
        let session = makeSession(role: .responder, now: now)
        responderSession = session
        schedulePairingSessionTimeout()
        return session
    }
}

enum BLEProbe {
    private final class Runner: NSObject, CBCentralManagerDelegate, CBPeripheralManagerDelegate {
        let queue = DispatchQueue(label: "glide.bleprobe")
        var central: CBCentralManager!
        var peripheral: CBPeripheralManager!
        let testUUID = CBUUID(string: BLEBeacon.uuidString(from: CryptoUtil.randomBytes(BLEBeacon.uuidLength))!)
        var seen = 0

        func start() {
            print("BLEProbe: authorization = \(CBManager.authorization.rawValue)")
            print("BLEProbe: advertising arbitrary 128-bit UUID \(testUUID.uuidString) (no local name)")
            central = CBCentralManager(delegate: self, queue: queue,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
            peripheral = CBPeripheralManager(delegate: self, queue: queue,
                                             options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            print("BLEProbe: central state = \(central.state.rawValue)")
            if central.state == .poweredOn {
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        }

        func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
            print("BLEProbe: peripheral state = \(peripheral.state.rawValue)")
            if peripheral.state == .poweredOn {
                peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [testUUID]])
            }
        }

        func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
            if let error {
                print("BLEProbe: startAdvertising FAILED: \(error)")
            } else {
                print("BLEProbe: startAdvertising OK")
            }
        }

        func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                            advertisementData: [String: Any], rssi RSSI: NSNumber) {
            let uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []
            if !uuids.isEmpty {
                seen += 1
                let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "<none>"
                print("BLEProbe: discovered #\(seen) rssi=\(RSSI) name=\(name) uuids=\(uuids)")
            }
        }
    }

    static let windowSeconds = 10

    static func run() -> Never {
        let runner = Runner()
        runner.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(windowSeconds)) {
            let count = runner.queue.sync { runner.seen }
            print("BLEProbe: finished \(windowSeconds) s window (seen \(count) advertisements with service UUIDs)")
            exit(0)
        }
        RunLoop.main.run()
        exit(0)
    }
}
