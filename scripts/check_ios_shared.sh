#!/usr/bin/env bash
set -euo pipefail

# Type-checks the app sources that the future iPhone app will share with the
# Mac app against the iOS SDK, so a Mac-only API cannot creep into them.
#
# The shared sources are listed in macos/ios-shared-sources.txt (one path per
# line, relative to macos/Sources/Moments; # starts a comment). MomentsCore is
# compiled for iOS first, straight from its sources, so the check does not
# depend on the package manifest's platform list.
#
# Usage (macOS with Xcode):
#   scripts/check_ios_shared.sh            check the listed files, fail on any error
#   scripts/check_ios_shared.sh --survey   type-check every app file for iOS and
#                                          print the errors per file (never fails)
#   mac-ci-turn --build scripts/check_ios_shared.sh --build   build the full iPhone scheme
#   scripts/check_ios_shared.sh --needed   print whether origin/main...HEAD needs --build

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
app="$root/macos/Sources/Moments"
core="$root/macos/MomentsCore/Sources/MomentsCore"
list="$root/macos/ios-shared-sources.txt"
mode="${1:-check}"
if [[ "$mode" == "--needed" ]]; then
  if [[ $# -ne 1 ]]; then
    echo "usage: scripts/check_ios_shared.sh --needed" >&2
    exit 2
  fi
  python3 - "$root" <<'PY'
from pathlib import Path
import os
import subprocess
import sys

root = Path(sys.argv[1])
# Treat moves as deletion plus addition so both paths count. NUL separators
# keep Git from quoting paths, including non-ASCII names.
diff = subprocess.run(
    ["git", "diff", "--name-only", "--no-renames", "-z", "origin/main...HEAD", "--"],
    cwd=root, stdout=subprocess.PIPE)
if diff.returncode:
    sys.exit("Cannot compare origin/main...HEAD. Fetch origin/main and check the shared history.")

manifest = "macos/ios-shared-sources.txt"
paths = set(os.fsdecode(diff.stdout).split("\0"))
needed = manifest in paths or any(
    path.startswith(("macos/MomentsCore/", "macos/Sources/MomentsPhone/")) for path in paths)
if not needed:
    for line in (root / manifest).read_text(encoding="utf-8").splitlines():
        name = line.partition("#")[0].strip()
        if name and "macos/Sources/Moments/" + name in paths:
            needed = True
            break
print("needed" if needed else "not needed")
PY
  exit 0
fi

if [[ "$mode" == "--build" ]]; then
  if [[ $# -ne 1 ]]; then
    echo "usage: scripts/check_ios_shared.sh --build" >&2
    exit 2
  fi
  derived_data="$root/macos/DerivedData/MomentsPhone-Debug.noindex"
  # Reject redirected output directories before creating anything in them.
  for directory in "$root/macos" "$root/macos/DerivedData" "$derived_data" "$derived_data/project"; do
    if [[ -L "$directory" ]]; then
      echo "Refusing symlink in build output path: $directory" >&2
      exit 1
    fi
  done
  mkdir -p "$derived_data/project"

  # The generated project refers to Config, ../demo and ../scripts relative to its root.
  ensure_link() {
    local link="$1" target="$2"
    if [[ ! -d "$target" || -L "$target" ]]; then
      echo "Expected a worktree directory at $target" >&2
      exit 1
    fi
    if [[ -L "$link" && ! -e "$link" ]]; then
      unlink "$link"
    fi
    if [[ -L "$link" ]]; then
      if [[ ! "$link" -ef "$target" ]]; then
        echo "Unexpected link at $link (expected $target)" >&2
        exit 1
      fi
    elif [[ -e "$link" ]]; then
      echo "Expected a symlink at $link" >&2
      exit 1
    else
      ln -s "$target" "$link"
    fi
  }
  ensure_link "$derived_data/project/Config" "$root/macos/Config"
  ensure_link "$derived_data/demo" "$root/demo"
  ensure_link "$derived_data/scripts" "$root/scripts"
  SECONDS=0
  python3 "$root/scripts/ios_shared_sources.py" --check
  xcodegen generate --spec "$root/macos/project.yml" \
    --project "$derived_data/project" \
    --project-root "$root/macos" \
    --cache-path "$derived_data/xcodegen-cache.json" \
    --quiet
  xcodebuild \
    -project "$derived_data/project/Moments.xcodeproj" \
    -scheme MomentsPhone \
    -configuration Debug \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data" \
    CODE_SIGNING_ALLOWED=NO \
    -quiet \
    build
  echo "iPhone build: MomentsPhone built for generic iOS in ${SECONDS}s"
  exit 0
fi

if [[ "$mode" != "check" && "$mode" != "--survey" ]]; then
  echo "usage: scripts/check_ios_shared.sh [--survey|--build|--needed]" >&2
  exit 2
fi

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
# The iPhone app's lowest system (deploymentTarget in macos/project.yml), so
# shared code may use what that system has, such as Liquid Glass.
target="arm64-apple-ios26.0-simulator"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

core_files=()
while IFS= read -r file; do core_files+=("$file"); done < <(find "$core" -name '*.swift' -print | sort)
echo "iOS check: compiling MomentsCore (${#core_files[@]} files) for $target"
xcrun swiftc -emit-module -parse-as-library -module-name MomentsCore -swift-version 5 \
  -sdk "$sdk" -target "$target" -emit-module-path "$work/MomentsCore.swiftmodule" \
  "${core_files[@]}"

app_files=()
if [[ "$mode" == "--survey" ]]; then
  # A missing module stops the type checker at the first file, so the survey
  # checks a copy in which `import AppKit` reads `import UIKit`: every use of
  # an AppKit-only type then shows up as its own error.
  mkdir -p "$work/app"
  (cd "$app" && find . -name '*.swift' -print) | while IFS= read -r rel; do
    mkdir -p "$work/app/$(dirname "$rel")"
    sed -E 's/^import (AppKit|Cocoa)$/import UIKit/' "$app/$rel" > "$work/app/$rel"
  done
  app="$work/app"
  while IFS= read -r file; do app_files+=("$file"); done < <(find "$app" -name '*.swift' -print | sort)
else
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    if [[ ! -f "$app/$line" ]]; then
      echo "iOS check: $line is listed in ios-shared-sources.txt but does not exist" >&2
      exit 1
    fi
    app_files+=("$app/$line")
  done < "$list"
fi
echo "iOS check: type-checking ${#app_files[@]} app files for $target"

typecheck() {
  xcrun swiftc -typecheck -continue-building-after-errors -parse-as-library -module-name Moments -swift-version 5 \
    -sdk "$sdk" -target "$target" -I "$work" "$@" "${app_files[@]}"
}

if [[ "$mode" == "--survey" ]]; then
  typecheck -D DEBUG > "$work/typecheck.log" 2>&1 || true
  grep -E ': error: ' "$work/typecheck.log" | sed -E "s#^$app/##" > "$work/errors.txt" || true
  echo "iOS survey: $(wc -l < "$work/errors.txt" | tr -d ' ') errors"
  echo "--- errors per file"
  cut -d: -f1 "$work/errors.txt" | sort | uniq -c | sort -rn
  echo "--- all errors"
  cat "$work/errors.txt"
  exit 0
fi

# Debug builds compile the test-only code under `#if DEBUG`; check both. Each
# type-check runs on one core, so the two run side by side.
typecheck -D DEBUG > "$work/debug.log" 2>&1 &
debug=$!
typecheck > "$work/release.log" 2>&1 &
release=$!
failed=0
for config in debug release; do
  if ! wait "${!config}"; then
    failed=1
    echo "iOS check ($config): errors" >&2
    # A compiler crash or a driver failure leaves no "error:" line: show
    # the end of the log instead.
    if grep -qE ': error: ' "$work/$config.log"; then
      grep -E ': error: ' "$work/$config.log" | sed -E "s#^$app/##" | head -80 >&2 || true
    else
      tail -40 "$work/$config.log" >&2
    fi
  fi
done
if [[ $failed -ne 0 ]]; then
  echo "iOS check: the shared sources do not type-check for iOS (see above)." >&2
  echo "Wrap the Mac-only part in #if os(macOS), or take the file off macos/ios-shared-sources.txt." >&2
  exit 1
fi
echo "iOS check: ${#app_files[@]} shared files type-check for iOS (debug and release)"
