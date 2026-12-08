import AppKit
import CoreGraphics
import Darwin
import Foundation

enum SecureInputInspector {
    struct Info: Codable, Equatable {
        let active: Bool
        let pid: Int32?
        let appName: String?
    }

    private static let secureInputPIDKey = "kCGSSessionSecureInputPID"

    static func current(active: Bool) -> Info {
        guard active else {
            return Info(active: false, pid: nil, appName: nil)
        }
        let pid = currentSecureInputPID()
        let appName = pid.flatMap { processName(for: $0) }
        return Info(active: true, pid: pid, appName: appName)
    }

    static func processName(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }

        if let localized = NSRunningApplication(processIdentifier: pid)?.localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty {
            return localized
        }

        var buf = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buf, UInt32(buf.count))
        if length > 0 {
            buf[buf.count - 1] = 0
            let name = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
        }

        return nil
    }

    static func menuSubtitle(for info: Info) -> String {
        if let name = info.appName, !name.isEmpty {
            return "Held by \(name)"
        }
        return "A password field or Secure Keyboard Entry is active"
    }

    private static func currentSecureInputPID() -> Int32? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let raw = session[secureInputPIDKey] else {
            return nil
        }
        if let number = raw as? NSNumber {
            let value = number.int32Value
            return value > 0 ? value : nil
        }
        if let value = raw as? Int32, value > 0 {
            return value
        }
        if let value = raw as? Int, value > 0, value <= Int(Int32.max) {
            return Int32(value)
        }
        return nil
    }
}

enum UniversalControlDetector {
    struct Status: Codable, Equatable {
        let likelyActive: Bool
        let processRunning: Bool
        let preferenceSummary: String
        let detail: String
    }

    private static let domain = "com.apple.universalcontrol"

    static func detect() -> Status {
        let processRunning = NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier?.lowercased() == domain
                || app.localizedName == "Universal Control"
        }

        let disableFlag = boolPreference(key: "Disable")
        let disableMagicEdgesFlag = boolPreference(key: "DisableMagicEdges")

        let cfDomain = domain as CFString
        let hostKeys = CFPreferencesCopyKeyList(
            cfDomain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost
        ) as? [String]
        let anyHostKeys = CFPreferencesCopyKeyList(
            cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) as? [String]
        let domainPresent = disableFlag != nil
            || disableMagicEdgesFlag != nil
            || !(hostKeys?.isEmpty ?? true)
            || !(anyHostKeys?.isEmpty ?? true)

        return evaluate(
            processRunning: processRunning,
            disableFlag: disableFlag,
            disableMagicEdgesFlag: disableMagicEdgesFlag,
            domainPresent: domainPresent
        )
    }

    static func evaluate(
        processRunning: Bool,
        disableFlag: Bool?,
        disableMagicEdgesFlag: Bool?,
        domainPresent: Bool
    ) -> Status {
        let explicitlyDisabled = (disableFlag == true) || (disableMagicEdgesFlag == true)
        let activeViaProcess = processRunning && !explicitlyDisabled
        let activeViaPrefs = domainPresent && (disableFlag == false) && (disableMagicEdgesFlag != true)
        let likelyActive = activeViaProcess || activeViaPrefs

        let hasPreferenceInfo = domainPresent || disableFlag != nil || disableMagicEdgesFlag != nil
        let preferenceSummary: String
        if !hasPreferenceInfo {
            preferenceSummary = "domain absent"
        } else {
            let disableText = disableFlag.map(String.init) ?? "unset"
            let magicEdgesText = disableMagicEdgesFlag.map(String.init) ?? "unset"
            preferenceSummary = "Disable=\(disableText), DisableMagicEdges=\(magicEdgesText)"
        }

        let processText = processRunning
            ? "UniversalControl process running"
            : "UniversalControl process not running"
        let prefDetail = hasPreferenceInfo
            ? "preferences: \(preferenceSummary)"
            : "preference domain absent"

        return Status(
            likelyActive: likelyActive,
            processRunning: processRunning,
            preferenceSummary: preferenceSummary,
            detail: "\(processText); \(prefDetail)"
        )
    }

    private static func boolPreference(key: String) -> Bool? {
        let cfKey = key as CFString
        let cfDomain = domain as CFString
        let raw = CFPreferencesCopyValue(
            cfKey, cfDomain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost
        ) ?? CFPreferencesCopyAppValue(cfKey, cfDomain)
        guard let raw else { return nil }
        if let value = raw as? Bool {
            return value
        }
        if let number = raw as? NSNumber {
            return number.boolValue
        }
        return nil
    }
}

struct DiagnosticsSnapshot: Codable, Equatable {
    struct AppInfo: Codable, Equatable {
        let version: String
        let build: String
        let protocolVersion: UInt16
        let macOSVersion: String
    }

    struct ConnectionInfo: Codable, Equatable {
        let connected: Bool
        let status: String
        let peerName: String?
        let forwardSecret: Bool
        let udpBlocked: Bool
        let usingTCPFallback: Bool
        let rttSummary: String?
        let peerToPeerMode: String
        let bleEnabled: Bool
        let bleState: String
    }

    struct PermissionsInfo: Codable, Equatable {
        let axTrusted: Bool
        let tapRunning: Bool
        let tapActive: Bool
        let secureInput: SecureInputInspector.Info
        let universalControl: UniversalControlDetector.Status
    }

    struct CursorInfo: Codable, Equatable {
        let isControllingRemote: Bool
        let isDriven: Bool
        let cursorLocked: Bool
        let hideCalls: Int
        let reassertCalls: Int
        let lastDockOverrideStatus: Int32?
    }

    struct DisplayDiagnostic: Codable, Equatable {
        let id: UInt32
        let name: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let isMain: Bool
        let isBuiltIn: Bool
        let isAsleep: Bool
        let isMirrored: Bool
        let isAirPlayOrTV: Bool
        let crossingEligible: Bool
    }

    struct PeerDisplayDiagnostic: Codable, Equatable {
        let name: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let isMain: Bool
    }

    struct PointDiagnostic: Codable, Equatable {
        let x: Double
        let y: Double

        init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        init(_ point: CGPoint) {
            self.x = Double(point.x)
            self.y = Double(point.y)
        }
    }

    struct DisplaysInfo: Codable, Equatable {
        let local: [DisplayDiagnostic]
        let peer: [PeerDisplayDiagnostic]
        let layoutOffset: PointDiagnostic?
        let layoutStamp: UInt64
    }

    let generatedAtISO8601: String
    let app: AppInfo
    let connection: ConnectionInfo
    let permissions: PermissionsInfo
    let cursor: CursorInfo
    let displays: DisplaysInfo
    let recentCrossings: [CrossingLog.Entry]

    init(
        generatedAtISO8601: String = DiagnosticsSnapshot.currentTimestampISO8601(),
        app: AppInfo,
        connection: ConnectionInfo,
        permissions: PermissionsInfo,
        cursor: CursorInfo,
        displays: DisplaysInfo,
        recentCrossings: [CrossingLog.Entry]
    ) {
        self.generatedAtISO8601 = generatedAtISO8601
        self.app = app
        self.connection = connection
        self.permissions = permissions
        self.cursor = cursor
        self.displays = displays
        self.recentCrossings = recentCrossings
    }

    static func currentTimestampISO8601() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    func prettyJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
