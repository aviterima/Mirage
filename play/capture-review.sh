#!/usr/bin/env bash
# Dedicated, throwaway CI emulator only. Never touch a phone or an existing installation.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
[[ "$(adb get-serialno)" == emulator-* ]]
[[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" == 1 || "$(adb shell getprop ro.boot.qemu | tr -d '\r')" == 1 ]]
package=com.erikaai.mirage
[[ -z "$(adb shell pm path "$package" | tr -d '\r')" ]] || exit 1
command -v ffprobe >/dev/null
mkdir review-evidence
cat > review-evidence/README.txt <<EOF
Mirage foreground service demonstrations, commit ${GITHUB_SHA}.
Android 14 emulator. Debug build, no map credentials, no map tiles, no checkout.
Automated taps exercise the actual app. Notifications are allowed at setup.
microphone: real dictation service, silent input. No voice or soundtrack captured.
journey: real location recording service, synthetic emulator GPS samples only.
simulation: a saved test pin and the Android mock location setting, not a real trip.
Only passing clips are included. Review visually before use. No upload to Play.
EOF
adb install -t android/app/build/outputs/apk/debug/app-debug.apk
adb install -t android/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb shell svc wifi disable
adb shell svc data disable
adb shell cmd location set-location-enabled true
adb shell settings put system show_touches 1
adb shell wm size 720x1520
adb shell wm density 300
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
sleep 3

work="$(mktemp -d)"
runner='' recorder='' feed=''
cleanup() {
  if [[ -n "$feed" ]]; then kill "$feed" 2>/dev/null || true; wait "$feed" || true; fi
  if [[ -n "$recorder" ]]; then
    adb shell pkill -INT -x screenrecord >/dev/null 2>&1 || true
    wait "$recorder" || true
  fi
  if [[ -n "$runner" ]]; then kill "$runner" 2>/dev/null || true; wait "$runner" || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
feed_gps() {
  # Synthetic ocean coordinates, never a user's route. Longitude first.
  for i in {1..180}; do
    adb emu geo fix "$(printf '0.20%04d' "$((i * 10))")" 0.20 0 >/dev/null
    sleep 1
  done
}
capture() {
  local name="$1" remote="/sdcard/Download/mirage-$1"
  adb shell pm clear "$package" >/dev/null || return 1
  adb shell pm grant "$package" android.permission.POST_NOTIFICATIONS || return 1
  if [[ "$name" == simulation ]]; then
    adb shell pm grant "$package" android.permission.ACCESS_COARSE_LOCATION || return 1
    adb shell pm grant "$package" android.permission.ACCESS_FINE_LOCATION || return 1
    adb shell appops set "$package" android:mock_location allow || return 1
  elif [[ "$name" == journey ]]; then
    feed_gps & feed=$!
  fi
  timeout 165 adb shell am instrument -w -e mirageReview yes -e class \
    "com.mirage.spike.PlayServiceEvidenceTest#$name" "$package.test/androidx.test.runner.AndroidJUnitRunner" \
    >"$work/$name.log" 2>&1 & runner=$!
  local ready=no
  for retry in {1..100}; do
    if adb shell test -f "$remote.ready"; then ready=yes; break; fi
    kill -0 "$runner" 2>/dev/null || break
    sleep 0.5
  done
  if [[ "$ready" == yes ]]; then
    timeout 155 adb shell screenrecord --bit-rate 4000000 --time-limit 145 "$remote.mp4" \
      >"$work/$name-video.log" 2>&1 & recorder=$!
    sleep 2
    adb shell touch "$remote.go" || true
  fi
  local result=0
  wait "$runner" || result=1
  runner=''
  if [[ -n "$recorder" ]]; then
    adb shell pkill -INT -x screenrecord >/dev/null 2>&1 || result=1
    wait "$recorder" || result=1
    recorder=''
  fi
  if [[ -n "$feed" ]]; then kill "$feed" 2>/dev/null || true; wait "$feed" || true; feed=''; fi
  if [[ "$result" != 0 || "$ready" != yes ]] || ! grep -Fq 'OK (1 test)' "$work/$name.log" || grep -q 'INSTRUMENTATION_FAILED' "$work/$name.log"; then
    tail -n 28 "$work/$name.log"
    if [[ -f "$work/$name-video.log" ]]; then tail -n 6 "$work/$name-video.log"; fi
    return 1
  fi
  adb pull "$remote.mp4" "$work/$name-original.mp4" >/dev/null || return 1
  # Android screenrecord may mux auxiliary timestamp/data streams. Keep just the
  # original video frames without re-encoding, audio or identifying metadata.
  ffmpeg -v error -nostdin -i "$work/$name-original.mp4" -map 0:v:0 -c:v copy \
    -map_metadata -1 -an -sn -dn -movflags +faststart "$work/$name.mp4" || return 1
  local streams seconds
  streams="$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "$work/$name.mp4")" || return 1
  seconds="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$work/$name.mp4")" || return 1
  echo "$name validated streams: $streams, seconds: $seconds"
  [[ "$streams" == video ]] && awk -v n="$seconds" 'BEGIN {exit !(n >= 8 && n < 145)}' || return 1
  mv "$work/$name.mp4" "review-evidence/$name.mp4" || return 1
}
failed=0
for name in microphone journey simulation; do
  if capture "$name"; then
    echo "$name passed" | tee -a review-evidence/README.txt
  else
    echo "$name failed, clip withheld" | tee -a review-evidence/README.txt
    failed=1
  fi
done
exit "$failed"
