import CryptoKit
import Darwin
import Foundation

extension SecTest {
    private final class FakeStore: PairingStoring {
        var value: String?
        var failWrite = false
        var failRead = false

        func read() throws -> String? {
            if failRead { throw PairingStore.Error.status(errSecAuthFailed) }
            return value
        }

        func write(_ code: String) throws {
            if failWrite { throw PairingStore.Error.status(errSecInteractionNotAllowed) }
            value = code
        }

        func delete() throws {
            value = nil
        }
    }

    static func ble() {
        bleBeaconTests()
        bleKeyRotationTests()
        blePairingTests()
        bleCodeDistributionTests()
        localEndpointTests()
        blePolicyTests()
    }

    private static func bleBeaconTests() {
        let keyA = Data((0..<32).map { UInt8($0 + 1) })
        let keyB = Data((0..<32).map { UInt8($0 + 65) })
        let sender = "mac-sender-uuid"
        let other = "mac-other-uuid"
        let t0: TimeInterval = 1_750_000_200

        let nonce = Data([0x11, 0x22, 0x33, 0x44])
        let payload = BLEBeacon.Payload(ipv4: [192, 168, 1, 42], flags: [.wantP2P])
        let sealed1 = BLEBeacon.seal(payload: payload, sessionKey: keyA, senderDeviceID: sender, unixTime: t0, nonce: nonce)
        let sealed2 = BLEBeacon.seal(payload: payload, sessionKey: keyA, senderDeviceID: sender, unixTime: t0, nonce: nonce)
        check(sealed1.count == 16 && sealed1 == sealed2, "BLE beacon: deterministic KAT sealing")

        let opened = BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: sender, unixTime: t0)
        check(opened == payload && opened?.ipv4String == "192.168.1.42", "BLE beacon: round trip with IPv4 + flags")

        let noIP = BLEBeacon.Payload(ipv4: nil, flags: [.lanUnreachable])
        let sealedNoIP = BLEBeacon.seal(payload: noIP, sessionKey: keyA, senderDeviceID: sender, unixTime: t0)
        let openedNoIP = BLEBeacon.open(beacon: sealedNoIP, keys: [keyA], expectedSenderID: sender, unixTime: t0)
        check(openedNoIP == noIP && openedNoIP?.ipv4String == nil, "BLE beacon: round trip without IPv4")

        var allRejected = true
        for bit in 0..<128 {
            var mutated = sealed1
            mutated[bit / 8] ^= UInt8(1 << (bit % 8))
            if BLEBeacon.open(beacon: mutated, keys: [keyA], expectedSenderID: sender, unixTime: t0) != nil {
                allRejected = false
                break
            }
        }
        check(allRejected, "BLE beacon: all 128 single-bit flips rejected")

        check(BLEBeacon.open(beacon: sealed1, keys: [keyB], expectedSenderID: sender, unixTime: t0) == nil,
              "BLE beacon: wrong key rejected")

        check(BLEBeacon.open(beacon: sealed1, keys: [keyB, keyA], expectedSenderID: sender, unixTime: t0) == payload,
              "BLE beacon: previous key accepted")

        check(BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: other, unixTime: t0) == nil,
              "BLE beacon: wrong sender direction rejected")

        check(BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: sender, unixTime: t0 + 600) == payload,
              "BLE beacon: epoch +1 accepted")
        check(BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: sender, unixTime: t0 - 600) == payload,
              "BLE beacon: epoch -1 accepted")
        check(BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: sender, unixTime: t0 + 1200) == nil,
              "BLE beacon: epoch +2 rejected")
        check(BLEBeacon.open(beacon: sealed1, keys: [keyA], expectedSenderID: sender, unixTime: t0 - 1200) == nil,
              "BLE beacon: epoch -2 rejected")

        let uuidStr = BLEBeacon.uuidString(from: sealed1)
        check(uuidStr != nil && BLEBeacon.bytes(fromUUIDString: uuidStr!) == sealed1,
              "BLE beacon: UUID string round trip")

        var seen = Set<Data>()
        var ipMatchesAtOffset4 = 0
        for _ in 0..<2000 {
            let b = BLEBeacon.seal(payload: payload, sessionKey: keyA, senderDeviceID: sender, unixTime: t0)
            seen.insert(b)
            if b[4] == 192 && b[5] == 168 && b[6] == 1 && b[7] == 42 { ipMatchesAtOffset4 += 1 }
        }
        check(seen.count == 2000, "BLE beacon: 2000 successive UUIDs all distinct")
        check(ipMatchesAtOffset4 == 0, "BLE beacon: IPv4 never appears in plaintext at fixed offset")

        check(BLEBeacon.isHighEntropyCode("abcd-efgh-jkmn-2345"), "BLE beacon: 4x4 generated code is high-entropy")
        check(BLEBeacon.isHighEntropyCode("abcd-efgh-jkmn-2345-6789-pqrs"), "BLE beacon: 6x4 BLE-paired code is high-entropy")
        check(!BLEBeacon.isHighEntropyCode("my-password-123"), "BLE beacon: user-typed code rejected for bootstrap")
        check(!BLEBeacon.isHighEntropyCode("12345678"), "BLE beacon: short 8-char code rejected for bootstrap")
    }

    private static func bleKeyRotationTests() {
        let store = FakeStore()
        let ks = BLEBeaconKeyStore(store: store)
        let k1 = Data(repeating: 0xA1, count: 32)
        let k2 = Data(repeating: 0xB2, count: 32)
        let k3 = Data(repeating: 0xC3, count: 32)

        check(ks.rotate(to: k1) && ks.load().current == k1 && ks.load().previous == nil,
              "BLE key store: initial rotate sets current")
        check(ks.rotate(to: k2) && ks.load().current == k2 && ks.load().previous == k1,
              "BLE key store: second rotate shifts current to previous")
        check(ks.rotate(to: k2) && ks.load().current == k2 && ks.load().previous == k1,
              "BLE key store: rotating same key is idempotent")

        store.failWrite = true
        let okFail = ks.rotate(to: k3)
        check(!okFail && ks.lastWriteFailed && ks.load().current == k3 && ks.load().previous == k2,
              "BLE key store: write failure keeps rotated keys in memory and flags error")
        store.failWrite = false

        check(ks.seed(k1) && ks.load().current == k1 && ks.load().previous == nil,
              "BLE key store: seed replaces current and clears previous")

        let suiteName = "com.personal.glide.sectest.ble.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pStore = FakeStore()
        let bStore = FakeStore()
        let settings = Settings(defaults: defaults, pairingStore: pStore, beaconStore: bStore)
        settings.pairingCode = "abcd-efgh-jkmn-2345"
        settings.beaconKeyStore.seed(k1)
        check(settings.beaconKeyStore.load().current == k1, "BLE key store: seeded key readable")
        settings.pairingCode = "wxyz-2345-6789-pqrs"
        check(settings.beaconKeyStore.load().all.isEmpty && bStore.value == nil,
              "BLE key store: changing pairingCode clears stored beacon keys")
    }

    private static func runHonestPairing(
        now: TimeInterval = 1000,
        iAddrs: [String] = ["192.168.1.10"],
        rAddrs: [String] = ["192.168.1.20"]
    ) -> (BLEPairingSession, BLEPairingSession) {
        let initS = BLEPairingSession(role: .initiator, localDeviceID: "dev-I", localName: "Mac I", localAddresses: iAddrs, now: now)
        let respS = BLEPairingSession(role: .responder, localDeviceID: "dev-R", localName: "Mac R", localAddresses: rAddrs, now: now)
        let m1 = initS.startInitiator()!
        let m2 = respS.receive(m1, now: now)!
        let m3 = initS.receive(m2, now: now)!
        let m4 = respS.receive(m3, now: now)!
        _ = initS.receive(m4, now: now)
        return (initS, respS)
    }

    private static func blePairingTests() {
        let t: TimeInterval = 1000

        let (initS, respS) = runHonestPairing(now: t)
        guard case let .awaitingUserCompare(sasI, peerI) = initS.state,
              case let .awaitingUserCompare(sasR, peerR) = respS.state else {
            check(false, "BLE pairing: honest run reaches awaitingUserCompare")
            return
        }
        check(sasI == sasR && sasI.count == 7 && peerI == "Mac R" && peerR == "Mac I",
              "BLE pairing: honest run yields identical 6-digit SAS and peer names")

        let cI = initS.userConfirmed(now: t + 1)!
        let cR = respS.userConfirmed(now: t + 1)!
        _ = respS.receive(cI, now: t + 2)
        _ = initS.receive(cR, now: t + 2)

        if case let .completed(resI) = initS.state, case let .completed(resR) = respS.state {
            check(resI.pairingCode == resR.pairingCode && resI.pairingCode.count == 29,
                  "BLE pairing: honest run derives identical 6x4 pairing code")
            check(resI.initialBeaconKey == resR.initialBeaconKey && resI.initialBeaconKey.count == 32,
                  "BLE pairing: honest run derives identical initial beacon key")
            check(resI.peerDeviceID == "dev-R" && resR.peerDeviceID == "dev-I",
                  "BLE pairing: honest run exchanges device IDs")
            check(resI.peerAddresses == ["192.168.1.20"] && resR.peerAddresses == ["192.168.1.10"],
                  "BLE pairing: honest run exchanges LAN addresses")
        } else {
            check(false, "BLE pairing: honest run completes on both sides")
        }

        var mitmMatches = 0
        for _ in 0..<2000 {
            let skI = Curve25519.KeyAgreement.PrivateKey()
            let skR = Curve25519.KeyAgreement.PrivateKey()
            let skM1 = Curve25519.KeyAgreement.PrivateKey()
            let skM2 = Curve25519.KeyAgreement.PrivateKey()
            let sidI = BLEPairing.randomBytes(16), sidR = BLEPairing.randomBytes(16)
            let nI = BLEPairing.randomBytes(16), nR = BLEPairing.randomBytes(16)
            let nM1 = BLEPairing.randomBytes(16), nM2 = BLEPairing.randomBytes(16)
            let cM1 = BLEPairing.computeCommitment(nonceR: nM1, pkR: skM1.publicKey.rawRepresentation, pkI: skI.publicKey.rawRepresentation)
            let t1 = BLEPairing.computeTranscript(
                sidI: sidI, pkI: skI.publicKey.rawRepresentation, nameI: "I", identityKeyI: Data(),
                sidR: sidR, pkR: skM1.publicKey.rawRepresentation, nameR: "R", identityKeyR: Data(),
                commitR: cM1, nonceI: nI, nonceR: nM1
            )
            let cR = BLEPairing.computeCommitment(nonceR: nR, pkR: skR.publicKey.rawRepresentation, pkI: skM2.publicKey.rawRepresentation)
            let t2 = BLEPairing.computeTranscript(
                sidI: sidI, pkI: skM2.publicKey.rawRepresentation, nameI: "I", identityKeyI: Data(),
                sidR: sidR, pkR: skR.publicKey.rawRepresentation, nameR: "R", identityKeyR: Data(),
                commitR: cR, nonceI: nM2, nonceR: nR
            )
            if BLEPairing.computeSASValue(transcript: t1, modulo: 100) == BLEPairing.computeSASValue(transcript: t2, modulo: 100) {
                mitmMatches += 1
            }
        }
        // Expected ~20/2000 (1%); generous 3..50 band avoids flaky failures.
        check(mitmMatches >= 3 && mitmMatches <= 50,
              "BLE pairing: MITM SAS match rate matches ~1/modulo (\(mitmMatches)/2000 for mod 100)")

        let badI = BLEPairingSession(role: .initiator, localDeviceID: "I", localName: "I", localAddresses: [], now: t)
        let badR = BLEPairingSession(role: .responder, localDeviceID: "R", localName: "R", localAddresses: [], now: t)
        let bm1 = badI.startInitiator()!
        let bm2 = badR.receive(bm1, now: t)!
        let bm3 = badI.receive(bm2, now: t)!
        _ = badR.receive(bm3, now: t)!
        let badReply = badI.receive(.pair4(nonceR: Data(repeating: 0xFF, count: 16)), now: t)
        check(badI.state == .failed(.commitmentFailed) && badReply == .abort(reason: .commitmentFailed),
              "BLE pairing: bad C_R commitment aborts session")

        let ooo = BLEPairingSession(role: .responder, localDeviceID: "R", localName: "R", localAddresses: [], now: t)
        _ = ooo.receive(.pair3(nonceI: Data(repeating: 1, count: 16)), now: t)
        check(ooo.state == .failed(.protocolError), "BLE pairing: out-of-order message aborts")

        let oversized = Data(repeating: 0x01, count: BLEPairing.maxMessageBytes + 1)
        let decodedOversized = try? BLEPairing.WireMessage.decode(oversized)
        check(decodedOversized == nil, "BLE pairing: oversized message rejected")

        var badVer = bm1.encode()
        badVer[1] = 99
        check((try? BLEPairing.WireMessage.decode(badVer)) == nil, "BLE pairing: wrong version rejected")

        let longMultiByte = String(repeating: "é", count: 20)
        let clamped = BLEPairing.clampName(longMultiByte)
        let pair1UTF8 = BLEPairing.WireMessage.pair1(
            sidI: Data(repeating: 1, count: 16), pkI: Data(repeating: 2, count: 32),
            nameI: longMultiByte, identityKeyI: Data()
        )
        check(clamped.utf8.count <= BLEPairing.maxNameBytes
              && (try? BLEPairing.WireMessage.decode(pair1UTF8.encode())) != nil,
              "BLE pairing: multi-byte UTF-8 name clamps within maxNameBytes without splitting scalars")

        let (rejI, rejR) = runHonestPairing(now: t)
        let rejMsg = rejI.userRejected(reason: .codeMismatch)!
        _ = rejR.receive(rejMsg, now: t + 1)
        check(rejI.state == .failed(.codeMismatch) && rejR.state == .failed(.codeMismatch),
              "BLE pairing: Don't Match aborts both sides")

        let (tamI, tamR) = runHonestPairing(now: t)
        _ = tamI.userConfirmed(now: t + 1)!
        if case let .confirm(mac, sealed) = tamR.userConfirmed(now: t + 1)! {
            var badMac = mac
            badMac[0] ^= 0x01
            _ = tamI.receive(.confirm(mac: badMac, sealedPayload: sealed), now: t + 2)
            check(tamI.state == .failed(.invalidConfirm), "BLE pairing: tampered confirm MAC aborts")
        } else {
            check(false, "BLE pairing: expected confirm message")
        }

        let toS = BLEPairingSession(role: .initiator, localDeviceID: "I", localName: "I", localAddresses: [], now: t)
        _ = toS.startInitiator()
        let toAbort = toS.checkTimeout(now: t + BLEPairing.sessionTimeoutSeconds + 1)
        check(toS.state == .failed(.timeout) && toAbort == .abort(reason: .timeout),
              "BLE pairing: timeout aborts session")

        let sidSmall = Data([0x01] + Array(repeating: UInt8(0), count: 15))
        let sidBig = Data([0x02] + Array(repeating: UInt8(0), count: 15))
        check(BLEPairing.shouldYield(ourInitiatorSID: sidBig, theirInitiatorSID: sidSmall)
              && !BLEPairing.shouldYield(ourInitiatorSID: sidSmall, theirInitiatorSID: sidBig),
              "BLE pairing: simultaneous initiation resolves identically on both sides")

        let gate = BLEPairingGate()
        gate.open(now: 100)
        for _ in 0..<3 {
            _ = gate.beginSession(now: 105)
            gate.endSession(failed: true)
        }
        check(!gate.isOpen && !gate.canAcceptSession(now: 106),
              "BLE pairing gate: 3 failures close pairing mode")
        gate.open(now: 200)
        check(!gate.canAcceptSession(now: 200 + BLEPairing.windowTimeoutSeconds + 1) && !gate.isOpen,
              "BLE pairing gate: 120 s window expiry closes pairing mode")

        let samplePayload = bm1.encode()
        var fragOK = true
        for mtuPayload in [20, 182, 509] {
            let chunks = BLEFragmenter.fragment(samplePayload, maxChunkBytes: mtuPayload)
            let reasm = BLEReassembler()
            var out: Data?
            for c in chunks {
                if c.count > mtuPayload { fragOK = false }
                out = try? reasm.push(c)
            }
            if out != samplePayload { fragOK = false }
        }
        check(fragOK, "BLE pairing: fragmentation round-trips at MTUs 23, 185, and 512")

        let badSeqReasm = BLEReassembler()
        var threwBadSeq = false
        do { _ = try badSeqReasm.push(Data([0x01, 0xAA])) } catch BLEReassembler.Error.badSequence { threwBadSeq = true } catch {}
        check(threwBadSeq, "BLE pairing: bad fragment sequence rejected")
    }

    private static func bleCodeDistributionTests() {
        var counts = [Character: Int]()
        let alphabetSet = Set(BLEPairing.codeAlphabet)
        var allValid = true
        for i in 0..<200 {
            let mk = SymmetricKey(data: SHA256.hash(data: Data("mk-\(i)".utf8)))
            let tr = Data(SHA256.hash(data: Data("tr-\(i)".utf8)))
            let code = BLEPairing.derivePairingCode(masterKey: mk, transcript: tr)
            if code.count != 29 || code.count < Link.minimumCodeLength || !BLEBeacon.isHighEntropyCode(code) {
                allValid = false
            }
            for ch in code where ch != "-" {
                if !alphabetSet.contains(ch) { allValid = false }
                counts[ch, default: 0] += 1
            }
        }
        check(allValid, "BLE pairing code: 200 derived codes match 6x4 alphabet and length")
        // Chi-square over 31 buckets (4800 chars, expected ~154.84 per char, df=30, critical p=0.001 is ~59.7)
        let expected = 4800.0 / 31.0
        var chi2 = 0.0
        for ch in BLEPairing.codeAlphabet {
            let diff = Double(counts[ch, default: 0]) - expected
            chi2 += (diff * diff) / expected
        }
        check(chi2 < 65.0, "BLE pairing code: uniform alphabet distribution (chi2=\(String(format: "%.1f", chi2)))")
    }

    private static func localEndpointTests() {
        let upRun = UInt32(IFF_UP | IFF_RUNNING)
        let upLoop = UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)
        let upP2P = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)

        let table: [LocalEndpoints.InterfaceAddress] = [
            .init(name: "lo0", ipv4: [127, 0, 0, 1], flags: upLoop),
            .init(name: "utun3", ipv4: [100, 100, 10, 5], flags: upP2P),
            .init(name: "awdl0", ipv4: [169, 254, 1, 2], flags: upRun),
            .init(name: "bridge100", ipv4: [192, 168, 64, 1], flags: upRun),
            .init(name: "en0", ipv4: [192, 168, 1, 50], flags: upRun),
            .init(name: "en5", ipv4: [10, 0, 0, 20], flags: upRun),
        ]

        let pick1 = LocalEndpoints.select(interfaces: table, preferredInterfaces: ["en5", "en0"])
        check(pick1?.ipv4String == "10.0.0.20", "LocalEndpoints: prefers NWPath physical interface (en5)")

        let pick2 = LocalEndpoints.select(interfaces: table, preferredInterfaces: [])
        check(pick2?.ipv4String == "192.168.1.50", "LocalEndpoints: skips lo/utun/awdl/bridge100 and picks en0")

        // 169.254 rejected on en0, allowed on bridge0
        let linkLocalTable: [LocalEndpoints.InterfaceAddress] = [
            .init(name: "en0", ipv4: [169, 254, 10, 1], flags: upRun),
            .init(name: "bridge0", ipv4: [169, 254, 20, 2], flags: upRun),
        ]
        let pick3 = LocalEndpoints.select(interfaces: linkLocalTable, preferredInterfaces: ["en0"])
        check(pick3?.name == "bridge0" && pick3?.ipv4String == "169.254.20.2",
              "LocalEndpoints: 169.254/16 rejected on en0, allowed on bridge0")

        let vpnOnly: [LocalEndpoints.InterfaceAddress] = [
            .init(name: "lo0", ipv4: [127, 0, 0, 1], flags: upLoop),
            .init(name: "utun0", ipv4: [10, 8, 0, 2], flags: upP2P),
        ]
        check(LocalEndpoints.select(interfaces: vpnOnly) == nil, "LocalEndpoints: VPN-only returns nil")
    }

    private static func blePolicyTests() {
        let base = BLEPolicy.Input(
            enabled: true, bluetoothPoweredOn: true, bluetoothAuthorized: true,
            linkConnected: false, pairingWindowOpen: false, hasBeaconKeyAndPeerID: true,
            disconnectedSince: 1000, now: 1000
        )

        var inp = base; inp.linkConnected = true
        let aConn = BLEPolicy.evaluate(inp)
        check(!aConn.advertiseBeacon && !aConn.advertisePairing && !aConn.scan,
              "BLEPolicy: silent when connected")

        inp = base; inp.now = 1003
        let aHead = BLEPolicy.evaluate(inp)
        check(aHead.advertiseBeacon && !aHead.scan && aHead.nextTransitionIn == 5,
              "BLEPolicy: Bonjour 8 s head start before scanning")

        inp = base; inp.now = 1009
        let aBurstOn = BLEPolicy.evaluate(inp)
        check(aBurstOn.advertiseBeacon && aBurstOn.scan, "BLEPolicy: scan ON during active burst")

        inp = base; inp.now = 1020
        let aBurstOff = BLEPolicy.evaluate(inp)
        check(aBurstOff.advertiseBeacon && !aBurstOff.scan, "BLEPolicy: scan OFF during active pause")

        inp = base; inp.now = 1605
        check(BLEPolicy.evaluate(inp).scan, "BLEPolicy: scan ON in idle 2-min burst")
        inp = base; inp.now = 1650
        check(!BLEPolicy.evaluate(inp).scan, "BLEPolicy: scan OFF in idle 2-min pause")

        inp = base; inp.bluetoothPoweredOn = false
        let aOff = BLEPolicy.evaluate(inp)
        check(!aOff.advertiseBeacon && !aOff.scan, "BLEPolicy: all off when BT powered off")

        // Pairing window open -> G_pair advertise + continuous scan even if Flow A disabled
        inp = base; inp.enabled = false; inp.pairingWindowOpen = true
        let aPair = BLEPolicy.evaluate(inp)
        check(aPair.advertisePairing && aPair.scan && !aPair.advertiseBeacon,
              "BLEPolicy: pairing window advertises G_pair and scans continuously")
    }
}
