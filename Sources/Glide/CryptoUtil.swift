import CryptoKit
import Foundation

enum CryptoUtil {
    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes)
    }

    static func hkdf(_ key: SymmetricKey, salt: Data, info: Data, length: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: info, outputByteCount: length)
    }

    static func hkdfBytes(_ key: SymmetricKey, salt: Data, info: Data, length: Int) -> Data {
        hkdf(key, salt: salt, info: info, length: length).withUnsafeBytes { Data($0) }
    }

    static func hmac(_ key: SymmetricKey, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    static func xor<A: Sequence, B: Sequence>(_ a: A, _ b: B) -> Data where A.Element == UInt8, B.Element == UInt8 {
        Data(zip(a, b).map { $0 ^ $1 })
    }

    static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }
}
