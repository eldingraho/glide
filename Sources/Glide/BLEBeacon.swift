import CryptoKit
import Foundation

/// Pure CryptoKit implementation — no CoreBluetooth dependency so tests never trigger TCC.
enum BLEBeacon {
    static let version: UInt8 = 1
    static let epochSeconds: TimeInterval = 600
    static let keyLength = 32
    static let uuidLength = 16

    private static let nonceLength = 4
    private static let payloadLength = 6
    private static let tagLength = 6
    private static let nonceRange = 0..<nonceLength
    private static let cipherRange = nonceLength..<(nonceLength + payloadLength)
    private static let tagRange = (nonceLength + payloadLength)..<uuidLength
    private static let ipv4Length = 4
    private static let flagsIndex = 4
    private static let versionIndex = 5

    struct Flags: OptionSet, Equatable {
        let rawValue: UInt8
        static let hasIPv4 = Flags(rawValue: 1 << 0)
        static let wantP2P = Flags(rawValue: 1 << 1)
        static let lanUnreachable = Flags(rawValue: 1 << 2)
    }

    struct Payload: Equatable {
        let ipv4: [UInt8]
        let flags: Flags
        let version: UInt8

        init(ipv4: [UInt8]?, flags: Flags, version: UInt8 = BLEBeacon.version) {
            if let ip = ipv4, ip.count == BLEBeacon.ipv4Length {
                self.ipv4 = ip
                self.flags = flags.union(.hasIPv4)
            } else {
                self.ipv4 = [0, 0, 0, 0]
                self.flags = flags.subtracting(.hasIPv4)
            }
            self.version = version
        }

        var ipv4String: String? {
            guard flags.contains(.hasIPv4) else { return nil }
            return LocalEndpoints.ipv4String(ipv4)
        }
    }

    static func epoch(for unixTime: TimeInterval) -> UInt64 {
        guard unixTime.isFinite, unixTime > 0 else { return 0 }
        return UInt64(floor(unixTime / epochSeconds))
    }

    /// Derives separate 32-byte encryption and MAC keys scoped to `senderDeviceID`,
    /// so a Mac never accepts its own beacon.
    static func directionKeys(sessionKey: Data, senderDeviceID: String) -> (enc: SymmetricKey, mac: SymmetricKey) {
        var info = Data("glide-beacon-v1".utf8)
        info.append(Data(senderDeviceID.utf8))
        let raw = CryptoUtil.hkdfBytes(SymmetricKey(data: sessionKey), salt: Data(), info: info, length: 2 * keyLength)
        return (SymmetricKey(data: raw.prefix(keyLength)), SymmetricKey(data: raw.suffix(keyLength)))
    }

    /// Seals a payload into a 16-byte UUID payload. Pass an explicit 4-byte `nonce` only for
    /// deterministic known-answer tests; production callers leave `nonce == nil`.
    static func seal(
        payload: Payload,
        sessionKey: Data,
        senderDeviceID: String,
        unixTime: TimeInterval,
        nonce: Data? = nil
    ) -> Data {
        precondition(sessionKey.count == keyLength, "BLEBeacon requires a 32-byte session key")
        if let nonce { precondition(nonce.count == nonceLength, "BLEBeacon nonce must be 4 bytes") }
        let n = nonce ?? CryptoUtil.randomBytes(nonceLength)
        let e = epoch(for: unixTime)
        let (kEnc, kMac) = directionKeys(sessionKey: sessionKey, senderDeviceID: senderDeviceID)

        var plain = Data(capacity: payloadLength)
        plain.append(contentsOf: payload.ipv4.count == ipv4Length ? payload.ipv4 : [0, 0, 0, 0])
        plain.append(payload.flags.rawValue)
        plain.append(payload.version)

        let cipher = CryptoUtil.xor(plain, keystream(encKey: kEnc, epoch: e, nonce: n))
        let tag = computeTag(macKey: kMac, epoch: e, nonce: n, cipher: cipher)
        return n + cipher + tag
    }

    static func open(
        beacon: Data,
        keys: [Data],
        expectedSenderID: String,
        unixTime: TimeInterval
    ) -> Payload? {
        guard beacon.count == uuidLength, !expectedSenderID.isEmpty else { return nil }
        let n = beacon.subdata(in: nonceRange)
        let cipher = beacon.subdata(in: cipherRange)
        let receivedTag = beacon.subdata(in: tagRange)

        let center = epoch(for: unixTime)
        var candidateEpochs: [UInt64] = [center]
        if center > 0 { candidateEpochs.append(center - 1) }
        candidateEpochs.append(center + 1)

        for key in keys where key.count == keyLength {
            let (kEnc, kMac) = directionKeys(sessionKey: key, senderDeviceID: expectedSenderID)
            for e in candidateEpochs {
                let expectedTag = computeTag(macKey: kMac, epoch: e, nonce: n, cipher: cipher)
                guard CryptoUtil.constantTimeEqual(receivedTag, expectedTag) else { continue }
                let plain = [UInt8](CryptoUtil.xor(cipher, keystream(encKey: kEnc, epoch: e, nonce: n)))
                let ver = plain[versionIndex]
                guard ver == BLEBeacon.version else { continue }
                let flags = Flags(rawValue: plain[flagsIndex])
                let ip: [UInt8]? = flags.contains(.hasIPv4) ? Array(plain[0..<ipv4Length]) : nil
                return Payload(ipv4: ip, flags: flags, version: ver)
            }
        }
        return nil
    }

    static func uuidString(from bytes: Data) -> String? {
        guard bytes.count == uuidLength else { return nil }
        let hex = bytes.map { String(format: "%02X", $0) }
        return "\(hex[0..<4].joined())-\(hex[4..<6].joined())-\(hex[6..<8].joined())-\(hex[8..<10].joined())-\(hex[10..<16].joined())"
    }

    static func bytes(fromUUIDString s: String) -> Data? {
        let clean = s.replacingOccurrences(of: "-", with: "")
        guard clean.count == 2 * uuidLength else { return nil }
        var out = Data(capacity: uuidLength)
        var idx = clean.startIndex
        for _ in 0..<uuidLength {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    /// Returns true only for high-entropy generated codes (4x4 = ~79 bits or BLE-paired 6x4 = ~119 bits
    /// over Glide's 31-character alphabet). Never returns true for user-typed short codes.
    static func isHighEntropyCode(_ code: String) -> Bool {
        let groups = code.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.count == 4 || groups.count == 6 else { return false }
        return groups.allSatisfy { g in
            g.count == PairingCode.groupLength && g.allSatisfy { PairingCode.alphabetSet.contains($0) }
        }
    }

    /// Optional bootstrap beacon key derived from a high-entropy code when no TLS-exporter session
    /// key exists yet. Returns nil for user-typed codes to prevent offline BLE dictionary attacks.
    static func bootstrapKey(fromPairingCode code: String) -> Data? {
        guard isHighEntropyCode(code) else { return nil }
        return Link.deriveKey(code, label: "glide-ble-bootstrap-v1")
    }

    private static func epochMessage(_ label: String, epoch: UInt64, nonce: Data, _ extra: Data = Data()) -> Data {
        Data(label.utf8) + CryptoUtil.bigEndian(epoch) + nonce + extra
    }

    private static func keystream(encKey: SymmetricKey, epoch: UInt64, nonce: Data) -> Data {
        CryptoUtil.hmac(encKey, epochMessage("ks", epoch: epoch, nonce: nonce)).prefix(payloadLength)
    }

    private static func computeTag(macKey: SymmetricKey, epoch: UInt64, nonce: Data, cipher: Data) -> Data {
        CryptoUtil.hmac(macKey, epochMessage("tag", epoch: epoch, nonce: nonce, cipher)).prefix(tagLength)
    }
}


/// Manages `{current, previous}` 32-byte BLE beacon keys in the macOS Keychain via `PairingStoring`.
/// Rotating on every forward-secret TLS session limits replay/recording exposure while keeping
/// `previous` as a bridge if one Mac fails to persist the new key.
final class BLEBeaconKeyStore {
    static let defaultService = "com.personal.glide.ble"
    static let defaultAccount = "beaconKeys"

    struct Keys: Equatable {
        var current: Data?
        var previous: Data?

        var all: [Data] {
            [current, previous].compactMap { $0 }
        }
    }

    private struct StoredBlob: Codable {
        let current: String?
        let previous: String?
    }

    private let store: PairingStoring
    private let lock = NSLock()
    private var loaded = false
    private var keys = Keys()
    private var _lastWriteFailed = false

    var lastWriteFailed: Bool { lock.withLock { _lastWriteFailed } }

    init(store: PairingStoring = PairingStore(service: BLEBeaconKeyStore.defaultService,
                                              account: BLEBeaconKeyStore.defaultAccount)) {
        self.store = store
    }

    func load() -> Keys {
        lock.withLock {
            loadIfNeededLocked()
            return keys
        }
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        keys = readFromStore()
        loaded = true
    }

    /// If the Keychain write fails, keeps the rotated keys in memory for this run and records the failure.
    @discardableResult
    func rotate(to newKey: Data) -> Bool {
        guard newKey.count == BLEBeacon.keyLength else { return false }
        return lock.withLock {
            loadIfNeededLocked()
            if keys.current == newKey { return true }
            let next = Keys(current: newKey, previous: keys.current)
            keys = next
            return persistLocked(next)
        }
    }

    @discardableResult
    func seed(_ key: Data) -> Bool {
        guard key.count == BLEBeacon.keyLength else { return false }
        return lock.withLock {
            loaded = true
            let next = Keys(current: key, previous: nil)
            keys = next
            return persistLocked(next)
        }
    }

    func clear() {
        lock.withLock {
            loaded = true
            keys = Keys()
            _lastWriteFailed = false
            do {
                try store.delete()
            } catch {
                NSLog("Glide: BLE beacon key delete failed (%@)", "\(error)")
            }
        }
    }

    private func readFromStore() -> Keys {
        do {
            guard let raw = try store.read(), let data = raw.data(using: .utf8) else { return Keys() }
            let blob = try JSONDecoder().decode(StoredBlob.self, from: data)
            func key(_ s: String?) -> Data? {
                s.flatMap { Data(base64Encoded: $0) }.flatMap { $0.count == BLEBeacon.keyLength ? $0 : nil }
            }
            return Keys(current: key(blob.current), previous: key(blob.previous))
        } catch {
            NSLog("Glide: BLE beacon key read failed (%@)", "\(error)")
            return Keys()
        }
    }

    private func persistLocked(_ k: Keys) -> Bool {
        let blob = StoredBlob(
            current: k.current?.base64EncodedString(),
            previous: k.previous?.base64EncodedString()
        )
        do {
            let encoded = try JSONEncoder().encode(blob)
            guard let str = String(data: encoded, encoding: .utf8) else { return false }
            try store.write(str)
            _lastWriteFailed = false
            return true
        } catch {
            NSLog("Glide: BLE beacon key write failed (%@); keeping in memory only", "\(error)")
            _lastWriteFailed = true
            return false
        }
    }
}
