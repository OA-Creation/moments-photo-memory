#!/bin/bash
# Moments sharing lab helper (docs/sharing-lab.md).
#
# Runs inside a macOS user set aside for the lab, signed in to the Apple
# Account that plays one side (owner or partner). The lab script, running in
# the Mac owner's own user, asks it through files in the lab's shared folder
# to start Moments from a fresh library, to start it again with its
# library as it is, to quit it, to save its log, or to open a share link.
#
#   bash /Users/Shared/MomentsLab/helper.sh install owner|partner
#       (once, in the test user: installs a login agent that runs `serve`)
#   bash /Users/Shared/MomentsLab/helper.sh uninstall
#
# Requests: <shared>/<role>/control/<name>.<id>.request; the answer goes to
# <name>.<id>.done, last line "ok" or "error: ...". A heartbeat in
# <shared>/<role>/helper.json says the user is logged in and listening, and
# names any problem that keeps the helper from working.
#
# Before it touches anything, the helper checks every time that this user
# is set aside for the lab: marked by `install`, not an administrator, and
# not the user that owns the lab's folder, which must be writable by that
# user only. So a library is only ever reset in a test user.
# macOS's bash 3.2: no associative arrays or other bash 4 features.
set -u

SHARED="${MOMENTS_LAB_SHARED:-/Users/Shared/MomentsLab}"
BUNDLE_ID="com.momentsphotomemory.Moments"
LABEL="com.momentsphotomemory.sharing-lab-helper"
LAB_HOME="$HOME/Library/Application Support/Moments Sharing Lab"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LINKS="$LAB_HOME/links"
LSREGISTER="${MOMENTS_LAB_LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"

usage() {
  echo "usage: helper.sh install owner|partner | uninstall | serve owner|partner" >&2
  exit 2
}

check_role() {
  case "${1:-}" in
    owner|partner) ;;
    *) usage ;;
  esac
}

# Whether group or others may write to a file or folder.
writable_by_others() {
  local mode
  mode="$(stat -f %Lp "$1" 2>/dev/null || echo 777)"
  mode="${mode: -2}"
  [ $(( (${mode:0:1} | ${mode:1:1}) & 2 )) -ne 0 ]
}

# Prints why this user must not run the lab, or nothing.
lab_problem() {
  local me runner
  me="$(id -un)"
  if [ ! -f "$LAB_HOME/lab-user" ]; then
    echo "$me is not marked as a lab user (run: helper.sh install owner|partner)"
    return
  fi
  if id -Gn | tr ' ' '\n' | grep -qx admin; then
    echo "$me is an administrator; the lab runs only in standard users"
    return
  fi
  runner="$(stat -f %Su "$SHARED" 2>/dev/null || true)"
  if [ -z "$runner" ] || [ "$runner" = "$me" ]; then
    echo "$SHARED must belong to the user that runs the lab, not $me"
    return
  fi
  # An access list entry could let someone else write there too.
  if [ "$(stat -f %Su "$SHARED/helper.sh" 2>/dev/null || true)" != "$runner" ] \
    || writable_by_others "$SHARED" || writable_by_others "$SHARED/helper.sh" \
    || ls -led "$SHARED" "$SHARED/helper.sh" 2>/dev/null | grep -Eq ' allow .*(write|add_|delete|append)'; then
    echo "$SHARED or its helper may be changed by someone other than $runner"
    return
  fi
  # The build this user copies and runs, the same way.
  local part
  for part in "$SHARED/build.noindex" "$SHARED/build.noindex/Moments.app"; do
    [ -e "$part" ] || continue
    if [ "$(stat -f %Su "$part" 2>/dev/null || true)" != "$runner" ] || writable_by_others "$part" \
      || ls -led "$part" 2>/dev/null | grep -Eq ' allow .*(write|add_|delete|append)'; then
      echo "$part may be changed by someone other than $runner"
      return
    fi
  done
}

install_helper() {
  local role="$1" shared_owner me
  check_role "$role"
  shared_owner="$(stat -f %Su "$SHARED" 2>/dev/null || true)"
  me="$(id -un)"
  if [ -z "$shared_owner" ] || [ ! -f "$SHARED/helper.sh" ]; then
    echo "No lab folder at $SHARED yet: run 'sharing_lab.py setup' in your own user first." >&2
    exit 1
  fi
  if [ "$shared_owner" = "$me" ]; then
    echo "This is the user that runs the lab ($me). Install the helper in a user set aside for the lab." >&2
    exit 1
  fi
  if id -Gn | tr ' ' '\n' | grep -qx admin; then
    echo "$me is an administrator. Install the helper in a standard user set aside for the lab." >&2
    exit 1
  fi
  if [ ! -w "$SHARED/$role" ]; then
    # The lab's next run (or `sharing_lab.py setup`) lets this user in.
    echo "Note: $me cannot write to $SHARED/$role yet; the lab lets it in on its next run."
  fi
  mkdir -p "$LAB_HOME" "$HOME/Library/LaunchAgents"
  # The app starts the lab only in a user that carries this mark.
  echo "$role" > "$LAB_HOME/lab-user"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$SHARED/helper.sh</string><string>serve</string><string>$role</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$LAB_HOME/helper.log</string>
  <key>StandardErrorPath</key><string>$LAB_HOME/helper.log</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "Moments sharing lab helper installed: this user plays the $role."
  echo "Switch back to your own user (Apple menu > your name); do not log this one out."
}

uninstall_helper() {
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  rm -f "$PLIST" "$LAB_HOME/lab-user"
  echo "Moments sharing lab helper removed from $(id -un)."
}

app_pid() {
  pgrep -U "$(id -u)" -x Moments | head -n 1
}

# A signal, not an Apple Event: nobody is in this session to allow one.
quit_app() {
  local i=0
  pkill -TERM -U "$(id -u)" -x Moments >/dev/null 2>&1 || true
  while [ -n "$(app_pid)" ] && [ "$i" -lt 10 ]; do
    sleep 1
    i=$((i + 1))
  done
  pkill -KILL -U "$(id -u)" -x Moments >/dev/null 2>&1 || true
  echo "ok"
}

# Starts Moments from the lab's build with an empty library, settings and
# sync state, listening to this role's mailbox. The last run's library is
# kept aside (one copy), never just deleted.
launch_app() {
  local role="$1" mode="${2:-mac}" problem
  [ -z "$mode" ] && mode="mac"
  [ "$mode" = "mac" ] || [ "$mode" = "phone" ] || { echo "error: unknown launch mode $mode"; return; }
  problem="$(lab_problem)"
  if [ -n "$problem" ]; then
    echo "error: $problem"
    return
  fi
  quit_app >/dev/null
  if [ ! -d "$SHARED/build.noindex/Moments.app" ]; then
    echo "error: no build at $SHARED/build.noindex/Moments.app"
    return
  fi
  rm -rf "$LAB_HOME/previous-library" "$LAB_HOME/profiles"
  if [ -d "$HOME/Library/Application Support/Moments" ]; then
    mv "$HOME/Library/Application Support/Moments" "$LAB_HOME/previous-library"
  fi
  rm -rf "$LAB_HOME/originals" \
    "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" "$HOME/Library/Caches/$BUNDLE_ID"
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
  mkdir -p "$LAB_HOME" "$HOME/MomentsLab.noindex"
  printf '%s\n' "$mode" > "$LAB_HOME/launch-mode"
  printf '%s\n' "$mode" > "$LAB_HOME/active-profile"
  # Older runs copied the app to ~/Applications, where Spotlight lists it.
  rm -rf "$HOME/Applications/Moments.app" "$HOME/MomentsLab.noindex/Moments.app"
  if ! ditto "$SHARED/build.noindex/Moments.app" "$HOME/MomentsLab.noindex/Moments.app"; then
    echo "error: could not copy the build"
    return
  fi
  rm -f "$SHARED/$role/logs/stuck.log"
  start_app "$role" "$mode"
}

# Quits Moments and starts it again with its library, settings and sync
# state as they are, as when the person opens it again later. The sync
# engine fetches at launch, so a change whose push has not come arrives
# then (sharing_lab.py asks for this only after waiting for the push).
reopen_app() {
  local role="$1" mode="${2:-}" problem
  [ -z "$mode" ] && [ -f "$LAB_HOME/launch-mode" ] && mode="$(cat "$LAB_HOME/launch-mode" 2>/dev/null || echo mac)"
  [ -z "$mode" ] && mode="mac"
  [ "$mode" = "mac" ] || [ "$mode" = "phone" ] || { echo "error: unknown launch mode $mode"; return; }
  problem="$(lab_problem)"
  if [ -n "$problem" ]; then
    echo "error: $problem"
    return
  fi
  if [ ! -d "$HOME/MomentsLab.noindex/Moments.app" ]; then
    echo "error: Moments was never launched in this user"
    return
  fi
  quit_app >/dev/null
  printf '%s\n' "$mode" > "$LAB_HOME/launch-mode"
  # Quit by a signal, the app leaves its window state behind, and macOS
  # would then ask whether to reopen its windows, which blocks the launch
  # with nobody in this session to answer. The library stays as it is.
  rm -rf "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
  start_app "$role" "$mode"
}

# Switches between saved lab profiles ("phone" with -MomentsPhonePushOnly and
# "mac" without it) on the same Apple Account, keeping each library separate.
switch_app() {
  local role="$1" target="${2:-}" current problem
  [ "$target" = "mac" ] || [ "$target" = "phone" ] || { echo "error: unknown profile $target"; return; }
  problem="$(lab_problem)"; [ -n "$problem" ] && { echo "error: $problem"; return; }
  [ -d "$HOME/MomentsLab.noindex/Moments.app" ] || { echo "error: Moments was never launched in this user"; return; }
  quit_app >/dev/null
  current="$(cat "$LAB_HOME/active-profile" 2>/dev/null || echo mac)"
  if [ "$current" != "$target" ]; then
    mkdir -p "$LAB_HOME/profiles" "$HOME/Library/Application Support"
    rm -rf "$LAB_HOME/profiles/$current"
    [ -d "$HOME/Library/Application Support/Moments" ] && mv "$HOME/Library/Application Support/Moments" "$LAB_HOME/profiles/$current"
    [ -d "$LAB_HOME/profiles/$target" ] && mv "$LAB_HOME/profiles/$target" "$HOME/Library/Application Support/Moments"
  fi
  printf '%s\n' "$target" > "$LAB_HOME/active-profile"
  printf '%s\n' "$target" > "$LAB_HOME/launch-mode"
  rm -rf "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" "$HOME/Library/Caches/$BUNDLE_ID"
  start_app "$role" "$target"
}

# Opens the copied build, listening to this role's mailbox. Not hidden
# (-j), so its window loads as a user's would; the lab itself starts at
# launch, window or not. Nobody sees it: this session is in the
# background. When the main thread stops answering for 3 s, the app writes
# where it was to stuck.log, which the run copies to its results.
start_app() {
  local role="$1" mode="${2:-mac}" i=0
  mkdir -p "$SHARED/$role/logs"
  set -- -MomentsSharingLab "$SHARED/$role" -MomentsUITestStuckLog "$SHARED/$role/logs/stuck.log"
  [ "$mode" = "phone" ] && set -- "$@" -MomentsPhonePushOnly
  open -n -g "$HOME/MomentsLab.noindex/Moments.app" --args "$@"
  while [ -z "$(app_pid)" ] && [ "$i" -lt 30 ]; do
    sleep 1
    i=$((i + 1))
  done
  if [ -z "$(app_pid)" ]; then
    echo "error: Moments did not start"
    return
  fi
  echo "ok"
}

# The fallback when the app cannot save its own log (sharing_lab.py asks
# the app first): the last minutes by the lab app's process id, so no other
# copy of Moments on this Mac is read. macOS may refuse this to a standard
# user; the file then says so.
save_log() {
  local role="$1" minutes="${2:-30}" pid
  pid="$(app_pid)"
  mkdir -p "$SHARED/$role/logs"
  case "$minutes" in
    ''|*[!0-9]*) minutes=30 ;;
  esac
  if [ -z "$pid" ]; then
    echo "Moments is not running in $(id -un)" > "$SHARED/$role/logs/app.log"
  else
    log show --last "${minutes}m" --style compact --predicate "processIdentifier == $pid" \
      > "$SHARED/$role/logs/app.log" 2>&1 || true
  fi
  echo "ok"
}

# Moments' crash, hang and spin reports of the last minutes in this user,
# into the role's log folder: the user that runs the lab cannot read this
# user's Library. Written with cat, so that user can read the copies.
save_crashes() {
  local role="$1" minutes="${2:-60}" report count=0
  case "$minutes" in
    ''|*[!0-9]*) minutes=60 ;;
  esac
  mkdir -p "$SHARED/$role/logs"
  rm -f "$SHARED/$role/logs/"crash-*
  while IFS= read -r report; do
    [ -f "$report" ] || continue
    if cat "$report" > "$SHARED/$role/logs/crash-$(basename "$report")"; then
      count=$((count + 1))
    fi
  done < <(find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 2 -type f -name 'Moments*' -mmin "-$minutes" 2>/dev/null)
  echo "$count report(s)"
  echo "ok"
}

# The Moments that macOS would open for a share link in this user.
chosen_app() {
  limited osascript -l JavaScript -e "ObjC.import('AppKit'); const u = \$.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier('$BUNDLE_ID'); u.isNil() ? '' : ObjC.unwrap(u.path)" 2>/dev/null
}

# Which programs show a window in this session: names of programs only.
window_owners() {
  limited osascript -l JavaScript -e "ObjC.import('CoreGraphics'); const all = ObjC.deepUnwrap(ObjC.castRefToObject(\$.CGWindowListCopyWindowInfo(1, 0))); [...new Set(all.map(w => w.kCGWindowOwnerName))].sort().join('\\n')" 2>/dev/null \
    || echo "(windows unknown)"
}

# Every Moments of this user that is not the lab's copy.
other_copies() {
  ps -axww -o pid=,uid=,comm= | while read -r pid uid path; do
    [ "$uid" = "$(id -u)" ] || continue
    case "$path" in
      "$HOME/MomentsLab.noindex/Moments.app/"*) ;;
      */Moments.app/Contents/MacOS/Moments) echo "$pid" ;;
    esac
  done
}

# Runs a command for at most 20 s: these talk to macOS, and one that never
# came back would block every later request.
limited() {
  local pid watch code
  "$@" &
  pid=$!
  ( i=0; while [ "$i" -lt 20 ]; do sleep 1; i=$((i + 1)); done; kill -KILL "$pid" ) >/dev/null 2>&1 &
  watch=$!
  wait "$pid" 2>/dev/null
  code=$?
  kill "$watch" >/dev/null 2>&1
  wait "$watch" 2>/dev/null
  return "$code"
}

# Stops any other copy of Moments while links are being tried, and
# remembers that there was one.
watch_copies() {
  local strays
  [ -f "$LINKS/forgotten" ] || return 0
  strays="$(other_copies)"
  [ -n "$strays" ] || return 0
  touch "$LINKS/stray"
  # shellcheck disable=SC2086
  kill -KILL $strays >/dev/null 2>&1
  return 0
}

# Hands a share link to macOS in this user, as a click on it does. macOS
# picks the app by its identifier, so it could start the released Moments in
# /Applications: this user's own list of apps first forgets every other copy
# (the files stay), and nothing is opened while macOS would still choose
# another one. The list gets them back in `close_links`, once no link can
# still be on its way; until then `serve` watches for another copy.
open_link() {
  local url="$1" ours="$HOME/MomentsLab.noindex/Moments.app" chosen code i=0
  local shape='^https://(www\.)?icloud\.com(\.cn)?/share/[A-Za-z0-9_#%.~-]+$'
  if ! [[ "$url" =~ $shape ]]; then
    echo "error: not a share link"
    return
  fi
  [ -n "$(app_pid)" ] || { echo "error: Moments is not running in this user"; return; }
  mkdir -p "$LINKS"
  touch "$LINKS/forgotten"
  chosen="$(chosen_app)"
  # What `close_links` must bring back: noted before anything is taken off.
  [ -f "$LINKS/first" ] || printf '%s\n' "$chosen" > "$LINKS/first"
  while [ -n "$chosen" ] && [ "$chosen" != "$ours" ] && [ "$i" -lt 5 ]; do
    # Written down first, so that it comes back whatever happens next.
    printf '%s\n' "$chosen" >> "$LINKS/forgotten"
    limited "$LSREGISTER" -u "$chosen" >/dev/null 2>&1
    i=$((i + 1))
    chosen="$(chosen_app)"
  done
  watch_copies
  if [ "$chosen" != "$ours" ] || [ -f "$LINKS/stray" ]; then
    echo "error: macOS would open another copy of Moments, or one was running; nothing was opened"
    return
  fi
  pgrep -U "$(id -u)" -x Safari >/dev/null 2>&1 || touch "$LINKS/no-safari"
  window_owners | sort > "$LINKS/windows"
  limited open "$url" >/dev/null 2>&1
  code=$?
  echo "open: $code"
  echo "ok"
}

# What showed up since the link was opened, or that another copy started.
check_link() {
  watch_copies
  if [ -f "$LINKS/stray" ]; then
    echo "error: macOS started another copy of Moments, which was stopped at once"
    return
  fi
  if [ -f "$LINKS/windows" ]; then
    window_owners | sort | comm -13 "$LINKS/windows" - | sed 's/^/new window: /'
  fi
  echo "ok"
}

# After the last link: the browser it may have opened closes, and this
# user's list of apps gets the other copies back. Says for each what
# lsregister answered and which copy macOS chooses before and after, since
# nobody can look into this user's list from outside; an error when it is
# not as it was. The home folder is written as ~.
close_links() {
  local path code first now failed=0
  [ -f "$LINKS/forgotten" ] || { echo "ok"; return; }
  [ -f "$LINKS/no-safari" ] && pkill -TERM -U "$(id -u)" -x Safari >/dev/null 2>&1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    limited "$LSREGISTER" -f "$path" >/dev/null 2>&1
    code=$?
    [ "$code" -eq 0 ] || failed=1
    echo "put back: $(short "$path"), lsregister said $code"
  done < "$LINKS/forgotten"
  first="$(cat "$LINKS/first" 2>/dev/null)"
  now="$(chosen_app)"
  echo "macOS chose before: $(short "${first:-(unknown)}")"
  echo "macOS chooses now: $(short "${now:-(unknown)}")"
  rm -rf "$LINKS"
  if [ "$failed" -ne 0 ] || [ -z "$now" ] || [ "$now" != "$first" ]; then
    echo "error: this user's list of apps is not as it was"
  else
    echo "ok"
  fi
}

short() {
  case "$1" in
    "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

beat() {
  local role="$1" problem="$2"
  printf '{"user": "%s", "role": "%s", "time": %s, "pid": "%s", "problem": "%s"}\n' \
    "$(id -un)" "$role" "$(date +%s)" "$(app_pid)" "$problem" > "$SHARED/$role/.helper.tmp" 2>/dev/null \
    && mv -f "$SHARED/$role/.helper.tmp" "$SHARED/$role/helper.json"
}

serve() {
  local role="$1" control request base name argument result problem started beating
  check_role "$role"
  control="$SHARED/$role/control"
  # A new helper (the lab copies it in on setup) takes over: launchd starts
  # this again (KeepAlive) when it exits.
  started="$(cksum < "$SHARED/helper.sh" 2>/dev/null || echo none)"
  while [ "$(cksum < "$SHARED/helper.sh" 2>/dev/null || echo none)" = "$started" ]; do
    mkdir -p "$control" 2>/dev/null || true
    problem="$(lab_problem)"
    beat "$role" "$problem"
    watch_copies
    for request in "$control"/*.request; do
      [ -e "$request" ] || continue
      base="$(basename "$request" .request)"
      name="${base%%.*}"
      argument="$(cat "$request" 2>/dev/null || true)"
      rm -f "$request"
      if [ -n "$problem" ]; then
        result="error: $problem"
      else
        # The heartbeat goes on while a request takes its time.
        ( while true; do sleep 10; beat "$role" ""; done ) &
        beating=$!
        case "$name" in
          launch) result="$(launch_app "$role" "$argument" 2>&1)" ;;
          reopen) result="$(reopen_app "$role" "$argument" 2>&1)" ;;
          switch) result="$(switch_app "$role" "$argument" 2>&1)" ;;
          quit) result="$(quit_app >/dev/null 2>&1; close_links 2>&1)" ;;
          logs) result="$(save_log "$role" "$argument" 2>&1)" ;;
          openlink) result="$(open_link "$argument" 2>&1)" ;;
          checklink) result="$(check_link 2>&1)" ;;
          closelinks) result="$(close_links 2>&1)" ;;
          crashes) result="$(save_crashes "$role" "$argument" 2>&1)" ;;
          *) result="error: unknown request $name" ;;
        esac
        kill "$beating" >/dev/null 2>&1 || true
        wait "$beating" 2>/dev/null || true
      fi
      printf '%s\n' "$result" > "$control/.$base.tmp" && mv -f "$control/.$base.tmp" "$control/$base.done"
    done
    sleep 2
  done
}

case "${1:-}" in
  install) install_helper "${2:-}" ;;
  uninstall) uninstall_helper ;;
  serve) serve "${2:-}" ;;
  *) usage ;;
esac
