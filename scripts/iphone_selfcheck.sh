#!/usr/bin/env bash
set -euo pipefail

# Runs the iPhone test app's self-check from the owner's Mac (iPhone plan,
# D1): does the phone find the same photo the Mac finds for an iCloud
# Photos identifier, and how long does a new photo take to get one. The
# phone must be paired with this Mac (cable or the same Wi-Fi), unlocked,
# with Developer Mode on.
#
# Usage:
#   scripts/iphone_selfcheck.sh STEP --out DIR [--device ID] [--dry-run]
#
#   devices   list the iPhones this Mac can reach
#   install   build the test app ("Moments 测试版") for the phone, signed with
#             the team in macos/Config/Local.xcconfig, install and open it
#   sample    pick 20 photos of this Mac's Photos library (DIR/mac-sample.json)
#             and put the list into the test app; the app then opens on its
#             self-check page. Needs Photos access: run it in the Terminal app
#   collect   take the phone's report (DIR/phone-report.json), look the
#             phone's newest photos up on this Mac, wait for the new photo,
#             write DIR/mac-result.json and print the numbers
#
#   --out      where the files go: outside the repository, on this Mac only
#              (they hold identifiers and dates of real photos)
#   --device   the phone's identifier from `devices` (default: the only
#              paired iPhone)
#   --dry-run  print the commands instead of running them
#
# This script never uploads anything and never touches the real Moments app.

usage() {
  sed -n '9,29p' "$0" | sed 's/^# \{0,1\}//'
}

step="${1:-}"
case "$step" in
  "") usage >&2; exit 2 ;;
  -h|--help) usage; exit 0 ;;
esac
shift
out=""
device=""
dry_run=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) [[ $# -ge 2 ]] || { usage >&2; exit 2; }; out="$2"; shift ;;
    --device) [[ $# -ge 2 ]] || { usage >&2; exit 2; }; device="$2"; shift ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "selfcheck: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

root="$(cd "$(dirname "$0")/.." && pwd)"
macos="$root/macos"
bundle_id="com.momentsphotomemory.Moments.dev"
container_dir="Documents/SelfCheck"
sample_count=20

run() {
  if [[ $dry_run -eq 1 ]]; then
    printf '+'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

# Paired iPhones as "identifier<TAB>udid<TAB>name", from devicectl's JSON.
list_devices() {
  local json
  json="$(mktemp)"
  xcrun devicectl list devices --json-output "$json" >/dev/null
  python3 - "$json" <<'PY'
import json, sys
devices = json.load(open(sys.argv[1])).get('result', {}).get('devices', [])
for d in devices:
    hardware = d.get('hardwareProperties', {})
    if hardware.get('platform') != 'iOS' or hardware.get('deviceType', 'iPhone') != 'iPhone':
        continue
    if d.get('connectionProperties', {}).get('pairingState') != 'paired':
        continue
    print('\t'.join([d.get('identifier', ''), hardware.get('udid', ''), d.get('deviceProperties', {}).get('name', '')]))
PY
  rm -f "$json"
}

pick_device() {
  [[ $dry_run -eq 0 ]] || { device="${device:-DEVICE}"; udid="UDID"; return; }
  local rows
  rows="$(list_devices)"
  if [[ -n "$device" ]]; then
    udid="$(awk -F'\t' -v id="$device" '$1 == id || $2 == id { print $2 }' <<<"$rows")"
    device="$(awk -F'\t' -v id="$device" '$1 == id || $2 == id { print $1 }' <<<"$rows")"
  elif [[ "$(grep -c . <<<"$rows")" -eq 1 ]]; then
    device="$(cut -f1 <<<"$rows")"
    udid="$(cut -f2 <<<"$rows")"
  fi
  if [[ -z "$device" || -z "${udid:-}" ]]; then
    echo "selfcheck: no single paired iPhone. Connect it, unlock it, tap Trust, then pick one with --device:" >&2
    [[ -z "$rows" ]] || cut -f1,3 <<<"$rows" >&2
    exit 1
  fi
}

need_out() {
  [[ -n "$out" ]] || { echo "selfcheck: --out DIR is required" >&2; exit 2; }
  case "$(cd "$(dirname "$out")" 2>/dev/null && pwd)/" in
    "$root"/*) echo "selfcheck: --out must be outside the repository" >&2; exit 2 ;;
  esac
  run mkdir -p "$out"
}

# Last assignment of KEY in an xcconfig, ignoring comments.
xcconfig_value() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 0
  sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*\\([^/[:space:]][^/]*\\).*/\\1/p" "$file" \
    | sed 's/[[:space:]]*$//' | tail -n 1
}

helper() {
  local binary="$out/iphone_selfcheck_mac"
  if [[ $dry_run -eq 1 || ! -x "$binary" || "$root/scripts/iphone_selfcheck_mac.swift" -nt "$binary" ]]; then
    run xcrun swiftc -O -o "$binary" "$root/scripts/iphone_selfcheck_mac.swift"
  fi
  helper_binary="$binary"
}

case "$step" in
  devices)
    if [[ $dry_run -eq 1 ]]; then run xcrun devicectl list devices; else list_devices; fi
    ;;
  install)
    need_out
    pick_device
    team="${MOMENTS_TEAM_ID:-$(xcconfig_value DEVELOPMENT_TEAM "$macos/Config/Local.xcconfig")}"
    if [[ -z "$team" || "$team" == "YOUR_TEAM_ID" ]]; then
      echo "selfcheck: no team. Set DEVELOPMENT_TEAM in macos/Config/Local.xcconfig or export MOMENTS_TEAM_ID." >&2
      exit 1
    fi
    derived="$HOME/Moments-Builds.noindex/iphone-selfcheck/DerivedData"
    run xcodegen generate --spec "$macos/project.yml"
    # The test app as committed (.dev, no iCloud), signed for this phone.
    # Xcode registers the phone with the team the first time.
    run xcodebuild build \
      -project "$macos/Moments.xcodeproj" \
      -scheme MomentsPhone \
      -configuration Debug \
      -destination "id=$udid" \
      -derivedDataPath "$derived" \
      -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
      CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
      CODE_SIGN_STYLE=Automatic "CODE_SIGN_IDENTITY=Apple Development" \
      "DEVELOPMENT_TEAM=$team"
    run xcrun devicectl device install app --device "$device" "$derived/Build/Products/Debug-iphoneos/MomentsPhone.app"
    # The first launch makes the folder the sample goes into.
    run xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle_id"
    ;;
  sample)
    need_out
    pick_device
    helper
    run "$helper_binary" sample "$sample_count" "$out/mac-sample.json"
    run xcrun devicectl device copy to --device "$device" \
      --domain-type appDataContainer --domain-identifier "$bundle_id" \
      --source "$out/mac-sample.json" --destination "$container_dir/mac-sample.json"
    # Opens on the self-check page now that the sample is in.
    run xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle_id"
    ;;
  collect)
    need_out
    pick_device
    helper
    run xcrun devicectl device copy from --device "$device" \
      --domain-type appDataContainer --domain-identifier "$bundle_id" \
      --source "$container_dir/phone-report.json" --destination "$out/phone-report.json"
    run "$helper_binary" verify "$out/phone-report.json" "$out/mac-result.json" 30
    ;;
  *)
    echo "selfcheck: unknown step $step" >&2; usage >&2; exit 2 ;;
esac
