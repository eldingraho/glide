import Foundation
import Security

extension SecTest {
    static func keychain() {
        print("— Keychain pairing store")
        let runID = UUID().uuidString
        let store = PairingStore(service: "com.personal.glide.pairing.test.\(runID)")
        defer { try? store.delete() }

        do {
            check(try store.read() == nil, "empty keychain returns nil")

            try store.write("abcd-1234-efgh-5678")
            check(try store.read() == "abcd-1234-efgh-5678", "write and read round-trip")

            try store.write("wxyz-9876-mnop-4321")
            check(try store.read() == "wxyz-9876-mnop-4321", "update overwrites existing keychain item")

            try store.write("p@ss-wörd-🔑-1234")
            check(try store.read() == "p@ss-wörd-🔑-1234", "UTF-8 pairing code round-trips")

            try store.delete()
            check(try store.read() == nil, "delete removes keychain item")

            try store.delete()
            check(true, "deleting missing keychain item succeeds")
        } catch {
            check(false, "keychain round-trip threw unexpected error: \(error)")
        }

        print("— UserDefaults to Keychain migration")
        let suiteName = "com.personal.glide.sectest.\(runID)"
        let migrateStore = PairingStore(service: "com.personal.glide.pairing.test.migrate.\(runID)")
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "create throwaway UserDefaults suite")
            return
        }
        defer {
            try? migrateStore.delete()
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set("legacy-pair-code-42", forKey: "pairingCode")
        let settings = Settings(defaults: defaults, pairingStore: migrateStore)
        check(defaults.string(forKey: "pairingCode") == "legacy-pair-code-42",
              "UserDefaults entry remains before first read")

        let migrated = settings.pairingCode
        check(migrated == "legacy-pair-code-42", "first read returns legacy pairing code")
        check(defaults.string(forKey: "pairingCode") == nil,
              "UserDefaults entry removed after verified keychain migration")
        check((try? migrateStore.read()) == "legacy-pair-code-42",
              "keychain holds migrated pairing code")

        let reloaded = Settings(defaults: defaults, pairingStore: migrateStore)
        check(reloaded.pairingCode == "legacy-pair-code-42",
              "subsequent launch reads pairing code from keychain")

        reloaded.pairingCode = "rotated-pair-code-99"
        check(reloaded.pairingCode == "rotated-pair-code-99"
              && (try? migrateStore.read()) == "rotated-pair-code-99"
              && defaults.string(forKey: "pairingCode") == nil,
              "updating pairing code writes to keychain without touching UserDefaults")

        defaults.set("stray-legacy-value", forKey: "pairingCode")
        reloaded.pairingCode = nil
        check(reloaded.pairingCode == nil
              && (try? migrateStore.read()) == nil
              && defaults.string(forKey: "pairingCode") == nil,
              "setting nil deletes pairing code from both keychain and UserDefaults")

        print("— Keychain failure fallbacks")
        let failReadSuiteName = "com.personal.glide.sectest.failread.\(runID)"
        if let failReadDefaults = UserDefaults(suiteName: failReadSuiteName) {
            defer { failReadDefaults.removePersistentDomain(forName: failReadSuiteName) }
            failReadDefaults.set("keep-me-on-read-fail", forKey: "pairingCode")
            let s = Settings(defaults: failReadDefaults, pairingStore: MockStore(readResult: .failure(PairingStore.Error.status(errSecInteractionNotAllowed))))
            check(s.pairingCode == "keep-me-on-read-fail"
                  && failReadDefaults.string(forKey: "pairingCode") == "keep-me-on-read-fail",
                  "keychain read failure falls back to UserDefaults without deleting it")
        } else {
            check(false, "create throwaway UserDefaults suite for read failure test")
        }

        let failWriteSuiteName = "com.personal.glide.sectest.failwrite.\(runID)"
        if let failWriteDefaults = UserDefaults(suiteName: failWriteSuiteName) {
            defer { failWriteDefaults.removePersistentDomain(forName: failWriteSuiteName) }
            failWriteDefaults.set("keep-me-on-write-fail", forKey: "pairingCode")
            let s = Settings(defaults: failWriteDefaults, pairingStore: MockStore(readResult: .success(nil), writeError: PairingStore.Error.status(errSecAuthFailed)))
            check(s.pairingCode == "keep-me-on-write-fail"
                  && failWriteDefaults.string(forKey: "pairingCode") == "keep-me-on-write-fail",
                  "keychain write failure during migration keeps UserDefaults entry")
        } else {
            check(false, "create throwaway UserDefaults suite for write failure test")
        }

        let newCodeSuiteName = "com.personal.glide.sectest.newcode.\(runID)"
        if let newCodeDefaults = UserDefaults(suiteName: newCodeSuiteName) {
            defer { newCodeDefaults.removePersistentDomain(forName: newCodeSuiteName) }
            let s = Settings(defaults: newCodeDefaults, pairingStore: MockStore(readResult: .success(nil), writeError: PairingStore.Error.status(errSecAuthFailed)))
            s.pairingCode = "brand-new-code-1234"
            check(s.pairingCode == "brand-new-code-1234"
                  && newCodeDefaults.string(forKey: "pairingCode") == nil
                  && s.pairingStoreFailed,
                  "keychain write failure for a new code keeps it in memory only, never in UserDefaults")
        } else {
            check(false, "create throwaway UserDefaults suite for new-code write failure test")
        }

        let readFailSuiteName = "com.personal.glide.sectest.readfail.\(runID)"
        if let readFailDefaults = UserDefaults(suiteName: readFailSuiteName) {
            defer { readFailDefaults.removePersistentDomain(forName: readFailSuiteName) }
            let s = Settings(defaults: readFailDefaults, pairingStore: MockStore(readResult: .failure(PairingStore.Error.status(errSecInteractionNotAllowed))))
            check(s.pairingCode == nil && s.pairingStoreFailed,
                  "keychain read failure is reported, so the app won't offer a fresh code (no silent re-pair)")
        } else {
            check(false, "create throwaway UserDefaults suite for read-failure flag test")
        }

        let mismatchSuiteName = "com.personal.glide.sectest.mismatch.\(runID)"
        if let mismatchDefaults = UserDefaults(suiteName: mismatchSuiteName) {
            defer { mismatchDefaults.removePersistentDomain(forName: mismatchSuiteName) }
            mismatchDefaults.set("keep-me-on-mismatch", forKey: "pairingCode")
            let s = Settings(defaults: mismatchDefaults, pairingStore: MockStore(readSequence: [.success(nil), .success("corrupted-value")]))
            check(s.pairingCode == "keep-me-on-mismatch"
                  && mismatchDefaults.string(forKey: "pairingCode") == "keep-me-on-mismatch",
                  "keychain migration read-back mismatch keeps UserDefaults entry")
        } else {
            check(false, "create throwaway UserDefaults suite for mismatch test")
        }

        try? store.delete()
        try? migrateStore.delete()
        check((try? store.read()) == nil && (try? migrateStore.read()) == nil,
              "test keychain items cleaned up")
    }

    private final class MockStore: PairingStoring {
        private var readQueue: [Result<String?, Swift.Error>]
        private let writeError: Swift.Error?

        init(readResult: Result<String?, Swift.Error>, writeError: Swift.Error? = nil) {
            self.readQueue = [readResult]
            self.writeError = writeError
        }

        init(readSequence: [Result<String?, Swift.Error>], writeError: Swift.Error? = nil) {
            self.readQueue = readSequence
            self.writeError = writeError
        }

        func read() throws -> String? {
            let next = readQueue.count > 1 ? readQueue.removeFirst() : readQueue[0]
            return try next.get()
        }

        func write(_ code: String) throws {
            if let writeError { throw writeError }
        }

        func delete() throws {}
    }
}
