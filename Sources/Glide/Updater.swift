import AppKit
import CryptoKit
import Security

/// Main thread only.
final class Updater {
    static let repo = "eldingraho/glide"
    static let publicKey = "S2NpK011aACdRaYphL/sGev51mh3yls/Hg6VyBedR2Y="
    static let bundleID = "com.personal.glide"
    /// SHA-1 of the "Glide Release" code-signing certificate (`security find-identity -p codesigning`).
    /// Rotating that certificate needs a release that adds the new hash here first.
    static let releaseCertSHA1 = "effe9e60da6dc28d3516c18d800b596cd0813a7e"

    static let maxMetadataBytes: Int64 = 1 * 1024 * 1024
    static let maxZipBytes: Int64 = 50 * 1024 * 1024
    static let maxSigBytes: Int64 = 1024

    static let codeValidationFlags = SecCSFlags(rawValue:
        kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode
    )

    static let tickInterval: TimeInterval = 60
    static let firstCheckDelay: TimeInterval = 15
    static let checkInterval: TimeInterval = 6 * 3600
    static let mismatchCheckInterval: TimeInterval = 600

    typealias Ready = (version: String, app: URL, tempDir: URL)

    static var currentVersion: String { shortVersion(of: .main) ?? "0" }

    private static func shortVersion(of bundle: Bundle) -> String? {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    var isBusy: () -> Bool = { false }

    private(set) var status: String?
    private(set) var ready: Ready?
    private var checking = false
    private var lastCheck = Date.distantPast
    private var timer: Timer?

    deinit {
        if let tempDir = ready?.tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// Only a real app bundle can replace itself (not `swift run` or the test binary).
    var canUpdate: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func start() {
        guard canUpdate else { return }
        let t = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheckDelay) { [weak self] in
            self?.check(userInitiated: false)
        }
    }

    func versionMismatch() {
        if Date().timeIntervalSince(lastCheck) > Self.mismatchCheckInterval { check(userInitiated: false) }
    }

    private func tick() {
        if Date().timeIntervalSince(lastCheck) > Self.checkInterval { check(userInitiated: false) }
        if ready != nil, Settings.shared.autoUpdate { installIfIdle() }
    }

    func check(userInitiated: Bool) {
        guard canUpdate, !checking else { return }
        if let r = ready {
            if userInitiated { install(r) }
            return
        }
        checking = true
        lastCheck = Date()
        if userInitiated { setStatus("Checking for updates…") }
        Task { @MainActor in
            do {
                let found = try await Updater.fetch()
                checking = false
                guard let found else {
                    setStatus(userInitiated ? "Glide is up to date" : nil)
                    return
                }
                if let oldTempDir = ready?.tempDir {
                    try? FileManager.default.removeItem(at: oldTempDir)
                }
                ready = found
                setStatus("Update \(found.version) downloaded")
                if userInitiated || Settings.shared.autoUpdate { installIfIdle(force: userInitiated) }
            } catch {
                checking = false
                setStatus(userInitiated ? "Update check failed: \(error.localizedDescription)" : nil)
            }
        }
    }

    private func installIfIdle(force: Bool = false) {
        guard let r = ready else { return }
        if isBusy() && !force {
            setStatus("Update \(r.version) will install when you're back on this Mac")
            return
        }
        install(r)
    }

    /// `nil` or negative (`NSURLResponseUnknownLength`, i.e. `-1`) means the length wasn't provided
    /// and is allowed here (the actual streamed byte count is still enforced).
    static func isContentLengthAllowed(_ contentLength: Int64?, maxBytes: Int64) -> Bool {
        guard maxBytes >= 0 else { return false }
        guard let length = contentLength, length >= 0 else { return true }
        return length <= maxBytes
    }

    /// Absent/empty header is allowed (actual streamed byte count is still enforced);
    /// non-numeric, negative, overflowing, or oversized values are rejected.
    static func isContentLengthHeaderAllowed(_ headerValue: String?, maxBytes: Int64) -> Bool {
        guard maxBytes >= 0 else { return false }
        guard let raw = headerValue?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return true
        }
        guard let parsed = Int64(raw), parsed >= 0 else { return false }
        return parsed <= maxBytes
    }

    static func isByteCountAllowed(_ byteCount: Int64, maxBytes: Int64) -> Bool {
        guard maxBytes >= 0, byteCount >= 0 else { return false }
        return byteCount <= maxBytes
    }

    static func certificateSHA1Hex(_ certDER: Data) -> String {
        Insecure.SHA1.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSafeRequirementLiteral(_ value: String) -> Bool {
        !value.isEmpty
            && !value.contains("\"")
            && !value.contains("\\")
            && !value.contains("\n")
            && !value.contains("\r")
    }

    private static func normalizedSHA1(_ sha1: String) -> String? {
        let n = sha1.lowercased()
        guard n.count == 40, n.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else { return nil }
        return n
    }

    /// Pure function: builds the macOS code-signing requirement string for an unpacked update.
    /// The update must carry identifier `bundleID` and be signed by either the pinned
    /// "Glide Release" certificate or the same certificate as the running app. Pinning by hash
    /// (not by common name, which anyone can put in a self-signed cert) keeps the Accessibility
    /// grant valid, and still lets a build signed with "Glide Dev" (or ad-hoc) update to a release.
    /// - Parameter selfLeafCertSHA1: SHA-1 of the running app's leaf certificate, `nil` if ad-hoc.
    /// - Parameter releaseCertSHA1: pinned release certificate; pass `nil` only in tests.
    /// Returns `nil` (fail closed) for any malformed input.
    static func codeSigningRequirement(
        selfLeafCertSHA1: String?,
        bundleID: String = bundleID,
        releaseCertSHA1: String? = releaseCertSHA1
    ) -> String? {
        guard isSafeRequirementLiteral(bundleID) else { return nil }
        var hashes: [String] = []
        for h in [releaseCertSHA1, selfLeafCertSHA1].compactMap({ $0 }) {
            guard let n = normalizedSHA1(h) else { return nil }
            if !hashes.contains(n) { hashes.append(n) }
        }
        let id = "identifier \"\(bundleID)\""
        if hashes.isEmpty { return id }
        let certs = hashes.map { "certificate leaf = H\"\($0)\"" }.joined(separator: " or ")
        return "\(id) and (\(certs))"
    }

    private static func reject(_ detail: String, _ error: UpdateError = .badCodeSignature) -> UpdateError {
        NSLog("Glide: update rejected — %@", detail)
        return error
    }

    static func selfLeafCertificateSHA1() throws -> String? {
        var selfCode: SecCode?
        let selfStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard selfStatus == errSecSuccess, let code = selfCode else {
            throw reject("SecCodeCopySelf failed (status \(selfStatus))")
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        if staticStatus == errSecCSUnsigned {
            return nil
        }
        guard staticStatus == errSecSuccess, let sCode = staticCode else {
            throw reject("SecCodeCopyStaticCode failed (status \(staticStatus))")
        }

        var infoRef: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            sCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        )
        if infoStatus == errSecCSUnsigned {
            return nil
        }
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
            throw reject("SecCodeCopySigningInformation failed (status \(infoStatus))")
        }

        guard let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else {
            // Ad-hoc signed (no certificate chain)
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        return certificateSHA1Hex(der)
    }

    static func validateCodeSignature(at appURL: URL, requirement requirementString: String) throws {
        var req: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(requirementString as CFString, SecCSFlags(), &req)
        guard reqStatus == errSecSuccess, let requirement = req else {
            throw reject("invalid code-signing requirement '\(requirementString)' (status \(reqStatus))")
        }

        var staticCodeRef: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &staticCodeRef)
        guard createStatus == errSecSuccess, let staticCode = staticCodeRef else {
            throw reject("SecStaticCodeCreateWithPath failed for \(appURL.path) (status \(createStatus))")
        }

        var cfError: Unmanaged<CFError>?
        let checkStatus = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            codeValidationFlags,
            requirement,
            &cfError
        )
        if checkStatus != errSecSuccess {
            let detail = cfError?.takeRetainedValue().localizedDescription ?? "OSStatus \(checkStatus)"
            throw reject("code signature validation failed for \(appURL.path) "
                         + "(status \(checkStatus), requirement: \(requirementString)): \(detail)")
        }
        cfError?.release()
    }

    static func validateCodeSignature(at appURL: URL) throws {
        let leafSHA1 = try selfLeafCertificateSHA1()
        guard let reqString = codeSigningRequirement(selfLeafCertSHA1: leafSHA1) else {
            throw reject("failed to build code-signing requirement")
        }
        try validateCodeSignature(at: appURL, requirement: reqString)
    }

    static func download(
        _ request: URLRequest,
        maxBytes: Int64,
        to fileURL: URL? = nil,
        configuration: URLSessionConfiguration = .ephemeral
    ) async throws -> Data {
        guard maxBytes >= 0 else { throw UpdateError.tooLarge }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let delegate = BoundedDownloadDelegate(maxBytes: maxBytes, fileURL: fileURL, queue: queue)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private struct Release: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        let tag_name: String
        let assets: [Asset]
    }

    enum UpdateError: LocalizedError, Equatable {
        case badResponse, missingAsset, tooLarge, badSignature, badCodeSignature, badBundle, notWritable
        var errorDescription: String? {
            switch self {
            case .badResponse: return "GitHub didn't answer as expected"
            case .missingAsset: return "the release has no Glide.zip"
            case .tooLarge: return "the update download is larger than allowed"
            case .badSignature: return "the download's signature is invalid, so it was not installed"
            case .badCodeSignature: return "the update's code signature is invalid, so it was not installed"
            case .badBundle: return "the download isn't a newer Glide"
            case .notWritable: return "Glide can't replace itself here; move it to /Applications"
            }
        }
    }

    private static func request(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        return req
    }

    private struct NewRelease {
        let zip: URL
        let sig: URL
    }

    private static func fetch() async throws -> Ready? {
        guard let release = try await fetchRelease() else { return nil }

        // Unpack next to the running app, so the final swap is a rename on the same volume.
        let fm = FileManager.default
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                             appropriateFor: Bundle.main.bundleURL, create: true)
        var keepDir = false
        defer {
            if !keepDir { try? fm.removeItem(at: dir) }
        }

        let zipFile = try await downloadVerified(release, into: dir)
        let ready = try unpackAndValidate(zipFile, in: dir)
        keepDir = true
        return ready
    }

    private static func fetchRelease() async throws -> NewRelease? {
        var req = request(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Glide-Updater", forHTTPHeaderField: "User-Agent")
        let body = try await download(req, maxBytes: maxMetadataBytes)
        let rel = try JSONDecoder().decode(Release.self, from: body)
        let version = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
        guard isNewer(version, than: currentVersion) else { return nil }

        guard let zipURL = rel.assets.first(where: { $0.name == "Glide.zip" })?.browser_download_url,
              let sigURL = rel.assets.first(where: { $0.name == "Glide.zip.sig" })?.browser_download_url else {
            throw UpdateError.missingAsset
        }
        return NewRelease(zip: zipURL, sig: sigURL)
    }

    private static func downloadVerified(_ release: NewRelease, into dir: URL) async throws -> URL {
        let sigText = try await download(request(release.sig), maxBytes: maxSigBytes)
        guard let sig = Data(base64Encoded: String(decoding: sigText, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)),
              let rawPubKey = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawPubKey) else {
            throw UpdateError.badSignature
        }

        let zipFile = dir.appendingPathComponent("Glide.zip")
        _ = try await download(request(release.zip), maxBytes: maxZipBytes, to: zipFile)

        // Defense in depth: re-check the size of what actually landed on disk.
        let zipData = try Data(contentsOf: zipFile, options: .mappedIfSafe)
        guard isByteCountAllowed(Int64(zipData.count), maxBytes: maxZipBytes) else {
            throw UpdateError.tooLarge
        }
        guard key.isValidSignature(sig, for: zipData) else {
            throw reject("Ed25519 signature verification failed", .badSignature)
        }
        return zipFile
    }

    private static func unpackAndValidate(_ zipFile: URL, in dir: URL) throws -> Ready {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipFile.path, dir.path]
        try ditto.run()
        ditto.waitUntilExit()
        try? FileManager.default.removeItem(at: zipFile)

        let app = dir.appendingPathComponent("Glide.app")
        guard ditto.terminationStatus == 0, let b = Bundle(url: app), b.bundleIdentifier == bundleID,
              let v = shortVersion(of: b), isNewer(v, than: currentVersion) else {
            throw UpdateError.badBundle
        }

        try validateCodeSignature(at: app)
        return (v, app, dir)
    }

    /// SemVer 2.0.0 version comparison (including prerelease tags like `1.0.5-beta.1`).
    /// Stable releases sort above prereleases of the same core version (`1.0.5` > `1.0.5-beta.1`),
    /// and a higher core prerelease sorts above an older stable (`1.0.5-beta.1` > `1.0.4`), so
    /// running a prerelease build never auto-downgrades to the previous stable `/releases/latest`.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parse(_ raw: String) -> (core: [Int], prerelease: [Substring]?) {
            // Strip optional build metadata (+...) which does not affect precedence.
            let noBuild = raw.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first ?? Substring(raw)
            let parts = noBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let core = parts[0].split(separator: ".").map { Int($0) ?? 0 }
            let pre: [Substring]? = parts.count > 1 && !parts[1].isEmpty
                ? parts[1].split(separator: ".", omittingEmptySubsequences: false)
                : nil
            return (core, pre)
        }
        let x = parse(a), y = parse(b)
        for i in 0..<max(x.core.count, y.core.count) {
            let p = i < x.core.count ? x.core[i] : 0
            let q = i < y.core.count ? y.core[i] : 0
            if p != q { return p > q }
        }
        switch (x.prerelease, y.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return true   // stable > prerelease
        case (.some, nil): return false  // prerelease < stable
        case let (.some(xp), .some(yp)):
            for i in 0..<min(xp.count, yp.count) {
                let pi = xp[i], qi = yp[i]
                if pi == qi { continue }
                switch (Int(pi), Int(qi)) {
                case let (pn?, qn?): return pn > qn
                case (.some, nil): return false // numeric < non-numeric (SemVer §11.4.3)
                case (nil, .some): return true
                case (nil, nil): return pi > qi
                }
            }
            return xp.count > yp.count
        }
    }

    private func install(_ update: Ready) {
        let current = Bundle.main.bundleURL
        ready = nil
        do {
            // Runs on every failure path AND on success before NSApp.terminate exits the process.
            defer { try? FileManager.default.removeItem(at: update.tempDir) }
            guard FileManager.default.isWritableFile(atPath: current.deletingLastPathComponent().path) else {
                throw UpdateError.notWritable
            }
            try Updater.validateCodeSignature(at: update.app)
            _ = try FileManager.default.replaceItemAt(current, withItemAt: update.app)
        } catch {
            setStatus("Update failed: \(error.localizedDescription)")
            return
        }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"",
                              "sh", String(ProcessInfo.processInfo.processIdentifier), current.path]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    private func setStatus(_ s: String?) {
        status = s
    }
}
