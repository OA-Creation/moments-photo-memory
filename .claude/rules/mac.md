---
paths:
  - "macos/project.yml"
  - "macos/Tests/**"
  - "macos/Config/**"
  - "scripts/ui_core_tests.txt"
  - "scripts/check_ios_shared.sh"
---

# Working on the owner's Mac

Everything that needs macOS runs here, not on GitHub's Macs: builds, unit tests, simulator tests, UI tests, timing.
A session that runs anything on this Mac reads this file first.

- Keep build products in a `.noindex` folder inside your worktree.
  Queue every build and test through `mac-ci-turn`:

| What | Command |
|---|---|
| builds and Mac unit tests (`MomentsTests`, `MomentsCore`) | `mac-ci-turn --build <command>` |
| iPhone simulator tests | `mac-ci-turn --window <command>` |
| Mac UI tests, in a clone of the Tart virtual machine image `maple-ci-moments` | `mac-ci-turn --vm --vm-name <name> <command>` |

- **Nothing opens a window or takes focus on the Mac's own screen.** Real-window UI tests run only in the virtual machine.
  Delete your clone after the run, and do not run `tart list` or `tart get` while a virtual machine may be starting: it makes the start fail.
- The Footprints globe tests need Apple's map resources inside the virtual machine.
  On a clone that had not received them MapKit drew a flat map for as long as it was watched; the tests then say the map fills its whole frame.
  That is a failure to repair on the machine (its network, or the image), never a reason to skip the tests or call them passed.
- Simulators are shared: use one that is already booted, leave it running, at most 2 at once, and never erase one.
- **Tests never touch real data**: not the owner's Moments store, settings, containers, photo library, Keychain or sign-ins.
  Use in-memory stores or temporary folders, leave nothing in `~/Library`, never start the owner's own copy of the app, and never run a program with a window under a fake home folder.
  Only `scripts/sharing_lab.py` and its helper use the sharing lab's folders.
- Install into /Applications only when the owner asks for that build.
- **A test build is always recognisable.** The build names it by itself: "Moments 测试版 <version> (<commit count>)" on the Mac, "Moments 测试版" on the iPhone with the numbers in Settings › About.
  Never pass another name, rename the file or raise `CFBundleVersion` (that 1 keeps the updater off); only the release path sets the plain "Moments".
- **Remove a test build when its test ends**: the app you built or copied, on the Mac, in the virtual machine or on the owner's iPhone, and its build products.
  Never remove `/Applications/Moments.app`, a library, logs, reports or pictures, or an app you cannot tell is a test build; ask instead.
- Logs, screenshots and drafts stay in the gitignored `local-data/`; report only failures and totals.

## What to run

Every Swift change gets these on its final commit:

- The Mac build, `MomentsTests` and `MomentsCore`; the iPhone build when `scripts/check_ios_shared.sh --needed` asks for it (`.claude/rules/iphone.md`), and the iPhone unit and UI tests for changes that touch the iPhone app.
  Several small topics may share a run, reported per commit.
  UI tests: the core list in `scripts/ui_core_tests.txt` when the change touches anything a window shows; the **whole suite** when it is high-risk (`python3 scripts/check_high_risk.py changes origin/main HEAD` prints why) or changes the UI tests, that list or `ui-tests.yml` (not when the only test files it changes are the page probe or the release tour).
  Two-person sharing is checked only with the sharing lab (`scripts/sharing_lab.py`, `docs/sharing-lab.md`) and its own test accounts, against CloudKit's development environment.
  The report names the commit, each command, and pass or fail with the failing tests.

The Mac app builds with `xcodegen generate --spec macos/project.yml`, then `xcodebuild -project macos/Moments.xcodeproj -scheme Moments -destination 'platform=macOS' -derivedDataPath macos/.derivedData CODE_SIGNING_ALLOWED=NO build test`.
