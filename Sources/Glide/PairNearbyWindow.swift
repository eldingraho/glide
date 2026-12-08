import AppKit

final class PairNearbyWindowController: NSWindowController, NSWindowDelegate {
    private let ble: BLEDiscovery
    private let hasExistingCode: () -> Bool

    private let headerLabel = NSTextField(wrappingLabelWithString: "")
    private let replaceWarning = NSTextField(wrappingLabelWithString: "")
    private let listStack = NSStackView()
    private let listScroll = NSScrollView()

    private let codeBox = NSStackView()
    private let codeLabel = NSTextField(labelWithString: "")
    private let codePrompt = NSTextField(wrappingLabelWithString: "")
    private let matchButton = NSButton(title: "They Match", target: nil, action: nil)
    private let mismatchButton = NSButton(title: "Don't Match", target: nil, action: nil)

    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)

    init(ble: BLEDiscovery, hasExistingCode: @escaping () -> Bool) {
        self.ble = ble
        self.hasExistingCode = hasExistingCode

        let w = NSWindow.makeContentWindow(title: "Pair Nearby Mac", size: NSSize(width: 420, height: 320),
                                           styleMask: [.titled, .closable])
        super.init(window: w)
        w.delegate = self

        setupUI(in: w)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    private func setupUI(in w: NSWindow) {
        headerLabel.font = .systemFont(ofSize: 13)
        headerLabel.textColor = .labelColor

        replaceWarning.font = .systemFont(ofSize: 11)
        replaceWarning.textColor = .systemOrange
        replaceWarning.stringValue = "Pairing replaces your current pairing code. Any Mac using the old code will disconnect."

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(listStack)
        NSLayoutConstraint.activate(listStack.constraintsPinning(to: docView, inset: 8))

        listScroll.hasVerticalScroller = true
        listScroll.borderType = .bezelBorder
        listScroll.documentView = docView
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        codePrompt.font = .systemFont(ofSize: 12)
        codePrompt.textColor = .secondaryLabelColor
        codePrompt.alignment = .center

        codeLabel.font = .monospacedDigitSystemFont(ofSize: 34, weight: .bold)
        codeLabel.alignment = .center

        // Neither button gets keyEquivalent = "\r" so pressing Return cannot accidentally approve.
        matchButton.bezelStyle = .rounded
        matchButton.keyEquivalent = ""
        matchButton.target = self
        matchButton.action = #selector(didTapMatch)

        mismatchButton.bezelStyle = .rounded
        mismatchButton.keyEquivalent = ""
        mismatchButton.target = self
        mismatchButton.action = #selector(didTapMismatch)

        let codeButtons = NSStackView.row([mismatchButton, matchButton], spacing: 12)

        codeBox.orientation = .vertical
        codeBox.alignment = .centerX
        codeBox.spacing = 10
        codeBox.addArrangedSubview(codePrompt)
        codeBox.addArrangedSubview(codeLabel)
        codeBox.addArrangedSubview(codeButtons)
        codeBox.isHidden = true

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor

        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(didTapClose)

        let footer = NSStackView.row([statusLabel, NSView(), closeButton], alignment: .centerY)

        let rows = [headerLabel, replaceWarning, listScroll, codeBox, footer]
        w.setPinnedContent(.windowColumn(rows), fullWidth: rows,
                           extra: [docView.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor)])
    }

    func show() {
        replaceWarning.isHidden = !hasExistingCode()
        present()
        ble.openPairingWindow()
    }

    func update(state: BLEDiscovery.PairingUIState) {
        dispatchPrecondition(condition: .onQueue(.main))
        switch state {
        case .closed:
            apply(header: "Open Pair Nearby Mac on both Macs to pair over Bluetooth.", status: "")
        case let .scanning(peers):
            apply(header: "Open \"Pair Nearby Mac…\" on your other Mac. Nearby Macs appear below:",
                 status: peers.isEmpty ? "Searching over Bluetooth…" : "Choose your other Mac.", list: true)
            rebuildPeerList(peers)
        case let .connecting(peerName):
            apply(header: "Pairing with \(peerName)…", status: "Exchanging keys over Bluetooth…")
        case let .comparing(sas, peerName):
            apply(header: "Confirm pairing with \(peerName)", status: "Click \"They Match\" on both Macs.", code: true)
            codePrompt.stringValue = "Make sure this 6-digit code matches the code shown on \(peerName):"
            codeLabel.stringValue = sas
            matchButton.isEnabled = true
            mismatchButton.isEnabled = true
        case let .waitingPeerConfirm(sas, peerName):
            apply(header: "Confirm pairing with \(peerName)", status: "Waiting for the other Mac…", code: true)
            codePrompt.stringValue = "Waiting for confirmation on \(peerName)…"
            codeLabel.stringValue = sas
            matchButton.isEnabled = false
            mismatchButton.isEnabled = true
        case let .completed(peerName):
            apply(header: "Paired with \(peerName) ✓", status: "Connecting over the network…")
        case let .failed(message):
            apply(header: "Pairing did not complete", status: message)
        }
    }

    private func apply(header: String, status: String, list: Bool = false, code: Bool = false) {
        headerLabel.stringValue = header
        listScroll.isHidden = !list
        codeBox.isHidden = !code
        statusLabel.stringValue = status
    }

    private func rebuildPeerList(_ peers: [BLEDiscovery.NearbyPeer]) {
        for v in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        if peers.isEmpty {
            let empty = NSTextField(labelWithString: "No Macs in pairing mode found nearby yet.")
            empty.textColor = .secondaryLabelColor
            listStack.addArrangedSubview(empty)
            return
        }
        for peer in peers {
            let signal = Self.signalBars(rssi: peer.rssi)
            let name = NSTextField(labelWithString: "\(peer.name)  \(signal)")
            name.lineBreakMode = .byTruncatingTail
            let btn = PeerPairButton(title: "Pair", peerID: peer.id) { [weak self] id in
                self?.ble.startPairing(with: id)
            }
            btn.bezelStyle = .rounded
            let row = NSStackView.row([name, NSView(), btn], alignment: .centerY)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    private static func signalBars(rssi: Int) -> String {
        if rssi >= -50 { return "●●●" }
        if rssi >= -62 { return "●●○" }
        return "●○○"
    }

    func windowWillClose(_ notification: Notification) {
        ble.closePairingWindow()
    }

    @objc private func didTapMatch() {
        ble.confirmPairingCodeMatch()
    }

    @objc private func didTapMismatch() {
        ble.rejectPairingCodeMatch()
    }

    @objc private func didTapClose() {
        close()
    }
}

private final class PeerPairButton: NSButton {
    private let peerID: UUID
    private let handler: (UUID) -> Void

    init(title: String, peerID: UUID, handler: @escaping (UUID) -> Void) {
        self.peerID = peerID
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        self.target = self
        self.action = #selector(fire)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { handler(peerID) }
}
