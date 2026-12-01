#!/bin/bash
# Invoked with the UDID of the unlocked iPhone previously selected over USB.
# CoreDevice selects and personalizes Apple's own developer image.
set -u

plist_value() {
  /usr/bin/plutil -extract "$1" raw -expect "$2" -o - "$3" 2>/dev/null
}

device_state() {
  local file="$1" wanted="$2" count i prefix udid transport paired ready
  local matches=0 state=unavailable
  count=$(plist_value result.devices array "$file") || return 22
  [[ "$count" =~ ^[0-9]+$ ]] || return 22
  for ((i = 0; i < count; i++)); do
    prefix="result.devices.$i"
    udid=$(plist_value "$prefix.hardwareProperties.udid" string "$file") || continue
    [[ "$(echo "$udid" | tr '[:lower:]' '[:upper:]')" == "$wanted" ]] || continue
    matches=$((matches + 1))
    transport=$(plist_value "$prefix.connectionProperties.transportType" string "$file") || return 22
    paired=$(plist_value "$prefix.connectionProperties.pairingState" string "$file") || return 22
    [[ "$transport" == wired && "$paired" == paired ]] || return 22
    ready=$(plist_value "$prefix.deviceProperties.ddiServicesAvailable" bool "$file") || ready=false
    [[ "$ready" != true ]] || state=ready
  done
  [[ "$matches" == 1 ]] || return 22
  echo "$state"
}

refresh_devices() {
  /usr/bin/xcrun devicectl list devices --timeout 15 --json-output "$1" >/dev/null 2>&1
}

mount_image() {
  /usr/bin/xcrun devicectl device info ddiServices --device "$1" --timeout 100 >/dev/null 2>&1
}

prepare_image() {
  local udid="$1" list="$2" state delay
  refresh_devices "$list" || return 22
  state=$(device_state "$list" "$udid") || return 22
  [[ "$state" != ready ]] || return 0
  mount_image "$udid" || return 21
  # CoreDevice may publish the updated availability just after the mount returns.
  for delay in 0 1 2; do
    sleep "$delay"
    refresh_devices "$list" || return 22
    state=$(device_state "$list" "$udid") || return 22
    [[ "$state" != ready ]] || return 0
  done
  return 21
}

main() {
  if [[ $# != 1 || ! "$1" =~ ^([[:xdigit:]]{8}-[[:xdigit:]]{16}|[[:xdigit:]]{40})$ ]]; then
    echo "Choose the connected iPhone again." >&2
    return 22
  fi
  local selected udid list status
  selected="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p 2>/dev/null)}"
  # Do not change the Mac's active developer directory.
  if [[ ! -x "$selected/usr/bin/devicectl" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/devicectl ]]; then
    selected=/Applications/Xcode.app/Contents/Developer
  fi
  if [[ ! -x "$selected/usr/bin/devicectl" ]]; then
    echo "Open a compatible copy of Xcode on this Mac to prepare Apple's developer image." >&2
    return 20
  fi
  export DEVELOPER_DIR="$selected"
  udid=$(echo "$1" | tr '[:lower:]' '[:upper:]')
  umask 077
  list=$(mktemp "${TMPDIR:-/tmp}/mirage-ddi.XXXXXXXX") || return 21
  # The listing can contain personal device details. Never emit it or retain it.
  trap 'rm -f -- "$list"' EXIT
  trap 'exit 21' HUP INT TERM
  if prepare_image "$udid" "$list"; then
    status=0
    echo "Apple developer services are available on the selected iPhone."
  else
    status=$?
    if [[ "$status" == 22 ]]; then
      echo "Reconnect and unlock the selected iPhone over USB, then confirm Trust and retry." >&2
    else
      echo "Xcode could not confirm a usable developer image. Check Developer Mode and finish device preparation in Xcode." >&2
    fi
  fi
  rm -f -- "$list"
  trap - EXIT HUP INT TERM
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
