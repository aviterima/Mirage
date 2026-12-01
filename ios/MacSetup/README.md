# Prepare This iPhone

The Apple-silicon Mac application installs a recipient-registered Mirage build and prepares its local Remote Pairing record through the owner’s trusted USB connection. An alternate build prepares a copy of Mirage already installed through a developer or distribution channel. The source and an unsigned build require maintainer tools. A signed recipient package opens from Finder on macOS 13 or later.

## Using a signed private package

1. On the Mac, download your private **Prepare-This-iPhone.zip** and double-click it. Open **Prepare This iPhone**.
2. Connect one unlocked iPhone with a data cable. In Finder, select the phone under **Locations**. Approve **Trust** on the Mac and iPhone if requested. The device passcode is entered only on the iPhone.
3. Click **Install Mirage and Prepare**. A companion-only package shows **Prepare This iPhone** and expects Mirage to be installed already. The Mac can use compatible, installed Xcode device support to prepare Apple's developer image. If the phone requests Developer Mode, follow Settings → Privacy & Security → Developer Mode, finish the restart, and retry.
4. Open Mirage on the phone and check its USB setup import. A successful transfer supplies pairing. Follow Mirage's on-phone setup for the tunnel and test a point in Apple Maps. Restarting the iPhone may require a fresh developer image. Test untethered operation on the intended iOS build before delivery.

## Building and distributing

The existing **iPhone signed distribution preparation** workflow runs a Mac compile, native helper test, and bundle check in `dry-run`. An operator can dispatch `release-testing` with `mac_setup` enabled. The existing iOS signing and private URL inputs still apply. The additional secrets are `MIRAGE_MAC_P12_BASE64`, `MIRAGE_MAC_P12_PASSWORD`, `MIRAGE_MAC_DEVELOPER_ID` (Developer ID Application identity), `MIRAGE_NOTARY_P8_BASE64`, `MIRAGE_NOTARY_KEY_ID`, and `MIRAGE_NOTARY_ISSUER_ID`. The workflow signs the helper and bundle, submits to Apple for notarization, staples Apple's ticket, reopens and verifies the ZIP, and transfers the ZIP to the private destination. The recipient's IPA stays inside the Mac app. Distribute the verified ZIP via the private download link after hardware acceptance. A TestFlight invitation requires a separate App Store Connect upload and Apple processing.

On a configured Apple-silicon build Mac with Rust 1.90 and Xcode, use `bash ios/scripts/package-mac-setup.sh --dry-run` for local verification. For a private signed installer, run `--signed-release-testing` against the signed pipeline’s `ios/build/Distribution/Export/Mirage.ipa` and `signing-validation.json` from the same source commit. Set `MIRAGE_MAC_DEVELOPER_ID` and `MIRAGE_MAC_NOTARY_PROFILE` to the Developer ID certificate name and configured notarytool keychain profile. `--signed-companion` builds a separately notarized setup utility for an existing Mirage installation. All modes use `ios/build/MacSetup` as a new output directory.

## USB transfer and acceptance

The Rust helper uses the same pinned `idevice` revision as the iPhone bridge. It selects one local USB device, requests the OS-authorized Mirage Documents container, pairs using the device's already trusted development service, and verifies the new record on a separate connection. It writes the record directly into Mirage's shared Documents directory over USB. The final `MirageSetup.mobiledevicepairing` becomes visible after a completed write and rename. The iOS app must consume it into protected app storage and remove it. Disconnecting the cable mid-transfer may leave `MirageSetup.pending`, which is discarded on the next successful connection. Debug protocol tracing is compiled out, and the Mac app neither saves the record nor displays it. Pairing is unavailable until the owner trusts the computer.

A release acceptance run should start with the actual private ZIP on the target Mac, confirm Gatekeeper opens it, and exercise first install, an upgrade retaining existing plans, denied trust, unplug/retry, pairing import on the phone, Mac disconnection, a point and route in Apple Maps, stop/reset, and an iPhone reboot. The host-only test covers unambiguous USB device selection. Python tests cover receipt, integrity, expiry, and package substitution. Local build checks do not establish iOS 26.6.2 hardware acceptance.

[Apple Developer ID distribution](https://developer.apple.com/developer-id/) · [USB pairing service](https://github.com/jkcoxson/idevice/blob/26a28f6a46b5d85a28043c2e62febfa394c8b0a6/tools/src/remotepairing_lockdown.rs)
