import CryptoKit
import Foundation

/// Glide's generated pairing-code alphabet: 31 lowercase letters and digits with the look-alikes
/// (i, l, o, 0, 1) removed. Codes are dash-separated groups of `groupLength` characters.
enum PairingCode {
    static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    static let alphabetSet = Set(alphabet)
    static let groupLength = 4
}

enum BLEPairing {
    static let version: UInt8 = 1
    static let maxMessageBytes = 512
    static let maxNameBytes = 32
    static let maxIdentityKeyBytes = 128
    static let maxAddresses = 4
    static let sessionTimeoutSeconds: TimeInterval = 60
    static let windowTimeoutSeconds: TimeInterval = 120
    static let maxFailuresPerWindow = 3
    static let codeAlphabet = PairingCode.alphabet

    static let sessionIDLength = 16
    static let nonceLength = 16
    static let publicKeyLength = 32
    static let macLength = 32
    static let keyLength = 32
    static let maxSealedConfirmBytes = 384
    static let maxDeviceIDLength = 128
    static let maxAddressLength = 64
    static let sasModulo: UInt32 = 1_000_000
    static let codeGroups = 6
    static let codeBlockBytes = 64
    /// Bytes at or above this are dropped so `byte % 31` is unbiased (8 * 31 = 248).
    static let codeByteLimit = (256 / PairingCode.alphabet.count) * PairingCode.alphabet.count

    enum Role: UInt8 {
        case initiator = 1
        case responder = 2

        var opposite: Role { self == .initiator ? .responder : .initiator }
    }

    enum AbortReason: UInt8, Equatable {
        case userCancelled = 1
        case codeMismatch = 2
        case commitmentFailed = 3
        case protocolError = 4
        case timeout = 5
        case busy = 6
        case invalidConfirm = 7
    }

    enum MessageKind: UInt8 {
        case pair1 = 1
        case pair2 = 2
        case pair3 = 3
        case pair4 = 4
        case confirm = 5
        case abort = 6
        case yield = 7
    }

    enum WireMessage: Equatable {
        case pair1(sidI: Data, pkI: Data, nameI: String, identityKeyI: Data)
        case pair2(sidR: Data, pkR: Data, commitR: Data, nameR: String, identityKeyR: Data)
        case pair3(nonceI: Data)
        case pair4(nonceR: Data)
        case confirm(mac: Data, sealedPayload: Data)
        case abort(reason: AbortReason)
        case yield(winningSID: Data)

        func encode() -> Data {
            var w = Writer()
            switch self {
            case let .pair1(sidI, pkI, nameI, identityKeyI):
                w.header(.pair1)
                w.blob(sidI); w.blob(pkI)
                w.str(BLEPairing.clampName(nameI))
                w.blob(identityKeyI)
            case let .pair2(sidR, pkR, commitR, nameR, identityKeyR):
                w.header(.pair2)
                w.blob(sidR); w.blob(pkR); w.blob(commitR)
                w.str(BLEPairing.clampName(nameR))
                w.blob(identityKeyR)
            case let .pair3(nonceI):
                w.header(.pair3); w.blob(nonceI)
            case let .pair4(nonceR):
                w.header(.pair4); w.blob(nonceR)
            case let .confirm(mac, sealedPayload):
                w.header(.confirm); w.blob(mac); w.blob(sealedPayload)
            case let .abort(reason):
                w.header(.abort); w.u8(reason.rawValue)
            case let .yield(winningSID):
                w.header(.yield); w.blob(winningSID)
            }
            return w.data
        }

        static func decode(_ data: Data) throws -> WireMessage {
            guard data.count <= BLEPairing.maxMessageBytes else { throw WireError.tooLarge }
            var r = Reader(data)
            let kind = try r.u8()
            let ver = try r.u8()
            guard ver == BLEPairing.version else { throw WireError.badNumber }
            switch MessageKind(rawValue: kind) {
            case .pair1:
                let sidI = try r.blob(maxBytes: sessionIDLength)
                let pkI = try r.blob(maxBytes: publicKeyLength)
                let nameData = try r.blob(maxBytes: maxNameBytes)
                let idKey = try r.blob(maxBytes: maxIdentityKeyBytes)
                guard sidI.count == sessionIDLength, pkI.count == publicKeyLength else { throw WireError.badNumber }
                return .pair1(sidI: sidI, pkI: pkI, nameI: String(decoding: nameData, as: UTF8.self), identityKeyI: idKey)
            case .pair2:
                let sidR = try r.blob(maxBytes: sessionIDLength)
                let pkR = try r.blob(maxBytes: publicKeyLength)
                let commitR = try r.blob(maxBytes: macLength)
                let nameData = try r.blob(maxBytes: maxNameBytes)
                let idKey = try r.blob(maxBytes: maxIdentityKeyBytes)
                guard sidR.count == sessionIDLength, pkR.count == publicKeyLength, commitR.count == macLength else {
                    throw WireError.badNumber
                }
                return .pair2(sidR: sidR, pkR: pkR, commitR: commitR, nameR: String(decoding: nameData, as: UTF8.self), identityKeyR: idKey)
            case .pair3:
                return .pair3(nonceI: try r.exactBlob(nonceLength))
            case .pair4:
                return .pair4(nonceR: try r.exactBlob(nonceLength))
            case .confirm:
                let mac = try r.blob(maxBytes: macLength)
                let sealed = try r.blob(maxBytes: maxSealedConfirmBytes)
                guard mac.count == macLength, !sealed.isEmpty else { throw WireError.badNumber }
                return .confirm(mac: mac, sealedPayload: sealed)
            case .abort:
                guard let reason = AbortReason(rawValue: try r.u8()) else { throw WireError.badNumber }
                return .abort(reason: reason)
            case .yield:
                return .yield(winningSID: try r.exactBlob(sessionIDLength))
            case nil:
                throw WireError.unknownType
            }
        }
    }

    struct Result: Equatable {
        let pairingCode: String
        let initialBeaconKey: Data
        let peerDeviceID: String
        let peerName: String
        let peerAddresses: [String]
    }

    static func randomBytes(_ count: Int) -> Data {
        CryptoUtil.randomBytes(count)
    }

    /// Truncates on Unicode scalar boundaries so splitting multi-byte UTF-8 never emits U+FFFD past `maxNameBytes`.
    static func clampName(_ name: String) -> String {
        if name.utf8.count <= maxNameBytes { return name }
        var out = ""
        var used = 0
        for scalar in name.unicodeScalars {
            let n = scalar.utf8.count
            if used + n > maxNameBytes { break }
            out.unicodeScalars.append(scalar)
            used += n
        }
        return out
    }

    static func computeCommitment(nonceR: Data, pkR: Data, pkI: Data) -> Data {
        CryptoUtil.hmac(SymmetricKey(data: nonceR), Data("glide-pair-commit-v1".utf8) + pkR + pkI)
    }

    static func computeTranscript(
        sidI: Data, pkI: Data, nameI: String, identityKeyI: Data,
        sidR: Data, pkR: Data, nameR: String, identityKeyR: Data,
        commitR: Data, nonceI: Data, nonceR: Data
    ) -> Data {
        var w = Writer()
        w.str("glide-pair-transcript-v1")
        w.blob(sidI); w.blob(pkI); w.str(clampName(nameI)); w.blob(identityKeyI)
        w.blob(sidR); w.blob(pkR); w.str(clampName(nameR)); w.blob(identityKeyR)
        w.blob(commitR); w.blob(nonceI); w.blob(nonceR)
        return Data(SHA256.hash(data: w.data))
    }

    static func computeSASValue(transcript: Data, modulo: UInt32 = sasModulo) -> UInt32 {
        let h = SHA256.hash(data: Data("glide-sas-v1".utf8) + transcript)
        let raw = h.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return raw % modulo
    }

    static func formatSAS(_ value: UInt32) -> String {
        let s = String(format: "%06u", value % sasModulo)
        return "\(s.prefix(3)) \(s.suffix(3))"
    }

    static func derivePairingCode(masterKey: SymmetricKey, transcript: Data) -> String {
        let alphabet = PairingCode.alphabet
        let group = PairingCode.groupLength
        let targetChars = codeGroups * group
        var chars: [Character] = []
        chars.reserveCapacity(targetChars)
        var block: UInt8 = 0
        while chars.count < targetChars {
            let info = Data("glide-pairing-code-v1".utf8) + [block]
            let derived = CryptoUtil.hkdfBytes(masterKey, salt: transcript, info: info, length: codeBlockBytes)
            for byte in derived where Int(byte) < codeByteLimit {
                chars.append(alphabet[Int(byte) % alphabet.count])
                if chars.count == targetChars { break }
            }
            block &+= 1
        }
        return stride(from: 0, to: targetChars, by: group).map { String(chars[$0..<$0 + group]) }.joined(separator: "-")
    }

    static func deriveBeaconKey(masterKey: SymmetricKey, transcript: Data) -> Data {
        CryptoUtil.hkdfBytes(masterKey, salt: transcript, info: Data("glide-pair-beacon-v1".utf8),
                             length: BLEBeacon.keyLength)
    }

    /// Simultaneous-initiation tie-breaker: the session whose initiator has the lexicographically
    /// smaller `sid` wins; the other side yields.
    static func shouldYield(ourInitiatorSID: Data, theirInitiatorSID: Data) -> Bool {
        for (a, b) in zip(ourInitiatorSID, theirInitiatorSID) where a != b {
            return a > b
        }
        return ourInitiatorSID.count > theirInitiatorSID.count
    }

    fileprivate static func encodeConfirmPayload(deviceID: String, addresses: [String]) -> Data {
        var w = Writer()
        w.str(deviceID)
        let limited = Array(addresses.prefix(maxAddresses))
        w.u8(UInt8(limited.count))
        for addr in limited { w.str(addr) }
        return w.data
    }

    fileprivate static func decodeConfirmPayload(_ data: Data) throws -> (deviceID: String, addresses: [String]) {
        var r = Reader(data)
        let id = try r.str()
        guard !id.isEmpty, id.count <= maxDeviceIDLength else { throw WireError.badNumber }
        let count = Int(try r.u8())
        guard count <= maxAddresses else { throw WireError.badNumber }
        var addrs: [String] = []
        for _ in 0..<count {
            let s = try r.str()
            guard s.count <= maxAddressLength else { throw WireError.badNumber }
            if !s.isEmpty { addrs.append(s) }
        }
        return (id, addrs)
    }
}

private extension Writer {
    mutating func header(_ kind: BLEPairing.MessageKind) {
        u8(kind.rawValue)
        u8(BLEPairing.version)
    }
}

private extension Reader {
    mutating func exactBlob(_ length: Int) throws -> Data {
        let d = try blob(maxBytes: length)
        guard d.count == length else { throw WireError.badNumber }
        return d
    }
}

enum BLEFragmenter {
    static func fragment(_ message: Data, maxChunkBytes: Int) -> [Data] {
        let cap = max(2, maxChunkBytes)
        let payloadPerChunk = cap - 1
        guard !message.isEmpty else { return [Data([0])] }
        var chunks: [Data] = []
        var offset = 0
        var seq: UInt8 = 0
        while offset < message.count {
            let end = min(offset + payloadPerChunk, message.count)
            let more: UInt8 = end < message.count ? 0x80 : 0x00
            var chunk = Data(capacity: 1 + (end - offset))
            chunk.append(more | (seq & 0x7F))
            chunk.append(message.subdata(in: offset..<end))
            chunks.append(chunk)
            offset = end
            seq &+= 1
        }
        return chunks
    }
}

final class BLEReassembler {
    enum Error: Swift.Error, Equatable {
        case emptyChunk
        case badSequence
        case tooLarge
    }

    private let maxBytes: Int
    private var buffer = Data()
    private var expectedSeq: UInt8 = 0

    init(maxBytes: Int = BLEPairing.maxMessageBytes) {
        self.maxBytes = maxBytes
    }

    func reset() {
        buffer.removeAll(keepingCapacity: false)
        expectedSeq = 0
    }

    func push(_ chunk: Data) throws -> Data? {
        guard let header = chunk.first else { throw Error.emptyChunk }
        let more = (header & 0x80) != 0
        let seq = header & 0x7F
        guard seq == expectedSeq else {
            reset()
            throw Error.badSequence
        }
        let body = chunk.dropFirst()
        guard buffer.count + body.count <= maxBytes else {
            reset()
            throw Error.tooLarge
        }
        buffer.append(contentsOf: body)
        if more {
            expectedSeq = (expectedSeq + 1) & 0x7F
            return nil
        }
        let result = buffer
        reset()
        return result
    }
}

final class BLEPairingGate {
    private(set) var isOpen = false
    private(set) var openedAt: TimeInterval = 0
    private(set) var failureCount = 0
    private(set) var hasActiveSession = false

    func open(now: TimeInterval) {
        isOpen = true
        openedAt = now
        failureCount = 0
        hasActiveSession = false
    }

    func close() {
        isOpen = false
        hasActiveSession = false
    }

    func isExpired(now: TimeInterval) -> Bool {
        !isOpen || (now - openedAt) >= BLEPairing.windowTimeoutSeconds
    }

    func canAcceptSession(now: TimeInterval) -> Bool {
        guard !isExpired(now: now), !hasActiveSession, failureCount < BLEPairing.maxFailuresPerWindow else {
            if isExpired(now: now) { close() }
            return false
        }
        return true
    }

    func beginSession(now: TimeInterval) -> Bool {
        guard canAcceptSession(now: now) else { return false }
        hasActiveSession = true
        return true
    }

    func endSession(failed: Bool) {
        hasActiveSession = false
        if failed {
            failureCount += 1
            if failureCount >= BLEPairing.maxFailuresPerWindow {
                close()
            }
        }
    }
}

final class BLEPairingSession {
    enum State: Equatable {
        case idle
        case waitingPair1
        case waitingPair2
        case waitingPair3
        case waitingPair4
        case awaitingUserCompare(sas: String, peerName: String)
        case awaitingPeerConfirm(sas: String, peerName: String)
        case completed(BLEPairing.Result)
        case yielded(winningSID: Data)
        case failed(BLEPairing.AbortReason)
    }

    typealias Message = BLEPairing.WireMessage

    let role: BLEPairing.Role
    let localDeviceID: String
    let localName: String
    let localAddresses: [String]
    let startedAt: TimeInterval

    private(set) var state: State
    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private let localSID: Data
    private let localNonce: Data

    private var sidI = Data()
    private var sidR = Data()
    private var pkI = Data()
    private var pkR = Data()
    private var nameI = ""
    private var nameR = ""
    private var idKeyI = Data()
    private var idKeyR = Data()
    private var commitR = Data()
    private var nonceI = Data()
    private var nonceR = Data()

    private var transcript: Data?
    private var masterKey: SymmetricKey?
    private var confKey: SymmetricKey?
    private var encKey: SymmetricKey?
    private var localUserConfirmed = false
    private var peerConfirmPayload: (deviceID: String, addresses: [String])?

    var ourSessionID: Data { localSID }

    var isSettled: Bool {
        switch state {
        case .completed, .yielded: return true
        default: return false
        }
    }

    private var isTerminal: Bool {
        if case .failed = state { return true }
        return isSettled
    }

    private var peerName: String { role == .initiator ? nameR : nameI }

    init(
        role: BLEPairing.Role,
        localDeviceID: String,
        localName: String,
        localAddresses: [String],
        now: TimeInterval,
        privateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(),
        sid: Data? = nil,
        nonce: Data? = nil
    ) {
        self.role = role
        self.localDeviceID = localDeviceID
        self.localName = BLEPairing.clampName(localName)
        self.localAddresses = Array(localAddresses.prefix(BLEPairing.maxAddresses))
        self.startedAt = now
        self.privateKey = privateKey
        self.localSID = sid ?? BLEPairing.randomBytes(BLEPairing.sessionIDLength)
        self.localNonce = nonce ?? BLEPairing.randomBytes(BLEPairing.nonceLength)
        self.state = (role == .initiator) ? .idle : .waitingPair1
    }

    func checkTimeout(now: TimeInterval) -> Message? {
        guard !isTerminal, (now - startedAt) >= BLEPairing.sessionTimeoutSeconds else { return nil }
        return fail(.timeout)
    }

    func startInitiator() -> Message? {
        guard role == .initiator, state == .idle else { return nil }
        sidI = localSID
        pkI = privateKey.publicKey.rawRepresentation
        nameI = localName
        idKeyI = Data()
        state = .waitingPair2
        return .pair1(sidI: sidI, pkI: pkI, nameI: nameI, identityKeyI: idKeyI)
    }

    func receive(_ msg: Message, now: TimeInterval) -> Message? {
        if let timeoutAbort = checkTimeout(now: now) { return timeoutAbort }

        switch (role, state, msg) {
        case let (_, _, .abort(reason)):
            if !isTerminal { state = .failed(reason) }
            return nil
        case let (_, _, .yield(winningSID)):
            if !isTerminal { state = .yielded(winningSID: winningSID) }
            return nil
        case let (.responder, .waitingPair1, .pair1(sI, pI, nI, ikI)):
            return receivePair1(sidI: sI, pkI: pI, nameI: nI, identityKeyI: ikI)
        case let (.initiator, .waitingPair2, .pair2(sR, pR, cR, nR, ikR)):
            return receivePair2(sidR: sR, pkR: pR, commitR: cR, nameR: nR, identityKeyR: ikR)
        case let (.responder, .waitingPair3, .pair3(nI)):
            return receivePair3(nonceI: nI)
        case let (.initiator, .waitingPair4, .pair4(nR)):
            return receivePair4(nonceR: nR)
        case let (_, .awaitingUserCompare, .confirm(mac, sealed)),
             let (_, .awaitingPeerConfirm, .confirm(mac, sealed)):
            return receiveConfirm(mac: mac, sealed: sealed)
        default:
            return isTerminal ? nil : fail(.protocolError)
        }
    }

    func userConfirmed(now: TimeInterval) -> Message? {
        if let timeoutAbort = checkTimeout(now: now) { return timeoutAbort }
        guard case let .awaitingUserCompare(sas, peerName) = state else { return nil }
        localUserConfirmed = true
        guard let msg = buildConfirmMessage() else { return fail(.protocolError) }
        if peerConfirmPayload != nil {
            finish()
        } else {
            state = .awaitingPeerConfirm(sas: sas, peerName: peerName)
        }
        return msg
    }

    func userRejected(reason: BLEPairing.AbortReason = .codeMismatch) -> Message? {
        guard !isTerminal else { return nil }
        return fail(reason)
    }

    private func receivePair1(sidI sI: Data, pkI pI: Data, nameI nI: String, identityKeyI ikI: Data) -> Message {
        sidI = sI; pkI = pI; nameI = nI; idKeyI = ikI
        sidR = localSID
        pkR = privateKey.publicKey.rawRepresentation
        nameR = localName
        idKeyR = Data()
        nonceR = localNonce
        commitR = BLEPairing.computeCommitment(nonceR: nonceR, pkR: pkR, pkI: pkI)
        state = .waitingPair3
        return .pair2(sidR: sidR, pkR: pkR, commitR: commitR, nameR: nameR, identityKeyR: idKeyR)
    }

    private func receivePair2(sidR sR: Data, pkR pR: Data, commitR cR: Data, nameR nR: String,
                              identityKeyR ikR: Data) -> Message {
        sidR = sR; pkR = pR; commitR = cR; nameR = nR; idKeyR = ikR
        nonceI = localNonce
        state = .waitingPair4
        return .pair3(nonceI: nonceI)
    }

    private func receivePair3(nonceI nI: Data) -> Message {
        nonceI = nI
        guard beginUserCompare() else { return fail(.protocolError) }
        return .pair4(nonceR: nonceR)
    }

    private func receivePair4(nonceR nR: Data) -> Message? {
        nonceR = nR
        let expected = BLEPairing.computeCommitment(nonceR: nonceR, pkR: pkR, pkI: pkI)
        guard CryptoUtil.constantTimeEqual(expected, commitR) else { return fail(.commitmentFailed) }
        guard beginUserCompare() else { return fail(.protocolError) }
        return nil
    }

    private func receiveConfirm(mac: Data, sealed: Data) -> Message? {
        guard peerConfirmPayload == nil else { return fail(.protocolError) }
        guard let payload = verifyPeerConfirm(mac: mac, sealed: sealed) else { return fail(.invalidConfirm) }
        peerConfirmPayload = payload
        if localUserConfirmed { finish() }
        return nil
    }

    private func fail(_ reason: BLEPairing.AbortReason) -> Message {
        state = .failed(reason)
        return .abort(reason: reason)
    }

    private func beginUserCompare() -> Bool {
        guard deriveSharedState(), let t = transcript else { return false }
        let sas = BLEPairing.formatSAS(BLEPairing.computeSASValue(transcript: t))
        state = .awaitingUserCompare(sas: sas, peerName: peerName)
        return true
    }

    private func deriveSharedState() -> Bool {
        let peerPKBytes = (role == .initiator) ? pkR : pkI
        guard let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPKBytes),
              let dh = try? privateKey.sharedSecretFromKeyAgreement(with: peerPub) else {
            return false
        }
        let t = BLEPairing.computeTranscript(
            sidI: sidI, pkI: pkI, nameI: nameI, identityKeyI: idKeyI,
            sidR: sidR, pkR: pkR, nameR: nameR, identityKeyR: idKeyR,
            commitR: commitR, nonceI: nonceI, nonceR: nonceR
        )
        let k = dh.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: t,
            sharedInfo: Data("glide-ble-pair-v1".utf8),
            outputByteCount: BLEPairing.keyLength
        )
        transcript = t
        masterKey = k
        confKey = CryptoUtil.hkdf(k, salt: t, info: Data("glide-pair-conf-v1".utf8), length: BLEPairing.keyLength)
        encKey = CryptoUtil.hkdf(k, salt: t, info: Data("glide-pair-enc-v1".utf8), length: BLEPairing.keyLength)
        return true
    }

    private func confirmAAD(_ sender: BLEPairing.Role, transcript t: Data) -> Data {
        Data([sender.rawValue]) + t
    }

    private func buildConfirmMessage() -> Message? {
        guard let t = transcript, let kc = confKey, let ke = encKey else { return nil }
        let aad = confirmAAD(role, transcript: t)
        let plain = BLEPairing.encodeConfirmPayload(deviceID: localDeviceID, addresses: localAddresses)
        guard let box = try? ChaChaPoly.seal(plain, using: ke, authenticating: aad) else { return nil }
        return .confirm(mac: CryptoUtil.hmac(kc, aad), sealedPayload: box.combined)
    }

    private func verifyPeerConfirm(mac: Data, sealed: Data) -> (deviceID: String, addresses: [String])? {
        guard let t = transcript, let kc = confKey, let ke = encKey else { return nil }
        let aad = confirmAAD(role.opposite, transcript: t)
        guard CryptoUtil.constantTimeEqual(mac, CryptoUtil.hmac(kc, aad)),
              let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: ke, authenticating: aad) else {
            return nil
        }
        return try? BLEPairing.decodeConfirmPayload(plain)
    }

    private func finish() {
        guard let t = transcript, let k = masterKey, let peer = peerConfirmPayload else {
            state = .failed(.protocolError)
            return
        }
        state = .completed(BLEPairing.Result(
            pairingCode: BLEPairing.derivePairingCode(masterKey: k, transcript: t),
            initialBeaconKey: BLEPairing.deriveBeaconKey(masterKey: k, transcript: t),
            peerDeviceID: peer.deviceID,
            peerName: peerName,
            peerAddresses: peer.addresses
        ))
    }
}
