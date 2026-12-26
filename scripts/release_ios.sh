#!/usr/bin/env bash
set -euo pipefail

# Builds the iPhone app for TestFlight: a Release archive with the real
# identity (com.momentsphotomemory.Moments, "Moments", iCloud Production),
# exported for App Store Connect and checked, and with --upload sent to
# App Store Connect. Run it on the owner's Mac; CI never signs.
#
# Usage:
#   scripts/release_ios.sh [--upload] [--out DIR.noindex] [--dry-run]
#
#   --upload     after the checks, upload the build to App Store Connect,
#                where it appears in TestFlight once Apple has processed it.
#                Only with the owner's go-ahead for this build.
#   --out        output folder; must sit inside a *.noindex folder (default
#                ~/Moments-Builds.noindex/ios-<version>-<build>).
#   --dry-run    print the commands instead of running them.
#
# TestFlight and App Store builds always talk to iCloud's Production
# environment, so anything new in the CloudKit schema must be deployed to
# Production (the owner's go-ahead) before a build that uses it goes out.
#
# One-time setup on the Mac (none of this is ever committed):
#   1. The same as scripts/release_mac.sh steps 1 and 4: Xcode signed in to
#      the developer account, and DEVELOPMENT_TEAM in Local.xcconfig (or
#      MOMENTS_TEAM_ID).
#   2. Xcode's iOS platform installed (Xcode › Settings › Components, or
#      `xcodebuild -downloadPlatform iOS`).
#   3. An app record in App Store Connect for com.momentsphotomemory.Moments
#      (platform iOS, name "Moments Photo Memory").
#   4. Optional, instead of the Xcode account for the upload: an App Store
#      Connect API key, given as MOMENTS_ASC_KEY_PATH (the .p8 file),
#      MOMENTS_ASC_KEY_ID and MOMENTS_ASC_ISSUER_ID.
#
# The build number is the number of commits on HEAD, the same rule as the
# Mac app, so it only goes up; App Store Connect refuses a number twice.
# This script never tags, pushes or publishes anything beyond --upload.

usage() {
  sed -n '9,17p' "$0" | sed 's/^# \{0,1\}//'
}

upload=0
out=""
dry_run=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --upload) upload=1 ;;
    --out)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      out="$2"; shift ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "release: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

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

# The real identity is the Mac app's (Signing.xcconfig), never a local one.
bundle_id="$(xcconfig_value MOMENTS_BUNDLE_ID "$signing")"
container="$(xcconfig_value MOMENTS_ICLOUD_CONTAINER "$signing")"
app_group="$(xcconfig_value MOMENTS_APP_GROUP "$signing")"
case "$bundle_id" in
  ""|org.example.*|*.dev)
    echo "release: bundle identifier '$bundle_id' is not the final one." >&2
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
display_name="Moments"

target_version() {
  awk -v target="$1" '
    $0 ~ "^  " target ":$" { inside = 1; next }
    /^  [A-Za-z][A-Za-z0-9_]*:$/ { inside = 0 }
    inside && /MARKETING_VERSION:/ { gsub(/[^0-9.]/, "", $2); print $2; exit }
  ' "$macos/project.yml"
}

# One version for both apps and embedded extensions: every target's
# MARKETING_VERSION must equal the Mac app's.
versions="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\{0,1\}\([0-9.]*\)"\{0,1\}.*/\1/p' "$macos/project.yml")"
mac_version="$(head -n 1 <<<"$versions")"
phone_version="$(target_version MomentsPhone)"
[[ -n "$mac_version" && -n "$phone_version" ]] || { echo "release: no MARKETING_VERSION in macos/project.yml" >&2; exit 1; }
if [[ "$mac_version" != "$phone_version" ]]; then
  echo "release: the iPhone app is version $phone_version but the Mac app $mac_version; one version for both." >&2
  exit 1
fi
version="$phone_version"
for ext_target in MomentsPhoneWidgets MomentsShareExtension; do
  if grep -q "^  ${ext_target}:$" "$macos/project.yml"; then
    ext_version="$(target_version "$ext_target")"
    if [[ -z "$ext_version" || "$ext_version" != "$version" ]]; then
      echo "release: $ext_target MARKETING_VERSION is '${ext_version:-missing}', expected '$version'." >&2
      exit 1
    fi
  fi
done
if [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == "true" ]]; then
  echo "release: this clone is shallow; run 'git fetch --unshallow' first so the build number is right." >&2
  [[ $dry_run -eq 1 ]] || exit 1
fi
build="$(git -C "$root" rev-list --count HEAD)"
commit="$(git -C "$root" rev-parse --short HEAD)"

[[ -n "$out" ]] || out="$HOME/Moments-Builds.noindex/ios-$version-$build"
case "/$out/" in
  *.noindex/*) ;;
  *) echo "release: --out must be inside a *.noindex folder (got $out)" >&2; exit 2 ;;
esac

if [[ -n "$(git -C "$root" status --porcelain --untracked-files=no)" ]]; then
  echo "release: warning: the working tree has uncommitted changes; build $build will not match commit $commit." >&2
fi

run() {
  if [[ $dry_run -eq 1 ]]; then
    printf '+'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

archive="$out/MomentsPhone.xcarchive"
export_dir="$out/export"
ipa="$export_dir/MomentsPhone.ipa"
unpacked="$out/unpacked"
app="$unpacked/Payload/MomentsPhone.app"

auth=()
if [[ -n "${MOMENTS_ASC_KEY_PATH:-}" ]]; then
  [[ -n "${MOMENTS_ASC_KEY_ID:-}" && -n "${MOMENTS_ASC_ISSUER_ID:-}" ]] \
    || { echo "release: MOMENTS_ASC_KEY_PATH needs MOMENTS_ASC_KEY_ID and MOMENTS_ASC_ISSUER_ID too" >&2; exit 1; }
  auth=(-authenticationKeyPath "$MOMENTS_ASC_KEY_PATH" -authenticationKeyID "$MOMENTS_ASC_KEY_ID" -authenticationKeyIssuerID "$MOMENTS_ASC_ISSUER_ID")
fi

echo "release: Moments for iPhone $version ($build, $commit), $bundle_id, CloudKit Production, into $out"
mkdir -p "$out"

if [[ $dry_run -eq 0 ]]; then
  xcode_version="$(xcodebuild -version | tr '\n' ' ')"
  echo "release: $xcode_version"
  xcodebuild -showsdks | grep -q iphoneos \
    || { echo "release: Xcode has no iOS platform; install it (xcodebuild -downloadPlatform iOS)." >&2; exit 1; }
else
  xcode_version="(dry run)"
fi

run xcodegen generate --spec "$macos/project.yml"

share_ext_arg=()
if [[ -f "$macos/Config/MomentsShareExtension.entitlements" ]]; then
  share_ext_arg=(MOMENTS_SHARE_EXT_ENTITLEMENTS=Config/MomentsShareExtension.entitlements)
fi

# The real identity, iCloud and push for Production; the export below signs
# it for App Store Connect.
run xcodebuild archive \
  -project "$macos/Moments.xcodeproj" \
  -scheme MomentsPhone \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive" \
  -derivedDataPath "$out/DerivedData" \
  -allowProvisioningUpdates ${auth[@]+"${auth[@]}"} \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Automatic "CODE_SIGN_IDENTITY=Apple Development" \
  "DEVELOPMENT_TEAM=$team" \
  "CURRENT_PROJECT_VERSION=$build" \
  "MOMENTS_PHONE_BUNDLE_ID=$bundle_id" \
  "MOMENTS_PHONE_DISPLAY_NAME=$display_name" \
  "MOMENTS_PHONE_APP_GROUP=$app_group" \
  MOMENTS_PHONE_ENTITLEMENTS=Config/MomentsPhone.entitlements \
  MOMENTS_PHONE_WIDGET_ENTITLEMENTS=Config/MomentsPhoneWidgets.entitlements \
  ${share_ext_arg[@]+"${share_ext_arg[@]}"} \
  "MOMENTS_PHONE_ICLOUD_CONTAINER=$container" \
  MOMENTS_PHONE_ICLOUD_ENVIRONMENT=Production \
  MOMENTS_APS_ENVIRONMENT=production

# The same export twice: first to a file for the checks, then (--upload)
# straight to App Store Connect.
export_options() {
  cat > "$2" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>$1</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$team</string>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
PLIST
}
export_options export "$out/ExportOptions.plist"
export_options upload "$out/ExportOptions-upload.plist"

run rm -rf "$export_dir" "$unpacked"
run xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportPath "$export_dir" \
  -exportOptionsPlist "$out/ExportOptions.plist" \
  -allowProvisioningUpdates ${auth[@]+"${auth[@]}"}

# Checks on the exported app: identity, name, version, distribution
# signing, Production iCloud and push, encryption declaration.
if [[ $dry_run -eq 0 && ! -f "$ipa" ]]; then
  ipa="$(find "$export_dir" -maxdepth 1 -name '*.ipa' | head -n 1)"
  [[ -n "$ipa" ]] || { echo "release: the export made no .ipa" >&2; exit 1; }
fi
run ditto -x -k "$ipa" "$unpacked"
if [[ $dry_run -eq 0 ]]; then
  [[ -d "$app" ]] || app="$(find "$unpacked/Payload" -maxdepth 1 -name '*.app' | head -n 1)"
  info="$app/Info.plist"
  value() { /usr/libexec/PlistBuddy -c "Print :$1" "$info" 2>/dev/null || true; }
  [[ "$(value CFBundleIdentifier)" == "$bundle_id" ]] \
    || { echo "release: built bundle identifier $(value CFBundleIdentifier), expected $bundle_id" >&2; exit 1; }
  [[ "$(value CFBundleDisplayName)" == "$display_name" ]] \
    || { echo "release: the app is named '$(value CFBundleDisplayName)', expected $display_name" >&2; exit 1; }
  python3 "$root/scripts/build_name.py" check-release "$app"
  [[ "$(value CFBundleShortVersionString)" == "$version" && "$(value CFBundleVersion)" == "$build" ]] \
    || { echo "release: version $(value CFBundleShortVersionString) ($(value CFBundleVersion)), expected $version ($build)" >&2; exit 1; }
  [[ "$(value ITSAppUsesNonExemptEncryption)" == "false" ]] \
    || { echo "release: ITSAppUsesNonExemptEncryption is not false" >&2; exit 1; }
  [[ "$(value MomentsCloudKitContainerIdentifier)" == "$container" ]] \
    || { echo "release: the app does not name the iCloud container $container" >&2; exit 1; }
  [[ "$(value MomentsAppGroupIdentifier)" == "$app_group" ]] \
    || { echo "release: the app does not name the App Group $app_group" >&2; exit 1; }
  [[ -n "$(value NSPhotoLibraryUsageDescription)" ]] \
    || { echo "release: no NSPhotoLibraryUsageDescription" >&2; exit 1; }
  [[ -n "$(value NSMicrophoneUsageDescription)" ]] \
    || { echo "release: no NSMicrophoneUsageDescription" >&2; exit 1; }
  codesign --verify --deep --strict --verbose=2 "$app"
  signature="$(codesign -dvv "$app" 2>&1)"
  grep -q '^Authority=Apple Distribution' <<<"$signature" \
    || { echo "release: the app is not signed for distribution" >&2; exit 1; }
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
  signed_container_env="$(entitlement com.apple.developer.icloud-container-environment)"
  signed_aps_env="$(entitlement aps-environment)"
  [[ "${signed_container_env:-Production}" == "Production" ]] \
    || { echo "release: the signed app talks to CloudKit $signed_container_env, expected Production" >&2; exit 1; }
  [[ "$signed_aps_env" == "production" ]] \
    || { echo "release: the signed app uses push environment '$signed_aps_env', expected production" >&2; exit 1; }
  [[ "$(entitlement get-task-allow)" != "true" ]] \
    || { echo "release: the signed app allows debugging (a development profile)" >&2; exit 1; }
  [[ -f "$app/PrivacyInfo.xcprivacy" ]] \
    || { echo "release: the app has no privacy manifest" >&2; exit 1; }
  # Embedded iOS extensions (MomentsPhoneWidgets.appex and MomentsShareExtension.appex).
  phone_widget_appex="$app/PlugIns/MomentsPhoneWidgets.appex"
  [[ -d "$phone_widget_appex" ]] \
    || { echo "release: missing embedded widget extension at $phone_widget_appex" >&2; exit 1; }
  share_ext_appex="$app/PlugIns/MomentsShareExtension.appex"
  [[ -d "$share_ext_appex" ]] \
    || { echo "release: missing embedded Share Extension at $share_ext_appex" >&2; exit 1; }
  while IFS= read -r appex; do
    appex_name="$(basename "$appex")"
    appex_info="$appex/Info.plist"
    appex_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$appex_info" 2>/dev/null || true)"
    appex_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$appex_info" 2>/dev/null || true)"
    appex_bld="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$appex_info" 2>/dev/null || true)"
    appex_group="$(/usr/libexec/PlistBuddy -c 'Print :MomentsAppGroupIdentifier' "$appex_info" 2>/dev/null || true)"
    [[ "$appex_id" == "${bundle_id}."* ]] \
      || { echo "release: $appex_name bundle id $appex_id must start with ${bundle_id}." >&2; exit 1; }
    [[ "$appex_ver" == "$version" && "$appex_bld" == "$build" ]] \
      || { echo "release: $appex_name version $appex_ver ($appex_bld), expected $version ($build)" >&2; exit 1; }
    [[ "$appex_group" == "$app_group" ]] \
      || { echo "release: $appex_name MomentsAppGroupIdentifier is '$appex_group', expected '$app_group'" >&2; exit 1; }
    [[ -f "$appex/embedded.mobileprovision" ]] \
      || { echo "release: $appex_name has no embedded.mobileprovision" >&2; exit 1; }
    [[ -f "$appex/PrivacyInfo.xcprivacy" ]] \
      || { echo "release: $appex_name has no PrivacyInfo.xcprivacy" >&2; exit 1; }
    plutil -lint "$appex/PrivacyInfo.xcprivacy"
    codesign --verify --strict --verbose=2 "$appex"
    appex_sig="$(codesign -dvv "$appex" 2>&1)"
    grep -q '^Authority=Apple Distribution' <<<"$appex_sig" \
      || { echo "release: $appex_name is not signed for distribution" >&2; exit 1; }
    appex_ent="$out/${appex_name}.entitlements.plist"
    codesign -d --entitlements - --xml "$appex" > "$appex_ent"
    python3 -c '
import plistlib, sys
ent_path, expected_group, name = sys.argv[1], sys.argv[2], sys.argv[3]
with open(ent_path, "rb") as fh:
    ent = plistlib.load(fh)
allowed = {
    "com.apple.security.application-groups",
    "application-identifier",
    "com.apple.developer.team-identifier",
    "beta-reports-active",
    "get-task-allow",
}
extra = sorted(set(ent.keys()) - allowed)
if extra:
    sys.exit("release: " + name + " has disallowed entitlements: " + ", ".join(extra))
if ent.get("com.apple.security.application-groups") != [expected_group]:
    sys.exit("release: " + name + " application-groups " + repr(ent.get("com.apple.security.application-groups")) + " != " + repr([expected_group]))
if ent.get("get-task-allow") is True:
    sys.exit("release: " + name + " allows debugging (get-task-allow=true)")
' "$appex_ent" "$app_group" "$appex_name"
    if [[ "$appex_name" == *ShareExtension.appex ]]; then
      python3 -c '
import plistlib, sys
info_path, name = sys.argv[1], sys.argv[2]
with open(info_path, "rb") as fh:
    info = plistlib.load(fh)
rule = info.get("NSExtension", {}).get("NSExtensionAttributes", {}).get("NSExtensionActivationRule")
if not isinstance(rule, dict):
    sys.exit("release: " + name + " NSExtensionActivationRule must be an explicit image-only dictionary (never string / TRUEPREDICATE); got " + repr(rule))
if set(rule.keys()) != {"NSExtensionActivationSupportsImageWithMaxCount"}:
    sys.exit("release: " + name + " NSExtensionActivationRule has unexpected keys: " + repr(sorted(rule.keys())))
count = rule["NSExtensionActivationSupportsImageWithMaxCount"]
if isinstance(count, bool) or not isinstance(count, int) or not (1 <= count <= 9):
    sys.exit("release: " + name + " NSExtensionActivationSupportsImageWithMaxCount must be an integer 1..9; got " + repr(count))
' "$appex_info" "$appex_name"
    fi
  done < <(find "$app/PlugIns" -maxdepth 1 -type d -name '*.appex' | sort)
fi

uploaded=no
if [[ $upload -eq 1 ]]; then
  run xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$out/upload" \
    -exportOptionsPlist "$out/ExportOptions-upload.plist" \
    -allowProvisioningUpdates ${auth[@]+"${auth[@]}"}
  uploaded=yes
fi

if [[ $dry_run -eq 0 ]]; then
  {
    echo "Moments for iPhone $version ($build)"
    echo "commit: $commit"
    echo "bundle identifier: $bundle_id"
    echo "iCloud container: $container (signed environment: ${signed_container_env:-Production})"
    echo "push environment: $signed_aps_env"
    echo "built with: $xcode_version"
    echo "signed: Apple Distribution (App Store Connect)"
    echo "uploaded: $uploaded"
    echo "sha256: $(shasum -a 256 "$ipa" | cut -d' ' -f1)"
  } > "$out/BUILD-INFO.txt"
  cat "$out/BUILD-INFO.txt"
fi
echo "release: done: $ipa (uploaded: $uploaded)"
