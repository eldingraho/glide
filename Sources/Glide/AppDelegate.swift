import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let ctl = Controller.shared
    private var permTimer: Timer?
    private var tapRecovery = TapRecoveryMachine()
    private let accessibilityRecheck = DelayedAction()
    private var arrangeWindow: ArrangeWindowController?
    private var pairNearbyWindow: PairNearbyWindowController?
    private let updater = Updater()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        ctl.onStateChange = { [weak self] in self?.updateIcon() }
        ctl.onSecureInputChange = { [weak self] _ in self?.updateIcon() }
        ctl.onCaptureFailed = { [weak self] in self?.handleCaptureFailed() }
        ctl.ble.onPairingUIUpdate = { [weak self] state in self?.pairNearbyWindow?.update(state: state) }
        updateIcon()

        updater.isBusy = { [weak self] in self.map { $0.ctl.isControllingRemote || $0.ctl.isDriven || $0.ctl.isAligning } ?? false }
        ctl.link.onVersionMismatch = { [weak self] in DispatchQueue.main.async { self?.updater.versionMismatch() } }
        updater.start()

        installEditMenu()
        CursorHider.setup()
        observeSystem()
        ctl.startLink()
        // One prompt at a time: Accessibility first, then (on first run) the pairing code.
        startCaptureWhenTrusted()
    }

    /// Accessory apps have no menu bar, but ⌘C/⌘V/⌘A in text fields are routed through the main
    /// menu's Edit items — without them, pasting the pairing code just beeps.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func firstRunIfNeeded() {
        // A Keychain error isn't "no code yet": offering a fresh code then would silently re-pair.
        if Settings.shared.pairingCode == nil, !Settings.shared.pairingStoreFailed { askPairingCode() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityRecheck.cancel()
        stopPermTimer()
        ctl.capture.stop()
        ctl.handleBLESleep()
        ctl.resetSync()
        CursorHider.showSync()
    }

    private func startCaptureWhenTrusted() {
        let started = ctl.startCapture(prompt: true)
        applyTapRecovery(tapRecovery.didAttemptStart(succeeded: started), showFirstRun: started)
        updateIcon()
    }

    private func handleCaptureFailed() {
        // If another path already recovered the tap before this async callback ran, leave it alone.
        guard !ctl.capture.isActive else { updateIcon(); return }
        applyTapRecovery(tapRecovery.handleCaptureFailed(), showFirstRun: false)
        updateIcon()
    }

    private func checkCaptureHealth() {
        if ctl.capture.isRunning {
            if !ctl.capture.isActive {
                ctl.captureFailed()
            }
            return
        }
        let started = ctl.startCapture(prompt: false)
        applyTapRecovery(tapRecovery.didAttemptStart(succeeded: started), showFirstRun: started)
        if started { updateIcon() }
    }

    private func applyTapRecovery(_ action: TapRecoveryMachine.Action, showFirstRun: Bool) {
        switch action {
        case .startPolling:
            startPermTimer()
        case .teardownAndPoll:
            ctl.capture.stop()
            startPermTimer()
        case .stopPolling:
            stopPermTimer()
            updateIcon()
            if showFirstRun { DispatchQueue.main.async { self.firstRunIfNeeded() } }
        case .none:
            if showFirstRun { DispatchQueue.main.async { self.firstRunIfNeeded() } }
        case .reEnableTap:
            break
        }
    }

    private func startPermTimer() {
        guard permTimer == nil else { return }
        // Common mode, so polling continues while a dialog or menu is open.
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let started = self.ctl.startCapture(prompt: false)
            self.applyTapRecovery(self.tapRecovery.didAttemptStart(succeeded: started), showFirstRun: started)
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        permTimer = t
    }

    private func stopPermTimer() {
        permTimer?.invalidate()
        permTimer = nil
    }

    private func observeSystem() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.refreshDisplays()
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.handleBLESleep()
            self?.ctl.resetSync()
        }
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.handleScreensDidSleep()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.handleScreensDidWake()
            self?.checkCaptureHealth()
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.refreshDisplays()
            self?.ctl.startLink() // network interfaces may have changed
            self?.ctl.handleBLEWake()
            self?.checkCaptureHealth()
        }
        ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.setSessionActive(false)
        }
        ws.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ctl.setSessionActive(true)
        }
        let dnc = DistributedNotificationCenter.default()
        let lockAndSaver: [(String, (Controller) -> Void)] = [
            ("com.apple.screenIsLocked", { $0.setScreenLocked(true) }),
            ("com.apple.screenIsUnlocked", { $0.setScreenLocked(false) }),
            ("com.apple.screensaver.didstart", { $0.setScreenSaverActive(true) }),
            ("com.apple.screensaver.didstop", { $0.setScreenSaverActive(false) }),
        ]
        for (name, apply) in lockAndSaver {
            dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                if let self { apply(self.ctl) }
            }
        }
        dnc.addObserver(forName: .init("com.apple.accessibility.api"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.checkCaptureHealth()
            // macOS can update TCC trust state slightly after broadcasting the notification.
            self.accessibilityRecheck.schedule(after: 0.25) { [weak self] in self?.checkCaptureHealth() }
        }
    }

    private func updateIcon() {
        let state: MenuIcon
        if ctl.isControllingRemote || ctl.isDriven { state = .active }
        else if ctl.link.isConnected { state = .connected }
        else { state = .disconnected }
        statusItem.button?.image = state.image
        statusItem.button?.appearsDisabled = !ctl.link.isConnected || !Settings.shared.enabled || !ctl.capture.isActive
        let secInfo = ctl.secureInputInfo
        if secInfo.active {
            let detail = SecureInputInspector.menuSubtitle(for: secInfo)
            statusItem.button?.toolTip = "Glide — Secure Input is on (\(detail)); keyboard stays on this Mac"
        } else if Settings.shared.cursorLocked {
            statusItem.button?.toolTip = "Glide — Cursor locked to this Mac"
        } else {
            statusItem.button?.toolTip = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        ctl.refreshSecureInput()
        checkCaptureHealth()
        menu.removeAllItems()
        let s = Settings.shared
        let peer = ctl.link.peerName ?? "Other Mac"
        let paired = s.pairingCode != nil

        addPermissionItems(to: menu, s)
        addStatusItems(to: menu, s, peer: peer, paired: paired)
        menu.addItem(.separator())
        addEverydayActions(to: menu, s, peer: peer, paired: paired)
        menu.addItem(.separator())
        menu.addItem(submenu("Options", optionsMenu(s)))
        menu.addItem(submenu("Connection", connectionMenu(s, paired: paired)))
        menu.addItem(.separator())
        addAppItems(to: menu, s)
    }

    private func addPermissionItems(to menu: NSMenu, _ s: Settings) {
        if !ctl.capture.isActive {
            menu.addItem(permissionItem(title: "Allow Accessibility Access…", pane: "Privacy_Accessibility"))
        }
        if ctl.link.localNetworkBlocked {
            menu.addItem(permissionItem(title: "Allow Local Network Access…", pane: "Privacy_LocalNetwork"))
        }
        if s.bleDiscovery && (ctl.ble.bluetoothState == .unauthorized || BLEDiscovery.authorization == .denied) {
            menu.addItem(permissionItem(title: "Allow Bluetooth Access…", pane: "Privacy_Bluetooth"))
        }
    }

    private func addStatusItems(to menu: NSMenu, _ s: Settings, peer: String, paired: Bool) {
        let headline: String
        if !paired {
            headline = s.pairingStoreFailed ? "Can't read the pairing code — relaunch Glide" : "Not paired yet"
        } else if !s.enabled {
            headline = "Paused"
        } else if ctl.isControllingRemote {
            headline = "Controlling \(peer)"
        } else if ctl.isDriven {
            headline = "Being controlled by \(peer)"
        } else {
            headline = ctl.link.status
        }
        let statusItem = info(headline, symbol: !paired && s.pairingStoreFailed ? Self.warningSymbol : nil)
        if ctl.isControllingRemote { setSubtitle(statusItem, "Press ⌃⌥⌘L to come back") }
        menu.addItem(statusItem)
        let secInfo = ctl.secureInputInfo
        if secInfo.active {
            let i = info("Secure Input is on — keyboard stays here", symbol: "lock.fill")
            setSubtitle(i, SecureInputInspector.menuSubtitle(for: secInfo))
            menu.addItem(i)
        }
        if s.cursorLocked {
            menu.addItem(info("Cursor locked to this Mac", symbol: "lock.desktopcomputer"))
        }
        if UniversalControlDetector.detect().likelyActive {
            let ucItem = alert("Universal Control may conflict with Glide") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            setSubtitle(ucItem, "Turn off Universal Control in Displays settings")
            menu.addItem(ucItem)
        }
        if ctl.link.isConnected {
            let (tcp, udp) = ctl.link.suites
            if !ctl.link.isForwardSecret, tcp != nil, udp != nil {
                menu.addItem(info("Weaker encryption — update Glide on \(peer)", symbol: Self.warningSymbol))
            }
            if ctl.usingTCPFallback {
                menu.addItem(info("UDP blocked — using TCP (higher latency)", symbol: "tortoise.fill"))
            } else if ctl.udpBlockedWithoutFallback {
                menu.addItem(info("UDP blocked — update Glide on \(peer)", symbol: Self.warningSymbol))
            }
        }
        if s.bleDiscovery && ctl.ble.bluetoothState == .poweredOff {
            menu.addItem(info("Bluetooth is off — nearby discovery paused", symbol: "antenna.radiowaves.left.and.right.slash"))
        }
        if ctl.blePeerBlockedByNetwork {
            menu.addItem(info("\(peer) is nearby, but this network blocks it", symbol: "wifi.exclamationmark"))
            if s.peerToPeerMode == .off {
                menu.addItem(ClosureItem("Use Peer-to-Peer Wi-Fi") { [weak self] in
                    s.peerToPeerMode = .on
                    self?.ctl.startLink()
                })
            } else if s.peerToPeerMode == .auto {
                menu.addItem(info("Trying Peer-to-Peer Wi-Fi…"))
            }
        }
    }

    private func addEverydayActions(to menu: NSMenu, _ s: Settings, peer: String, paired: Bool) {
        if paired {
            let switchItem = ClosureItem("Switch to \(peer)", key: "l") { [weak self] in self?.ctl.switchMacs() }
            switchItem.keyEquivalentModifierMask = [.control, .option, .command]
            switchItem.isEnabled = ctl.link.isConnected && s.enabled && (!s.cursorLocked || ctl.isControllingRemote || ctl.isDriven)
            menu.addItem(switchItem)
            menu.addItem(ClosureItem("Arrange Displays…") { [weak self] in self?.showArrange() })
            let alignItem = ClosureItem("Align Displays Visually…") { [weak self] in self?.ctl.startVisualAlign() }
            alignItem.isEnabled = ctl.link.isConnected && s.enabled && !ctl.arrangement.peer.isEmpty && !ctl.isAligning
            menu.addItem(alignItem)
        } else {
            menu.addItem(ClosureItem("Pair Nearby Mac…") { [weak self] in self?.showPairNearby() })
            menu.addItem(ClosureItem("Enter Pairing Code…") { [weak self] in self?.askPairingCode() })
        }
    }

    private func addAppItems(to menu: NSMenu, _ s: Settings) {
        menu.addItem(ClosureItem(s.enabled ? "Pause Glide" : "Resume Glide") { [weak self] in
            s.enabled.toggle()
            if !s.enabled { self?.ctl.reset() }
            self?.updateIcon()
        })
        if updater.canUpdate {
            let title = updater.ready.map { "Install \($0.version) and Relaunch" } ?? "Check for Updates…"
            let i = ClosureItem(title) { [weak self] in self?.updater.check(userInitiated: true) }
            setSubtitle(i, "Glide \(Updater.currentVersion)" + (updater.status.map { " — \($0)" } ?? ""))
            menu.addItem(i)
        } else {
            menu.addItem(info("Glide \(Updater.currentVersion)"))
        }
        menu.addItem(ClosureItem("Quit Glide", key: "q") { NSApp.terminate(nil) })
    }

    private func optionsMenu(_ s: Settings) -> NSMenu {
        let m = makeSubmenu()
        m.addItem(ClosureItem("Lock Cursor to This Mac", state: s.cursorLocked) { [weak self] in
            s.cursorLocked.toggle()
            if s.cursorLocked, self?.ctl.isControllingRemote == true {
                self?.ctl.reset()
            }
            self?.updateIcon()
        })
        m.addItem(ClosureItem("Forward Trackpad Gestures", state: s.forwardGestures) { s.forwardGestures.toggle() })
        m.addItem(ClosureItem("Ignore Screen Corners", state: s.cornerDeadZone > 0) {
            s.cornerDeadZone = s.cornerDeadZone > 0 ? 0 : Settings.defaultCornerDeadZone
        })
        if Bundle.main.bundleURL.pathExtension == "app" {
            let launchAtLogin = SMAppService.mainApp.status == .enabled
            m.addItem(ClosureItem("Launch at Login", state: launchAtLogin) { [weak self] in
                self?.toggleLaunchAtLogin()
            })
        }
        if updater.canUpdate {
            m.addItem(ClosureItem("Install Updates Automatically", state: s.autoUpdate) { s.autoUpdate.toggle() })
        }
        return m
    }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                Log.updater.info("Launch at Login unregistered")
            } else {
                try service.register()
                Log.updater.info("Launch at Login registered")
            }
        } catch {
            Log.updater.error("Launch at Login toggle failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func connectionMenu(_ s: Settings, paired: Bool) -> NSMenu {
        let m = makeSubmenu()
        if paired {
            m.addItem(ClosureItem("Pair Nearby Mac…") { [weak self] in self?.showPairNearby() })
            m.addItem(ClosureItem("Enter Pairing Code…") { [weak self] in self?.askPairingCode() })
        }
        m.addItem(ClosureItem("Connect to Address…") { [weak self] in self?.askAddress() })
        m.addItem(ClosureItem("Reconnect") { [weak self] in
            self?.ctl.startLink()
            self?.ctl.handleBLEWake()
        })

        m.addItem(.sectionHeader(title: "Discovery"))
        m.addItem(ClosureItem("Find Other Mac with Bluetooth", state: s.bleDiscovery) { [weak self] in
            self?.toggleBLEDiscovery()
        })
        let p2p = makeSubmenu()
        for mode in PeerToPeerMode.allCases {
            p2p.addItem(ClosureItem(mode.title, state: s.peerToPeerMode == mode) { [weak self] in
                s.peerToPeerMode = mode
                self?.ctl.startLink()
            })
        }
        m.addItem(submenu("Peer-to-Peer Wi-Fi (AWDL)", p2p))

        m.addItem(.sectionHeader(title: "Diagnostics"))
        if ctl.link.isConnected, ctl.link.isForwardSecret {
            m.addItem(info("Encrypted with forward secrecy", symbol: "lock.fill"))
        }
        if let lat = ctl.stats.summary() {
            m.addItem(info(lat))
            m.addItem(ClosureItem("Reset Latency Stats") { [weak self] in self?.ctl.stats.reset() })
        }
        m.addItem(ClosureItem("Copy Diagnostics") { [weak self] in
            guard let json = self?.ctl.diagnosticsJSON() else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(json, forType: .string)
        })
        return m
    }

    private func makeSubmenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        return m
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = menu
        return i
    }

    private static let warningSymbol = "exclamationmark.triangle.fill"

    private func alert(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
        let i = ClosureItem(title, handler)
        i.image = NSImage(systemSymbolName: Self.warningSymbol, accessibilityDescription: "Warning")
        return i
    }

    private func permissionItem(title: String, pane: String) -> NSMenuItem {
        alert(title) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
        }
    }

    private func setSubtitle(_ item: NSMenuItem, _ text: String) {
        if #available(macOS 14.4, *) { item.subtitle = text } else { item.toolTip = text }
    }

    private func info(_ title: String, symbol: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        if let symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return i
    }

    private func showArrange() {
        if arrangeWindow == nil { arrangeWindow = ArrangeWindowController(controller: ctl) }
        arrangeWindow?.show()
    }

    private func showPairNearby() {
        if pairNearbyWindow == nil {
            pairNearbyWindow = PairNearbyWindowController(ble: ctl.ble, hasExistingCode: { Settings.shared.pairingCode != nil })
        }
        pairNearbyWindow?.show()
    }

    private func toggleBLEDiscovery() {
        let s = Settings.shared
        if s.bleDiscovery {
            s.bleDiscovery = false
            ctl.ble.setEnabled(false)
            return
        }
        if BLEDiscovery.authorization == .notDetermined {
            guard runAlert(
                title: "Find Other Mac with Bluetooth",
                text: "Glide can broadcast a short rotating, encrypted Bluetooth beacon while disconnected so your Macs find each other even on Wi-Fi networks that block automatic discovery. Bluetooth is turned off as soon as Glide connects, so it won't interfere with AirPods or mice. macOS will ask for Bluetooth permission next.",
                buttons: ["Turn On", "Cancel"]
            ) else { return }
        }
        s.bleDiscovery = true
        ctl.ble.setEnabled(true)
        ctl.ble.setLinkConnected(ctl.link.isConnected)
    }

    private func askPairingCode() {
        let existing = Settings.shared.pairingCode
        var value = existing ?? Self.randomCode()
        var revealed = (existing == nil)
        var note = ""
        while true {
            guard let result = promptPairingCode(
                text: "Enter the same code on both Macs. It authenticates and encrypts everything Glide sends — "
                    + "anyone who knows it could control this Mac, so keep the suggested random code or use "
                    + "something just as long.\(note)",
                value: value,
                revealed: revealed
            ) else { return }
            if result.code.count >= Link.minimumCodeLength {
                Settings.shared.pairingCode = result.code
                ctl.startLink()
                return
            }
            value = result.code
            revealed = result.revealed
            note = "\n\n⚠️ Use at least \(Link.minimumCodeLength) characters."
        }
    }

    private func promptPairingCode(text: String, value: String, revealed: Bool) -> (code: String, revealed: Bool)? {
        let accessory = PairingCodeAccessoryView(value: value, revealed: revealed)
        guard runAlert(title: "Pairing Code", text: text, buttons: ["Save", "Cancel"],
                       accessory: accessory, firstResponder: accessory.activeField) else { return nil }
        let code = accessory.currentValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (code, accessory.isRevealed)
    }

    private func askAddress() {
        guard Settings.shared.pairingCode != nil else { askPairingCode(); return }
        guard let host = prompt(
            title: "Connect to Address",
            text: "IP address or hostname of the other Mac (e.g. 192.168.1.20 or other-mac.local). Use this if it isn't found automatically. Leave empty to clear.",
            value: Settings.shared.manualAddress ?? ""
        ) else { return }
        Settings.shared.manualAddress = host.isEmpty ? nil : host
        if !host.isEmpty { ctl.link.connect(toHost: host) }
    }

    private func prompt(title: String, text: String, value: String) -> String? {
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        f.stringValue = value
        guard runAlert(title: title, text: text, buttons: ["Save", "Cancel"], accessory: f, firstResponder: f) else { return nil }
        return f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runAlert(title: String, text: String, buttons: [String],
                          accessory: NSView? = nil, firstResponder: NSView? = nil) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        if let accessory { a.accessoryView = accessory }
        for b in buttons { a.addButton(withTitle: b) }
        if let firstResponder { a.window.initialFirstResponder = firstResponder }
        return a.runModal() == .alertFirstButtonReturn
    }

    private static func randomCode() -> String {
        let alphabet = PairingCode.alphabet
        let groups = (0..<4).map { _ in String((0..<PairingCode.groupLength).map { _ in alphabet.randomElement()! }) }
        return groups.joined(separator: "-")
    }
}

private final class PairingCodeAccessoryView: NSView {
    private let secureField: NSSecureTextField
    private let plainField: NSTextField
    private let showCheckbox: NSButton
    private let copyButton: NSButton
    private let resetCopy = DelayedAction()
    private(set) var isRevealed: Bool

    var activeField: NSTextField { isRevealed ? plainField : secureField }
    var currentValue: String { activeField.stringValue }

    init(value: String, revealed: Bool) {
        self.isRevealed = revealed
        let width: CGFloat = 320

        showCheckbox = NSButton(checkboxWithTitle: "Show", target: nil, action: nil)
        showCheckbox.state = revealed ? .on : .off
        showCheckbox.sizeToFit()

        copyButton = NSButton(title: "Copied", target: nil, action: nil)
        copyButton.bezelStyle = .rounded
        copyButton.sizeToFit()
        let copyWidth = copyButton.frame.width
        copyButton.title = "Copy"

        let rowHeight = max(showCheckbox.frame.height, copyButton.frame.height)
        let fieldY = rowHeight + 8
        let fieldRect = NSRect(x: 0, y: fieldY, width: width, height: 24)

        secureField = NSSecureTextField(frame: fieldRect)
        plainField = NSTextField(frame: fieldRect)
        for field in [secureField, plainField] {
            field.stringValue = value
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.cell?.wraps = false
        }
        secureField.isHidden = revealed
        plainField.isHidden = !revealed

        showCheckbox.frame.origin = NSPoint(x: 0, y: round((rowHeight - showCheckbox.frame.height) / 2))
        copyButton.frame = NSRect(
            x: width - copyWidth,
            y: round((rowHeight - copyButton.frame.height) / 2),
            width: copyWidth,
            height: copyButton.frame.height
        )

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: fieldY + 24))

        showCheckbox.target = self
        showCheckbox.action = #selector(toggleReveal)
        copyButton.target = self
        copyButton.action = #selector(copyCode)

        addSubview(secureField)
        addSubview(plainField)
        addSubview(showCheckbox)
        addSubview(copyButton)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    @objc private func toggleReveal() {
        let fromField = activeField
        let current = fromField.stringValue
        let selectedRange = fromField.currentEditor()?.selectedRange
        isRevealed = (showCheckbox.state == .on)
        let toField = activeField
        toField.stringValue = current
        secureField.isHidden = isRevealed
        plainField.isHidden = !isRevealed
        if let window {
            window.makeFirstResponder(toField)
            if let editor = toField.currentEditor() {
                if let range = selectedRange, NSMaxRange(range) <= current.utf16.count {
                    editor.selectedRange = range
                } else {
                    editor.selectedRange = NSRange(location: current.utf16.count, length: 0)
                }
            }
        }
    }

    @objc private func copyCode() {
        let code = currentValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)

        copyButton.title = "Copied"
        resetCopy.schedule(after: 1.2) { [weak self] in self?.copyButton.title = "Copy" }
    }
}

final class ClosureItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", state: Bool = false, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        self.state = state ? .on : .off
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func run() { handler() }
}

private enum MenuIcon {
    case disconnected, connected, active

    private static let cache: [MenuIcon: NSImage] = [
        .disconnected: render(.disconnected),
        .connected: render(.connected),
        .active: render(.active),
    ]

    var image: NSImage { Self.cache[self]! }

    private static func render(_ state: MenuIcon) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { ctx.endTransparencyLayer() }

            let ink = NSColor.black.cgColor
            ctx.setStrokeColor(ink)
            ctx.setFillColor(ink)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let leftRect = CGRect(x: 1.2, y: 3.4, width: 8.6, height: 11.2)
            let rightRect = CGRect(x: 12.2, y: 3.4, width: 8.6, height: 11.2)
            let cr: CGFloat = 2.0
            let leftPath = CGPath(roundedRect: leftRect, cornerWidth: cr, cornerHeight: cr, transform: nil)
            let rightPath = CGPath(roundedRect: rightRect, cornerWidth: cr, cornerHeight: cr, transform: nil)

            if state == .active {
                ctx.saveGState()
                ctx.setAlpha(0.24)
                ctx.addPath(rightPath)
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.setLineWidth(1.4)
            ctx.addPath(leftPath)
            ctx.strokePath()

            if state == .disconnected {
                ctx.setAlpha(0.68)
                ctx.setLineDash(phase: 0, lengths: [2.2, 2.0])
            }
            ctx.addPath(rightPath)
            ctx.strokePath()
            ctx.restoreGState()

            if state == .connected || state == .active {
                ctx.saveGState()
                ctx.setLineWidth(1.25)
                ctx.setAlpha(state == .active ? 0.95 : 0.65)
                ctx.move(to: CGPoint(x: 3.8, y: 9.0))
                ctx.addLine(to: CGPoint(x: 9.4, y: 9.0))
                ctx.strokePath()
                if state == .active {
                    ctx.setLineWidth(1.05)
                    ctx.setAlpha(0.68)
                    ctx.move(to: CGPoint(x: 5.4, y: 11.4))
                    ctx.addLine(to: CGPoint(x: 9.4, y: 11.4))
                    ctx.move(to: CGPoint(x: 5.4, y: 6.6))
                    ctx.addLine(to: CGPoint(x: 9.4, y: 6.6))
                    ctx.strokePath()
                }
                ctx.restoreGState()
            }

            let cursor = CGMutablePath()
            cursor.move(to: CGPoint(x: 0, y: 0))
            cursor.addLine(to: CGPoint(x: 0, y: -8.8))
            cursor.addLine(to: CGPoint(x: 2.2, y: -6.8))
            cursor.addLine(to: CGPoint(x: 3.7, y: -9.8))
            cursor.addLine(to: CGPoint(x: 5.0, y: -9.2))
            cursor.addLine(to: CGPoint(x: 3.5, y: -6.2))
            cursor.addLine(to: CGPoint(x: 6.3, y: -6.2))
            cursor.closeSubpath()

            var xf = CGAffineTransform.identity
            switch state {
            case .disconnected:
                xf = xf.translatedBy(x: 3.7, y: 12.6).scaledBy(x: 0.72, y: 0.72)
            case .connected:
                xf = xf.translatedBy(x: 10.7, y: 13.5).scaledBy(x: 0.90, y: 0.90)
            case .active:
                xf = xf.translatedBy(x: 12.6, y: 13.7).scaledBy(x: 0.92, y: 0.92)
            }
            let cPath = cursor.copy(using: &xf)!

            if state != .disconnected {
                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.addPath(cPath)
                ctx.setLineWidth(2.2)
                ctx.setLineJoin(.round)
                ctx.strokePath()
                ctx.addPath(cPath)
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.addPath(cPath)
            ctx.fillPath()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Glide"
        return img
    }
}
