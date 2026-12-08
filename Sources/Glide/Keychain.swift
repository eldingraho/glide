import Foundation
import Security

protocol PairingStoring {
    func read() throws -> String?
    func write(_ code: String) throws
    func delete() throws
}

/// Intentionally omits `kSecUseDataProtectionKeychain`: Glide is signed with a self-signed
/// certificate and has no `keychain-access-groups` entitlement, so the legacy Keychain ACL
/// binds to the stable code-signing identity and survives app updates.
struct PairingStore: PairingStoring {
    static let defaultService = "com.personal.glide.pairing"
    static let defaultAccount = "pairingCode"

    enum Error: Swift.Error, CustomStringConvertible {
        case status(OSStatus)
        case invalidData

        var description: String {
            switch self {
            case .status(let code):
                let message = SecCopyErrorMessageString(code, nil) as String? ?? "unknown"
                return "OSStatus \(code) (\(message))"
            case .invalidData:
                return "invalid UTF-8 data"
            }
        }
    }

    let service: String
    let account: String

    init(service: String = PairingStore.defaultService, account: String = PairingStore.defaultAccount) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Error.status(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw Error.invalidData
        }
        return value
    }

    func write(_ code: String) throws {
        let data = Data(code.utf8)
        var addQuery = baseQuery
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return }
        if addStatus == errSecDuplicateItem {
            let updateAttributes: [String: Any] = [
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData as String: data,
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
            guard updateStatus == errSecSuccess else { throw Error.status(updateStatus) }
            return
        }
        throw Error.status(addStatus)
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return }
        throw Error.status(status)
    }
}
