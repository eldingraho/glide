import CommonCrypto
import CryptoKit
import Foundation
import Network

enum LinkChannel {
    case tcp, udp
}

protocol LinkDelegate: AnyObject {
    func linkDidChange()
    func linkReceived(_ m: Msg, via channel: LinkChannel)
    func linkDidDisconnect()
    func linkDidConnect()
}

extension LinkDelegate {
    func linkDidConnect() {}
}

/// A new connection only replaces the active one after it has completed the PSK handshake
/// *and* sent a valid hello, so unauthenticated hosts on the LAN can't disturb a live session.
final class Link {
    static let protocolVersion: UInt16 = 4
    static let minimumCodeLength = 8

    let queue = DispatchQueue(label: "glide.link", qos: .userInteractive)
    weak var delegate: LinkDelegate?

    let myID: String
    let myName: String
    let serviceType: String
    let tcpPort: NWEndpoint.Port
    let udpPort: NWEndpoint.Port
    var peerToPeer: () -> Bool = { false }
    var pairedPeerIDProvider: () -> String? = { nil }
    var onVersionMismatch: (() -> Void)?
    var onSessionBeaconKey: ((Data) -> Void)?
    var onPeerConnected: ((_ peerID: String, _ remoteIP: String?) -> Void)?
    var onCandidateDialFailed: (() -> Void)?

    enum CandidateSource: Equatable {
        case ble, remembered, manual
    }

    private struct Candidate {
        let host: NWEndpoint.Host
        let port: NWEndpoint.Port
        let source: CandidateSource
        var expiresAt: TimeInterval
    }

    // Everything below is touched only on `queue`.
    private var tlsKey: Data?
    private var dtlsKey: Data?
    private var running = false
    private var listener: NWListener?
    private var udpListener: NWListener?
    private var browser: NWBrowser?
    private var manualHost: String?

    private final class Conn {
        let c: NWConnection
        let outbound: Bool
        let seq: UInt64
        let remoteIP: Data?
        let candidateSource: CandidateSource?
        var rx = Data()
        var helloDone = false
        var peerID = ""
        var peerCaps: UInt32 = 0
        var readyAt: UInt64 = 0
        var viable = true
        var peerSupportsTCPFallback: Bool { (peerCaps & PeerCaps.tcpFallback) != 0 }
        var peerSupportsBLEBeacon: Bool { (peerCaps & PeerCaps.bleBeacon) != 0 }
        var peerSupportsVisualAlign: Bool { (peerCaps & PeerCaps.visualAlign) != 0 }
        init(_ c: NWConnection, outbound: Bool, seq: UInt64, remoteIP: Data?, candidateSource: CandidateSource? = nil) {
            self.c = c; self.outbound = outbound; self.seq = seq; self.remoteIP = remoteIP
            self.candidateSource = candidateSource
        }
    }
    private final class UDPFlow {
        let c: NWConnection
        let seq: UInt64
        let remoteIP: Data?
        var authenticated = false
        var suiteChecked = false
        init(_ c: NWConnection, seq: UInt64, remoteIP: Data?) {
            self.c = c; self.seq = seq; self.remoteIP = remoteIP
        }
    }
    struct PathSnapshot: Equatable {
        enum Status: Equatable { case satisfied, unsatisfied, requiresConnection }
        let status: Status
        let interfaces: [String]
        let gateways: [String]
        let supportsIPv4: Bool
        let supportsIPv6: Bool

        init(status: Status, interfaces: [String], gateways: [String] = [],
             supportsIPv4: Bool = true, supportsIPv6: Bool = true) {
            self.status = status
            self.interfaces = interfaces
            self.gateways = gateways
            self.supportsIPv4 = supportsIPv4
            self.supportsIPv6 = supportsIPv6
        }

        init(_ path: NWPath) {
            switch path.status {
            case .satisfied: self.status = .satisfied
            case .unsatisfied: self.status = .unsatisfied
            case .requiresConnection: self.status = .requiresConnection
            @unknown default: self.status = .unsatisfied
            }
            self.interfaces = path.availableInterfaces.map(\.name)
            self.gateways = path.gateways.map { "\($0)" }
            self.supportsIPv4 = path.supportsIPv4
            self.supportsIPv6 = path.supportsIPv6
        }
    }

    private var active: Conn?
    private var pending: [ObjectIdentifier: Conn] = [:]
    private var udpOut: NWConnection?
    /// `udpOut` once its DTLS handshake is done and its suite is forward secret. Datagrams go out
    /// only through a verified flow, so nothing is sent on a flow that's about to be refused.
    private var udpOutVerified: NWConnection?
    private var udpPeerPort: NWEndpoint.Port?
    private var udpIns: [ObjectIdentifier: UDPFlow] = [:]
    private var nextSeq: UInt64 = 0
    private lazy var retryWork = DelayedAction(queue: queue)
    private lazy var fallbackWork = DelayedAction(queue: queue)
    private lazy var restartWork = DelayedAction(queue: queue)
    private lazy var udpOutRetryWork = DelayedAction(queue: queue)
    private lazy var udpOutTimeoutWork = DelayedAction(queue: queue)
    private var udpOutRetryDelay = Link.udpRetryBase
    private var retryDelay = Link.retryBase
    private var lastPeerID: String?
    private var candidates: [Candidate] = []
    private var candidateDialCursor = 0

    private var tcpMoveInFlight = false
    private var pendingTCPMove: Msg?

    private var pathMonitor: NWPathMonitor?
    private var lastPathSnapshot: PathSnapshot?
    private var pendingPathSnapshot: PathSnapshot?
    private lazy var pathChangeWork = DelayedAction(queue: queue)
    private lazy var viabilityWork = DelayedAction(queue: queue)
    private var needsDiscoveryRefresh = false

    private var dropOutgoingUDPOnQueue = false
    private var simulatingPathChanges = false
    private var testActiveInterfaceName: String?

    private static let maxPending = 8
    private static let maxPendingPerIP = 4
    private static let maxUDPFlows = 16
    private static let handshakeTimeout: Double = 5
    static let pathChangeDebounce: Double = 0.5
    private static let fallbackDialDelay: Double = 3
    private static let listenerRestartDelay: Double = 3
    private static let retryBase: Double = 1
    private static let retryMax: Double = 15
    private static let udpRetryBase: Double = 0.5
    private static let udpRetryMax: Double = 2.0
    private static let simultaneousDialWindowNs: UInt64 = 3_000_000_000
    private static let maxReadChunk = 64 * 1024
    private static let maxFrameBytes = 1 << 20
    private static let pskLength = 32

    private let stateLock = NSLock()
    private var _connected = false
    private var _peerName: String?
    private var _status = "Idle"
    private var _handshakeFailures = 0
    private var _peerID: String?
    private var _localNetworkBlocked = false
    private var _tcpSuite: UInt16?
    private var _udpSuite: UInt16?
    private var _peerSupportsTCPFallback = false
    private var _peerSupportsVisualAlign = false
    private var _tcpMovesSent = 0
    private var _tcpMovesCoalesced = 0
    private var _pathChangeCount = 0
    private var _discoveryRefreshCount = 0
    var isConnected: Bool { stateLock.withLock { _connected } }
    var peerID: String? { stateLock.withLock { _peerID } }
    var localNetworkBlocked: Bool { stateLock.withLock { _localNetworkBlocked } }
    var peerName: String? { stateLock.withLock { _peerName } }
    var status: String { stateLock.withLock { _status } }
    var suites: (tcp: UInt16?, udp: UInt16?) { stateLock.withLock { (_tcpSuite, _udpSuite) } }
    var isForwardSecret: Bool { stateLock.withLock { _tcpSuite == Link.forwardSecretSuite && _udpSuite == Link.forwardSecretSuite } }
    var handshakeFailures: Int { stateLock.withLock { _handshakeFailures } }
    var peerSupportsTCPFallback: Bool { stateLock.withLock { _peerSupportsTCPFallback } }
    var peerSupportsVisualAlign: Bool { stateLock.withLock { _peerSupportsVisualAlign } }
    var tcpMovesSent: Int { stateLock.withLock { _tcpMovesSent } }
    var tcpMovesCoalesced: Int { stateLock.withLock { _tcpMovesCoalesced } }
    var pathChangeCount: Int { stateLock.withLock { _pathChangeCount } }
    var discoveryRefreshCount: Int { stateLock.withLock { _discoveryRefreshCount } }

    init(id: String, name: String, serviceType: String = "_glide._tcp",
         tcpPort: UInt16 = 47800, udpPort: UInt16 = 47801) {
        myID = id
        myName = name
        self.serviceType = serviceType
        self.tcpPort = NWEndpoint.Port(rawValue: tcpPort)!
        self.udpPort = NWEndpoint.Port(rawValue: udpPort)!
    }

    func start(psk: String, manualHost: String? = nil) {
        guard psk.count >= Link.minimumCodeLength else {
            stop()
            queue.async { self.setStatus("Pairing code must be at least \(Link.minimumCodeLength) characters") }
            return
        }
        // Key stretching is deliberately slow (~0.1 s); do it off the link queue.
        let tls = Link.deriveKey(psk, label: "glide-tls-psk-v2")
        let dtls = Link.deriveKey(psk, label: "glide-dtls-psk-v2")
        queue.async {
            self.stopOnQueue()
            self.tlsKey = tls
            self.dtlsKey = dtls
            self.manualHost = manualHost?.isEmpty == false ? manualHost : nil
            self.running = true
            self.retryDelay = Link.retryBase
            self.startListeners()
            self.startBrowser()
            self.startPathMonitor()
            self.scheduleRetry(after: 2)
        }
    }

    func stop() { queue.async { self.stopOnQueue() } }

    func connect(toHost host: String) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.manualHost = host
            if self.active == nil { self.dial(.hostPort(host: NWEndpoint.Host(host), port: self.tcpPort), source: .manual) }
        }
    }

    func addCandidates(_ hosts: [NWEndpoint.Host], port: NWEndpoint.Port? = nil, source: CandidateSource, ttl: TimeInterval) {
        guard !hosts.isEmpty, ttl > 0 else { return }
        let targetPort = port ?? tcpPort
        queue.async { [weak self] in
            guard let self, self.running else { return }
            let now = Date().timeIntervalSince1970
            self.pruneCandidates(now: now)
            let expiry = now + ttl
            for h in hosts {
                if let idx = self.candidates.firstIndex(where: { $0.host == h && $0.port == targetPort }) {
                    self.candidates[idx].expiresAt = max(self.candidates[idx].expiresAt, expiry)
                } else {
                    self.candidates.append(Candidate(host: h, port: targetPort, source: source, expiresAt: expiry))
                }
            }
            guard self.active == nil, !self.isDialing else { return }
            let targetHost = hosts[0]
            if source == .ble, let peerID = self.pairedPeerIDProvider(), !peerID.isEmpty, self.myID > peerID {
                if !self.fallbackWork.isPending {
                    self.fallbackWork.schedule(after: Link.fallbackDialDelay) { [weak self] in
                        guard let self, self.running, self.active == nil, !self.isDialing else { return }
                        self.dial(.hostPort(host: targetHost, port: targetPort), source: source)
                    }
                }
            } else {
                if source == .ble {
                    self.setStatus("Found your other Mac nearby (Bluetooth) — connecting to \(targetHost)…")
                }
                self.dial(.hostPort(host: targetHost, port: targetPort), source: source)
            }
        }
    }

    private func pruneCandidates(now: TimeInterval) {
        candidates.removeAll { $0.expiresAt <= now }
        if candidates.isEmpty { candidateDialCursor = 0 }
    }

    func send(_ m: Msg) {
        let frame = Link.frame(m)
        let clearPendingMove: Bool
        switch m {
        case .enter, .releaseAll, .leave: clearPendingMove = true
        default: clearPendingMove = false
        }
        queue.async {
            if clearPendingMove { self.pendingTCPMove = nil }
            guard let c = self.active?.c else { return }
            c.send(content: frame, completion: .idempotent)
        }
    }

    func sendDatagram(_ m: Msg) {
        let body = m.encode()
        queue.async {
            guard !self.dropOutgoingUDPOnQueue, let u = self.udpOut, u === self.udpOutVerified else { return }
            u.send(content: body, completion: .idempotent)
        }
    }

    func sendCoalescedMove(_ m: Msg) {
        queue.async {
            guard self.active != nil else { return }
            if self.tcpMoveInFlight {
                if self.pendingTCPMove != nil {
                    self.stateLock.withLock { self._tcpMovesCoalesced += 1 }
                }
                self.pendingTCPMove = m
                return
            }
            self.sendTCPMoveNow(m)
        }
    }

    private func sendTCPMoveNow(_ m: Msg) {
        guard let conn = active else {
            resetTCPMoveState()
            return
        }
        tcpMoveInFlight = true
        let frame = Link.frame(m)
        stateLock.withLock { _tcpMovesSent += 1 }
        conn.c.send(content: frame, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn, conn === self.active else { return }
            self.tcpMoveInFlight = false
            if error == nil, let next = self.pendingTCPMove {
                self.pendingTCPMove = nil
                self.sendTCPMoveNow(next)
            }
        })
    }

    func setDropOutgoingUDP(_ drop: Bool) {
        queue.async { self.dropOutgoingUDPOnQueue = drop }
    }

    func setSimulatedPathBaseline(_ snapshot: PathSnapshot, activeInterface: String? = nil) {
        queue.async {
            self.simulatingPathChanges = true
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            self.pathChangeWork.cancel()
            self.pendingPathSnapshot = nil
            self.lastPathSnapshot = snapshot
            self.testActiveInterfaceName = activeInterface
        }
    }

    func simulatePathChange(_ snapshot: PathSnapshot, activeInterface: String? = nil) {
        queue.async {
            self.simulatingPathChanges = true
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            if let activeInterface { self.testActiveInterfaceName = activeInterface }
            self.handlePathSnapshot(snapshot)
        }
    }

    func clearSimulatedActiveInterface() {
        queue.async { self.testActiveInterfaceName = nil }
    }

    /// PBKDF2-SHA256 stretch of the pairing code, domain-separated per protocol.
    /// Pure PSK has no forward secrecy, so the code itself must be strong; stretching
    /// makes offline guessing of a captured handshake much more expensive.
    static func deriveKey(_ code: String, label: String) -> Data {
        var out = Data(count: pskLength)
        let pw = Array(code.utf8)
        let salt = Array(label.utf8)
        _ = out.withUnsafeMutableBytes { o in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw.map { Int8(bitPattern: $0) }, pw.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000,
                                 o.bindMemory(to: UInt8.self).baseAddress, pskLength)
        }
        return out
    }

    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256.
    static let forwardSecretSuite: UInt16 = 0xCCAC
    var legacyCiphersOnly = false
    var legacyUDPCiphersOnly = false
    var legacyNoTCPFallback = false
    var legacyNoBLEBeacon = false
    var disableBonjourForTesting = false

    static func negotiatedSuite(_ c: NWConnection) -> UInt16? {
        guard let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(m.securityProtocolMetadata).rawValue
    }

    static func exportBeaconKey(_ c: NWConnection, myID: String, peerID: String) -> Data? {
        guard let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        let label = "EXPORTER-glide-ble-beacon-v1"
        let ordered = [myID, peerID].sorted().joined(separator: "\0")
        let ctx = Data(ordered.utf8)
        let secret: dispatch_data_t? = label.withCString { cstr in
            ctx.withUnsafeBytes { buf -> dispatch_data_t? in
                guard let base = buf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return sec_protocol_metadata_create_secret_with_context(
                    m.securityProtocolMetadata, strlen(cstr), cstr, buf.count, base, BLEBeacon.keyLength
                )
            }
        }
        guard let dd = secret else { return nil }
        var out = Data()
        (dd as DispatchData).enumerateBytes { ptr, _, _ in
            out.append(contentsOf: ptr)
        }
        guard out.count == BLEBeacon.keyLength, out != Data(repeating: 0, count: BLEBeacon.keyLength) else { return nil }
        return out
    }

    private static func remoteIPString(of c: NWConnection) -> String? {
        guard let ep = c.currentPath?.remoteEndpoint, case let .hostPort(host, _) = ep else { return nil }
        switch host {
        case let .ipv4(addr):
            let b = Array(addr.rawValue)
            return b.count == 4 ? "\(b[0]).\(b[1]).\(b[2]).\(b[3])" : nil
        case let .ipv6(addr):
            if let v4 = addr.asIPv4 {
                let b = Array(v4.rawValue)
                return b.count == 4 ? "\(b[0]).\(b[1]).\(b[2]).\(b[3])" : nil
            }
            return nil
        case let .name(name, _):
            let stripped = String(name.prefix { $0 != "%" })
            return IPv4Address(stripped) != nil ? stripped : nil
        @unknown default:
            return nil
        }
    }

    private func acceptsSuite(_ c: NWConnection, isUDP: Bool) -> Bool {
        legacyCiphersOnly || (isUDP && legacyUDPCiphersOnly) || Link.negotiatedSuite(c) == Link.forwardSecretSuite
    }
    static let oldPeerReason = "The other Mac's Glide is too old (no forward secrecy) — update it to 0.3.2 or later"

    private static func tlsOptions(key: Data, datagram: Bool, legacyCiphersOnly: Bool) -> NWProtocolTLS.Options {
        let opts = NWProtocolTLS.Options()
        let sec = opts.securityProtocolOptions
        let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("glide".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(sec, keyData as __DispatchData, identity as __DispatchData)
        // Network.framework silently appends plain PSK suites even when not offered, so `acceptsSuite` refuses them post-handshake.
        if legacyCiphersOnly {
            sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        } else {
            sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: forwardSecretSuite)!)
        }
        let v: tls_protocol_version_t = datagram ? .DTLSv12 : .TLSv12
        sec_protocol_options_set_min_tls_protocol_version(sec, v)
        sec_protocol_options_set_max_tls_protocol_version(sec, v)
        // No session resumption or tickets: every connection (including each DTLS reconnect) runs
        // a fresh X25519 exchange instead of reusing a cached master secret.
        sec_protocol_options_set_tls_resumption_enabled(sec, false)
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        return opts
    }

    private func params(tcp: Bool) -> NWParameters {
        let p: NWParameters
        if tcp {
            let t = NWProtocolTCP.Options()
            t.noDelay = true
            t.enableKeepalive = true
            t.keepaliveIdle = 2
            t.keepaliveInterval = 1
            t.keepaliveCount = 3
            t.connectionTimeout = 5
            t.connectionDropTime = 5 // give up on unacknowledged data after 5 s (keepalive doesn't cover that)
            t.retransmitFinDrop = true
            p = NWParameters(tls: Link.tlsOptions(key: tlsKey ?? Data(), datagram: false, legacyCiphersOnly: legacyCiphersOnly), tcp: t)
            p.serviceClass = .interactiveVideo
        } else {
            p = NWParameters(dtls: Link.tlsOptions(key: dtlsKey ?? Data(), datagram: true, legacyCiphersOnly: legacyCiphersOnly || legacyUDPCiphersOnly), udp: NWProtocolUDP.Options())
            p.serviceClass = .interactiveVoice
        }
        p.includePeerToPeer = peerToPeer()
        p.allowLocalEndpointReuse = true
        return p
    }

    private func startListeners() {
        do {
            let service = disableBonjourForTesting ? nil
                : NWListener.Service(name: myName, type: serviceType, domain: nil, txtRecord: NWTXTRecord(["id": myID]))
            try makeListener(tcp: true, port: tcpPort, slot: \.listener, service: service,
                             failure: "Listener failed") { $0.track($1, outbound: false) }
            try makeListener(tcp: false, port: udpPort, slot: \.udpListener,
                             failure: "UDP listener failed") { $0.acceptUDP($1) }
            setStatus("Searching for your other Mac…")
        } catch {
            cancelListeners()
            setStatus("Cannot listen: \(error)")
            scheduleRestart()
        }
    }

    private func makeListener(tcp: Bool, port: NWEndpoint.Port, slot: ReferenceWritableKeyPath<Link, NWListener?>,
                              service: NWListener.Service? = nil, failure: String,
                              onConnection: @escaping (Link, NWConnection) -> Void) throws {
        let l = try NWListener(using: params(tcp: tcp), on: port)
        if let service { l.service = service }
        l.newConnectionHandler = { [weak self, weak l] c in
            guard let self, let l, l === self[keyPath: slot], self.running else { c.cancel(); return }
            onConnection(self, c)
        }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, let l, l === self[keyPath: slot] else { return }
            if case let .failed(e) = s { self.setStatus("\(failure): \(e)"); self.scheduleRestart() }
        }
        l.start(queue: queue)
        self[keyPath: slot] = l
    }

    private func cancelListeners() {
        listener?.cancel(); listener = nil
        udpListener?.cancel(); udpListener = nil
    }

    private func scheduleRestart() {
        guard running, !restartWork.isPending else { return }
        restartWork.schedule(after: Link.listenerRestartDelay) { [weak self] in
            guard let self, self.running else { return }
            self.cancelListeners()
            self.startListeners()
        }
    }

    private func resetPathTracking() {
        pathMonitor?.cancel(); pathMonitor = nil
        pathChangeWork.cancel()
        lastPathSnapshot = nil
        pendingPathSnapshot = nil
        needsDiscoveryRefresh = false
        simulatingPathChanges = false
    }

    private func cancelDialTimers() {
        retryWork.cancel()
        fallbackWork.cancel()
    }

    private func startPathMonitor() {
        resetPathTracking()
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self, weak m] path in
            guard let self, let m, m === self.pathMonitor, self.running, !self.simulatingPathChanges else { return }
            self.handlePathSnapshot(PathSnapshot(path))
        }
        m.start(queue: queue)
        pathMonitor = m
    }

    private func handlePathSnapshot(_ snapshot: PathSnapshot) {
        guard running else { return }
        if lastPathSnapshot == nil {
            // Initial path delivered immediately on start: record baseline without refreshing.
            lastPathSnapshot = snapshot
            return
        }
        if snapshot == lastPathSnapshot && pendingPathSnapshot == nil {
            return
        }
        pendingPathSnapshot = snapshot
        pathChangeWork.schedule(after: Link.pathChangeDebounce) { [weak self] in
            guard let self, self.running, let next = self.pendingPathSnapshot else { return }
            self.pendingPathSnapshot = nil
            self.lastPathSnapshot = next
            self.applyPathChange(next)
        }
    }

    static func isConnectionPathValid(
        activeInterface: String?,
        isLoopback: Bool,
        connPathSatisfied: Bool,
        connViable: Bool,
        newPath: PathSnapshot
    ) -> Bool {
        guard connPathSatisfied, connViable else { return false }
        if isLoopback {
            // Loopback (`lo0`) is not listed in NWPathMonitor.availableInterfaces.
            return true
        }
        guard newPath.status == .satisfied else { return false }
        if let iface = activeInterface {
            return newPath.interfaces.contains(iface)
        }
        return true
    }

    private func isActivePathValid(_ conn: Conn, newPath: PathSnapshot) -> Bool {
        let connPath = conn.c.currentPath
        let connSatisfied = connPath.map { $0.status == .satisfied } ?? true
        if let testIface = testActiveInterfaceName {
            return Link.isConnectionPathValid(
                activeInterface: testIface,
                isLoopback: false,
                connPathSatisfied: connSatisfied,
                connViable: conn.viable,
                newPath: newPath
            )
        }
        let firstIface = connPath?.availableInterfaces.first
        let isLoopback = firstIface?.type == .loopback
        return Link.isConnectionPathValid(
            activeInterface: firstIface?.name,
            isLoopback: isLoopback,
            connPathSatisfied: connSatisfied,
            connViable: conn.viable,
            newPath: newPath
        )
    }

    private func applyPathChange(_ snapshot: PathSnapshot) {
        stateLock.withLock { _pathChangeCount += 1 }
        if let conn = active {
            if !isActivePathValid(conn, newPath: snapshot) {
                lose(reason: snapshot.status == .unsatisfied ? "Waiting for network…" : "Network changed",
                     refreshAfter: snapshot.status == .satisfied)
                return
            }
            // Healthy session on a still-valid path: keep it up. Remember to refresh discovery
            // if the session later disconnects, and heal UDP if its path was lost.
            needsDiscoveryRefresh = true
            if snapshot.status == .satisfied,
               (udpOut == nil || udpOut?.currentPath?.status != .satisfied) {
                startUDPOut()
            }
            return
        }

        // Disconnected: clear any outbound dials stuck on an old interface.
        for conn in pending.values where conn.outbound {
            discard(conn, failed: false, reschedule: false)
        }
        if snapshot.status == .unsatisfied {
            cancelDialTimers()
            setStatus("Waiting for network…")
            return
        }
        refreshDiscovery()
    }

    private func scheduleViabilityRecheck(conn: Conn) {
        viabilityWork.schedule(after: Link.pathChangeDebounce) { [weak self, weak conn] in
            guard let self, self.running, let conn, conn === self.active, !conn.viable else { return }
            let satisfied = self.lastPathSnapshot?.status ?? .satisfied
            self.lose(reason: satisfied == .unsatisfied ? "Waiting for network…" : "Network changed",
                      refreshAfter: satisfied == .satisfied)
        }
    }

    private func refreshDiscovery() {
        guard running else { return }
        stateLock.withLock { _discoveryRefreshCount += 1 }
        restartWork.cancel()
        cancelDialTimers()
        cancelListeners()
        browser?.cancel(); browser = nil
        startListeners()
        startBrowser()
        retryDelay = Link.retryBase
        scheduleRetry(after: 0.2)
    }

    private func startBrowser() {
        guard !disableBonjourForTesting else { return }
        let p = NWParameters()
        p.includePeerToPeer = peerToPeer()
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: p)
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self, let b, b === self.browser else { return }
            self.consider(results)
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self, let b, b === self.browser else { return }
            switch state {
            case let .waiting(e), let .failed(e):
                if case let .dns(code) = e, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
                    self.stateLock.withLock { self._localNetworkBlocked = true }
                    self.setStatus("Local Network access is blocked for Glide")
                } else if self.active == nil {
                    self.setStatus("Discovery problem: \(e)")
                }
            case .ready:
                self.stateLock.withLock { self._localNetworkBlocked = false }
            default: break
            }
        }
        b.start(queue: queue)
        browser = b
    }

    private func stopOnQueue() {
        running = false
        cancelDialTimers()
        restartWork.cancel()
        viabilityWork.cancel()
        resetPathTracking()
        resetTCPMoveState()
        candidates.removeAll()
        candidateDialCursor = 0
        let wasConnected = active?.helloDone == true
        active?.c.cancel(); active = nil
        pending.values.forEach { $0.c.cancel() }; pending = [:]
        closeUDP()
        cancelListeners()
        browser?.cancel(); browser = nil
        setConnected(false, peer: nil)
        setStatus("Stopped")
        if wasConnected { delegate?.linkDidDisconnect() }
    }

    private var isDialing: Bool { pending.values.contains { $0.outbound } }

    private func consider(_ results: Set<NWBrowser.Result>) {
        guard running, active == nil, !isDialing else { return }
        let peers: [(id: String, endpoint: NWEndpoint)] = results.compactMap { r in
            guard case let .bonjour(txt) = r.metadata, let id = txt["id"], id != myID else { return nil }
            return (id, r.endpoint)
        }.sorted { a, b in
            if a.id == lastPeerID { return true }
            if b.id == lastPeerID { return false }
            return a.id < b.id
        }
        guard let peer = peers.first else { return }
        if myID < peer.id {
            dial(peer.endpoint)
        } else if !fallbackWork.isPending {
            // The other Mac should dial us. If it hasn't within `fallbackDialDelay`, dial anyway.
            fallbackWork.schedule(after: Link.fallbackDialDelay) { [weak self] in
                guard let self, self.running, self.active == nil, !self.isDialing else { return }
                self.dial(peer.endpoint)
            }
        }
    }

    private func dial(_ endpoint: NWEndpoint, source: CandidateSource? = nil) {
        if active == nil, source != .ble { setStatus("Connecting…") }
        track(NWConnection(to: endpoint, using: params(tcp: true)), outbound: true, candidateSource: source)
    }

    /// Extracts the remote IP address bytes (IPv4 or IPv4-mapped IPv6 normalized to 4 bytes,
    /// IPv6 to 16 bytes), ignoring any interface/scope ID. Returns nil for unresolved/non-IP hosts.
    private static func remoteIP(of c: NWConnection) -> Data? {
        if let ep = c.currentPath?.remoteEndpoint, let ip = ipBytes(from: ep) { return ip }
        return ipBytes(from: c.endpoint)
    }

    private static func ipBytes(from endpoint: NWEndpoint) -> Data? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case let .ipv4(addr):
            return addr.rawValue
        case let .ipv6(addr):
            return addr.asIPv4?.rawValue ?? addr.rawValue
        case let .name(name, _):
            let stripped = String(name.prefix { $0 != "%" })
            if let v4 = IPv4Address(stripped) { return v4.rawValue }
            if let v6 = IPv6Address(stripped) { return v6.asIPv4?.rawValue ?? v6.rawValue }
            return nil
        @unknown default:
            return nil
        }
    }

    private func track(_ c: NWConnection, outbound: Bool, candidateSource: CandidateSource? = nil) {
        let ip = outbound ? nil : Link.remoteIP(of: c)
        if !outbound {
            // Per-IP cap on pre-hello inbound connections: evict that IP's oldest pending
            // candidate so one host cannot monopolize slots or block a fresh reconnect from itself.
            let sameIP = pending.values.filter { !$0.outbound && $0.remoteIP == ip }
            if sameIP.count >= Link.maxPendingPerIP,
               let victim = sameIP.min(by: { $0.seq < $1.seq }) {
                discard(victim, failed: true)
            }
        }
        if pending.count >= Link.maxPending {
            // Global cap: evict the oldest pending connection belonging to the IP with the most
            // pending entries rather than refusing the newcomer (preferring inbound candidates
            // so a flood cannot evict our own outbound dial).
            let inbound = pending.values.filter { !$0.outbound }
            let pool = inbound.isEmpty ? Array(pending.values) : inbound
            let byIP = Dictionary(grouping: pool, by: \.remoteIP)
            let victim = byIP.values.compactMap { group -> (count: Int, oldest: Conn)? in
                guard let oldest = group.min(by: { $0.seq < $1.seq }) else { return nil }
                let count = group.count + (!outbound && oldest.remoteIP == ip ? 1 : 0)
                return (count, oldest)
            }.max { a, b in
                a.count != b.count ? a.count < b.count : a.oldest.seq > b.oldest.seq
            }?.oldest
            if let victim { discard(victim, failed: true) }
        }
        nextSeq &+= 1
        let conn = Conn(c, outbound: outbound, seq: nextSeq, remoteIP: ip, candidateSource: candidateSource)
        pending[ObjectIdentifier(c)] = conn
        c.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            self.stateChanged(conn, state)
        }
        c.viabilityUpdateHandler = { [weak self, weak conn] viable in
            guard let self, let conn, conn === self.active else { return }
            conn.viable = viable
            if viable {
                self.viabilityWork.cancel()
            } else {
                self.scheduleViabilityRecheck(conn: conn)
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Link.handshakeTimeout) { [weak self, weak conn] in
            guard let self, let conn, !conn.helloDone, self.pending[ObjectIdentifier(conn.c)] != nil else { return }
            self.discard(conn, failed: true)
        }
    }

    private func stateChanged(_ conn: Conn, _ state: NWConnection.State) {
        let isActive = conn === active
        guard isActive || pending[ObjectIdentifier(conn.c)] != nil else { return }
        switch state {
        case .ready:
            guard acceptsSuite(conn.c, isUDP: false) else {
                reject(conn, Link.oldPeerReason)
                return
            }
            conn.readyAt = nowNs()
            conn.viable = true
            receive(conn) // only read once the PSK handshake has succeeded
            var caps: UInt32 = PeerCaps.visualAlign
            if !legacyNoTCPFallback { caps |= PeerCaps.tcpFallback }
            if !legacyNoBLEBeacon { caps |= PeerCaps.bleBeacon }
            conn.c.send(content: Link.frame(Msg.hello(id: myID, name: myName, version: Link.protocolVersion,
                                                      udpPort: udpPort.rawValue, caps: caps)),
                        completion: .idempotent)
        case let .failed(e):
            if isActive { lose(reason: "Disconnected: \(e)") }
            else {
                discard(conn, failed: true)
                if active == nil { setStatus("Connection failed (\(e)). Is the pairing code the same on both Macs?") }
            }
        case .cancelled:
            if isActive { lose(reason: "Disconnected") } else { discard(conn, failed: !conn.helloDone) }
        case let .waiting(e):
            if active == nil { setStatus("Waiting for network: \(e)") } // the handshake timeout bounds this
        default:
            break
        }
    }

    private func discard(_ conn: Conn, failed: Bool, reschedule: Bool = true) {
        if pending.removeValue(forKey: ObjectIdentifier(conn.c)) != nil, failed {
            stateLock.withLock { _handshakeFailures += 1 }
            if conn.outbound && conn.candidateSource == .ble {
                onCandidateDialFailed?()
            }
        }
        conn.c.cancel()
        if reschedule, active == nil, running, pending.isEmpty { scheduleRetry(after: retryDelay) }
    }

    private func promote(_ conn: Conn, name: String, peerUDP: UInt16) {
        pending.removeValue(forKey: ObjectIdentifier(conn.c))
        if let old = active {
            // Simultaneous dial: both sides keep the connection dialled by the smaller ID,
            // so they agree. Otherwise the newer connection wins (e.g. the peer restarted).
            let oldInitiator = old.outbound ? myID : old.peerID
            let newInitiator = conn.outbound ? myID : conn.peerID
            let racing = nowNs() &- old.readyAt < Link.simultaneousDialWindowNs && oldInitiator != newInitiator
            if racing && oldInitiator < newInitiator {
                conn.c.cancel()
                return
            }
            active = nil
            old.c.cancel()
            closeUDP(keepPending: true)
            if old.helloDone { setConnected(false, peer: nil); delegate?.linkDidDisconnect() }
        }
        active = conn
        resetTCPMoveState()
        viabilityWork.cancel()
        udpOutRetryDelay = Link.udpRetryBase
        let tcpSuite = Link.negotiatedSuite(conn.c)
        stateLock.withLock {
            _tcpSuite = tcpSuite
            _udpSuite = nil
            _peerSupportsTCPFallback = conn.peerSupportsTCPFallback
            _peerSupportsVisualAlign = conn.peerSupportsVisualAlign
        }
        lastPeerID = conn.peerID
        retryDelay = Link.retryBase
        cancelDialTimers()
        pending.values.forEach { $0.c.cancel() }; pending = [:]
        udpPeerPort = NWEndpoint.Port(rawValue: peerUDP)
        startUDPOut()
        setConnected(true, peer: name)
        setStatus("Connected to \(name)")
        if conn.peerSupportsBLEBeacon && !legacyNoBLEBeacon && acceptsSuite(conn.c, isUDP: false),
           let beaconKey = Link.exportBeaconKey(conn.c, myID: myID, peerID: conn.peerID) {
            onSessionBeaconKey?(beaconKey)
        }
        onPeerConnected?(conn.peerID, Link.remoteIPString(of: conn.c))
        delegate?.linkDidConnect()
    }

    private func lose(reason: String, refreshAfter: Bool = false) {
        guard let conn = active else { return }
        active = nil
        resetTCPMoveState()
        viabilityWork.cancel()
        conn.c.cancel()
        closeUDP()
        let wasConnected = conn.helloDone
        setConnected(false, peer: nil)
        setStatus(reason)
        if wasConnected { delegate?.linkDidDisconnect() }
        if refreshAfter || needsDiscoveryRefresh {
            needsDiscoveryRefresh = false
            refreshDiscovery()
        } else {
            scheduleRetry(after: 0.5)
        }
    }

    private func scheduleRetry(after delay: Double) {
        guard running, !retryWork.isPending else { return }
        retryWork.schedule(after: delay) { [weak self] in
            guard let self, self.running, self.active == nil else { return }
            if !self.isDialing {
                self.pruneCandidates(now: Date().timeIntervalSince1970)
                var targets: [(host: NWEndpoint.Host, port: NWEndpoint.Port, source: CandidateSource)] =
                    self.candidates.map { ($0.host, $0.port, $0.source) }
                if let host = self.manualHost {
                    let h = NWEndpoint.Host(host)
                    if !targets.contains(where: { $0.host == h && $0.port == self.tcpPort }) {
                        targets.append((h, self.tcpPort, .manual))
                    }
                }
                if !targets.isEmpty {
                    let idx = self.candidateDialCursor % targets.count
                    self.candidateDialCursor = (idx + 1) % targets.count
                    let t = targets[idx]
                    self.dial(.hostPort(host: t.host, port: t.port), source: t.source)
                }
            }
            if let b = self.browser { self.consider(b.browseResults) }
            self.retryDelay = min(self.retryDelay * 2, Link.retryMax)
            self.scheduleRetry(after: self.retryDelay)
        }
    }

    private func resetTCPMoveState() {
        tcpMoveInFlight = false
        pendingTCPMove = nil
    }

    static func frame(_ m: Msg) -> Data {
        let body = m.encode()
        var f = Data(capacity: body.count + 4)
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { f.append(contentsOf: $0) }
        f.append(body)
        return f
    }

    private func receive(_ conn: Conn) {
        conn.c.receive(minimumIncompleteLength: 1, maximumLength: Link.maxReadChunk) { [weak self, weak conn] data, _, done, error in
            guard let self, let conn else { return }
            let live = conn === self.active || self.pending[ObjectIdentifier(conn.c)] != nil
            guard live else { return }
            if let data, !data.isEmpty {
                conn.rx.append(data)
                guard self.drain(conn) else { return }
            }
            if done || error != nil {
                if conn === self.active { self.lose(reason: "Disconnected\(error.map { ": \($0)" } ?? "")") }
                else { self.discard(conn, failed: true) }
                return
            }
            self.receive(conn)
        }
    }

    private func drain(_ conn: Conn) -> Bool {
        var offset = conn.rx.startIndex
        defer { conn.rx = conn.rx.subdata(in: offset..<conn.rx.endIndex) }
        while conn.rx.endIndex - offset >= 4 {
            let b = conn.rx
            var header = Reader(b[offset ..< offset + 4])
            let len = Int((try? header.int(UInt32.self)) ?? 0)
            guard len > 0, len < Link.maxFrameBytes else { reject(conn, "Protocol error"); return false }
            guard b.endIndex - offset >= 4 + len else { break }
            let body = b.subdata(in: offset + 4 ..< offset + 4 + len)
            offset += 4 + len
            guard let m = try? Msg.decode(body) else { continue }
            if case let .hello(id, name, version, peerUDP, caps) = m {
                guard !conn.helloDone else { continue }
                guard version == Link.protocolVersion else {
                    onVersionMismatch?()
                    reject(conn, "Version mismatch — update Glide on both Macs"); return false
                }
                guard id != myID else { reject(conn, "That address is this Mac"); return false }
                conn.helloDone = true
                conn.peerID = id
                conn.peerCaps = caps
                promote(conn, name: name, peerUDP: peerUDP)
                if conn !== active { return false }
            } else if conn === active, conn.helloDone,
                      m.isReliableKind || (conn.peerSupportsTCPFallback && m.isDatagramKind) {
                delegate?.linkReceived(m, via: .tcp)
            }
        }
        return true
    }

    private func reject(_ conn: Conn, _ reason: String) {
        if conn === active { lose(reason: reason) } else { discard(conn, failed: true); setStatus(reason) }
    }

    private func startUDPOut() {
        cancelUDPOutTimers()
        udpOut?.cancel(); udpOut = nil; udpOutVerified = nil
        guard running, let conn = active, let port = udpPeerPort,
              case let .hostPort(host, _)? = conn.c.currentPath?.remoteEndpoint else { return }
        let p = params(tcp: false)
        if let iface = conn.c.currentPath?.availableInterfaces.first { p.requiredInterface = iface } // same path as TCP
        let u = NWConnection(host: host, port: port, using: p)
        u.stateUpdateHandler = { [weak self, weak u] s in
            guard let self, let u, u === self.udpOut else { return }
            switch s {
            case .ready:
                self.udpOutTimeoutWork.cancel()
                guard self.acceptsSuite(u, isUDP: true) else {
                    self.stateLock.withLock { self._handshakeFailures += 1 }
                    self.udpOut = nil
                    self.udpOutVerified = nil
                    u.cancel()
                    self.scheduleUDPOutRetry()
                    return
                }
                self.udpOutVerified = u
                self.udpOutRetryDelay = Link.udpRetryBase
                let suite = Link.negotiatedSuite(u)
                self.stateLock.withLock { self._udpSuite = suite }
                self.delegate?.linkDidChange()
            case .failed, .cancelled:
                self.udpOutTimeoutWork.cancel()
                self.udpOut = nil
                self.udpOutVerified = nil
                self.scheduleUDPOutRetry()
            default: break
            }
        }
        u.start(queue: queue)
        udpOut = u
        // If DTLS stalls (e.g. UDP blocked during initial handshake), periodically restart it so
        // it recovers promptly once UDP opens up.
        udpOutTimeoutWork.schedule(after: Link.handshakeTimeout) { [weak self, weak u] in
            guard let self, let u, u === self.udpOut, u.state != .ready else { return }
            self.udpOut = nil
            self.udpOutVerified = nil
            u.cancel()
            self.scheduleUDPOutRetry()
        }
    }

    private func cancelUDPOutTimers() {
        udpOutRetryWork.cancel()
        udpOutTimeoutWork.cancel()
    }

    private func scheduleUDPOutRetry() {
        guard running, active != nil, udpOut == nil, !udpOutRetryWork.isPending else { return }
        let delay = udpOutRetryDelay
        udpOutRetryDelay = min(udpOutRetryDelay * 2, Link.udpRetryMax)
        udpOutRetryWork.schedule(after: delay) { [weak self] in
            guard let self, self.running, self.active != nil, self.udpOut == nil else { return }
            self.startUDPOut()
        }
    }

    private func closeUDP(keepPending: Bool = false) {
        cancelUDPOutTimers()
        let out = udpOut
        udpOut = nil
        udpOutVerified = nil
        out?.cancel()
        if keepPending {
            for (k, flow) in udpIns where flow.authenticated {
                udpIns.removeValue(forKey: k)?.c.cancel()
            }
        } else {
            udpIns.values.forEach { $0.c.cancel() }
            udpIns = [:]
        }
    }

    private func acceptUDP(_ c: NWConnection) {
        if udpIns.count >= Link.maxUDPFlows {
            // Evict a pending (unauthenticated) flow rather than rejecting so junk UDP cannot
            // starve the peer. Prefer evicting flows whose IP differs from the active TCP peer
            // (interface scope ignored; unknown hosts treated as differing), else the oldest
            // pending flow. Never evict an authenticated flow to admit a pending one.
            let pendingFlows = udpIns.values.filter { !$0.authenticated }
            guard !pendingFlows.isEmpty else { c.cancel(); return }
            let peerIP = active.flatMap { Link.remoteIP(of: $0.c) }
            let differing = pendingFlows.filter { flow in
                guard let peerIP, let flowIP = flow.remoteIP ?? Link.remoteIP(of: flow.c) else { return true }
                return flowIP != peerIP
            }
            let pool = differing.isEmpty ? pendingFlows : differing
            if let victim = pool.min(by: { $0.seq < $1.seq }) {
                udpIns.removeValue(forKey: ObjectIdentifier(victim.c))?.c.cancel()
            }
        }
        let key = ObjectIdentifier(c)
        nextSeq &+= 1
        let flow = UDPFlow(c, seq: nextSeq, remoteIP: Link.remoteIP(of: c))
        udpIns[key] = flow
        c.stateUpdateHandler = { [weak self, weak flow] s in
            guard let self, let flow, self.udpIns[key] === flow else { return }
            switch s {
            case .failed, .cancelled: self.udpIns.removeValue(forKey: key)?.c.cancel()
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Link.handshakeTimeout) { [weak self, weak flow] in
            guard let self, let flow, self.udpIns[key] === flow, flow.c.state != .ready else { return }
            self.udpIns.removeValue(forKey: key)?.c.cancel()
        }
        receiveUDP(flow)
    }

    private func receiveUDP(_ flow: UDPFlow) {
        flow.c.receiveMessage { [weak self, weak flow] data, _, _, error in
            guard let self, let flow, self.udpIns[ObjectIdentifier(flow.c)] === flow else { return }
            if let data, flow.c.state == .ready, let m = try? Msg.decode(data), m.isDatagramKind {
                if !flow.suiteChecked {
                    guard self.acceptsSuite(flow.c, isUDP: true) else {
                        self.stateLock.withLock { self._handshakeFailures += 1 }
                        self.udpIns.removeValue(forKey: ObjectIdentifier(flow.c))?.c.cancel()
                        return
                    }
                    flow.suiteChecked = true
                }
                if !flow.authenticated {
                    flow.authenticated = true
                    // The peer has one outbound flow at a time, so a newly authenticated flow
                    // replaces older ones (they'd otherwise pile up across DTLS re-handshakes).
                    for (k, other) in self.udpIns where other !== flow && other.authenticated {
                        self.udpIns.removeValue(forKey: k)?.c.cancel()
                    }
                }
                if self.active?.helloDone == true {
                    self.delegate?.linkReceived(m, via: .udp)
                }
            }
            if error != nil {
                self.udpIns.removeValue(forKey: ObjectIdentifier(flow.c))?.c.cancel()
                return
            }
            self.receiveUDP(flow)
        }
    }

    private func setConnected(_ v: Bool, peer: String?) {
        let id = v ? active?.peerID : nil
        stateLock.withLock {
            _connected = v; _peerName = peer; _peerID = id
            if !v {
                _tcpSuite = nil; _udpSuite = nil
                _peerSupportsTCPFallback = false
                _peerSupportsVisualAlign = false
            }
        }
    }

    private func setStatus(_ s: String) {
        stateLock.withLock { _status = s }
        delegate?.linkDidChange()
    }
}
