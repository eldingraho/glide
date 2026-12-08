# Working on Glide

## Build
```sh
./build.sh                      # → build/Glide.app (Apple silicon / arm64)
swift build -c release          # just the binary, for running tests
```
See the README for the **Glide Dev** signing certificate, which keeps the Accessibility grant across rebuilds.

Only `Glide.app` runs as the app. The bare binary only runs with a test flag and refuses to start without one, so it can't compete with the real app for the Keychain or Accessibility.

## Tests
```sh
.build/release/Glide --geotest            # edges, corners, multi-monitor arrangements, snapping, wire format
.build/release/Glide --sectest            # Keychain, event allow-list, update checks, BLE beacon and pairing crypto/state machines
.build/release/Glide --reltest-session    # outer-corner dead zones, display wake throttling, lock / screen saver / user switching
.build/release/Glide --reltest-input      # input edge cases and event-tap recovery
.build/release/Glide --uitest             # springs, overlay feedback
.build/release/Glide --nettest            # discovery, TLS/DTLS, both directions, junk-connection resistance, RTT
.build/release/Glide --nettest --bad-psk        # mismatched codes are attempted and rejected
.build/release/Glide --nettest --legacy-peer    # a Mac on an older release still connects (old Mac listens)
.build/release/Glide --nettest --legacy-dialer  # same, with the old Mac dialling
.build/release/Glide --nettest --udp-blocked    # pointer motion falls back to TCP
.build/release/Glide --nettest --legacy-udp     # DTLS with an older Mac's cipher suites
.build/release/Glide --nettest --ble-candidate  # BLE-paired code, candidate handoff (Bonjour off), TLS-exporter beacon keys
.build/release/Glide --bleprobe           # CoreBluetooth advertising/scanning hardware probe (10 s; never touches the pairing Keychain)
```
The tests use a private Bonjour service, so they never touch a running Glide. `--nettest` binds fixed loopback ports, so run only one at a time (for example, wrap it in `lockf -k /tmp/glide-nettest.lock`).

Input capture and injection can only be tested by hand on two Macs.

### Hand-testing multiple monitors
Update **both** Macs if the protocol version changed. Open **Arrange Displays…** on one Mac, then:
1. Stack a monitor above a laptop, or place one beside it. Only edges that actually touch the other Mac should turn green. Push through each green edge and back.
2. Drag the other Mac so it touches only part of an edge. The cursor should cross only along the green stretch and land at the matching height.
3. Give the other Mac two displays. You should enter the display that faces you, not necessarily its main one.
4. Plug in or unplug a monitor on the side facing the other Mac. On both Macs, the other Mac should move out (or back in) and the green edge should follow.
5. Choose **Forget Arrangement**, then push through an edge. Glide should learn the arrangement, centred where you pushed.

## Compatibility
Keep transport changes backward-compatible for at least one release. If the TLS handshake fails, the hello message never arrives, so the protocol-version check that triggers an auto-update never runs. A peer on the older release then stays stuck until its next update check, which runs every 6 hours.

## Releasing
```sh
./scripts/release.sh 1.0.6                             # builds, signs, tests, tags, and publishes to GitHub Releases
./scripts/release.sh 1.0.6 --dry-run                   # build, sign, and test without tagging or publishing
./scripts/release.sh 1.0.7-beta.1 --prerelease         # publish a pre-release (ignored by auto-update)
./scripts/release.sh 1.0.6 --notes-file notes.md       # attach custom release notes
```

One-time setup:
1. Import the **Glide Release** code-signing `.p12` into your Keychain: `security import <cert.p12> -T /usr/bin/codesign`
2. Save the base64 Ed25519 update-signing private key to `~/.config/glide/update.key` (`chmod 600`), or set `GLIDE_UPDATE_KEY=...` in the environment. To make a new key pair, run `swift scripts/updatekey.swift generate <file>` and put the new public key in `Updater.swift`. Ship that change in a release signed with the *old* key first.
3. Log in to `gh` (`gh auth login`).

The GitHub Actions **Release** workflow is a manual `workflow_dispatch` fallback (secrets `SIGNING_CERT_P12`, `SIGNING_CERT_PASSWORD`, `UPDATE_SIGNING_KEY`), so tags pushed by `scripts/release.sh` don't trigger a duplicate run.

### How updates are verified
Glide checks the latest GitHub release at launch, every 6 hours, and right away when the other Mac reports a different protocol version. It downloads the update (at most 50 MB), checks its Ed25519 signature against the key built into the app, checks that the new app is signed by the Glide Release certificate (or the running app's own certificate), and relaunches into it. It doesn't install while either Mac is controlling the other.

## Source layout
`Sources/Glide/`
- `Controller.swift`: source and target state machines
- `Link.swift`: Bonjour, TLS-PSK (ECDHE), DTLS
- `Input.swift`: event tap, injection, cursor hiding
- `Layout.swift`: the two-Mac arrangement: crossing, landing, snapping
- `Displays.swift`: this Mac's displays, edge geometry before arranging
- `Wire.swift`: protocol
- `ArrangeWindow.swift`, `PairNearbyWindow.swift`, `Overlay.swift`, `Spring.swift`: UI and animation
- `AppDelegate.swift`, `Settings.swift`: menu bar and preferences
- `Diagnostics.swift`, `Log.swift`: structured logging, crossing ring buffer, diagnostics snapshot, Secure Input & Universal Control checks
- `Updater.swift`, `BoundedDownloadDelegate.swift`: self-update from GitHub releases
- `Keychain.swift`: pairing code storage
- `BLEBeacon.swift`, `BLEPairing.swift`, `BLEDiscovery.swift`, `LocalEndpoints.swift`: BLE beacon crypto, X25519 + SAS pairing, CoreBluetooth adapter, LAN address selection
- `*Test*.swift`: the self-tests above

## Lower latency
- Use 5/6 GHz Wi-Fi with a strong signal. The menu shows the median, 95th percentile and maximum one-way latency.
- To cut jitter, try **Peer-to-Peer Wi-Fi (AWDL)** in the menu, or turn AWDL off with `sudo ifconfig awdl0 down` (this breaks AirDrop until `sudo ifconfig awdl0 up` or a reboot).
