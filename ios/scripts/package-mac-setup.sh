#!/usr/bin/env bash
# Build on a maintainer's Apple-silicon Mac or the macOS Actions runner.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-}"
case "$MODE" in
  --dry-run|--signed-companion|--signed-release-testing) ;;
  *) echo 'Choose --dry-run, --signed-companion, or --signed-release-testing.' >&2; exit 2 ;;
esac
[[ $# == 1 && "$(uname -s)" == Darwin ]] || { echo 'A macOS builder is required.' >&2; exit 2; }
OUT="$ROOT/build/MacSetup"
[[ ! -e "$OUT" ]] || { echo 'Use a fresh build/MacSetup directory.' >&2; exit 2; }
mkdir -p "$OUT"
PRIVATE="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mirage-mac.XXXXXX")"
trap 'rm -rf -- "$PRIVATE"' EXIT
APP="$PRIVATE/Prepare This iPhone.app"
CONTENTS="$APP/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources"
TARGET=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=13.0
export CARGO_TARGET_DIR="$ROOT/build/MacSetupRust"
MANIFEST="$ROOT/MacSetup/usb/Cargo.toml"
SOURCE="$(git -C "$ROOT" rev-parse HEAD)"
if [[ "$MODE" != --dry-run ]]; then
  git -C "$ROOT" diff --quiet HEAD -- . || { echo 'Sign the committed iOS source revision.' >&2; exit 1; }
  [[ -z "$(git -C "$ROOT" ls-files --others --exclude-standard -- .)" ]] || { echo 'Untracked iOS input found.' >&2; exit 1; }
  : "${MIRAGE_MAC_DEVELOPER_ID:?Specify a Developer ID Application signing identity.}"
  [[ "$MIRAGE_MAC_DEVELOPER_ID" == 'Developer ID Application: '* ]] || { echo 'A Developer ID Application certificate is required.' >&2; exit 2; }
  : "${MIRAGE_MAC_NOTARY_PROFILE:?Configure the notarytool keychain profile.}"
fi
if [[ "$MODE" == --signed-release-testing ]]; then
  IPA="$ROOT/build/Distribution/Export/Mirage.ipa"
  RECEIPT="$ROOT/build/Distribution/signing-validation.json"
  VERSION="$(ruby -ryaml -e 'print YAML.load_file(ARGV[0]).fetch("targets").fetch("Mirage").fetch("settings").fetch("base").fetch("MARKETING_VERSION")' "$ROOT/project.yml")"
  python3 "$ROOT/MacSetup/verify-setup-input.py" "$IPA" "$RECEIPT" "$SOURCE" "$VERSION"
  cp "$IPA" "$CONTENTS/Resources/Mirage.ipa"
fi
rustup target add --toolchain 1.90.0 "$TARGET"
cargo +1.90.0 test --locked --manifest-path "$MANIFEST"
cargo +1.90.0 build --locked --manifest-path "$MANIFEST" --target "$TARGET" --release
cp "$CARGO_TARGET_DIR/$TARGET/release/mirage-usb-setup" "$CONTENTS/Helpers/"
cargo +1.90.0 metadata --locked --manifest-path "$MANIFEST" --format-version 1 --filter-platform "$TARGET" |
  python3 "$ROOT/MacSetup/notices.py" > "$CONTENTS/Resources/Third-Party Notices.txt"
cp "$ROOT/scripts/prepare-developer-image.sh" "$CONTENTS/Resources/"
cp "$ROOT/MacSetup/Info.plist" "$CONTENTS/Info.plist"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  "$ROOT/MacSetup/PreparePhone.swift" -o "$CONTENTS/MacOS/PreparePhone"
plutil -lint "$CONTENTS/Info.plist" >/dev/null
lipo "$CONTENTS/MacOS/PreparePhone" -verify_arch arm64
lipo "$CONTENTS/Helpers/mirage-usb-setup" -verify_arch arm64
if [[ "$MODE" == --dry-run ]]; then
  codesign --force --sign - "$CONTENTS/Helpers/mirage-usb-setup"
  codesign --force --sign - "$APP"
  codesign --verify --strict --deep "$APP"
  mv "$APP" "$OUT/"
  echo 'Local compile and bundle checks passed. This development build is not a recipient package.'
  exit 0
fi
sign=(codesign --force --options runtime --timestamp --sign "$MIRAGE_MAC_DEVELOPER_ID")
notary_args=(--keychain-profile "$MIRAGE_MAC_NOTARY_PROFILE")
if [[ -n "${MIRAGE_MAC_KEYCHAIN:-}" ]]; then
  sign+=(--keychain "$MIRAGE_MAC_KEYCHAIN")
  notary_args+=(--keychain "$MIRAGE_MAC_KEYCHAIN")
fi
"${sign[@]}" "$CONTENTS/Helpers/mirage-usb-setup"
"${sign[@]}" "$APP"
codesign --verify --deep --strict "$APP"
ditto -c -k --keepParent "$APP" "$PRIVATE/notary.zip"
xcrun notarytool submit "$PRIVATE/notary.zip" "${notary_args[@]}" --wait --output-format json > "$PRIVATE/status.json"
python3 - "$PRIVATE/status.json" <<'PY'
import json, sys
if json.load(open(sys.argv[1])).get('status') != 'Accepted':
    raise SystemExit('Apple notarization did not accept this build.')
PY
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/Prepare-This-iPhone.zip"
mkdir "$PRIVATE/reopened"
ditto -x -k "$OUT/Prepare-This-iPhone.zip" "$PRIVATE/reopened"
REOPENED="$PRIVATE/reopened/Prepare This iPhone.app"
codesign --verify --strict --deep "$REOPENED"
xcrun stapler validate "$REOPENED"
spctl --assess --type execute "$REOPENED"
if [[ "$MODE" == --signed-release-testing ]]; then
  cmp "$IPA" "$REOPENED/Contents/Resources/Mirage.ipa"
fi
python3 - "$OUT" "$SOURCE" "$MODE" <<'PY'
import hashlib, json, pathlib, sys
out = pathlib.Path(sys.argv[1]); package = out / 'Prepare-This-iPhone.zip'
receipt = {'schema': 1, 'source_commit': sys.argv[2], 'mode': sys.argv[3][2:],
           'mac_signature_verified': True, 'notarized_and_stapled': True,
           'package_sha256': hashlib.sha256(package.read_bytes()).hexdigest(),
           'package_bytes': package.stat().st_size, 'hardware_tested': False}
(out / 'mac-validation.json').write_text(json.dumps(receipt, indent=2) + '\n')
PY
