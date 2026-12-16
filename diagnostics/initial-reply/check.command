#!/bin/bash
# Owner-run, first-reply-only Mac diagnostic. No iPhone deployment or configuration.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
phone='REPLACE_WITH_PAIRED_PHONE_NAME'
root="$(cd "$(dirname "$0")" && pwd -P)"
sourceFile="$root/MacCheck.swift"
expected='REPLACE_WITH_SOURCE_HASH'
stop() { printf '\n%s\n' "$1"; exit 1; }
echo "Mirage   •   Mac connection check"
echo "Leave USB unplugged. Keep the phone unlocked and on the same Wi-Fi as this Mac."
[ -f "$sourceFile" ] && [ ! -L "$sourceFile" ] && [ "$(shasum -a 256 "$sourceFile" | awk '{print $1}')" = "$expected" ] ||
    stop "MAC 1001 — Keep the original two files together."
if ! xcrun --find devicectl >/dev/null 2>&1; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
xcrun --find devicectl >/dev/null 2>&1 || stop "MAC 1002 — Xcode device tools are unavailable."
work=$(mktemp -d "${TMPDIR:-/tmp}/MirageCheck.XXXXXXXX")
cleanup() { rm -f "$work/phone.json" "$work/compare" "$work/MacCheck.swift"; rmdir "$work" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cp "$sourceFile" "$work/MacCheck.swift"
[ "$(shasum -a 256 "$work/MacCheck.swift" | awk '{print $1}')" = "$expected" ] || stop "MAC 1001 — The check file changed."
echo "Building a temporary Mac check with Xcode. The phone app stays unchanged."
xcrun swiftc -swift-version 5 "$work/MacCheck.swift" -o "$work/compare" >/dev/null 2>&1 ||
    stop "MAC 1003 — Xcode could not build the Mac check."
echo "Checking the paired iPhone over Wi-Fi..."
xcrun devicectl device info details --device "$phone" --timeout 30 --json-output "$work/phone.json" >/dev/null 2>&1 ||
    stop "MAC 1004 — Xcode could not reach the paired iPhone."
xcrun devicectl device info ddiServices --device "$phone" --timeout 30 >/dev/null 2>&1 ||
    stop "MAC 1005 — Xcode could not reach the developer services."
echo "Xcode responded. Look for the iPhone Wi-Fi address window."
"$work/compare" "$work/phone.json" 2>/dev/null || stop "MAC 1006 — The Mac check stopped."
