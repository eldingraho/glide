# Glide

Share one mouse and keyboard between two Macs on the same Wi-Fi, even when they use different Apple IDs. Push the cursor past a screen edge and it moves to the other Mac, with the keyboard following it.

Glide is a menu bar app. Install it on both Macs.

## Requirements
- Two Macs with Apple silicon, on the same network
- Bluetooth (optional), to pair the Macs or find each other when the network blocks Bonjour

## Install (on both Macs)
```sh
curl -fL https://github.com/eldingraho/glide/releases/latest/download/Glide.zip -o /tmp/Glide.zip \
  && ditto -x -k /tmp/Glide.zip /Applications && open /Applications/Glide.app
```
Glide isn't notarized. Downloading with `curl` rather than a browser avoids the "unidentified developer" block.

## Set up
1. Allow **Accessibility** when asked (System Settings → Privacy & Security → Accessibility). Glide starts working within a couple of seconds, with no relaunch.
2. Allow **Local Network** access when asked.
3. Pair the Macs. Either choose **Pair Nearby Mac…** on both and confirm the 6-digit code, or enter the **same pairing code** on both: the first Mac suggests one, type it on the other.
4. Choose **Arrange Displays…** and drag the other Mac to where it sits on your desk. (Or skip this and push the cursor through the edge that faces the other Mac; Glide learns it.)

Press **⌃⌥⌘L** at any time to jump to the other Mac and back.

If the Macs don't find each other, use **Connect to Address…** or turn on **Find Other Mac with Bluetooth** in the menu.

## Updates
Glide updates itself from GitHub releases and keeps its permissions across updates. To install updates by hand, turn off **Install Updates Automatically** in the menu.

## Build from source
```sh
./build.sh                      # → build/Glide.app
cp -R build/Glide.app /Applications/
```
Ad-hoc signed builds lose the Accessibility grant on every rebuild. To keep it, create a self-signed code-signing certificate named **Glide Dev** in Keychain Access (Certificate Assistant → Create a Certificate…, Identity Type "Self Signed Root", Certificate Type "Code Signing"); `build.sh` uses it automatically.

Switching from a self-built app to a release build (or back) asks for Accessibility again: remove the old Glide entry from the Accessibility list, then allow the new one.
