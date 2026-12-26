#!/usr/bin/env bash
# high-risk: signs, packages and notarizes the release build
set -euo pipefail

# Builds Moments for installing on another Mac: a Release archive for Apple
# silicon, re-signed with Developer ID, packaged into a signed DMG, optionally
# notarized and stapled, with a matching .dmg.sha256 checksum. Local reference
# fallback for .github/workflows/release-mac.yml.
#
# It makes no appcast.xml and no Sparkle signature, so its DMG is for
# installing by hand only, never for a GitHub Release: installed copies read
# their updates from the latest Release's appcast.xml, and a Release without
# one breaks every copy's update check until the next proper release. Publish
# only through the workflow (a v* tag), which signs the update and writes the
# appcast (scripts/sparkle_appcast.py).
#
# Usage:
#   scripts/release_mac.sh [--notarize] [--out DIR.noindex] [--preflight DIR] [--force] [--dry-run]
#
#   --notarize      send the app to Apple's notary service, wait, and staple
#                   the ticket, so Gatekeeper opens it on a Mac that has never
#                   seen it. Without it the app is signed but not notarized.
#   --out           output folder; must sit inside a *.noindex folder so
#                   Spotlight never indexes build products (default
#                   ~/Moments-Builds.noindex/<version>-<build>).
#   --preflight     the folder of the preflight run to go by (default: the
#                   newest under qa/preflight/). The release stops unless that
#                   run checked this very commit, ran every part and passed.
#   --force         release even so, with a warning. Uncommitted changes stop
#                   it whatever the options.
#   --dry-run       print the commands instead of running them; what would
#                   stop the release is only reported.
#
# A Developer ID app always talks to the Production CloudKit environment and
# production push: Apple's Developer ID profiles allow nothing else, and
# export refuses iCloudContainerEnvironment=Development. Sharing in such a
# build works only once the CloudKit schema is deployed to Production, which
# is one-way and needs the owner's go-ahead. To try sharing against the
# Development environment, use a development-signed build instead
# (MOMENTS_ENTITLEMENTS in Local.xcconfig).
#
# One-time setup on the Mac (none of this is ever committed):
#   1. Xcode › Settings › Accounts: sign in with the Apple developer account.
#   2. In the same pane, Manage Certificates › + › Developer ID Application.
#      If it lists an Apple Development certificate marked "Not in Keychain"
#      (made on a previous install), revoke it so Xcode can make a new one.
#   3. Register this Mac on developer.apple.com › Devices (platform macOS,
#      Device ID = "Provisioning UDID" from System Information › Hardware).
#      The archive is signed with a development profile, which needs at
#      least one registered device; xcodebuild cannot register the Mac it
#      runs on. Apple refuses all of this until the latest Program License
#      Agreement is accepted on developer.apple.com.
#   4. macos/Config/Local.xcconfig (copy Local.xcconfig.example) with
#      DEVELOPMENT_TEAM set, or export MOMENTS_TEAM_ID.
#   5. For --notarize, once:
#        xcrun notarytool store-credentials moments-notary \
#          --apple-id <Apple ID> --team-id <team id>
#      It asks for an app-specific password and keeps it in the login
#      keychain. Override the profile name with MOMENTS_NOTARY_PROFILE.
#
# This script never tags, pushes or publishes anything.

usage() {
  # The header from "Usage:" to the next paragraph.
  awk '/^# Usage:/ { on = 1 } on && /^# [^ ]/ && !/^# Usage:/ { exit } on { sub(/^# ?/, ""); print }' "$0"
}

notarize=0
out=""
preflight=""
force=0
dry_run=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notarize) notarize=1 ;;
    --out)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      out="$2"; shift ;;
    --preflight)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      preflight="$2"; shift ;;
    --force) force=1 ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "release: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# Developer ID: Production only (see the header).
export_env=Production
aps_env=production

root="$(cd "$(dirname "$0")/.." && pwd)"
macos="$root/macos"
signing="$macos/Config/Signing.xcconfig"
local_config="$macos/Config/Local.xcconfig"

# Last assignment of KEY in an xcconfig, ignoring comments.
xcconfig_value() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 0
  sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*\\([^/[:space:]][^/]*\\).*/\\1/p" "$file" \
    | sed 's/[[:space:]]*$//' | tail -n 1
}

team="${MOMENTS_TEAM_ID:-$(xcconfig_value DEVELOPMENT_TEAM "$local_config")}"
if [[ -z "$team" || "$team" == "YOUR_TEAM_ID" ]]; then
  echo "release: no team. Set DEVELOPMENT_TEAM in macos/Config/Local.xcconfig or export MOMENTS_TEAM_ID." >&2
  exit 1
fi

bundle_id="$(xcconfig_value MOMENTS_BUNDLE_ID "$local_config")"
[[ -n "$bundle_id" ]] || bundle_id="$(xcconfig_value MOMENTS_BUNDLE_ID "$signing")"
container="$(xcconfig_value MOMENTS_ICLOUD_CONTAINER "$local_config")"
[[ -n "$container" ]] || container="$(xcconfig_value MOMENTS_ICLOUD_CONTAINER "$signing")"
app_group="$(xcconfig_value MOMENTS_APP_GROUP "$local_config")"
[[ -n "$app_group" ]] || app_group="$(xcconfig_value MOMENTS_APP_GROUP "$signing")"
case "$bundle_id" in
  ""|org.example.*)
    echo "release: bundle identifier '$bundle_id' is a placeholder; release builds use the final one." >&2
    if [[ -n "$(xcconfig_value MOMENTS_BUNDLE_ID "$local_config")" ]]; then
      echo "release: it comes from macos/Config/Local.xcconfig; delete its MOMENTS_BUNDLE_ID line." >&2
    fi
    exit 1 ;;
esac
case "$app_group" in
  ""|*.dev)
    echo "release: App Group '$app_group' is missing or a dev group; release builds use the production App Group." >&2
    exit 1 ;;
  group.*) ;;
  *)
    echo "release: App Group '$app_group' must start with 'group.'." >&2
    exit 1 ;;
esac

target_version() {
  awk -v target="$1" '
    $0 ~ "^  " target ":$" { inside = 1; next }
    /^  [A-Za-z][A-Za-z0-9_]*:$/ { inside = 0 }
    inside && /MARKETING_VERSION:/ { gsub(/[^0-9.]/, "", $2); print $2; exit }
  ' "$macos/project.yml"
}

version="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\{0,1\}\([0-9.]*\)"\{0,1\}.*/\1/p' "$macos/project.yml" | head -n 1)"
[[ -n "$version" ]] || { echo "release: no MARKETING_VERSION in macos/project.yml" >&2; exit 1; }
if grep -q '^  MomentsMacWidgets:$' "$macos/project.yml"; then
  mac_widget_version="$(target_version MomentsMacWidgets)"
  if [[ -z "$mac_widget_version" || "$mac_widget_version" != "$version" ]]; then
    echo "release: MomentsMacWidgets MARKETING_VERSION is '${mac_widget_version:-missing}', expected '$version'." >&2
    exit 1
  fi
fi
# The build number only ever goes up: it is the number of commits on HEAD,
# which a shallow clone would get wrong.
if [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == "true" ]]; then
  echo "release: this clone is shallow; run 'git fetch --unshallow' first so the build number is right." >&2
  [[ $dry_run -eq 1 ]] || exit 1
fi
build="$(git -C "$root" rev-list --count HEAD)"
commit="$(git -C "$root" rev-parse --short HEAD)"

[[ -n "$out" ]] || out="$HOME/Moments-Builds.noindex/$version-$build"
case "/$out/" in
  *.noindex/*) ;;
  *) echo "release: --out must be inside a *.noindex folder (got $out)" >&2; exit 2 ;;
esac

if [[ -n "$(git -C "$root" status --porcelain --untracked-files=no)" ]]; then
  echo "release: the working tree has uncommitted changes, so build $build would not be commit $commit: commit or stash them first." >&2
  [[ $dry_run -eq 1 ]] || exit 1
fi

# A release is a commit that the preflight (python3 scripts/preflight.py;
# AGENTS.md, Releases) checked whole and passed: its result.json names the
# commit, whether every part ran, and the verdict.
if [[ -z "$preflight" ]]; then
  newest="$(ls -t "$root"/qa/preflight/*/result.json 2>/dev/null | head -n 1 || true)"
  preflight="${newest%/result.json}"
fi
preflight_problem=""
if [[ -z "$preflight" || ! -f "$preflight/result.json" ]]; then
  preflight_problem="no preflight result${preflight:+ in $preflight}"
else
  preflight_fields="$(python3 -c 'import json, sys
result = json.load(open(sys.argv[1]))
print(result.get("commit", "")); print(result.get("complete") is True); print(result.get("state", ""))' "$preflight/result.json" 2>/dev/null || true)"
  { read -r preflight_commit; read -r preflight_complete; read -r preflight_state; } <<<"$preflight_fields" || true
  if [[ "${preflight_commit:-}" != "$(git -C "$root" rev-parse HEAD)" ]]; then
    preflight_problem="the preflight in $preflight checked ${preflight_commit:0:7}, not $commit"
  elif [[ "${preflight_complete:-}" != True ]]; then
    preflight_problem="the preflight in $preflight left parts out (--local-only, --no-mac-checks or --no-tour)"
  elif [[ "${preflight_state:-}" != pass ]]; then
    preflight_problem="the preflight in $preflight did not pass (${preflight_state:-no verdict}; see its report.md)"
  fi
fi
if [[ -z "$preflight_problem" ]]; then
  preflight_note="passed ($preflight)"
  echo "release: the preflight passed on $commit ($preflight)"
elif [[ $force -eq 1 ]]; then
  preflight_note="not passed, released with --force: $preflight_problem"
  echo "release: warning: $preflight_problem; releasing anyway (--force)." >&2
else
  echo "release: $preflight_problem. Release a commit once python3 scripts/preflight.py has passed on it, or pass --force." >&2
  [[ $dry_run -eq 1 ]] || exit 1
fi

run() {
  if [[ $dry_run -eq 1 ]]; then
    printf '+'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

archive="$out/Moments.xcarchive"
export_dir="$out/export"
app="$export_dir/Moments.app"
export_options="$out/ExportOptions.plist"
profile="${MOMENTS_NOTARY_PROFILE:-moments-notary}"

echo "release: Moments $version ($build, $commit), $bundle_id, CloudKit Production, into $out"
mkdir -p "$out"

if [[ $dry_run -eq 0 ]]; then
  xcode_version="$(xcodebuild -version | tr '\n' ' ')"
  echo "release: $xcode_version"
else
  xcode_version="(dry run)"
fi

run xcodegen generate --spec "$macos/project.yml"

# Archive with the development identity; the export below re-signs the app
# with Developer ID and the matching provisioning profile.
run xcodebuild archive \
  -project "$macos/Moments.xcodeproj" \
  -scheme Moments \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$archive" \
  -derivedDataPath "$out/DerivedData" \
  -allowProvisioningUpdates \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Automatic "CODE_SIGN_IDENTITY=Apple Development" \
  "DEVELOPMENT_TEAM=$team" \
  "CURRENT_PROJECT_VERSION=$build" \
  MOMENTS_APP_NAME=Moments \
  MOMENTS_ENTITLEMENTS=Config/Moments.entitlements MOMENTS_HARDENED_RUNTIME=YES \
  MOMENTS_MAC_WIDGET_ENTITLEMENTS=Config/MomentsMacWidgets.entitlements \
  "MOMENTS_APP_GROUP=$app_group" \
  "MOMENTS_APS_ENVIRONMENT=$aps_env"

cat > "$export_options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>destination</key>
	<string>export</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$team</string>
</dict>
</plist>
PLIST

run rm -rf "$export_dir"
run xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportPath "$export_dir" \
  -exportOptionsPlist "$export_options" \
  -allowProvisioningUpdates

if [[ $dry_run -eq 1 ]]; then
  signing_identity="Developer ID Application"
else
  signing_identity="$(security find-identity -v -p codesigning | awk -F '"' -v team="($team)" '/Developer ID Application/ && index($2, team) {print $2; exit}')"
  if [[ -z "$signing_identity" ]]; then
    echo "release: no 'Developer ID Application' signing identity found for team $team" >&2
    exit 1
  fi
fi

# Sparkle (built-in updates) ships its helpers (XPC services, Autoupdate,
# Updater.app) ad hoc with the hardened runtime; the Developer ID export
# above re-signs each of them with a timestamp, the way Sparkle's
# documentation recommends. Never --deep. The checks below make sure.
sparkle="$app/Contents/Frameworks/Sparkle.framework"

# Checks on the exported app: signature, Developer ID, hardened runtime,
# entitlements, Apple silicon only, and the Date symbols that crash on
# some macOS seeds.
run codesign --verify --deep --strict --verbose=2 "$app"
if [[ $dry_run -eq 0 ]]; then
  signature="$(codesign -dvv "$app" 2>&1)"
  grep -q '^Authority=Developer ID Application' <<<"$signature" \
    || { echo "release: the app is not signed with Developer ID" >&2; exit 1; }
  grep -q 'flags=.*runtime' <<<"$signature" \
    || { echo "release: the hardened runtime is off" >&2; exit 1; }
  codesign -d --entitlements - --xml "$app" > "$out/entitlements.plist"
  entitlement() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$out/entitlements.plist" 2>/dev/null || true
  }
  grep -q "<string>$container</string>" "$out/entitlements.plist" \
    || { echo "release: the signed app does not name the container $container" >&2; exit 1; }
  grep -q "<string>$app_group</string>" "$out/entitlements.plist" \
    || { echo "release: the signed app does not name the App Group $app_group" >&2; exit 1; }
  [[ "$(entitlement com.apple.developer.weatherkit)" == "true" ]] \
    || { echo "release: the signed app has no WeatherKit entitlement" >&2; exit 1; }
  grep -q "<string>InProcessOneTimeLinks</string>" "$out/entitlements.plist" \
    || { echo "release: the signed app has no one-time invitation links (iCloud extended share access)" >&2; exit 1; }
  [[ "$(entitlement com.apple.security.personal-information.photos-library)" == "true" ]] \
    || { echo "release: the signed app has no Photos entitlement" >&2; exit 1; }
  [[ "$(entitlement com.apple.security.device.audio-input)" == "true" ]] \
    || { echo "release: the signed app has no microphone (audio-input) entitlement" >&2; exit 1; }
  # Export re-signs with the Developer ID profile, which may rewrite these;
  # BUILD-INFO records what the signed app actually carries.
  signed_container_env="$(entitlement com.apple.developer.icloud-container-environment)"
  signed_aps_env="$(entitlement com.apple.developer.aps-environment)"
  [[ -n "$signed_aps_env" ]] \
    || { echo "release: the signed app has no push (aps-environment) entitlement" >&2; exit 1; }
  # Without the key a distribution-signed app uses Production.
  if [[ "${signed_container_env:-Production}" != "$export_env" ]]; then
    echo "release: the signed app talks to CloudKit ${signed_container_env:-Production}, expected $export_env" >&2
    exit 1
  fi
  if [[ "$signed_aps_env" != "$aps_env" ]]; then
    echo "release: the signed app uses push environment $signed_aps_env, expected $aps_env" >&2
    exit 1
  fi
  # Every piece of Sparkle: Developer ID, hardened runtime, timestamp.
  for part in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app ""; do
    target="$sparkle/Versions/B${part:+/$part}"
    codesign --verify --strict "$target"
    part_signature="$(codesign -dvv "$target" 2>&1)"
    grep -q '^Authority=Developer ID Application' <<<"$part_signature" \
      || { echo "release: Sparkle ${part:-framework} is not signed with Developer ID" >&2; exit 1; }
    grep -q 'flags=.*runtime' <<<"$part_signature" \
      || { echo "release: Sparkle ${part:-framework} has no hardened runtime" >&2; exit 1; }
    grep -q '^Timestamp=' <<<"$part_signature" \
      || { echo "release: Sparkle ${part:-framework} has no secure timestamp" >&2; exit 1; }
  done
  built_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"
  [[ "$built_id" == "$bundle_id" ]] \
    || { echo "release: built bundle identifier $built_id, expected $bundle_id" >&2; exit 1; }
  [[ -n "$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$app/Contents/Info.plist" 2>/dev/null || true)" ]] \
    || { echo "release: Info.plist has no NSMicrophoneUsageDescription" >&2; exit 1; }
  # Embedded Mac extensions (MomentsMacWidgets.appex and any future .appex).
  mac_widget_appex="$app/Contents/PlugIns/MomentsMacWidgets.appex"
  [[ -d "$mac_widget_appex" ]] \
    || { echo "release: missing embedded widget extension at $mac_widget_appex" >&2; exit 1; }
  while IFS= read -r appex; do
    appex_name="$(basename "$appex")"
    codesign --verify --strict --verbose=2 "$appex"
    appex_sig="$(codesign -dvv "$appex" 2>&1)"
    grep -q '^Authority=Developer ID Application' <<<"$appex_sig" \
      || { echo "release: $appex_name is not signed with Developer ID" >&2; exit 1; }
    grep -q 'flags=.*runtime' <<<"$appex_sig" \
      || { echo "release: $appex_name has no hardened runtime" >&2; exit 1; }
    grep -q '^Timestamp=' <<<"$appex_sig" \
      || { echo "release: $appex_name has no secure timestamp" >&2; exit 1; }
    [[ -f "$appex/Contents/embedded.provisionprofile" ]] \
      || { echo "release: $appex_name has no embedded.provisionprofile" >&2; exit 1; }
    appex_ent="$out/${appex_name}.entitlements.plist"
    codesign -d --entitlements - --xml "$appex" > "$appex_ent"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$appex_ent" 2>/dev/null || true)" == "true" ]] \
      || { echo "release: $appex_name must be sandboxed (com.apple.security.app-sandbox=true)" >&2; exit 1; }
    grep -q "<string>$app_group</string>" "$appex_ent" \
      || { echo "release: $appex_name does not name App Group $app_group" >&2; exit 1; }
    ! grep -q 'com.apple.developer.icloud-services' "$appex_ent" \
      || { echo "release: $appex_name must not carry CloudKit entitlements" >&2; exit 1; }
    appex_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$appex/Contents/Info.plist")"
    appex_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$appex/Contents/Info.plist")"
    appex_bld="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$appex/Contents/Info.plist")"
    [[ "$appex_id" == "${bundle_id}."* ]] \
      || { echo "release: $appex_name bundle id $appex_id must start with ${bundle_id}." >&2; exit 1; }
    [[ "$appex_ver" == "$version" && "$appex_bld" == "$build" ]] \
      || { echo "release: $appex_name version $appex_ver ($appex_bld), expected $version ($build)" >&2; exit 1; }
  done < <(find "$app/Contents/PlugIns" -maxdepth 1 -type d -name '*.appex' | sort)
fi
run python3 "$root/scripts/build_name.py" check-release "$app"
run "$root/scripts/check_app_archs.sh" "$app"
run "$root/scripts/check_date_symbols.sh" "$app"

dmg_root="$out/dmg-root"
dmg_name="Moments_macOS_arm64_${version}.dmg"
package="$out/$dmg_name"
run rm -rf "$dmg_root" "$package"
run mkdir -p "$dmg_root"
run ditto "$app" "$dmg_root/Moments.app"
run ln -s /Applications "$dmg_root/Applications"
run hdiutil create -volname "Moments" -srcfolder "$dmg_root" -ov -format UDZO "$package"
run rm -rf "$dmg_root"

run codesign --force --sign "$signing_identity" --timestamp "$package"
run codesign --verify --verbose=2 "$package"

notarized=no
if [[ $notarize -eq 1 ]]; then
  # On failure, `xcrun notarytool log <submission id> --keychain-profile ...`
  # prints Apple's reasons.
  if [[ $dry_run -eq 1 ]]; then
    run xcrun notarytool submit "$package" --keychain-profile "$profile" --wait --output-format json
  else
    # --wait can exit 0 on a rejected upload, so read the status itself.
    submission="$(xcrun notarytool submit "$package" --keychain-profile "$profile" --wait --output-format json || true)"
    status="$(plutil -extract status raw -o - - <<<"$submission" 2>/dev/null || true)"
    submission_id="$(plutil -extract id raw -o - - <<<"$submission" 2>/dev/null || true)"
    if [[ "$status" != "Accepted" ]]; then
      echo "release: notarization status '${status:-unknown}' for submission ${submission_id:-?}" >&2
      [[ -z "$submission_id" ]] || xcrun notarytool log "$submission_id" --keychain-profile "$profile" >&2 || true
      exit 1
    fi
  fi
  run xcrun stapler staple "$package"
  run xcrun stapler validate "$package"
  notarized=yes
fi

if [[ $dry_run -eq 0 ]]; then
  # Compute SHA-256 after stapling so it reflects the stapled DMG.
  sha256="$(shasum -a 256 "$package" | awk '{print $1}')"
  printf '%s  %s\n' "$sha256" "$dmg_name" > "${package}.sha256"
  {
    echo "Moments $version ($build)"
    echo "commit: $commit"
    echo "bundle identifier: $bundle_id"
    echo "iCloud container: $container (signed environment: ${signed_container_env:-Production})"
    echo "push environment: $signed_aps_env"
    echo "built with: $xcode_version"
    echo "signed: Developer ID"
    echo "notarized: $notarized"
    echo "preflight: $preflight_note"
    echo "architectures: arm64"
    echo "Sparkle appcast: none (install by hand only; publish through release-mac.yml)"
    echo "artifact: $dmg_name"
    echo "sha256: $sha256"
  } > "$out/BUILD-INFO.txt"
  cat "$out/BUILD-INFO.txt"
fi
echo "release: done: $package (notarized: $notarized)"
echo "release: this DMG has no Sparkle signature or appcast.xml: install it by hand, never attach it to a GitHub Release (publish with a v* tag through release-mac.yml)."
