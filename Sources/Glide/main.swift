import AppKit

if CommandLine.arguments.contains("--geotest") { GeoTest.run() }
if CommandLine.arguments.contains("--bleprobe") { BLEProbe.run() }
if CommandLine.arguments.contains("--sectest") { SecTest.run() }
if CommandLine.arguments.contains("--reltest-session") { RelTestSession.run() }
if CommandLine.arguments.contains("--reltest-input") { RelTestInput.run() }
if CommandLine.arguments.contains("--uitest") { UITest.run() }
if CommandLine.arguments.contains("--nettest") {
    NetTest.run(badPSK: CommandLine.arguments.contains("--bad-psk"),
                legacyPeer: CommandLine.arguments.contains("--legacy-peer"),
                legacyDialer: CommandLine.arguments.contains("--legacy-dialer"),
                udpBlocked: CommandLine.arguments.contains("--udp-blocked"),
                legacyUDP: CommandLine.arguments.contains("--legacy-udp"),
                bleCandidate: CommandLine.arguments.contains("--ble-candidate"))
}

// Only Glide.app may run as the app. A bare binary (outside the bundle) has no bundle ID, so it
// can't reach the Keychain item or Accessibility grant, and would compete with the real app.
guard Bundle.main.bundleIdentifier == "com.personal.glide" else {
    FileHandle.standardError.write(Data("Glide: run Glide.app, not the bare binary (test flags: --geotest, --sectest, --reltest-input, --reltest-session, --uitest, --bleprobe, --nettest [--bad-psk | --legacy-peer | --legacy-dialer | --udp-blocked | --legacy-udp | --ble-candidate])\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
