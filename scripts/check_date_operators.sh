#!/usr/bin/env bash
set -euo pipefail

# Type-checks one Swift module's sources and fails if any of them compares two
# Dates with `>=` or `<=` (see scripts/check_date_operators.py for why the
# binary check alone misses this on CI's older SDK).
#
# Usage: scripts/check_date_operators.sh <module-name> <sources-dir> [swiftc args...]
#   Linux:  scripts/check_date_operators.sh MomentsCore macos/MomentsCore/Sources/MomentsCore
#   macOS:  scripts/check_date_operators.sh Moments macos/Sources/Moments \
#             -sdk "$(xcrun --sdk macosx --show-sdk-path)" -target arm64-apple-macos15.0 \
#             -I macos/.derivedData/Build/Products/Debug

if [[ $# -lt 2 ]]; then
  echo "usage: $0 <module-name> <sources-dir> [swiftc args...]" >&2
  exit 2
fi

here="$(cd "$(dirname "$0")" && pwd)"
module="$1"
sources="$2"
shift 2

python3 "$here/check_date_operators.py" --self-test

files=()
while IFS= read -r file; do
  files+=("$file")
done < <(find "$sources" -name '*.swift' -print | sort)
if [[ ${#files[@]} -eq 0 ]]; then
  echo "date operator check: no Swift files in $sources" >&2
  exit 2
fi

dump="$(mktemp)"
trap 'rm -f "$dump"' EXIT
# Swift writes the dump to stdout or stderr depending on the version.
status=0
swiftc -dump-ast -parse-as-library -module-name "$module" "$@" "${files[@]}" >"$dump" 2>&1 || status=$?
if [[ $status -ne 0 ]]; then
  # A compiler error starts with the file and its position; the dump itself
  # is full of "error:" argument labels, which say nothing.
  errors="$(grep -E '^[^ (]+\.swift:[0-9]+:[0-9]+: error: ' "$dump" | head -40 || true)"
  if [[ -n "$errors" ]]; then
    echo "$errors" >&2
  else
    echo "date operator check: swiftc printed no error; the end of its output:" >&2
    tail -n 40 "$dump" >&2
  fi
  echo "date operator check: swiftc -dump-ast failed for $module (exit $status)" >&2
  exit 1
fi
python3 "$here/check_date_operators.py" "$dump"
