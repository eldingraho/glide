import CoreGraphics
import Foundation

enum PeerToPeerMode: String, CaseIterable {
    case off
    case auto
    case on

    var title: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto (when BLE sees peer)"
        case .on: return "On"
        }
    }
}

/// Preferences, cached in memory so the event-tap thread never touches UserDefaults/cfprefsd.
/// Writes go to UserDefaults on a background queue.
final class Settings {
    static let shared = Settings()
    static let defaultCornerDeadZone: CGFloat = 36
    private static let maxPeerAddresses = 8
    private let d: UserDefaults
    private let pairingStore: PairingStoring
    let beaconKeyStore: BLEBeaconKeyStore
    private let lock = NSLock()
    private let pairingLock = NSLock()
    private let io = DispatchQueue(label: "glide.settings", qos: .utility)

    let deviceID: String
    private var _peerSide: Side?
    private var _pairingCode: String?
    private var _pairingCodeLoaded = false
    private var _pairingStoreFailed = false
    private var _enabled: Bool
    private var _peerToPeerMode: PeerToPeerMode
    private var _bleDiscovery: Bool
    private var _pairedPeerID: String?
    private var _lastPeerAddresses: [String]
    private var _forwardGestures: Bool
    private var _manualAddress: String?
    private var _autoUpdate: Bool
    private var _peerOffset: CGPoint?
    private var _layoutStamp: UInt64
    private var _cornerDeadZone: CGFloat
    private var _cursorLocked = false

    init(
        defaults: UserDefaults = .standard,
        pairingStore: PairingStoring = PairingStore(),
        beaconStore: PairingStoring = PairingStore(service: BLEBeaconKeyStore.defaultService,
                                                   account: BLEBeaconKeyStore.defaultAccount)
    ) {
        self.d = defaults
        self.pairingStore = pairingStore
        self.beaconKeyStore = BLEBeaconKeyStore(store: beaconStore)
        if let s = d.string(forKey: "deviceID") { deviceID = s } else {
            deviceID = UUID().uuidString
            d.set(deviceID, forKey: "deviceID")
        }
        _peerSide = (d.object(forKey: "peerSide") as? Int).flatMap { UInt8(exactly: $0) }.flatMap(Side.init(rawValue:))
        _enabled = d.object(forKey: "enabled") as? Bool ?? true
        if let raw = d.string(forKey: "peerToPeerMode"), let mode = PeerToPeerMode(rawValue: raw) {
            _peerToPeerMode = mode
        } else {
            _peerToPeerMode = d.bool(forKey: "peerToPeer") ? .on : .off
        }
        _bleDiscovery = d.object(forKey: "bleDiscovery") as? Bool ?? false
        _pairedPeerID = d.string(forKey: "pairedPeerID")
        _lastPeerAddresses = (d.stringArray(forKey: "lastPeerAddresses") ?? []).filter { !$0.isEmpty }
        _forwardGestures = d.object(forKey: "forwardGestures") as? Bool ?? true
        _manualAddress = d.string(forKey: "manualAddress")
        _autoUpdate = d.object(forKey: "autoUpdate") as? Bool ?? true
        if let a = d.array(forKey: "peerOffset") as? [Double], a.count == 2 { _peerOffset = CGPoint(x: a[0], y: a[1]) }
        _layoutStamp = UInt64(max(0, d.double(forKey: "layoutStamp")))
        if let v = d.object(forKey: "cornerDeadZone") as? Double, v.isFinite {
            _cornerDeadZone = CGFloat(max(0, v))
        } else {
            _cornerDeadZone = Self.defaultCornerDeadZone
        }
    }

    private func persist(_ value: Any?, _ key: String) {
        io.async { [d] in d.set(value, forKey: key) }
    }

    /// `stored` is passed separately so an optional is saved as nil, never as a boxed `.none`.
    private func store<T>(_ field: ReferenceWritableKeyPath<Settings, T>, _ value: T, key: String, as stored: Any?) {
        lock.withLock { self[keyPath: field] = value }
        persist(stored, key)
    }

    private func storeIfChanged<T: Equatable>(_ field: ReferenceWritableKeyPath<Settings, T>, _ value: T,
                                              key: String, as stored: @autoclosure () -> Any?) {
        let changed = lock.withLock { () -> Bool in
            defer { self[keyPath: field] = value }
            return self[keyPath: field] != value
        }
        if changed { persist(stored(), key) }
    }

    var layout: (offset: CGPoint?, stamp: UInt64) {
        get { lock.withLock { (_peerOffset, _layoutStamp) } }
        set {
            lock.withLock { _peerOffset = newValue.offset; _layoutStamp = newValue.stamp }
            persist(newValue.offset.map { [Double($0.x), Double($0.y)] }, "peerOffset")
            persist(Double(newValue.stamp), "layoutStamp")
        }
    }

    /// Before arrangements existed: which side the other Mac was on. Read once to migrate.
    var peerSide: Side? {
        get { lock.withLock { _peerSide } }
        set { storeIfChanged(\._peerSide, newValue, key: "peerSide", as: newValue.map { Int($0.rawValue) }) }
    }

    /// True if the Keychain couldn't be read or written. The app must then not offer a new code
    /// (that would silently re-pair) and never falls back to storing a new code in plain text.
    var pairingStoreFailed: Bool {
        _ = pairingCode
        return pairingLock.withLock { _pairingStoreFailed }
    }

    var pairingCode: String? {
        get {
            pairingLock.withLock {
                if !_pairingCodeLoaded {
                    _pairingCode = loadPairingCode()
                    _pairingCodeLoaded = true
                }
                return _pairingCode
            }
        }
        set {
            let changed: Bool = pairingLock.withLock {
                let prev = _pairingCodeLoaded ? _pairingCode : loadPairingCode()
                let diff = prev != newValue
                _pairingCode = newValue
                _pairingCodeLoaded = true
                if let code = newValue {
                    do {
                        try pairingStore.write(code)
                        d.removeObject(forKey: "pairingCode")
                        _pairingStoreFailed = false
                    } catch {
                        // Never persist a new code in plain text: keep it in memory for this run only.
                        NSLog("Glide: Keychain write failed (%@); pairing code kept in memory only", "\(error)")
                        _pairingStoreFailed = true
                    }
                } else {
                    do {
                        try pairingStore.delete()
                    } catch {
                        NSLog("Glide: Keychain delete failed (%@)", "\(error)")
                    }
                    d.removeObject(forKey: "pairingCode")
                }
                return diff
            }
            if changed {
                beaconKeyStore.clear()
            }
        }
    }

    private func loadPairingCode() -> String? {
        let existing: String?
        do {
            existing = try pairingStore.read()
        } catch {
            NSLog("Glide: Keychain read failed (%@); falling back to UserDefaults", "\(error)")
            _pairingStoreFailed = true
            return d.string(forKey: "pairingCode")
        }
        if let existing {
            return existing
        }
        guard let legacy = d.string(forKey: "pairingCode") else {
            return nil
        }
        do {
            try pairingStore.write(legacy)
            let verified = try pairingStore.read()
            if verified == legacy {
                d.removeObject(forKey: "pairingCode")
            } else {
                NSLog("Glide: Keychain migration read-back mismatch; keeping UserDefaults entry")
            }
        } catch {
            NSLog("Glide: Keychain migration failed (%@); keeping UserDefaults entry", "\(error)")
        }
        return legacy
    }

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { store(\._enabled, newValue, key: "enabled", as: newValue) }
    }

    var peerToPeerMode: PeerToPeerMode {
        get { lock.withLock { _peerToPeerMode } }
        set {
            lock.withLock { _peerToPeerMode = newValue }
            persist(newValue.rawValue, "peerToPeerMode")
            persist(newValue == .on, "peerToPeer")
        }
    }

    /// Off by default so auto-updates never trigger an unexpected Bluetooth permission prompt.
    var bleDiscovery: Bool {
        get { lock.withLock { _bleDiscovery } }
        set { store(\._bleDiscovery, newValue, key: "bleDiscovery", as: newValue) }
    }

    var pairedPeerID: String? {
        get { lock.withLock { _pairedPeerID } }
        set { storeIfChanged(\._pairedPeerID, newValue, key: "pairedPeerID", as: newValue) }
    }

    var lastPeerAddresses: [String] {
        get { lock.withLock { _lastPeerAddresses } }
        set {
            let cleaned = Array(newValue.filter { !$0.isEmpty }.prefix(Self.maxPeerAddresses))
            storeIfChanged(\._lastPeerAddresses, cleaned, key: "lastPeerAddresses", as: cleaned)
        }
    }

    var forwardGestures: Bool {
        get { lock.withLock { _forwardGestures } }
        set { store(\._forwardGestures, newValue, key: "forwardGestures", as: newValue) }
    }

    var autoUpdate: Bool {
        get { lock.withLock { _autoUpdate } }
        set { store(\._autoUpdate, newValue, key: "autoUpdate", as: newValue) }
    }

    var manualAddress: String? {
        get { lock.withLock { _manualAddress } }
        set { store(\._manualAddress, newValue, key: "manualAddress", as: newValue) }
    }

    var cornerDeadZone: CGFloat {
        get { lock.withLock { _cornerDeadZone } }
        set {
            let v: CGFloat = newValue.isFinite ? max(0, newValue) : Self.defaultCornerDeadZone
            lock.withLock { _cornerDeadZone = v }
            persist(Double(v), "cornerDeadZone")
        }
    }

    /// Temporarily locks the cursor to this Mac (in-memory only; never persisted across relaunch).
    var cursorLocked: Bool {
        get { lock.withLock { _cursorLocked } }
        set { lock.withLock { _cursorLocked = newValue } }
    }

    /// Reads crossing hot-path settings under a single lock acquisition.
    var crossingSettings: (enabled: Bool, cornerDeadZone: CGFloat, cursorLocked: Bool) {
        lock.withLock { (_enabled, _cornerDeadZone, _cursorLocked) }
    }
}
