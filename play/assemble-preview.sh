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
: "${MIRAGE_API_BASE:?Supply the HTTPS URL of the non-billing test gateway}"
[[ -r "$MIRAGE_UPLOAD_KEYSTORE" && "$MIRAGE_UPLOAD_KEYSTORE" != *debug.keystore && "$MIRAGE_UPLOAD_ALIAS" != androiddebugkey ]] || {
  echo "Choose a readable Play upload keystore and alias." >&2
  exit 1
}
[[ "$MIRAGE_API_BASE" =~ ^https://[[:alnum:].-]+(:[0-9]+)?(/[-[:alnum:]._~]*)*$ ]] || {
  echo "Use an HTTPS gateway without credentials or query parameters." >&2
  exit 1
}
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
work="$(mktemp -d "$output/sign.XXXXXXXX")"
trap 'rm -f "$work/pilot.aab"; rmdir "$work"' EXIT
jarsigner -keystore "$MIRAGE_UPLOAD_KEYSTORE" -signedjar "$work/pilot.aab" "$input" "$MIRAGE_UPLOAD_ALIAS"
jarsigner -verify "$work/pilot.aab"
mv "$work/pilot.aab" "$target"
echo "Closed preview bundle created at $PWD/$target"
echo "Confirm the upload certificate and check the app in an internal test before closed distribution."
