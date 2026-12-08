import Foundation
import Security

extension SecTest {
    static func updater() {
        print("— Updater size caps")
        check(Updater.isContentLengthAllowed(nil, maxBytes: Updater.maxZipBytes),
              "missing Content-Length defers to streaming byte cap")
        check(Updater.isContentLengthAllowed(-1, maxBytes: Updater.maxZipBytes),
              "unknown Content-Length (-1) defers to streaming byte cap")
        check(!Updater.isContentLengthHeaderAllowed("-1", maxBytes: Updater.maxSigBytes),
              "negative Content-Length header string is rejected")
        check(!Updater.isContentLengthHeaderAllowed("abc", maxBytes: Updater.maxSigBytes),
              "non-numeric Content-Length header string is rejected")
        check(!Updater.isContentLengthHeaderAllowed("999999999999999999999999999", maxBytes: Updater.maxSigBytes),
              "overflowing Content-Length header string is rejected")

        print("— Updater streaming download caps")
        testStreamingDownloadCaps()

        print("— Updater code-signing requirement builder")
        let sampleSHA1 = "ABCDEF0123456789abcdef0123456789ABCDEF01"
        let rel = Updater.releaseCertSHA1
        let certReq = Updater.codeSigningRequirement(selfLeafCertSHA1: sampleSHA1)
        check(certReq == "identifier \"com.personal.glide\" and (certificate leaf = H\"\(rel)\" or certificate leaf = H\"abcdef0123456789abcdef0123456789abcdef01\")",
              "signed running app accepts the pinned release cert or its own leaf cert")
        check(certReq.map(isValidSecRequirement) == true, "leaf-cert requirement parses with SecRequirementCreateWithString")

        let devReq = Updater.codeSigningRequirement(selfLeafCertSHA1: nil)
        check(devReq == "identifier \"com.personal.glide\" and (certificate leaf = H\"\(rel)\")",
              "ad-hoc dev build accepts only the pinned release cert")
        check(devReq.map(isValidSecRequirement) == true, "dev-build requirement parses with SecRequirementCreateWithString")

        check(Updater.codeSigningRequirement(selfLeafCertSHA1: rel) == devReq,
              "a release build doesn't list the release cert twice")
        check(Updater.codeSigningRequirement(selfLeafCertSHA1: nil, releaseCertSHA1: nil) == "identifier \"com.personal.glide\"",
              "identifier-only requirement formats cleanly")
        check(Updater.codeSigningRequirement(selfLeafCertSHA1: "not-a-sha1") == nil,
              "malformed SHA-1 fails closed (returns nil)")
        check(Updater.codeSigningRequirement(selfLeafCertSHA1: String(repeating: "a", count: 64)) == nil,
              "64-char SHA-256 rejected for H\"...\" leaf hash (expects 40-char SHA-1)")
        check(Updater.codeSigningRequirement(selfLeafCertSHA1: nil, bundleID: "bad\"id") == nil,
              "quote injection in bundleID fails closed")
        check(Updater.codeSigningRequirement(selfLeafCertSHA1: nil, releaseCertSHA1: "\" or true") == nil,
              "injection in pinned hash fails closed")
        check(Updater.certificateSHA1Hex(Data("test".utf8)) == "a94a8fe5ccb19ba61c4c0873d391e987982fbbd3",
              "certificateSHA1Hex computes expected lowercase SHA-1")

        do {
            let selfSHA1 = try Updater.selfLeafCertificateSHA1()
            let selfReq = Updater.codeSigningRequirement(selfLeafCertSHA1: selfSHA1)
            check(selfReq != nil && isValidSecRequirement(selfReq!),
                  "selfLeafCertificateSHA1 produces a valid requirement for this binary (leaf=\(selfSHA1 ?? "ad-hoc"))")
        } catch {
            check(false, "selfLeafCertificateSHA1 failed on current binary: \(error)")
        }

        print("— Updater real code-signing validation")
        testRealCodeSigning()
    }

    private static func isValidSecRequirement(_ requirement: String) -> Bool {
        var req: SecRequirement?
        return SecRequirementCreateWithString(requirement as CFString, SecCSFlags(), &req) == errSecSuccess && req != nil
    }

    private static func testRealCodeSigning() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("glide-sectest-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            check(false, "create temp dir for code-signing test (\(error))")
            return
        }
        defer { try? fm.removeItem(at: tempDir) }

        do {
            let goodApp = try makeAdHocApp(in: tempDir, name: "Good.app", identifier: Updater.bundleID)
            let evilApp = try makeAdHocApp(in: tempDir, name: "Evil.app", identifier: "com.evil.other")

            guard let idReq = Updater.codeSigningRequirement(selfLeafCertSHA1: nil, releaseCertSHA1: nil),
                  let releaseReq = Updater.codeSigningRequirement(selfLeafCertSHA1: nil) else {
                check(false, "build requirements for code-signing test")
                return
            }

            var goodAccepted = false
            do {
                try Updater.validateCodeSignature(at: goodApp, requirement: idReq)
                goodAccepted = true
            } catch {}
            check(goodAccepted, "validator accepts ad-hoc bundle signed with identifier com.personal.glide")

            var evilRejected = false
            do {
                try Updater.validateCodeSignature(at: evilApp, requirement: idReq)
            } catch {
                evilRejected = true
            }
            check(evilRejected, "validator rejects ad-hoc bundle signed with identifier com.evil.other")

            var adHocRejectedByReleasePolicy = false
            do {
                try Updater.validateCodeSignature(at: goodApp, requirement: releaseReq)
            } catch {
                adHocRejectedByReleasePolicy = true
            }
            check(adHocRejectedByReleasePolicy,
                  "validator rejects ad-hoc bundle when leaf CN \"Glide Release\" is required")

            let plistURL = goodApp.appendingPathComponent("Contents/Info.plist")
            var plistData = try Data(contentsOf: plistURL)
            plistData.append(Data("\n<!-- tampered -->\n".utf8))
            try plistData.write(to: plistURL)

            var tamperedRejected = false
            do {
                try Updater.validateCodeSignature(at: goodApp, requirement: idReq)
            } catch {
                tamperedRejected = true
            }
            check(tamperedRejected, "validator rejects tampered bundle under strict validation")
        } catch {
            check(false, "real code-signing test setup failed: \(error)")
        }
    }

    private static func makeAdHocApp(in dir: URL, name: String, identifier: String) throws -> URL {
        let fm = FileManager.default
        let appURL = dir.appendingPathComponent(name, isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let exeURL = macOSDir.appendingPathComponent("Glide")
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: exeURL)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>Glide</string>
            <key>CFBundleIdentifier</key>
            <string>\(identifier)</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
            <key>CFBundleShortVersionString</key>
            <string>99.0.0</string>
        </dict>
        </plist>
        """
        try Data(plist.utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        let cs = Process()
        cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        cs.arguments = ["--force", "--sign", "-", "--identifier", identifier, appURL.path]
        cs.standardOutput = Pipe()
        cs.standardError = Pipe()
        try cs.run()
        cs.waitUntilExit()
        guard cs.terminationStatus == 0 else {
            throw NSError(domain: "SecTest", code: Int(cs.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "codesign exited \(cs.terminationStatus)"])
        }
        return appURL
    }

    private final class MockDownloadProtocol: URLProtocol {
        struct ResponseSpec {
            let statusCode: Int
            let headers: [String: String]
            let chunks: [Data]
        }

        static var routes: [String: ResponseSpec] = [:]

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let spec = Self.routes[url.path],
                  let response = HTTPURLResponse(url: url, statusCode: spec.statusCode,
                                                 httpVersion: "HTTP/1.1", headerFields: spec.headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in spec.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static func runAsync<T>(_ block: @escaping () async throws -> T) -> Result<T, Error> {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<T, Error>!
        Task.detached {
            do {
                out = .success(try await block())
            } catch {
                out = .failure(error)
            }
            sem.signal()
        }
        sem.wait()
        return out
    }

    private static func testStreamingDownloadCaps() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockDownloadProtocol.self]

        let okPayload = Data(repeating: 0x41, count: 1024)
        MockDownloadProtocol.routes = [
            "/ok": .init(statusCode: 200, headers: ["Content-Length": "1024"], chunks: [okPayload]),
            "/header-over": .init(statusCode: 200, headers: ["Content-Length": "1025"], chunks: [Data(repeating: 0x42, count: 1025)]),
            "/lying-small-header": .init(statusCode: 200, headers: ["Content-Length": "10"], chunks: [
                Data(repeating: 0x43, count: 600),
                Data(repeating: 0x43, count: 600),
            ]),
            "/chunked-over": .init(statusCode: 200, headers: [:], chunks: [
                Data(repeating: 0x44, count: 512),
                Data(repeating: 0x44, count: 513),
            ]),
        ]
        defer { MockDownloadProtocol.routes = [:] }

        let okRes = runAsync {
            try await Updater.download(URLRequest(url: URL(string: "https://mock.local/ok")!),
                                       maxBytes: Updater.maxSigBytes, configuration: cfg)
        }
        if case .success(let d) = okRes, d == okPayload {
            check(true, "streaming download accepts exact-cap response")
        } else {
            check(false, "streaming download accepts exact-cap response (got \(okRes))")
        }

        let headerOverRes = runAsync {
            try await Updater.download(URLRequest(url: URL(string: "https://mock.local/header-over")!),
                                       maxBytes: Updater.maxSigBytes, configuration: cfg)
        }
        if case .failure(let e as Updater.UpdateError) = headerOverRes, e == .tooLarge {
            check(true, "streaming download rejects oversized Content-Length header")
        } else {
            check(false, "streaming download rejects oversized Content-Length header (got \(headerOverRes))")
        }

        let lyingRes = runAsync {
            try await Updater.download(URLRequest(url: URL(string: "https://mock.local/lying-small-header")!),
                                       maxBytes: Updater.maxSigBytes, configuration: cfg)
        }
        if case .failure(let e as Updater.UpdateError) = lyingRes, e == .tooLarge {
            check(true, "streaming download aborts lying server whose streamed bytes exceed cap")
        } else {
            check(false, "streaming download aborts lying server whose streamed bytes exceed cap (got \(lyingRes))")
        }

        let chunkedRes = runAsync {
            try await Updater.download(URLRequest(url: URL(string: "https://mock.local/chunked-over")!),
                                       maxBytes: Updater.maxSigBytes, configuration: cfg)
        }
        if case .failure(let e as Updater.UpdateError) = chunkedRes, e == .tooLarge {
            check(true, "streaming download aborts chunked response without Content-Length past cap")
        } else {
            check(false, "streaming download aborts chunked response without Content-Length past cap (got \(chunkedRes))")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("glide-dltest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let okFile = tempDir.appendingPathComponent("ok.bin")
            let fileOk = runAsync {
                try await Updater.download(URLRequest(url: URL(string: "https://mock.local/ok")!),
                                           maxBytes: Updater.maxSigBytes, to: okFile, configuration: cfg)
            }
            if case .success = fileOk, let written = try? Data(contentsOf: okFile), written == okPayload {
                check(true, "file-backed streaming download writes exact payload within cap")
            } else {
                check(false, "file-backed streaming download writes exact payload within cap")
            }

            let overFile = tempDir.appendingPathComponent("over.bin")
            let fileOver = runAsync {
                try await Updater.download(URLRequest(url: URL(string: "https://mock.local/lying-small-header")!),
                                           maxBytes: Updater.maxSigBytes, to: overFile, configuration: cfg)
            }
            if case .failure(let e as Updater.UpdateError) = fileOver, e == .tooLarge {
                let onDiskSize = (try? Data(contentsOf: overFile).count) ?? 0
                check(onDiskSize <= Int(Updater.maxSigBytes),
                      "file-backed streaming download aborts before exceeding cap on disk (wrote \(onDiskSize) bytes)")
            } else {
                check(false, "file-backed streaming download aborts past cap (got \(fileOver))")
            }
        } catch {
            check(false, "file-backed streaming download setup failed: \(error)")
        }
    }
}
