#!/usr/bin/env bash
# Run from a private release machine with a JDK, Android SDK and full checkout.
# The JDK asks for passwords directly. Do not pass them as arguments.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root/android"
: "${MIRAGE_UPLOAD_KEYSTORE:?Set the absolute path of the private upload keystore}"
: "${MIRAGE_UPLOAD_ALIAS:?Set the upload key alias}"
: "${MAPS_API_KEY:?Supply the package-restricted Maps SDK key}"
[[ "$MIRAGE_UPLOAD_KEYSTORE" == /* && -f "$MIRAGE_UPLOAD_KEYSTORE" && -r "$MIRAGE_UPLOAD_KEYSTORE" && "$MIRAGE_UPLOAD_KEYSTORE" != *debug.keystore && "$MIRAGE_UPLOAD_ALIAS" != androiddebugkey ]] || {
  echo "Choose a readable Play upload keystore and alias." >&2
  exit 1
}
case "${MIRAGE_DIRECT_PREVIEW-0}" in
  1)
    [[ -z "${MIRAGE_API_BASE:-}" ]] || {
      echo "Unset MIRAGE_API_BASE for a direct preview." >&2
      exit 1
    }
    export MIRAGE_API_BASE=""
    echo "Direct preview uses the existing Google Maps quota. Verify key restrictions before distribution."
    ;;
  0)
    : "${MIRAGE_API_BASE:?Set an HTTPS test gateway or explicitly choose MIRAGE_DIRECT_PREVIEW=1}"
    python3 - <<'PY'
import os, re
from urllib.parse import urlsplit

def valid_gateway(value):
    if not re.fullmatch(r"https://[a-zA-Z0-9.-]+(?::[0-9]{1,5})?(?:/[-a-zA-Z0-9._~]+)*/?", value):
        return False
    url = urlsplit(value)
    try:
        if url.port == 0:
            return False
    except ValueError:
        return False
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    return (all(re.fullmatch(label, part) for part in url.hostname.split("."))
            and not {".", ".."}.intersection(url.path.split("/")))

if not valid_gateway(os.environ["MIRAGE_API_BASE"]):
    raise SystemExit("Use a valid HTTPS test gateway without credentials, queries or fragments.")
PY
    ;;
  *)
    echo "MIRAGE_DIRECT_PREVIEW must be 1 for direct access or 0 for a test gateway." >&2
    exit 1
    ;;
esac
if [[ -f local.properties ]] && grep -Eq '^[[:space:]]*MAPS_API_KEY[[:space:]]*[:=]' local.properties; then
  echo "A local.properties key would override the release Maps key. Use a clean checkout." >&2
  exit 1
fi
command -v jarsigner >/dev/null || { echo "Install a full JDK with jarsigner." >&2; exit 1; }
output=app/build/outputs/bundle/release
target="$output/mirage-closed-preview.aab"
[[ ! -e "$target" ]] || { echo "Move the previous signed bundle first." >&2; exit 1; }
bash ./gradlew --no-daemon -PplayCheckout=false -PexperimentalLanguageModel=false \
  :app:testDebugUnitTest :app:lintRelease :app:bundleRelease
input="$output/app-release.aab"
[[ -s "$input" ]] || { echo "Missing release bundle." >&2; exit 1; }
python3 ../play/check-preview.py "$input"
python3 - <<'PY'
import os
from pathlib import Path

config = Path("app/build/generated/source/buildConfig/release/com/mirage/spike/BuildConfig.java").read_text()
for field in ("MAPS_API_KEY", "MIRAGE_API_BASE"):
    if f'String {field} = "{os.environ[field]}";' not in config:
        raise SystemExit(f"Unexpected {field} configuration. Check the selected preview mode and rebuild.")
PY
work="$(mktemp -d "$output/sign.XXXXXXXX")"
trap 'rm -f "$work/pilot.aab"; rmdir "$work"' EXIT
jarsigner -keystore "$MIRAGE_UPLOAD_KEYSTORE" -signedjar "$work/pilot.aab" "$input" "$MIRAGE_UPLOAD_ALIAS"
jarsigner -verify "$work/pilot.aab"
mv "$work/pilot.aab" "$target"
echo "Closed preview bundle created at $PWD/$target"
echo "Confirm the upload certificate and check the app in an internal test before closed distribution."
