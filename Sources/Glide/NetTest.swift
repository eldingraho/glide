import Foundation
import Network

enum NetTest {
    private final class Peer: LinkDelegate {
        let name: String
        var link: Link!
        let connected = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        let gotKey = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var rtts: [UInt32: Double] = [:]
        var udpRtts: [UInt32: Double] = [:]
        var tcpRtts: [UInt32: Double] = [:]
        var keys: [Msg] = []
        var udpMoves: [(seq: UInt32, sumX: Double, sumY: Double)] = []
        var tcpMoves: [(seq: UInt32, sumX: Double, sumY: Double)] = []
        var udpPings = 0
        var tcpPings = 0
        var lastPingNs: UInt64 = 0
        var lastPongNs: UInt64 = 0
        var onPong: ((LinkChannel, UInt64) -> Void)?
        var disconnects = 0
        private var signalled = false

        init(name: String) { self.name = name }

        func resetConnection() {
            lock.withLock {
                signalled = false
                rtts.removeAll()
                udpRtts.removeAll()
                tcpRtts.removeAll()
                udpMoves.removeAll()
                tcpMoves.removeAll()
                udpPings = 0
                tcpPings = 0
            }
        }

        func linkDidChange() {
            let fire = lock.withLock {
                if link.isConnected && !signalled { signalled = true; return true }
                return false
            }
            if fire { connected.signal() }
        }

        func linkReceived(_ m: Msg, via channel: LinkChannel) {
            switch m {
            case let .ping(seq, t):
                if channel == .udp { link.sendDatagram(.pong(seq: seq, t: t)) }
                else { link.send(.pong(seq: seq, t: t)) }
                lock.withLock {
                    lastPingNs = nowNs()
                    if channel == .udp { udpPings += 1 } else { tcpPings += 1 }
                }
            case let .pong(seq, t):
                let now = nowNs()
                let ms = Double(now &- t) / 1e6
                let cb: ((LinkChannel, UInt64) -> Void)? = lock.withLock {
                    rtts[seq] = ms
                    if channel == .udp { udpRtts[seq] = ms } else { tcpRtts[seq] = ms }
                    lastPongNs = now
                    return onPong
                }
                cb?(channel, now)
            case let .move(_, seq, sumX, sumY, _, _):
                lock.withLock {
                    if channel == .udp { udpMoves.append((seq, sumX, sumY)) }
                    else { tcpMoves.append((seq, sumX, sumY)) }
                }
            case .key:
                lock.withLock { keys.append(m) }
                gotKey.signal()
            default: break
            }
        }

        func linkDidDisconnect() {
            lock.withLock { disconnects += 1 }
            disconnected.signal()
        }
    }

    private static func runLegacyUDP() -> Never {
        let (a, b) = makeLinkPair { _, b in b.link.legacyUDPCiphersOnly = true }
        DispatchQueue.global().async {
            guard a.connected.wait(timeout: .now() + 10) == .success else { fail("TCP did not connect: \(a.link.status)") }
            if a.link.suites.tcp != Link.forwardSecretSuite { fail("TCP isn't forward secret") }
            usleep(1_500_000)
            for i in 0..<40 {
                a.link.sendDatagram(.ping(seq: UInt32(i), t: nowNs()))
                b.link.sendDatagram(.ping(seq: UInt32(1000 + i), t: nowNs()))
                usleep(10_000)
            }
            usleep(500_000)
            let aGotUDP = a.lock.withLock { a.udpPings }, bGotUDP = b.lock.withLock { b.udpPings }
            let refused = a.link.handshakeFailures
            print("A got \(aGotUDP) UDP pings from B, B got \(bGotUDP) from A, A refused \(refused) DTLS flows; A UDP suite \(a.link.suites.udp.map { String(format: "0x%04X", $0) } ?? "none")")
            if aGotUDP > 0 { fail("A accepted datagrams from a plain-PSK inbound DTLS flow") }
            if bGotUDP > 0 { fail("A sent datagrams over a plain-PSK outbound DTLS flow") }
            if refused < 2 { fail("expected both DTLS directions to be refused, got \(refused)") }
            if a.link.isForwardSecret { fail("A reports forward secrecy without a forward-secret UDP channel") }
            if !a.link.isConnected { fail("TCP session dropped") }
            print("PASS: plain-PSK DTLS refused in both directions while forward-secret TCP stayed up")
            exit(0)
        }
        dispatchMain()
    }

    private static func runBLECandidate() -> Never {
        let t: TimeInterval = 1000
        let initS = BLEPairingSession(role: .initiator, localDeviceID: "ble-A", localName: "BLE A", localAddresses: ["127.0.0.1"], now: t)
        let respS = BLEPairingSession(role: .responder, localDeviceID: "ble-B", localName: "BLE B", localAddresses: ["127.0.0.1"], now: t)
        let m1 = initS.startInitiator()!
        let m2 = respS.receive(m1, now: t)!
        let m3 = initS.receive(m2, now: t)!
        let m4 = respS.receive(m3, now: t)!
        _ = initS.receive(m4, now: t)
        let cI = initS.userConfirmed(now: t + 1)!
        let cR = respS.userConfirmed(now: t + 1)!
        _ = respS.receive(cI, now: t + 2)
        _ = initS.receive(cR, now: t + 2)
        guard case let .completed(resI) = initS.state, case let .completed(resR) = respS.state,
              resI.pairingCode == resR.pairingCode else {
            fail("in-memory BLE pairing failed to produce matching codes")
        }
        let code = resI.pairingCode

        let keyLock = NSLock()
        var keyA: Data?
        var keyB: Data?
        let (a, b) = makeLinkPair(label: "BLE", aPort: 47830, bPort: 47840, psk: code) { a, b in
            a.link.disableBonjourForTesting = true
            b.link.disableBonjourForTesting = true
            a.link.onSessionBeaconKey = { k in keyLock.withLock { keyA = k } }
            b.link.onSessionBeaconKey = { k in keyLock.withLock { keyB = k } }
        }

        DispatchQueue.global().async {
            usleep(300_000)
            a.link.addCandidates([NWEndpoint.Host("127.0.0.1")], port: NWEndpoint.Port(rawValue: 47899)!, source: .ble, ttl: 1.5)
            a.link.addCandidates([NWEndpoint.Host("127.0.0.1")], port: NWEndpoint.Port(rawValue: 47840)!, source: .ble, ttl: 30)

            awaitConnected(a, b, 12, 5, orFail: "BLE-candidate connection failed: A=\(a.link.status) B=\(b.link.status)")
            usleep(300_000)
            let (kA, kB) = keyLock.withLock { (keyA, keyB) }
            guard let kA, let kB, kA.count == 32, kA == kB else {
                fail("TLS-exporter beacon keys did not match (A=\(kA?.count ?? -1) B=\(kB?.count ?? -1))")
            }
            let sealed = BLEBeacon.seal(payload: BLEBeacon.Payload(ipv4: [192, 168, 1, 77], flags: []),
                                        sessionKey: kA, senderDeviceID: "nettest-A", unixTime: 1_750_000_000)
            guard let opened = BLEBeacon.open(beacon: sealed, keys: [kB], expectedSenderID: "nettest-A", unixTime: 1_750_000_000),
                  opened.ipv4String == "192.168.1.77" else {
                fail("exported beacon key failed seal/open round-trip")
            }
            print("PASS: BLE-candidate connect (Bonjour off) + matching 32B TLS-exporter beacon keys + BLE-paired code")

            a.link.stop(); b.link.stop()
            usleep(300_000)
            a.resetConnection(); b.resetConnection()
            keyLock.withLock { keyA = nil; keyB = nil }
            b.link.legacyNoBLEBeacon = true
            a.link.start(psk: code)
            b.link.start(psk: code)
            usleep(300_000)
            a.link.addCandidates([NWEndpoint.Host("127.0.0.1")], port: NWEndpoint.Port(rawValue: 47840)!, source: .ble, ttl: 30)
            guard a.connected.wait(timeout: .now() + 10) == .success else {
                fail("legacy-no-ble-beacon peer did not connect: \(a.link.status)")
            }
            usleep(300_000)
            let (lkA, lkB) = keyLock.withLock { (keyA, keyB) }
            if lkA != nil || lkB != nil {
                fail("beacon key was exported despite peer lacking PeerCaps.bleBeacon")
            }
            print("PASS: peer without PeerCaps.bleBeacon skips beacon key rotation")
            exit(0)
        }
        dispatchMain()
    }

    private static func fail(_ s: String) -> Never { print("FAIL: \(s)"); exit(1) }

    private static let defaultPSK = "nettest-secret"

    private static func makeLinkPair(label: String = "NetTest", aPort: UInt16 = 47810, bPort: UInt16 = 47820,
                                     psk: String = defaultPSK, bPSK: String? = nil,
                                     configure: (Peer, Peer) -> Void = { _, _ in }) -> (Peer, Peer) {
        let service = "_glidetest\(Int.random(in: 1000...9999))._tcp"
        let a = Peer(name: "A"), b = Peer(name: "B")
        a.link = Link(id: "nettest-A", name: "Glide \(label) A", serviceType: service, tcpPort: aPort, udpPort: aPort + 1)
        b.link = Link(id: "nettest-B", name: "Glide \(label) B", serviceType: service, tcpPort: bPort, udpPort: bPort + 1)
        a.link.delegate = a
        b.link.delegate = b
        configure(a, b)
        a.link.start(psk: psk)
        b.link.start(psk: bPSK ?? psk)
        return (a, b)
    }

    private static func awaitConnected(_ a: Peer, _ b: Peer, _ aSecs: Double, _ bSecs: Double,
                                       orFail msg: @autoclosure () -> String) {
        guard a.connected.wait(timeout: .now() + aSecs) == .success,
              b.connected.wait(timeout: .now() + bSecs) == .success else { fail(msg()) }
    }

    private static func stopAndAwaitDisconnect(_ a: Peer, _ b: Peer, orFail msg: String) {
        a.link.stop()
        guard a.disconnected.wait(timeout: .now() + 3) == .success,
              b.disconnected.wait(timeout: .now() + 3) == .success else { fail(msg) }
        a.resetConnection(); b.resetConnection()
    }

    private static func sendPings(_ p: Peer, count: Int, firstSeq: UInt32 = 0) {
        for i in 0..<UInt32(count) {
            p.link.sendDatagram(.ping(seq: firstSeq + i, t: nowNs()))
            usleep(5_000)
        }
    }

    private static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    static func run(badPSK: Bool, legacyPeer: Bool = false, legacyDialer: Bool = false,
                    udpBlocked: Bool = false, legacyUDP: Bool = false, bleCandidate: Bool = false) -> Never {
        if bleCandidate { runBLECandidate() }
        if udpBlocked { runUDPBlocked() }
        if legacyUDP { runLegacyUDP() }
        let legacyPeer = legacyPeer || legacyDialer
        let (a, b) = makeLinkPair(bPSK: badPSK ? "a-different-secret" : defaultPSK) { a, b in
            // A has the smaller ID, so it dials: --legacy-dialer makes the old Mac the TLS client.
            (legacyDialer ? a : b).link.legacyCiphersOnly = legacyPeer
        }

        DispatchQueue.global().async {
            if legacyPeer {
                // Since 0.3.3 a Mac that only speaks plain PSK (pre-0.3.1) is refused on every channel.
                let connected = a.connected.wait(timeout: .now() + 8) == .success
                let strict = legacyDialer ? b.link! : a.link!
                print("A status: \(a.link.status)\nB status: \(b.link.status)\nfailed handshakes: \(strict.handshakeFailures)")
                if connected { fail("connected to a plain-PSK peer; forward secrecy must be required") }
                if strict.handshakeFailures == 0 { fail("no handshake was refused — discovery didn't work, so this proves nothing") }
                if !strict.status.contains("too old") { fail("refusal didn't tell the user to update the other Mac: \(strict.status)") }
                print("PASS: a pre-0.3.1 \(legacyDialer ? "dialer" : "listener") offering only plain PSK was refused, with an update hint")
                exit(0)
            }
            if badPSK {
                let connected = a.connected.wait(timeout: .now() + 8) == .success
                let attempts = a.link.handshakeFailures + b.link.handshakeFailures
                print("A status: \(a.link.status)\nB status: \(b.link.status)\nfailed handshakes: \(attempts)")
                if connected { fail("connected with mismatched pairing codes") }
                if attempts == 0 { fail("no handshake was attempted — discovery didn't work, so this proves nothing") }
                print("PASS: peers found each other and the mismatched PSK handshake was rejected")
                exit(0)
            }

            awaitConnected(a, b, 10, 5, orFail: "peers did not connect. A: \(a.link.status) | B: \(b.link.status)")
            print("PASS: connected over Bonjour + TLS-PSK (A sees \(a.link.peerName ?? "?"), B sees \(b.link.peerName ?? "?"))")

            a.link.send(.key(kind: 0, keycode: 37, flags: 0x10_0000, autorepeat: true))
            b.link.send(.key(kind: 1, keycode: 12, flags: 0x8_0000, autorepeat: false))
            guard b.gotKey.wait(timeout: .now() + 3) == .success,
                  a.gotKey.wait(timeout: .now() + 3) == .success else { fail("TCP message not delivered") }
            guard case .key(0, 37, 0x10_0000, true)? = b.lock.withLock({ b.keys.first }),
                  case .key(1, 12, 0x8_0000, false)? = a.lock.withLock({ a.keys.first }) else {
                fail("TCP message fields corrupted")
            }
            print("PASS: reliable channel delivered exact key events in both directions")

            let junk = DispatchQueue(label: "junk")
            let tcpJunk = NWConnection(host: "127.0.0.1", port: 47810, using: .tcp)
            tcpJunk.start(queue: junk)
            tcpJunk.send(content: Data("GET / HTTP/1.0\r\n\r\n".utf8), completion: .idempotent)
            var udpJunk: [NWConnection] = []
            for _ in 0..<5 {
                let u = NWConnection(host: "127.0.0.1", port: 47811, using: .udp)
                u.start(queue: junk)
                u.send(content: Data(repeating: 0x41, count: 40), completion: .idempotent)
                udpJunk.append(u)
            }
            usleep(1_500_000)
            if !a.link.isConnected || a.lock.withLock({ a.disconnects }) > 0 {
                fail("unauthenticated connections disturbed the live session (\(a.link.status))")
            }
            print("PASS: unauthenticated TCP + UDP connections were ignored; session stayed up")

            sendPings(a, count: 300)
            usleep(300_000)
            let r = a.lock.withLock { a.rtts.values.sorted() }
            guard r.count >= 285 else { fail("only \(r.count)/300 DTLS pongs returned") }
            print(String(format: "PASS: DTLS datagrams %d/300 returned. RTT p50 %.3f ms, p95 %.3f ms, max %.3f ms",
                         r.count, percentile(r, 0.5), percentile(r, 0.95), r.last!))

            let want = Link.forwardSecretSuite
            for (n, l) in [("A", a.link!), ("B", b.link!)] {
                let (tcp, udp) = l.suites
                guard tcp == want, udp == want else {
                    fail(String(format: "%@ negotiated TCP 0x%04X / UDP 0x%04X, expected 0x%04X", n, tcp ?? 0, udp ?? 0, want))
                }
                if l.isForwardSecret == legacyPeer { fail("\(n) isForwardSecret is wrong") }
            }
            print("PASS: TLS and DTLS negotiated ECDHE-PSK ChaCha20-Poly1305 (0xCCAC): forward secret")

            var w = Writer()
            w.u8(20); w.int(UInt32(1)); w.int(UInt32(1)); w.f64(.nan); w.f64(0); w.int(UInt64(0))
            if (try? Msg.decode(w.data)) != nil { fail("NaN move was accepted") }
            print("PASS: malformed numbers rejected by the decoder")
            tcpJunk.cancel(); udpJunk.forEach { $0.cancel() }

            // Pre-connect UDP flood: 20 junk flows (garbage + DTLS ClientHello-ish bytes) hit B's
            // UDP listener before A's real DTLS flow arrives; eviction must still let A's flow in.
            stopAndAwaitDisconnect(a, b, orFail: "peers did not disconnect before UDP flood test")
            var dtlsHello = Data([0x16, 0xfe, 0xfd, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x01])
            dtlsHello.append(Data(repeating: 0x00, count: 31))
            let udpFlood: [NWConnection] = (0..<20).map { i in
                let u = NWConnection(host: "127.0.0.1", port: 47821, using: .udp)
                u.start(queue: junk)
                u.send(content: i % 2 == 0 ? Data(repeating: 0x42, count: 48) : dtlsHello, completion: .idempotent)
                return u
            }
            usleep(300_000)
            a.link.start(psk: defaultPSK)
            awaitConnected(a, b, 8, 5, orFail: "peers did not reconnect after UDP flood. A: \(a.link.status) | B: \(b.link.status)")
            usleep(200_000)
            sendPings(a, count: 100)
            usleep(300_000)
            let floodCount = a.lock.withLock { a.rtts.count }
            udpFlood.forEach { $0.cancel() }
            guard floodCount >= 95 else { fail("only \(floodCount)/100 DTLS pongs returned after 20 pre-connect junk UDP flows") }
            print("PASS: DTLS delivered \(floodCount)/100 datagrams despite 20 pre-connect junk UDP flows")

            stopAndAwaitDisconnect(a, b, orFail: "peers did not disconnect before TCP flood test")
            let stalledTCP: [NWConnection] = (0..<10).map { _ in
                let t = NWConnection(host: "127.0.0.1", port: 47820, using: .tcp)
                t.start(queue: junk)
                return t
            }
            usleep(300_000)
            a.link.start(psk: defaultPSK)
            awaitConnected(a, b, 4, 4, orFail: "legitimate reconnect blocked by 10 stalled TCP connections. A: \(a.link.status) | B: \(b.link.status)")
            a.link.send(.key(kind: 0, keycode: 49, flags: 0, autorepeat: false))
            guard b.gotKey.wait(timeout: .now() + 2) == .success else { fail("TCP message not delivered after stalled-TCP reconnect") }
            stalledTCP.forEach { $0.cancel() }
            print("PASS: legitimate reconnect succeeded despite 10 stalled TCP connections from 127.0.0.1")

            runPathChangeChecks(a: a, b: b)
            exit(0)
        }
        dispatchMain()
    }

    private static func runPathChangeChecks(a: Peer, b: Peer) {
        let wifiOnly = Link.PathSnapshot(status: .satisfied, interfaces: ["en0"])
        let wifiAndVPN = Link.PathSnapshot(status: .satisfied, interfaces: ["utun3", "en0"])
        let wifiAndEth = Link.PathSnapshot(status: .satisfied, interfaces: ["en5", "en0"])
        let ethOnly = Link.PathSnapshot(status: .satisfied, interfaces: ["en5"])
        let down = Link.PathSnapshot(status: .unsatisfied, interfaces: [])

        guard Link.isConnectionPathValid(activeInterface: "en0", isLoopback: false,
                                         connPathSatisfied: true, connViable: true, newPath: wifiAndVPN) else {
            fail("adding VPN interface should keep en0 session valid")
        }
        guard Link.isConnectionPathValid(activeInterface: "en0", isLoopback: false,
                                         connPathSatisfied: true, connViable: true, newPath: wifiAndEth) else {
            fail("adding Ethernet/Thunderbolt interface should keep en0 session valid")
        }
        guard !Link.isConnectionPathValid(activeInterface: "en0", isLoopback: false,
                                          connPathSatisfied: true, connViable: true, newPath: ethOnly) else {
            fail("losing active en0 interface must invalidate session")
        }
        guard !Link.isConnectionPathValid(activeInterface: "en0", isLoopback: false,
                                          connPathSatisfied: true, connViable: true, newPath: down) else {
            fail("unsatisfied system path must invalidate non-loopback session")
        }
        guard !Link.isConnectionPathValid(activeInterface: "en0", isLoopback: false,
                                          connPathSatisfied: true, connViable: false, newPath: wifiOnly) else {
            fail("non-viable connection must be invalidated")
        }
        guard Link.isConnectionPathValid(activeInterface: "lo0", isLoopback: true,
                                         connPathSatisfied: true, connViable: true, newPath: ethOnly) else {
            fail("loopback session should stay valid across system interface changes")
        }

        a.link.setSimulatedPathBaseline(wifiOnly, activeInterface: "en0")
        usleep(50_000)
        let evalsBefore = a.link.pathChangeCount
        let disconnectsBefore = a.lock.withLock { a.disconnects }

        a.link.simulatePathChange(wifiAndVPN)
        usleep(100_000)
        a.link.simulatePathChange(Link.PathSnapshot(status: .satisfied, interfaces: ["utun3", "en5", "en0"]))
        usleep(100_000)
        a.link.simulatePathChange(wifiAndEth)

        usleep(250_000)
        guard a.link.pathChangeCount == evalsBefore else {
            fail("path-change fired before 500 ms debounce window (\(a.link.pathChangeCount) vs \(evalsBefore))")
        }

        usleep(450_000)
        guard a.link.pathChangeCount == evalsBefore + 1 else {
            fail("expected 1 debounced path-change evaluation, got \(a.link.pathChangeCount - evalsBefore)")
        }
        guard a.link.isConnected, a.lock.withLock({ a.disconnects }) == disconnectsBefore else {
            fail("healthy session was torn down when unrelated interfaces appeared/disappeared")
        }
        a.link.send(.key(kind: 0, keycode: 53, flags: 0, autorepeat: false))
        guard b.gotKey.wait(timeout: .now() + 2) == .success else {
            fail("TCP stalled after unrelated path change")
        }
        print("PASS: path-change burst debounced (3 → 1) and healthy session stayed up across unrelated interfaces")

        let refreshBefore = a.link.discoveryRefreshCount
        a.resetConnection(); b.resetConnection()
        // Drain any stale disconnect semaphore count before triggering path loss.
        while a.disconnected.wait(timeout: .now()) == .success {}
        while b.disconnected.wait(timeout: .now()) == .success {}

        a.link.simulatePathChange(ethOnly)
        guard a.disconnected.wait(timeout: .now() + 3) == .success else {
            fail("active session was not torn down when its interface disappeared")
        }
        // Clear simulated interface override so the freshly reconnected loopback session validates normally.
        a.link.clearSimulatedActiveInterface()
        guard a.link.discoveryRefreshCount > refreshBefore else {
            fail("listeners/browser were not refreshed after active path loss")
        }
        awaitConnected(a, b, 8, 5, orFail: "peers did not reconnect after path-loss refresh. A: \(a.link.status) | B: \(b.link.status)")
        a.link.send(.key(kind: 1, keycode: 53, flags: 0, autorepeat: false))
        guard b.gotKey.wait(timeout: .now() + 2) == .success else {
            fail("TCP failed after path-change reconnect")
        }
        usleep(150_000)
        sendPings(a, count: 20, firstSeq: 500)
        usleep(200_000)
        let recoveredUDP = a.lock.withLock { a.udpRtts.count }
        guard recoveredUDP >= 18 else {
            fail("only \(recoveredUDP)/20 UDP pongs returned after path-change reconnect")
        }
        print("PASS: active path loss tore down cleanly, refreshed discovery, and reconnected (TCP + \(recoveredUDP)/20 UDP)")
    }

    private static func runUDPBlocked() -> Never {
        let (a, b) = makeLinkPair()

        DispatchQueue.global().async {
            awaitConnected(a, b, 10, 5, orFail: "peers did not connect. A: \(a.link.status) | B: \(b.link.status)")
            guard a.link.peerSupportsTCPFallback, b.link.peerSupportsTCPFallback else {
                fail("peers did not negotiate PeerCaps.tcpFallback")
            }
            usleep(150_000)

            let fbLock = NSLock()
            var fb = UDPFallback()
            var pingSeq: UInt32 = 0
            a.lock.withLock {
                a.lastPongNs = nowNs()
                a.onPong = { ch, now in
                    fbLock.withLock { _ = fb.notePong(via: ch, now: now) }
                }
            }
            b.lock.withLock { b.lastPingNs = nowNs() }

            for _ in 0..<15 {
                let seq = fbLock.withLock { () -> UInt32 in pingSeq &+= 1; return pingSeq }
                a.link.sendDatagram(.ping(seq: seq, t: nowNs()))
                usleep(10_000)
            }
            usleep(100_000)
            let baselineUDP = a.lock.withLock { a.udpRtts.count }
            guard baselineUDP >= 12, fbLock.withLock({ fb.verified && !fb.usingTCP }) else {
                fail("baseline UDP did not verify (\(baselineUDP)/15 pongs)")
            }
            print("PASS: connected with PeerCaps.tcpFallback and verified baseline UDP (\(baselineUDP)/15 pongs)")

            a.link.setDropOutgoingUDP(true)
            b.link.setDropOutgoingUDP(true)
            usleep(50_000)

            a.lock.withLock {
                a.lastPongNs = nowNs()
                a.tcpRtts.removeAll()
                a.udpRtts.removeAll()
            }
            b.lock.withLock {
                b.lastPingNs = nowNs()
                b.tcpMoves.removeAll()
                b.udpMoves.removeAll()
            }

            var sourceWatchdogFired = false
            var targetWatchdogFired = false
            var maxPongGapMs = 0.0
            var maxPingGapMs = 0.0

            let keepalive = makeRepeatingTimer(queue: a.link.queue, interval: .milliseconds(20), leeway: .milliseconds(2)) {
                let now = nowNs()
                let peerCap = a.link.peerSupportsTCPFallback
                let (udpSeq, tcpSeq): (UInt32?, UInt32?) = fbLock.withLock {
                    let act = fb.tick(now: now, active: true, peerSupportsTCPFallback: peerCap)
                    var u: UInt32?
                    var t: UInt32?
                    if act.sendUDPPing { pingSeq &+= 1; u = pingSeq }
                    if act.sendTCPPing { pingSeq &+= 1; t = pingSeq }
                    return (u, t)
                }
                if let u = udpSeq { a.link.sendDatagram(.ping(seq: u, t: nowNs())) }
                if let t = tcpSeq { a.link.send(.ping(seq: t, t: nowNs())) }
            }
            let watchdog = makeRepeatingTimer(queue: a.link.queue, interval: .milliseconds(250),
                                              leeway: .nanoseconds(0), startNow: false) {
                let now = nowNs()
                let pongGap = Controller.elapsed(now, since: a.lock.withLock { a.lastPongNs })
                let pingGap = Controller.elapsed(now, since: b.lock.withLock { b.lastPingNs })
                fbLock.withLock {
                    maxPongGapMs = max(maxPongGapMs, Double(pongGap) / 1e6)
                    maxPingGapMs = max(maxPingGapMs, Double(pingGap) / 1e6)
                    if pongGap > Controller.sourceWatchdogNs { sourceWatchdogFired = true }
                    if pingGap > Controller.targetWatchdogNs { targetWatchdogFired = true }
                }
            }

            let deadline = nowNs() + 2_500_000_000
            var fallbackEnteredAt: UInt64 = 0
            while nowNs() < deadline {
                if fallbackEnteredAt == 0, fbLock.withLock({ fb.usingTCP }) {
                    fallbackEnteredAt = nowNs()
                    for i in 1...200 {
                        a.link.sendCoalescedMove(.move(epoch: 1, seq: UInt32(i),
                                                       sumX: Double(i), sumY: -0.5 * Double(i),
                                                       flags: 0, buttons: 0))
                    }
                    for _ in 0..<50 {
                        let seq = fbLock.withLock { () -> UInt32 in pingSeq &+= 1; return pingSeq }
                        a.link.send(.ping(seq: seq, t: nowNs()))
                        usleep(5_000)
                    }
                }
                usleep(20_000)
            }

            guard fallbackEnteredAt != 0 else {
                fail("UDPFallback never transitioned to TCP fallback while UDP was blocked")
            }
            guard !fbLock.withLock({ sourceWatchdogFired }), !fbLock.withLock({ targetWatchdogFired }) else {
                fail(String(format: "watchdog fired during UDP block (max pong gap %.0f ms, max ping gap %.0f ms)",
                            maxPongGapMs, maxPingGapMs))
            }
            guard a.link.isConnected, b.link.isConnected,
                  a.lock.withLock({ a.disconnects }) == 0, b.lock.withLock({ b.disconnects }) == 0 else {
                fail("session disconnected during UDP block")
            }

            let tcpMovesRx = b.lock.withLock { b.tcpMoves }
            let udpMovesRx = b.lock.withLock { b.udpMoves }
            let tcpMovesSent = a.link.tcpMovesSent
            guard !tcpMovesRx.isEmpty, udpMovesRx.isEmpty else {
                fail("expected moves via TCP only while blocked (tcp=\(tcpMovesRx.count), udp=\(udpMovesRx.count))")
            }
            guard let lastMove = tcpMovesRx.last, lastMove.seq == 200,
                  lastMove.sumX == 200.0, lastMove.sumY == -100.0 else {
                fail("final coalesced TCP move missing or wrong: \(String(describing: tcpMovesRx.last))")
            }
            guard tcpMovesSent < 200 else {
                fail("expected TCP move coalescing to collapse burst (<200 sends), sent \(tcpMovesSent)")
            }

            let tcpRtts = a.lock.withLock { a.tcpRtts.values.sorted() }
            guard tcpRtts.count >= 50 else {
                fail("expected ≥50 TCP pongs during fallback, got \(tcpRtts.count)")
            }
            print(String(format: "PASS: UDP blocked → TCP fallback stayed up >2.5 s (watchdog max pong gap %.0f ms, ping gap %.0f ms)",
                         maxPongGapMs, maxPingGapMs))
            print(String(format: "PASS: coalesced 200 moves into %d TCP sends (coalesced %d), final (seq=%u, %.1f, %.1f) arrived via TCP",
                         tcpMovesSent, a.link.tcpMovesCoalesced, lastMove.seq, lastMove.sumX, lastMove.sumY))
            print(String(format: "PASS: fallback TCP RTT (%d pongs): p50 %.3f ms, p95 %.3f ms, max %.3f ms",
                         tcpRtts.count, percentile(tcpRtts, 0.5), percentile(tcpRtts, 0.95), tcpRtts.last!))

            a.link.setDropOutgoingUDP(false)
            b.link.setDropOutgoingUDP(false)
            let recoverDeadline = nowNs() + 2_500_000_000
            while nowNs() < recoverDeadline && fbLock.withLock({ fb.usingTCP }) {
                usleep(20_000)
            }
            keepalive.cancel()
            watchdog.cancel()
            usleep(50_000)

            guard fbLock.withLock({ !fb.usingTCP && !fb.udpBlocked }) else {
                fail("failed to automatically recover to UDP after lifting block")
            }
            b.lock.withLock { b.udpMoves.removeAll(); b.tcpMoves.removeAll() }
            a.lock.withLock { a.udpRtts.removeAll() }
            a.link.sendDatagram(.move(epoch: 1, seq: 201, sumX: 205.0, sumY: -102.0, flags: 0, buttons: 0))
            for _ in 0..<20 {
                let seq = fbLock.withLock { () -> UInt32 in pingSeq &+= 1; return pingSeq }
                a.link.sendDatagram(.ping(seq: seq, t: nowNs()))
                usleep(5_000)
            }
            usleep(150_000)
            let postUDPMoves = b.lock.withLock { b.udpMoves }
            let postUDPPongs = a.lock.withLock { a.udpRtts.count }
            guard postUDPMoves.last?.seq == 201, postUDPPongs >= 18 else {
                fail("post-recovery UDP traffic failed (moves=\(postUDPMoves.count), pongs=\(postUDPPongs)/20)")
            }
            print("PASS: automatically recovered to UDP once block lifted (move seq=201 + \(postUDPPongs)/20 UDP pongs)")

            stopAndAwaitDisconnect(a, b, orFail: "peers did not disconnect before pre-connect UDP-block test")
            a.link.setDropOutgoingUDP(true)
            b.link.setDropOutgoingUDP(true)
            fbLock.withLock { fb.reset() }
            a.link.start(psk: defaultPSK)
            awaitConnected(a, b, 8, 5, orFail: "peers did not reconnect with UDP pre-blocked")
            for _ in 0..<8 {
                let act = fbLock.withLock {
                    fb.tick(now: nowNs(), active: false, peerSupportsTCPFallback: a.link.peerSupportsTCPFallback)
                }
                if act.sendUDPPing {
                    let seq = fbLock.withLock { () -> UInt32 in pingSeq &+= 1; return pingSeq }
                    a.link.sendDatagram(.ping(seq: seq, t: nowNs()))
                }
                if fbLock.withLock({ fb.usingTCP }) { break }
                usleep(250_000)
            }
            guard fbLock.withLock({ fb.udpBlocked && fb.usingTCP }) else {
                fail("pre-connect UDP block was not detected by idle probes")
            }
            a.link.sendCoalescedMove(.move(epoch: 2, seq: 1, sumX: 10, sumY: 20, flags: 0, buttons: 0))
            usleep(150_000)
            guard b.lock.withLock({ b.tcpMoves.last?.seq == 1 }) else {
                fail("TCP move not delivered after pre-connect UDP block detection")
            }
            a.link.setDropOutgoingUDP(false)
            b.link.setDropOutgoingUDP(false)
            print("PASS: pre-connect UDP block detected via idle probes and moves delivered over TCP")

            // Current hello (with trailing caps) decoded by a v0.3.1-style reader (ignores trailing bytes).
            let newHelloBytes = Msg.hello(id: "mac-a", name: "Mac A", version: 4, udpPort: 47801,
                                          caps: PeerCaps.tcpFallback).encode()
            var legacyReader = Reader(newHelloBytes)
            guard (try? legacyReader.u8()) == 1,
                  (try? legacyReader.str()) == "mac-a",
                  (try? legacyReader.str()) == "Mac A",
                  (try? legacyReader.int(UInt16.self)) == 4,
                  (try? legacyReader.int(UInt16.self)) == 47801 else {
                fail("v0.3.1 reader could not parse new hello frame")
            }
            let oldHelloBytes = Msg.hello(id: "mac-b", name: "Mac B", version: 4, udpPort: 47801, caps: 0).encode()
            guard oldHelloBytes.count + 4 == newHelloBytes.count,
                  case .hello("mac-b", "Mac B", 4, 47801, 0)? = try? Msg.decode(oldHelloBytes) else {
                fail("v0.3.1 hello wire compatibility check failed")
            }
            a.link.stop(); b.link.stop()
            usleep(200_000)
            a.resetConnection(); b.resetConnection()
            b.link.legacyNoTCPFallback = true
            a.link.start(psk: defaultPSK)
            b.link.start(psk: defaultPSK)
            awaitConnected(a, b, 8, 5, orFail: "current peer failed to connect to simulated v0.3.1 peer")
            guard !a.link.peerSupportsTCPFallback, b.link.peerSupportsTCPFallback else {
                fail("capability negotiation mismatch against v0.3.1 peer (a=\(a.link.peerSupportsTCPFallback), b=\(b.link.peerSupportsTCPFallback))")
            }
            var legacyFB = UDPFallback()
            let t0: UInt64 = 1_000_000_000
            _ = legacyFB.tick(now: t0, active: true, peerSupportsTCPFallback: false)
            let act = legacyFB.tick(now: t0 + UDPFallback.deadThresholdNs, active: true,
                                    peerSupportsTCPFallback: false)
            guard legacyFB.udpBlocked, !legacyFB.usingTCP, !act.sendTCPPing else {
                fail("UDPFallback must not send TCP moves/pings to a v0.3.1 peer")
            }
            print("PASS: v0.3.1 backward compatibility verified (hello wire format + capability gating)")
            exit(0)
        }
        dispatchMain()
    }
}
