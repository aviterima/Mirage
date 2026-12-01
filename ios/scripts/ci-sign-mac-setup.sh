#!/usr/bin/env bash
# Optional private release-testing dispatch on an ephemeral hosted macOS builder.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
for name in MIRAGE_MAC_P12_BASE64 MIRAGE_MAC_P12_PASSWORD MIRAGE_MAC_DEVELOPER_ID MIRAGE_NOTARY_P8_BASE64 MIRAGE_NOTARY_KEY_ID MIRAGE_NOTARY_ISSUER_ID; do
  [[ -n "${!name:-}" ]] || { echo 'Mac signing and notary credentials are incomplete.' >&2; exit 1; }
done
PRIVATE="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mirage-mac-signing.XXXXXX")"
export MIRAGE_MAC_KEYCHAIN="$PRIVATE/setup.keychain-db"
export MIRAGE_MAC_NOTARY_PROFILE=mirage-setup
trap 'security delete-keychain "$MIRAGE_MAC_KEYCHAIN" >/dev/null 2>&1 || true; rm -rf -- "$PRIVATE"' EXIT
python3 - "$PRIVATE" <<'PY'
import base64, os, pathlib, sys
for key, name in [('MIRAGE_MAC_P12_BASE64', 'sign.p12'), ('MIRAGE_NOTARY_P8_BASE64', 'notary.p8')]:
    (pathlib.Path(sys.argv[1]) / name).write_bytes(base64.b64decode(os.environ[key], validate=True))
PY
KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$MIRAGE_MAC_KEYCHAIN"
security set-keychain-settings -lut 3600 "$MIRAGE_MAC_KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$MIRAGE_MAC_KEYCHAIN"
security import "$PRIVATE/sign.p12" -k "$MIRAGE_MAC_KEYCHAIN" -P "$MIRAGE_MAC_P12_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$MIRAGE_MAC_KEYCHAIN" >/dev/null
xcrun notarytool store-credentials "$MIRAGE_MAC_NOTARY_PROFILE" --keychain "$MIRAGE_MAC_KEYCHAIN" \
  --key "$PRIVATE/notary.p8" --key-id "$MIRAGE_NOTARY_KEY_ID" --issuer "$MIRAGE_NOTARY_ISSUER_ID" >/dev/null
bash "$ROOT/scripts/package-mac-setup.sh" --signed-release-testing
