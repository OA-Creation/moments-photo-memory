# Moments · rules for coding agents

This file is the **only** place repository rules live.
Change a rule by redesigning the section it belongs to and updating this file in the same change; do not add patches elsewhere (no second rules file, no progress board).
Progress, plans and status belong to the project threads and their checklists, not to the repository.

## Read first

| Before you change | Read | Checked by |
|---|---|---|
| anything: where it lives, which shared path it must use | `docs/architecture.md` | `scripts/check_docs.py`, `scripts/check_design.py` |
| a screen, sheet or control, or how anything looks | `docs/design/ui.md` (tones, type, corners, spacing, shared components), UI below, `macos/Sources/Moments/Design/Paper.swift` | `scripts/check_design.py`, `scripts/check_tour.py`, the UI tests |
| a page or state the owner approved in a mock-up | `docs/design/approved/` (one list per mock-up, row by row), UI below | `scripts/check_mockups.py`, the UI tests the lists name |
| how anything moves | `docs/design/motion.md` (tempos, numbers, each scene, Reduce Motion), UI below, `Motion` in `macos/Sources/Moments/Design/Paper.swift`, `macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift` | `scripts/check_docs.py`, `scripts/check_design.py`, the UI tests |
| user-visible text | `docs/design/copy.md` (names, glossary, punctuation), UI below, `scripts/add_translations.py` | `scripts/check_design.py`, `scripts/check_localization.py` |
| stored data or a migration | Data compatibility below, `macos/Sources/Moments/Models.swift` | the whole UI suite (see CI) |
| sharing or sync | `docs/sharing-lab.md`, the sharing rows of `docs/architecture.md` | the sharing lab (see Verification) |
| speed | Performance work below | the page probe |
| a file the iPhone app will share | `macos/ios-shared-sources.txt` | `ios.yml` (the iPhone Debug and Release builds), `scripts/check_design.py`; `scripts/check_ios_shared.sh --survey` by hand to see what else would type-check for iOS |
| anything in the iPhone app | "Where iPhone code goes" in `docs/architecture.md`, the iPhone section of `docs/design/ui.md`, iPhone below | `scripts/check_design.py`, `scripts/check_tour.py`, `scripts/check_mockups.py`, `scripts/check_docs.py` |
| CI or a workflow | CI below | `scripts/check_docs.py` |
| what may leave the device | Privacy below | `scripts/check_privacy.py` |
| a document | Docs and design checks below | `scripts/check_docs.py` |
| a release | Releases below | `scripts/preflight.py`: local Python checks, local Mac build and headless tests via `mac-ci-turn`, and the three active GitHub checks |

## Project

Moments is a private app for two people to organize photos, places and shared memories, on the Mac and on the iPhone. No Windows, iPad or Android.

- The Mac app is a **native SwiftUI app** in `macos/` (macOS 15+, SwiftData, Vision and a bundled SFace model for faces, MapKit, PhotoKit; CloudKit sharing of chosen trips with one partner, sync layer in `MomentsCore/Sync`).
- The iPhone app (being built, iOS 26+, iPhone only, portrait) is a second app in the same project (`macos/project.yml`), in `macos/Sources/MomentsPhone/`.
  It builds the package and the shared files listed in `macos/ios-shared-sources.txt` with the Mac app, and adds only its own pages; see iPhone below.
  Both apps ship together, one version from one commit.
- The first web prototype is kept on the branch `archive/first-web-prototype` as a memento: it is not built, checked or referred to, and never merged back into `main`.
- A cloud sandbox can run Python, the privacy check and the `MomentsCore` package tests (Linux).
  Daily Swift builds and headless unit tests run locally on the owner's Mac across parallel `git worktree`s through `mac-ci-turn` (never stealing foreground focus).
  Formal Mac releases are built, signed, notarized and packaged on GitHub's cloud macOS runners when a `v*` tag is pushed.
- The owner's Mac runs a newer macOS than GitHub's hosted macOS image and has no Apple Intelligence, so some problems appear only there.
  Reproduce with automated tests first; if that is impossible, say the fix is a guess and put the check on the owner's handover list (see Verification).

## Who decides

- **The owner decides product questions**: adding or removing features, visible UI style and interaction trade-offs, any user-visible text (even one word), defaults, and what data leaves the device (for example what an AI feature sends).
  Test: would the owner notice it and possibly disagree?
  If so, ask.
  Ask once, with a recommendation.
- **Everything else is technical** (bug fixes, optimizations, refactors, tests, CI and workflow changes) and goes ahead once evidence and checks pass.
  Never ask "can I merge?" for these.
- Never invent a product-level acceptance threshold (for example a performance target). Propose one with evidence and let the owner confirm it.
- If a request can be read two ways, start on the most likely reading and say which one you chose.

## Threads and work split

- The project coordinator talks with the owner and starts threads with a brief: the owner's words, done criteria, background and hard limits.
  Threads message each other only when their work depends on each other.
- A large request gets a planning thread first.
  The planning thread only plans.
  The plan is split into work packages that do not overlap (different screens, files or modules); each package gets its own thread and branch.
  Cloud threads have no fixed limit: open another whenever its work is independent.
  Before opening one, compare its files with every open PR and every working thread; if they would change the same files or the same PR, queue it behind that thread instead.
  Never give one module to two threads at once.
- Daily development on the owner's Mac runs across parallel `git worktree`s (at most 3 heavy local tasks at a time via `mac-ci-turn`) using local incremental builds and headless unit tests (`MomentsTests`, `MomentsCore`).
  Nothing opens a window or steals foreground focus while the owner is using the Mac.
  Real-window UI tests run only inside the local Tart macOS virtual machine (`maple-ci-moments`) on the owner's Mac, never on the Mac's own screen.
- **A pull request's Mac checks run on the owner's Mac, not on GitHub's Macs** (owner, 12-14: run the checks locally, don't queue in the cloud).
  The coordinator asks a Claude Code session on the owner's Mac (reached through Remote Control) to check out the PR's branch at its head commit and run, through `mac-ci-turn`: the Mac build and the headless unit tests (`MomentsTests`, `MomentsCore`) for any Swift change, and the UI tests inside the local Tart virtual machine (`maple-ci-moments`) when the change touches anything a window shows, the UI tests or their core list, or is high-risk (`python3 scripts/check_high_risk.py changes origin/main HEAD` prints why; a high-risk change runs the whole UI suite, any other the core list in `scripts/ui_core_tests.txt`).
  The session reports back the commit, each command it ran, and pass or fail with the failing tests; the report goes on the PR thread's checklist.
  A new push to the PR needs a new report for its new head.
- Model and effort when starting a thread: code threads: Opus 5.5 (bug fixes and small features medium; cross-module work, performance, algorithms and planning xhigh); per-batch check threads (open the PR, queue it, read failures, fix small things, merge): Sonnet 5.5; purely mechanical work (watching checks, re-running a flaky job, queueing, changing a setting): Haiku subtasks of the check thread; lookups and setup guidance: Sonnet 5.5 medium; documentation and copy: Sonnet 5.5 high;.
  A mixed task takes the highest tier it needs.
  The independent review (see Review) is a separate job at Opus 5.5 high, at most one round.
  Do not use Fable unless the owner names it.
- After a thread's PR merges, reset its branch to the latest `main` before the next PR on that branch.
- **iPhone work is split by folder.** A page thread changes only its page's folder in the iPhone app (`Chapters`, `ChapterRead`, `Writing`, `Comments`, `Recent`, `Welcome`, `Status`, `Settings`, later `People`, `Moments`, `Map`), its own test and tour files, and its `docs/design/approved/iphone-<page>.md`.
  Everything else has one owner thread at a time, and other threads ask it through the coordinator: the iPhone app's `App/` folder and the iPhone part of `macos/project.yml` (the app thread); its `Design/` folder, the colour pairs in `Paper.swift` and the iPhone section of `docs/design/ui.md` (the design-foundation thread); the package's `Sync/`, the app's `Sharing/`, `SyncSchema.swift` and the CloudKit schema (the sync thread, alone); the iPhone test targets, their tour framework and the iPhone workflow (the test-foundation thread); `PhotoReplica.swift` and `ReplicaRecords.swift` (the replica thread).
  Where a package needs a change in someone else's file, it queues behind that thread.
- Each thread writes, tests and checks its own code; work is not handed to coding agents or services outside the project.
  Should any outside service ever see project content, it may only receive what is already in this public repository: never photos, EXIF, GPS, real paths, Apple Photos data, personal memories or credentials, and never gitignored files such as `macos/Config/Local.xcconfig`.

## Pull requests

- Every PR is based on `main`. Never base a PR on another PR's branch, and there is no integration or "assemble the preview" thread.
- Keep PRs small, one concern each. When two PRs touch the same file, whoever merges second merges `main` into the branch and resolves the conflict.
- Split a PR that mixes fixes with a product decision, so the fixes can merge while the decision waits.
- Open the PR as a **draft** while iterating; once local incremental build/headless unit tests and the fast Linux/Guard checks pass, mark it ready and enable squash `auto-merge` into `main`.
  Daily PRs and merge-queue groups require only the three fast GitHub Linux/Guard checks (`MomentsCore tests`, `Repository checks`, `Docs and design guard` from `linux.yml` and `guard.yml`); no GitHub Mac CI runs on pull requests or in the merge queue.
  The Mac build, unit tests and UI tests run on the owner's Mac instead (see Threads and work split).
- **A coding thread only writes code:** it runs unit tests, type check and lint, pushes the branch and ends. A per-batch check thread then opens the PR, queues it, reads failures, fixes small things and merges; a one- or two-file fix is pushed and queued by its own author with no check thread. **Whoever holds the PR subscribes to its activity (`subscribe_pr_activity`) right after opening it and ends the turn.** CI results, reviews and merge conflicts wake the thread.
  Never sleep, poll, or schedule a "check CI every few minutes" routine.
  A scheduled check-in is only for something time-based that no event announces; space such check-ins further apart each time and stop after a few with no change.
- Tell the owner about a PR at most twice: when it is up, and when it needs them. Fixes in between go on the checklist.
- A PR that has no checks yet, or whose checks are skipped, is not green.
  Never claim a check passed when it was skipped.

## Merging

- The check thread (the author, for a one- or two-file fix) squash-merges the PR once every check is green on the head commit and its self-test passed, then tells the owner.
  Use the PR title with its number as the commit title.
- Before merging confirm that the three required Linux/Guard checks (`MomentsCore tests`, `Repository checks`, `Docs and design guard`) passed on the head commit and, for any Swift change, that the owner's Mac session reported the Mac build, unit tests and (where they apply) the UI tests in the local Tart virtual machine (`maple-ci-moments`) passing on that same commit.
  Those two together are enough to merge.
  The old `macci` self-hosted Mac CI runner has been removed, and `macos.yml`, `ui-tests.yml` and `ios.yml` do not run on pull requests or merge-queue groups, so nothing waits on them.
- PRs that wait for the owner: anything that is a product decision (see Who decides) and any release step.
- **Docs-only small edits** (this file, comments, notes): run the privacy and whitespace checks locally, then push straight to `main`; no PR.
  The lists in `docs/design/approved/` are the exception: they change only through a PR (see UI).
- Red CI: first check whether `main` is red too (its latest batch, see CI).
  If so, fix `main` in its own small PR instead of working around it.
  Otherwise the author reads the log, fixes and pushes until green.
- A job that died before any test ran (checkout, install, runner loss) may be re-run once ("Re-run failed jobs"). A second failure is real.
- Never skip, disable or quarantine a test to get green; never push an empty commit or close and reopen a PR to re-run CI; never rewrite history on someone else's branch.
- Tagging and releases always need the owner's go-ahead (see Releases).

## Review

Default quality comes from the author's self-test plus CI.
An extra independent review by Opus 5.5 at high effort is required, at most one round, only for sync, data structures and migrations, privacy and secrets; there is no other review tier (owner, 12-08: cross-module, performance and CI changes no longer need one).
The reviewer is read-only: it checks the diff against `main`, the acceptance criteria, the privacy rules and the named tests, reports findings with file and line references (most severe first), lists missing tests and risks, and ends with exactly one verdict: `APPROVED` or `CHANGES_REQUESTED`.

## CI

| Workflow | Runs on | When | What |
|---|---|---|---|
| `linux.yml` | ubuntu | every push to a PR (drafts included) and to `main` | `swift test` for the `MomentsCore` package; the scripts' tests (`tests/`), privacy check, CloudKit schema check, whitespace check |
| `guard.yml` | ubuntu | every PR (drafts included) when it is opened, pushed, marked ready or its description is edited, and every push to `main` | in seconds: `scripts/check_docs.py`, `scripts/check_design.py`, `scripts/check_tour.py` and `scripts/check_mockups.py` (see Docs and design checks); `scripts/check_high_risk.py` (see High-risk PRs below) |
| `macos.yml` | GitHub hosted Mac (on demand only; legacy `macci` self-hosted runner removed) | manual dispatch only, and main's batch while `main-batch.yml` is on (no `pull_request` or `merge_group` trigger; disabled in Actions since 12-09, so enable it before a manual run) | app build + `MomentsTests`, UI test compile, `MomentsCore` tests, translation check; `daily_check` on GitHub's macOS 15 image |
| `ios.yml` | GitHub hosted Mac (on demand only; legacy `macci` self-hosted runner removed) | manual dispatch only, and main's batch while `main-batch.yml` is on (no `pull_request` or `merge_group` trigger; disabled in Actions since 12-09, so enable it before a manual run) | shared-source check, iPhone Debug/Release build, `MomentsPhoneTests`, `MomentsPhoneUITests` and `suite: tour` |
| `ui-tests.yml` | GitHub hosted Mac (on demand only; a PR's UI tests run in the local Tart virtual machine (`maple-ci-moments`) on the owner's Mac) | manual dispatch only (`suite: tour`, `only_testing`), and main's batch while `main-batch.yml` is on (no `pull_request` or `merge_group` trigger; disabled in Actions since 12-09, so enable it before a manual run) | Mac UI test suite on synthetic data and `suite: tour` release overview images |
| `main-batch.yml` | ubuntu (legacy batch gate; disabled in Actions since 12-09) | merge to `main`, hourly or manual `force` | legacy batch gate (`scripts/main_batch_gate.py`) |
| `release-mac.yml` | ubuntu (`validate`) + GitHub hosted `xcode-27` (`release`) | ONLY `push` of `v*` tags and manual `workflow_dispatch` (never `pull_request` or `merge_group`) | plain manual dispatch builds only the unsigned test app without secrets, explicit re-releases require the existing tag at HEAD, and release validation checks tag/version alignment across `Moments`, `MomentsPhone` and `MomentsMacWidgets` (including optional `workflow_dispatch` `release_tag`), required signing secrets (`APPLE_PROVISIONING_PROFILE` and `APPLE_MAC_WIDGET_PROVISIONING_PROFILE`) and, for a release, the release notes on Linux first; selects the newest non-beta Xcode 27.x, builds arm64 Release with Developer ID signing + Production CloudKit & App Group provisioning profiles (stamping embedded `.appex` extensions inside-out), verifies signature/entitlements (including `com.apple.security.device.audio-input`)/`NSMicrophoneUsageDescription`/icon/embedded `.appex` bundles/`check_app_archs.sh`/`check_date_symbols.sh`, packages and signs `Moments_macOS_arm64_<version>.dmg`, notarizes and staples the DMG, signs it for Sparkle with the `SPARKLE_ED_PRIVATE_KEY` secret and writes `appcast.xml` (`scripts/sparkle_appcast.py`: tag equals the app's version, signature checked against the app's `SUPublicEDKey`; a release without the secret or the notes fails), writes `Moments_macOS_arm64_<version>.dmg.sha256` and `BUILD-INFO.txt`, uploads them as a workflow artifact, and creates (draft) or updates the GitHub Release (attaching only `.dmg`, `.dmg.sha256` and `appcast.xml`, cleaning legacy `.zip`/`BUILD-INFO.txt` assets, and embedding `BUILD-INFO.txt` inside `docs/release-notes/<version>.md` notes) |
| `release-ios-testflight.yml` | ubuntu (`validate`) + GitHub hosted `xcode-27` (`release`) | ONLY `push` of `v*` tags and manual `workflow_dispatch` (never `pull_request` or `merge_group`) | validates `MomentsPhone` and embedded iOS extensions (`MomentsPhoneWidgets`, `MomentsShareExtension`) version alignment and required secret presence on Linux first; selects the newest non-beta Xcode 27.x, defaults to an unsigned manual test build, signs `MomentsPhone` and its extensions for verification or upload using a saved Apple Distribution identity and three App Store profiles with production App Group `group.com.momentsphotomemory.Moments`, verifies signature/entitlements/icon/`NSMicrophoneUsageDescription`/`PrivacyInfo.xcprivacy`/`MomentsAppGroupIdentifier`/explicit activation rules on both the main app and every `PlugIns/*.appex`, uses ASC credentials to validate and upload the IPA via `altool` only for tags or explicit uploads, and optionally assigns only to an explicitly named internal group (`isInternalGroup === true`) via `scripts/asc_testflight.mjs` |

- A new push cancels the older run of the same PR, so each PR head is checked once.
- **The Mac workflows (`macos.yml`, `ui-tests.yml`, `ios.yml`) do not run on pull requests or in the merge queue** (owner, 12-14): a PR's Mac build, unit tests and UI tests run on the owner's Mac (see Threads and work split), and GitHub's merge queue (since the move to the OA-Creation organization, 12-06) waits only on the three Linux/Guard checks.
  Their pull-request jobs (`pick`/`plan`, `passed`, `scripts/already_passed.py`) are still in the files but never start.
- **Never take in `main` just to be current.** A PR merges when it has no conflict; take in `main` only to settle a conflict, and settle it without touching the PR's own lines in `macos/` when the conflict is elsewhere, so the Mac checks need not run again.
- Each Mac workflow starts only for the files it can be affected by.
  When a workflow starts depending on a new file outside `macos/` (a script, fixture or check), add that file to its list in `.github/ci-paths/` in the same change; when unsure whether a file matters, list it.
  main's batch (`main-batch.yml`) and `guard.yml`'s high-risk check read these lists.
- **`main` is checked in batches, not after every merge:** each PR already passes the Mac build, unit tests and core UI tests on the owner's Mac before it merges.
  `main-batch.yml` is disabled in Actions (12-09), so no batch runs now; the rest of this point applies when it is turned back on.
  Nobody is mailed when a batch fails (the bot starts it), so the `batch-checks` status on `main` is where a red batch shows.
  A red batch blocks further merges until it is located; when it died before any test ran or the failure is not reproducible, re-run its failed run once (as for a PR), and the next hourly check turns it green if the re-run passes.
  Otherwise locate it: run the failing check on the merges in between, halving the range each time (dispatch on your own branch reset to that commit, or on the owner's Mac at night), then fix it in its own small PR.
- **High-risk PRs run the whole UI suite themselves** (in the local Tart virtual machine (`maple-ci-moments`) on the owner's Mac) and never wait for a batch.
  A file says it is high-risk in a comment line of its own, `// high-risk: <what it keeps>` (`#` in scripts, `<!-- … -->` in plists), so the list moves with the files: stored data and its migrations (`Models.swift`, the frozen schemas, `AppIdentityMigration.swift`), the library's decisions and the files kept beside the store, sharing and the sync format (`Sharing/`, `MomentsCore` `Sync/`), backups, and the app's identity and signing (`Signing.xcconfig`, `Moments-Info.plist`, entitlements, `scripts/release_mac.sh`); `python3 scripts/check_high_risk.py list` shows them all.
  Any file declaring a SwiftData `@Model`, a version bump and the two CloudKit schema files (`macos/Config/CloudKitSchema.ckdb` and `CloudKitSchema.deployed.ckdb`, which cannot hold a comment and are listed in the script) count without a line.
  The Mac session (and `ui-tests.yml` when it runs) asks `scripts/check_high_risk.py changes` (a file that loses its line in the PR still counts, and the whole suite runs when the script fails).
  Add or remove a `high-risk:` line only in a PR, never in a direct push to `main`; `tests/test_check_high_risk.py` keeps everything the old hand-written list covered high-risk.
  `guard.yml` fails when an app file writes encoded data to a file or opens a SwiftData store without saying which it is (a cache rebuilt when lost, or a test's own files, says `// not-high-risk: <why>`), when a new file joins a folder whose Swift files are all high-risk without saying, and when a high-risk file would not start `ui-tests.yml` (`.github/ci-paths/ui-tests.txt`).
- A PR that changes the UI tests, the core list or `ui-tests.yml` also runs the whole suite on the owner's Mac, except when the only test files it changes are the page probe or the release tour: neither runs in the suite (the PR still builds them).
- For a quick UI probe, the Mac session runs that one test in the local Tart virtual machine (`maple-ci-moments`, using `xcodebuild`'s `-only-testing:`, for example `MomentsUITests/MomentsUITests/testDoubleClickRenamesATripInPlace`); on a GitHub Mac, dispatch `ui-tests.yml` by hand with `only_testing` (enable the workflow first).
  Manual runs are never cancelled.
- The log API returns only about the last 5,000 lines: look for the `FAILURES-BEGIN`/`FAILURES-END` block, and rerun a single test with `only_testing`.
  Artifact zips may fail to download.
- Logic that needs no AppKit, SwiftUI, SwiftData, CoreGraphics or ImageIO belongs in the `MomentsCore` package (`macos/MomentsCore`) with its tests there, so Linux checks it in minutes.
  Guard any Apple-only API in the package with `#if canImport(...)`.
- **What CI runs is pinned and read-only.**
  Every action from outside the repository is pinned to a commit, with its version beside it (`actions/checkout@<commit> # v4`); `.github/dependabot.yml` proposes newer ones once a month (Actions only): minor and patch versions in one PR, a new major version in its own, since it can need a newer runner on the owner's Mac.
  A workflow's token only reads the repository unless the workflow or one of its jobs asks for more in its own `permissions`: `main-batch.yml` starts the batch's runs and sets its status, the legacy runner-pick jobs (`pick` in `macos.yml` and `ios.yml`, `plan` in `ui-tests.yml`) still carry `actions: write` for `scripts/mac_pick.py`, and `release-mac.yml`'s `release` job creates or updates the GitHub Release and its assets.
  Checkouts keep no credentials (`persist-credentials: false`), since nothing in CI pushes; CI's later git reads work without a token only because the repository is public: the page probe's fetch of `measure_ref`, and the files the sparse checkout of `macos.yml`'s `pick` leaves out, which git fetches when `scripts/already_passed.py` diffs them (should that fail, the script runs the Mac checks).
  `.github/actions/setup-xcodegen` uses XcodeGen's release zip only when its SHA-256 matches the one pinned beside the version (a new version needs both).
  The zip is kept in a folder named after both, which is never changed once it exists, as jobs on the owner's Mac share it; each job copies the zip into its own temporary folder and checks the copy before unzipping it there, so a cache hit is checked too.
- Cache every download or build that CI repeats (tools, packages, build products, test fixtures), keyed by runner OS plus the hash of the lock file or tool version, with restore keys.
  Never cache signing or release outputs.
  A new cache is accepted after two runs where the second hits the cache, with both times in the PR.
- **Fast local dev & merge + cloud tag release (current formal policy):**
  - Daily development runs locally on the owner's Mac across parallel `git worktree`s, with local incremental builds and headless unit tests (`MomentsTests`, `MomentsCore`) serialized via `mac-ci-turn <command>` (never stealing foreground focus).
  - Pull requests require only the three fast GitHub Linux/Guard checks (`MomentsCore tests`, `Repository checks`, `Docs and design guard`, with zero GitHub Mac CI on routine PRs) and enable squash `auto-merge` directly into `main`.
  - The legacy `macci` self-hosted GitHub Actions Mac runner has been removed; do not wait for or configure self-hosted Mac runners.
  - A PR's Mac build, unit tests and UI tests are run by a Claude Code session on the owner's Mac on the PR's branch, the UI tests inside the local Tart virtual machine (`maple-ci-moments`) there (never on the Mac's own screen); once that run and the three Linux/Guard checks pass, the PR merges.
  - Formal new releases are built, Developer ID signed, notarized, stapled and packaged exclusively in GitHub Actions cloud runners triggered by pushing a `v*` tag (after explicit owner confirmation); formal release packages are no longer built locally on the owner's Mac.
- Hosted Macs are scarce: no GitHub Mac CI on PRs or merge groups (the Mac workflows have no such trigger); reserve GitHub macOS runners for cloud `v*` tag releases and explicit on-demand checks (such as release tours).
- Routine CI builds without signing.
  Formal Mac release builds are signed with Developer ID, notarized and stapled in GitHub Actions on `v*` tag push using repository secrets (certificate, provisioning profile, notary credentials); `scripts/release_mac.sh` remains in the repository as a local reference/fallback script (`--dry-run` prints the plan).
  Entitlements and the hardened runtime are off in committed builds, because unsigned/ad-hoc test builds are killed by macOS if they claim iCloud; the cloud release workflow, `scripts/release_mac.sh` and `Local.xcconfig` turn them on.
  Developer credentials stay in GitHub Secrets (for cloud tag releases) or the Mac's local keychain and gitignored `Local.xcconfig` (never committed).
- `release-ios-testflight.yml` defaults to an unsigned manual build.
  Tags and explicit `upload_testflight` runs sign and upload, while `verify_signing` alone signs and verifies without installing the ASC key or assigning testers.
  Signing requires `APPLE_TEAM_ID`, `IOS_DISTRIBUTION_CERTIFICATE`, `IOS_DISTRIBUTION_CERTIFICATE_PASSWORD`, `IOS_PROFILE_MOMENTS`, `IOS_PROFILE_MOMENTS_SHARE` and `IOS_PROFILE_MOMENTS_WIDGET`.
  Only upload and optional internal group assignment use `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8`.
  `scripts/release_ios.sh` remains the local Mac fallback (`--dry-run` prints the plan, `--upload` requires the owner's go-ahead).
  Default builds are the test app (`.dev`, "Moments 测试", no iCloud).
- `scripts/iphone_selfcheck.sh` installs the test app on the owner's iPhone and runs its self-check page (`MomentsPhone/Debug`): the Mac and the phone look up each other's photos by iCloud Photos identifier and time a new photo.
  Its files stay on the owner's Mac; only the numbers it prints may be noted elsewhere.
- The bundle identifier `com.momentsphotomemory.Moments` and the iCloud container `iCloud.com.momentsphotomemory.Moments` are registered with Apple and final; never rename them.
  Code reads the container from the Info.plist key `MomentsCloudKitContainerIdentifier`.
- The CloudKit schema the code needs is `macos/Config/CloudKitSchema.ckdb`, generated from `SyncSchema.swift` by `scripts/cloudkit_schema.py`; what the container's Production environment holds is `macos/Config/CloudKitSchema.deployed.ckdb`.
  Production only grows: a type or field can be added, never removed or retyped, and `linux.yml` fails when the needed schema drops or retypes anything deployed.
  A change to `SyncSchema.swift` regenerates the file and is imported into Development (CloudKit Console › Import Schema); it is deployed to Production with the owner's go-ahead, and `--mark-deployed` then updates the deployed file, before any build that writes it ships (`scripts/preflight.py` fails until then).

## Verification before handing over

Every check runs in the cheapest, fastest place that can prove it, and moves to a later tier only when the earlier one truly cannot.
Cloud threads cannot reach the owner's Mac themselves; work for it goes through the coordinator to the Mac sessions (see Threads and work split).

1. **Local fast checks and GitHub Linux/Guard (required on every PR):** the `MomentsCore` package tests (`swift test`), Python script tests (`tests/`), privacy check (`scripts/check_privacy.py`), docs/design/tour/mockups/high-risk guards (`guard.yml`, `linux.yml`).
   New logic goes into `MomentsCore` so that it is checked here in seconds, for both apps at once.
2. **Local Mac headless incremental build and unit tests (default for Swift changes):** in a dedicated `git worktree`, run incremental `xcodebuild` builds and headless `MomentsTests` / `MomentsCore` tests through `mac-ci-turn`, never opening a window or stealing foreground focus.
   The UI tests run inside the local Tart virtual machine (`maple-ci-moments`) on the owner's Mac, when the change touches anything a window shows, the UI tests or is high-risk (see Threads and work split).
   A Claude Code session on the owner's Mac runs this tier on the PR's branch and reports back; GitHub's Macs do not.
3. **GitHub hosted Mac (on demand and cloud releases):** reserved for formal cloud `v*` tag release builds (signing, notarization, packaging) and explicit on-demand runs such as release tours (`preflight.py`), never routine daily PRs.
   The Mac app ships for Apple silicon Macs on macOS 15 and later: GitHub's `macos-latest` compiles `AppIcon.icon` with Xcode 26, while `macos-15` leaves the icon out (`.github/actions/newest-xcode`).
   Two-person sharing against CloudKit's development environment is verified locally via the sharing lab (`docs/sharing-lab.md`).
4. **The owner's handover list (only what automation cannot prove):** the real Photos library and real user data, anything that needs a real iPhone (a device install, background sync and notifications over time, the camera roll, TestFlight), the final check of sharing with both real accounts on the signed release build, upgrading a copy of the real store before a release, explicit go-ahead before pushing a `v*` release tag, and problems seen only on the owner's newer macOS.
   Before an item goes on the list, try a substitute (synthetic data, headless unit tests, a simulated service); it goes on the list only when none can prove it.

- The handover list goes to the owner through the coordinator in batches: once five items are waiting, not one at a time.
  **A release build never starts while any handover item is pending:** when the owner asks for a new release, send the whole pending list first, however short, and build only after every item has passed.
  Each entry says what tiers 1 to 3 already verified, with a link to the run or PR as evidence; the check itself, written so the owner can mark it pass or fail; and where any file it needs is.
- A build or static check alone is not verification.
  Run at least one test that exercises the change (`swift test`, XCTest, or a UI test on the runner) and name it in the PR.
  Docs-only changes are exempt; run the privacy check instead.
- State plainly what you did not run, why, and what could break.
  "Should be fine" is not verified.
  Never say something got faster without a before/after measurement.
- Test data is public or synthetic. The owner's photos, EXIF, places and memories never go to the runners or any other outside service (see Privacy).
- Tests never take over a screen (real-window UI tests run only inside the local Tart virtual machine (`maple-ci-moments`) on the owner's Mac; local `MomentsTests` hosts open no windows) and never read or write the real store, settings or the app's Application Support folder; use in-memory stores or temporary directories.
- When fixing a UI bug, check every screen the change touches, not only the one reported.
  When the same kind of bug shows up a second time, fix the shared mechanism and sweep all screens.
- Design and test for a first import of 20,000 to 50,000 photos, not only a few thousand.

## Bug reports

The owner's description is a hint for locating the bug, not a diagnosis.
If what or where is unclear (which screen, which control, when), ask briefly; do not guess click positions.
If the bug is hard to describe (flashes, jitter, timing, visual glitches), reproduce it on the runner and confirm the cause with evidence (test output, logged values, recorded frames) before fixing, then show the same check passing after the fix.
Do not fix on a guess and do not ask the owner to diagnose.
Do not state why something is slow or failing until the cause is checked.

## Performance work

- Evidence first: finish the measurement harness and record each phase before choosing fixes.
  Suspects (loading every photo at once, database queries or image decoding on the main thread, grids without on-demand loading, whole-page recomputation on every change, background work after import saturating the main thread) are directions, not conclusions.
- The page probe measures, on synthetic libraries of 5,000, 20,000 and 50,000 items: first import, post-import work, the large map, Chapters, Library, viewer open/close, chapter open/close, repeat navigation, one person's photos, a Library search (pasted and typed), and the refresh after a memory is written.
  Each report gives ready time, longest main-thread stall, count of stalls over 100 ms, main-thread busy time, memory and a stack sample.
- Each performance fix carries a focused test (no independent review unless it touches sync, data or privacy), and fixes the shared mechanism when the same slowness appears on several pages.
  Performance work merges once its unit tests and core UI tests pass; speed is measured in batches: after every 3 to 5 merged performance PRs, one before/after page-probe run on `main` (batch before against batch after).
  Only when the batch is slower are its PRs measured one by one.
  A high-risk change (for example opening a copy of the real store) is measured on its own before merging.
- Page-probe and timing runs go to the owner's Mac locally at night (through `mac-ci-turn` and the local Tart virtual machine `maple-ci-moments`), not to GitHub's hosted Macs; the large map is measured only there.
  A hosted-Mac probe is for when the owner's Mac is unavailable.
- The responsiveness threshold is the owner's decision (see Who decides).

## People and iCloud

- People prominence follows Apple Photos' actual behavior as far as it can be observed or is publicly documented; do not invent a ranking rule from a phrase like "main people".
  Observation notes and screenshots of the owner's library stay outside the repository.
- Original photos are downloaded from iCloud only when the owner opens a large view or plays a video.
  One exception (owner, 2026-12-05): while packing a chapter film, a clear copy that is not on the Mac may be fetched from iCloud once at 2048 px, never the original.
  A second exception (owner, 2026-12-19, via cola: the annual album PDF bug): while saving a memory book PDF the person started, each placed photo may be fetched from iCloud Photos at its frame's size at 300 dpi (at most 4096 px, `MemoryBookPrintSize`), only through PhotoKit, with progress and a stop button; nothing is uploaded.
  Face scanning, burst detection and every other background job use only images already on the device.
  Missing a very small face is an accepted cost.
- Face-scanning changes live in one task at a time; two implementers never edit them concurrently.

## Preview for the owner

Cloud threads build on the owner's Mac only through its sessions (see Threads and work split), and install into /Applications only when the owner asks for the build.
The owner gets a signed build when a release is ready (see Releases); what they should check on it goes on the handover list (see Verification).

## Data compatibility

- Every schema change ships a migration and a test that opens a store from the previous schema with data in it.
- Devices of different app versions sync the same zone for days.
  A new synced field or record type needs nothing more: older versions skip it, and CloudKit is expected to keep a field when an older version saves the record without it.
  Until the sharing lab has confirmed that on the real service, don't rely on a new field surviving such a save.
  A change in what a synced field means, or in who may write it, raises the sync format (`SyncFormat.current` in `MomentsCore/Sync/SyncFormat.swift`), ships with code that can still write the format below while a device in use reads only that one, and adds a fixed sample of the format below beside the existing ones (`SyncFormatSampleTests`); the current code must read every sample unchanged, and write unchanged every sample of a format it can still write (`SyncFormat.oldestWritable` and up).
  Each device lists itself in every zone it syncs, and the zone moves to a newer format only once every device that synced in the last 30 days reads it; a device that meets a format it cannot read stops syncing and asks to be updated.
  Builds from before the device list (0.10 and earlier) never list themselves, so no device can see them: before `SyncFormat.current` first goes above 1, ask the owner whether every Mac and iPhone of both people runs 0.11 or later.
- A store that cannot be opened is never deleted or overwritten.
  Copy it to a timestamped backup path, start a usable store, and tell the user where the backup is.
- Before a release, upgrade a copy of the previous version's real store on the Mac (never the original). This is an item on the owner's handover list.

## Privacy (hard rules)

- Never commit photos, videos, previews, EXIF, real GPS, real place history, real paths, Apple Photos data, pairing tokens, credentials or personal memories.
  The repository is public (only to use free hosted Macs): add no README, description or topics.
- API keys live only in the Keychain, never in code, docs or logs.
- Personal data lives only in the gitignored `private-data/` or the app's Application Support folder on the Mac.
- `demo/sample-data.json` stays synthetic (`kind: synthetic-demo-only`, coordinates near 0,0). Tests and scale measurements use synthetic data.
- When adding a new file type or folder, extend the allowlist in `scripts/check_privacy.py` narrowly.
- Do not put personal details about the owner or their partner in repository files.
- **What the app sends to an AI or any other third party** is the owner's decision, one flow at a time (the people's own iCloud and the partner are not third parties here).
  Originals, videos, file names, paths, EXIF and exact coordinates never go out.
  Face data (people's names, who is in which photo, face positions, embeddings, face crops) never goes to an AI or any third party, except for chapter films below (translation refinement only marks names that already appear in the text being translated to keep them unchanged, and never sends the people list or face data).
  Memory organizing sends only the user's own words, the photo's date and its place name to the AI the user set up.
  Judging a chapter's kind (owner, 2026-12-05 review, item 21) sends that AI only a text description of the chapter: its dates and weekend days, how many photos and how many were taken in working hours, its place name, how far it is from home or work and from the home town, whether it is abroad, how many of the photos looked at show work or leisure and what they show most, the name the person gave it, the kinds to choose from (with the ones the person named), and the person's earlier decisions on the chapters most like it, summed up the same way.
  Never photos, coordinates or the names of the person's own places; `ChapterJudgeTests.testThePromptSendsOnlyTheListedFacts` pins these facts, and Settings › AI says what each of these sends.
- **Translation with My AI (owner, 2026-12-19):** automatic translation defaults to Apple’s on-device `Translation` framework. When the person chooses My AI, `TranslationCoordinator` may send individual partner memories and replies to their configured AI service through `CloudAITranslationEngine`, with Apple offline translation as the fallback. Background batches never use My AI.
  Automatic requests send only the original text, source and target languages and terms matched in the text to keep unchanged. Explicit single-item refinement may also include how the people address each other, nearby replies on the same photo and a coarse place name (`AITranslationPrompt`).
  Never photos, videos, EXIF, exact GPS coordinates, file names or paths, the full people list, face embeddings or crops, or Keychain contents; `TranslationPromptTests.testThePromptSendsOnlyTheListedFacts` pins these facts, `AITranslationGuard` blocks malformed outputs from overwriting the local cache, and Settings › AI on both apps states what leaves the device.
- **Historical weather (owner, 2026-12-15):** on demand when viewing a photo's details (Mac info panel or iPhone writing page), the app may send only a coarse coordinate rounded to 0.1 degrees (about 10 km) and the photo's local calendar day (`WeatherRequest`) to Apple's `WeatherKit` service to look up that day's historical weather.
  Never exact GPS coordinates, sub-day capture times, EXIF metadata, file names, paths, place names, people names, or photo content; `MomentsCoreTests/WeatherRequestTests`, `MomentsTests/WeatherServiceTests` and `MomentsPhoneTests/PhoneWeatherTests` pin the 10 km truncation, zero exact GPS or EXIF in the request, permanent local caching (`WeatherCache`, so cache hits never refetch), and zero network calls when disabled.
  Weather is on by default (`WeatherSettings.enabledKey`, `moments.weather.enabled`, per device and never synced) and can be turned off at any time in Settings (Mac Settings › General › Weather and iPhone Settings › Weather), which explains that a rough location (about 10 km) is sent to Apple and immediately stops all new WeatherKit requests and hides weather while keeping cached entries only on that device.
- **Journaling Suggestions on iPhone (owner, 2026-12-15, item 24):** in the iPhone "Write about this day…" sheet (`PhoneJournalingSuggestions.swift`), an optional entry opens Apple's out-of-process `JournalingSuggestionsPicker` (`com.apple.developer.journal.allow` in `macos/Config/MomentsPhone.entitlements` and `macos/Config/MomentsPhoneDev.entitlements`).
  It requests no extra system permission and sends nothing off the device: only the text hints (starting line, place, date) from the single suggestion the user explicitly chooses enter the editable draft, never auto-saved, and the entry stays hidden whenever the framework or entitlement is unavailable (`MomentsCoreTests/JournalingSuggestionDraftTests`, `MomentsPhoneTests/PhoneJournalingSuggestionsTests`, `MomentsPhoneUITests/RecentUITests`).
- **Slideshow background music (owner, 2026-12-16):** no audio files are bundled in the app or committed to the repository; the first time light background music is played, `SlideshowAudioPlayer` (`macos/Sources/Moments/Timeline/SlideshowAudioPlayer.swift`, shared with the iPhone app) fetches only the selected fixed CC0 track asset from a fixed GitHub Release URL of this repository (`SlideshowMusicCatalog` in `macos/MomentsCore/Sources/MomentsCore/Chapters/ChapterSlideshowPlan.swift`) using an ephemeral, cookie-free request, verifies its pinned SHA-256 checksum, and caches it in the system Caches folder.
  This outgoing request fetches only fixed public audio files and sends no user data, cookies, credentials, photos, memories, or device identifiers; unit and UI test processes never perform live downloads, and if a download or verification fails, playback falls back to silence with no error UI (`MomentsTests/SlideshowAudioPlayerTests`).
- **Voice memories (owner, 2026-12-18):** recorded voice-memory audio stays strictly on the person's devices and in their own iCloud: `.shared` carries audio only for photos in chapters the person chose to share with their partner, `.own` carries audio only for the person's own photos, and voice audio never enters `.circle` zones.
  Transcription runs strictly on the device (`VoiceTranscriber` in `macos/Sources/Moments/Voice/VoiceTranscriber.swift` using Apple's on-device `SpeechAnalyzer`, downloading language assets only when the person asks).
  Audio never leaves the device to any cloud AI, the chapter-film relay, or diagnostics bundles; if the person explicitly refines a partner's transcript text with their own AI, only that text follows the existing five-fact text-only allowlist above.
  Both apps declare `NSMicrophoneUsageDescription` (with `com.apple.security.device.audio-input` in `macos/Config/Moments.entitlements` for the notarized Mac build), `VoiceMemoriesFlag` (`macos/MomentsCore/Sources/MomentsCore/Sync/VoiceMemoriesFlag.swift`) stays off by default until rollout, and tests synthesize short fixtures in temporary directories rather than committing audio files (`MomentsTests/VoiceAudioStoreTests`, `MomentsTests/VoiceTranscriberTests`).
- **Update checks (owner, 2026-12-12):** the Mac app updates itself with Sparkle 2 (`macos/Sources/Moments/Settings/AppUpdates.swift`): it reads `appcast.xml` of the latest published GitHub Release and downloads the DMG from there, sending only what any download sends (its version in the user agent), never Sparkle's system profile.
  Only a release build checks (signed with Developer ID, build number above 1); a build from Xcode, CI or a test never does.
  Automatic checks are on until the person turns them off (Settings › About).
  Nothing installs without their click, unless they tick "Automatically download and install updates in the future" in Sparkle's update window (off until ticked).
  The iPhone app has no in-app updates; it updates through TestFlight.
  The EdDSA private key that signs updates lives only in the owner's login keychain (where Sparkle's `generate_keys` put it) and the repository secret `SPARKLE_ED_PRIVATE_KEY`; never in a file, a log or this repository.
- **Chapter films (owner, 2026-12-05; multi-model authorized 2026-12-10, item 70 option 2):** to make one chapter's animated film, the app may send that chapter's package through the owner's own relay to the AI model the owner configured and selected on the relay (for example Claude or Gemini 4 Neon): both people's memories, comments and place notes; the chapter's days, places and route as the app already grouped them (coordinates rounded to about 1 km, private places such as home and work left out); who is in each photo; a thumbnail of at most 512 px on the long edge for every photo; and clear copies of at most 2048 px on the long edge for up to about 60 photos most likely to appear, plus any single photo the run asks for while drawing.
  Never originals, videos, file names, paths, other EXIF, face embeddings or face crops.
  The relay deletes a package once its film is collected, and nothing from a package, a character design or a finished film is committed to any repository.
- **Chapter covers (owner, 2026-12-06):** a chapter's cover is first picked on the device (Vision scores, no upload).
  Only when AI is on with a cloud model (Settings › AI) may the app then send that chapter, **once**, to the model the person set up, to choose the cover among the on-device shortlist: thumbnails of at most 512 px on the long edge of at most 12 shortlisted photos, re-encoded from images already on the device (no EXIF, nothing downloaded for this), numbered only; and the words written on that chapter (both people's memories on its photos, its days and the chapter itself).
  Nothing else: no names, no who is in which photo, no places, dates, coordinates, file names, originals or videos.
  A cover the person chose by hand is never sent.
  With AI off, the on-device model chosen or no network, the on-device first choice stands.
  In code, an image goes into a request to a language model only from the files `scripts/check_privacy.py` lists in `IMAGE_SENDERS`.
- **Face data stays with its person (owner, 2026-12-03).** Face data (people's names and relations, who is in which photo, confirmed and rejected matches, face positions, embeddings, face crops, which photos were scanned) syncs only between one person's own devices, through that person's own zone in their own iCloud private database, stored as encrypted fields or assets.
  It never goes into the shared zone or to the partner, never to an AI (the chapter-film exception above is the only one; translation refinement only flags names already present in the text to keep unchanged, never the people list or face data), never into this repository and never to any third party.
  The partner's face data stays on the partner's side in the same way.
  Until people sync is built, no face record type is listed in `SyncSchema.swift`, so none leaves the device.
  When it is built, each face record type lists only `.own` in `SyncRecordType.spaces` (`macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneScope.swift`), and the shared zone's send path refuses every type whose `spaces` leave out `.shared`.
  That refusal is not built yet: the package that builds the own zone in the app (M2) adds it, before any face type exists.
- **One's own zone holds one's own library, never the other person's (owner, 2026-12-03).** Each person's own zone (in their own iCloud private database, used only by their own devices) is filled by `OwnZoneScope.swift`: whatever rests on a photo goes where the photo goes.
  The other person's photos and everything on them, one's own words on them included, never enter it, so when the other person takes a photo out of the share it leaves every device, and a new device never gets it back.
  Two readings are built but wait for the owner's word: what the other person wrote on one's own photo stays out of one's own zone too, and travels only through the shared zone (design note 3.2); and a trip of the other person's that holds one's own photo stays out, while the photo goes in (3.5).
  The own-zone design note (2026-12-06, in the project files) goes through it record type by record type.
  Own-zone record types (`Own` in front of the name, `OwnZoneWire.swift`) encrypt every field.

## UI

- Follow `docs/design/ui.md`, the current UI spec (the owner approved it on 12-05).
  New screens and sheets use the shared Paper design layer in `macos/Sources/Moments/Design/Paper.swift` (tones, type, corners, spacing steps, text field style, sheets, form labels, banners, empty states, status lines, motion).
  A look the spec does not cover (a new colour, size, corner or shared component) goes to the owner first, with a before/after picture.
- The Mac interface is locked to light appearance.
  Check every Mac UI change at a small window (about 900×600) as well as a large one.
  When space is tight show icons only, otherwise icon and label.
  The iPhone app has light and dark (colours come in pairs in `Paper.swift`) and follows the system text size; check both appearances.
- Every user-visible string needs German and Chinese (Simplified) as well as English.
  Existing keys stay in `macos/Sources/Moments/Resources/Localizable.xcstrings` and are never moved; reuse them when the words already fit.
  New keys go into their per-feature String Catalog under `macos/Sources/Moments/Resources/` (`MainWindow.xcstrings`, `Recent.xcstrings`, `Review.xcstrings`, `Settings.xcstrings`, `Translation.xcstrings`; bundled into both Mac and iPhone targets) so parallel branches do not collide on `Localizable.xcstrings`.
  Add new keys with `scripts/add_translations.py --table <Name> TSV [PLURALS_JSON]` (omitting `--table` keeps the legacy `CATALOG TSV [PLURALS_JSON]` form); `scripts/check_design.py` and `scripts/check_localization.py` check every catalog for missing de or zh-Hans translations, glossary terms and Chinese punctuation.
  Each catalog is kept sorted by key (case-insensitive); the script inserts each new string at its sorted place.
  At Swift call sites, pass the feature table name as a string literal (`String(localized: "…", table: "Translation")`, `Text("…", tableName: "Translation")`) so Xcode's string extraction writes new keys into that catalog rather than `Localizable.xcstrings`; `macos/Sources/Moments/Design/L10nTable.swift` holds the canonical table list for dynamic lookups and tests.
  Never append strings to the end of a catalog by hand: every other PR that adds text then conflicts at the file's tail.
- **Big UI changes need a mock-up before implementation.** Make a single-file static HTML sample (synthetic data only, no build step) that shows the states that matter: empty, loading, normal or expanded, and any dangerous confirmation.
  Show it to the owner and implement after they agree.
  Big means any of: a new screen, sheet or panel; a changed layout or navigation structure; a new interaction pattern (gesture, drag, multi-step flow); or a change to how a whole page looks.
  Small means no mock-up: bug fixes, spacing or alignment, wording of existing strings (still the owner's call, see Who decides), icon swaps, moving one control within the same container, and adding a state to an existing view in the existing style.
  When unsure, treat it as small if the owner can judge it from one screenshot after the fact, otherwise as big.
- **What the owner approves in a mock-up is written down and compared, row by row.** When the owner approves a mock-up (an HTML sample, a before/after picture, a review's after picture), the thread that made it writes it into a list in `docs/design/approved/` the same day: one row per state of a page, saying what must be there, when it was approved, where the mock-up is, the release-tour stop that shows it, and the UI test that holds it where one can (see its `README.md`).
  A PR that changes a file a list covers puts a comparison table in its description, one row per list row: done (screenshots are sampled: per batch only the 2 or 3 most changed screens, one phone and one desktop each, not every row, language, appearance or before/after), untouched (a row whose look the PR leaves alone, with the reason; any visible change to that state, however small, is done or goes to the owner, and a state that could not be screenshotted is not untouched for that reason), changed or not done (with the reason).
  A changed or not-done row goes to the owner on a decision card first, and the PR merges only after their answer is linked in the table; a design the owner has seen merges once green without asking again only when every row is done or untouched.
  Dropping or rewriting an approved row also needs the owner's answer, and the lists change only through a PR, never by a push straight to `main`.
- Respect reduced motion. Never lose user input, memories, tags or filter state on view switches.
- A new page, sheet, alert, confirmation, popover, menu or empty state gets a stop in the release tour (`macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift`: open it, `shot` it with its Chinese name, close it), so the overview the owner sees before a release shows it.
  In the iPhone app the stop goes in that page's tour file (in macos/Tests/MomentsPhoneUITests/, with `Tour` in its name).

## iPhone

Before merging a pull request that changes `macos/MomentsCore/`, a file listed in
`macos/ios-shared-sources.txt`, or a source in `macos/Sources/MomentsPhone/`,
run `mac-ci-turn --build scripts/check_ios_shared.sh --build`. The build uses
the worktree's `macos/DerivedData/MomentsPhone-Debug.noindex` folder and reuses
it between runs. Run `scripts/check_ios_shared.sh --needed` to print whether
the current `origin/main...HEAD` diff needs the build. It checks both paths of
a rename and uses the local `origin/main` ref. Fetch it first if stale or missing.
A failed comparison exits with an error.

- One code base, two sets of pages: new code goes into the package if it can be pure logic, into a shared file (listed in `macos/ios-shared-sources.txt`) if it needs the store or the system, and into a page only if it is layout. iPhone pages never read or write the store, iCloud or Photos, hold business rules, define colour values or show text the String Catalog lacks; they show what the shared layer works out, and when it lacks something, it is extended for both apps (`docs/architecture.md`, "Where iPhone code goes").
- **The iPhone only pushes (stages 1 and 2 of the iPhone plan).** Every zone the iPhone app syncs must follow `PhoneWriteRule` through `PhoneSyncWriter` (both in `macos/MomentsCore/Sources/MomentsCore/Sync/PhoneWriteRule.swift`), the same objects its tests use.
  The phone sends only its person's own words and choices (memories, comments, notes, favorites, personal place names), new ones into the shared zone only when the zone holds what they rest on, and deletes only what its person deleted by hand (a memory takes its earlier versions with it).
  Adding photos, chapters, places and tags to a zone, taking them out, and creating or deleting a zone stay with the Macs.
  The phone never works out what is shared and never reads a difference between its library and a zone as a deletion, so a record missing on the phone stays in the zone.
  Stage 3 widens what it may add and change, never that last line.
  The iPhone app syncs through `PhoneSyncWriter` in push-only mode (`CloudSyncEngine` never calls `reconcile` or `saveZone`, hands local saves and hand deletions to `PhoneSyncWriter.saved`, runs `catchUp` after fetches and at launch, registers the device and stamps `fmt` via `SyncDeviceRegistry`, and `SyncCoordinator` enforces the phone guard).
- iPhone code is clean from its first line: it never goes on `scripts/design_baseline.json`, and the iPhone's own components live in its `Design/` folder (`docs/design/ui.md`, iPhone).
- Mock-ups the owner approved for the iPhone are listed in `docs/design/approved/iphone-<page>.md`; a PR that builds one compares row by row with sampled screenshots from the iOS simulator (locally on the owner's Mac or on a GitHub Mac).
- **Both apps stay alike** (from the iPhone app's stage-1 acceptance on): a PR that adds or changes something visible in one app says, in a line `Other-app: <what>` (or `另一端：…`) in its description or a commit message, what the other app does about it: the same change in this PR, a named later package, or why it belongs to one app only (no camera on the Mac, no menu bar on the iPhone).
  `scripts/check_tour.py` enforces it for a new page, sheet, alert, menu or other surface the tour counts; a changed one is on the author.
  The thread that passes stage-1 acceptance turns the check on (`ONE_RELEASE`); until then it only suggests the line.
- One release carries both apps: the same version number from the same commit.
  The release check below covers both apps: the Mac's two overview images and the iPhone's four, and both apps' approved lists.
- iPhone UI tests go in macos/Tests/MomentsPhoneUITests/, on `PhoneUITestCase` (the test app on an in-memory library in one of the synthetic states, `-MomentsPhoneScenario`, and a page link, `-MomentsPhoneOpen`); a page's tour stops go in its `<Page>TourUITests.swift` on `PhoneTourCase`, with a group number of its own.
  Every iPhone UI test but the tour runs locally on the owner's Mac (and on manual `ios.yml` dispatch) for changes that touch the iPhone app, so keep each to a launch or two.

## Docs and design checks

- `guard.yml` runs `scripts/check_docs.py` on every PR and on `main`, in about a second.
  It fails when a current document (this file and `docs/`) names a path, file or test that does not exist; when the CI table above or a checked table in `docs/architecture.md` (directories, checks) no longer matches the repository; when the tempo or number tables in `docs/design/motion.md` no longer match the code (`MotionTempo.swift`, `Motion` in `Paper.swift`, `MotionTiming`, `RemovalMotion`, `ViewerZoomPath`, the paper plane); when the colour, type, corner or rule tables, the spacing steps or the named insets in `docs/design/ui.md` no longer match `Paper.swift` and `scripts/check_design.py`; or when a PR changes code that a document describes without changing that document (workflows: this file's CI section; the sharing lab: `docs/sharing-lab.md`; the tempos in `MotionTempo.swift`: `docs/design/motion.md`; `Paper.swift`: `docs/design/ui.md`).
  If the document truly needs no change, add a line `Docs-not-needed: <reason>` to the PR description or to a commit message; editing the description runs the check again.
  This and the other guard checks read a commit message only while that commit's change is still in the PR (`scripts/pr_commits.py`): a branch used again after a squash merge keeps its old commits, and their reasons no longer count.
- Write prose in this file and in `docs/` one sentence per line (a bullet's further sentences indented under it).
  Many threads edit these files at once, and two edits to one long line always conflict, even in different sentences (12-06: this file changed in 30 of 106 merges, more than any other).
- Update `docs/architecture.md` in the same PR that adds or removes a directory of Swift sources, a top-level folder or a `scripts/check_*` check, or moves one of the shared paths it lists.
- `guard.yml` also runs `scripts/check_design.py`, in about a second, on the Swift sources and String Catalogs.
  In app code outside `Design/` it stops a hard-coded colour or system colour, a hard-coded font size, an animation with its own duration or curve (use `Motion`), a bare `ProgressView` spinner (use `WaitingIndicator`), a rounded-border text field (use `.paper`), a `*Sheet` view in a file that never uses `PaperSheet`, an `NSAlert`, and a shadow not in `Paper.shadow`; also a text style or corner radius off the tiers in `docs/design/ui.md` (`PaperType`, `PaperRadius`, continuous corners), spacing above 8 points off `PaperMetrics.steps`, white as a surface, an outline in `Paper.line`, `ContentUnavailableView` (use `PaperEmptyState`), and a colour added to `Paper` outside `Design/`.
  It also stops two kinds of flicker in app code (Mac and iPhone): a thumbnail cell that clears its picture before reloading or has no stand-in of any size (`thumb-fallback`; use `ThumbnailSlot` with `bestCachedImage`), and a page that corrects itself after its first frame, a `scrollTo` in `onAppear` or a state write after `DispatchQueue.main.async` (`deferred-fix`).
  `python3 scripts/check_design.py --advisory` lists further places worth a look by hand (task keys that re-run, loading branches); it never fails and the guard does not run it (`docs/design/motion.md`, 防闪三问).
  In app code it also stops `try? context.save()` (use `saveOrReport()`), image decoding outside the shared decoders, and an `@Query` of photos or faces (use `LibraryStore` or `PhotoReplica`); in app and package code, logging around `MomentsLog`; an import of UI or Apple-only frameworks that the Linux build of `MomentsCore` would reach, and an `import AppKit` that the iPhone build of a file listed in `macos/ios-shared-sources.txt` would reach (both read the `#if` branches).
  In the catalogs it stops an entry without German or Chinese; a word or mark that the glossary in `docs/design/copy.md` rules out (章节 for Chapters, straight quotes, three dots for an ellipsis…), read from that table so the guide and the check always agree; and, in Chinese, half-width punctuation or no space between Chinese and Latin letters or digits.
  The glossary only grows: a term comes out only through a PR (never a direct push to `main`), with a commit message line `Glossary-removed: <when the owner changed it>`.
  A catalog entry the owner approved as it is goes in the guide's exceptions table, with the rule it skips and why.
- Code that broke a rule before the check existed is listed per rule and file in `scripts/design_baseline.json`.
  The list only shrinks: a file with more cases than listed fails, and so does a file the PR changed that now has fewer, until `python3 scripts/check_design.py --update` lowers the list in the same PR (it refuses to raise a rule's total, so moving code between files is fine).
  A line that truly needs an exception says why at its end, or on a line of its own just above it: `// design-allow: <rule> <reason>`.
  On a PR the list is also held to `main`'s, so raising a number by hand fails; a renamed file keeps its count after `--update`, but old code moved into another file counts as new.
  `--list <rule>` prints a rule's listed cases for anyone clearing them.
  A PR that adds a rule lists the existing cases with `--update --add-rule <rule>`, which only works for a rule with no list yet.
- The same checks hold in the iPhone app (`macos/Sources/MomentsPhone/`), outside its `Design/` folder, with three more (`ui-alert` outside `Design/`, the other two in every folder they name): an iPhone page (any folder but `App/` and `Debug/`) that imports SwiftData, CoreData, CloudKit or Photos, or uses a model context or container, `@Query`, a fetch descriptor or a CloudKit or Photos object (`phone-data`); a `UIAlertController` (`ui-alert`); and text written as a literal in `Text`, `Button`, `Label`, a navigation title and the like that its String Catalog (`macos/Sources/Moments/Resources/Localizable.xcstrings` by default, or the `<Name>.xcstrings` named by `table:` / `tableName:`) does not have as a key (`phone-copy`; `Text(verbatim:)` for text nobody reads).
  Colours are stopped in the iPhone's `Design/` folder too. iPhone sheets may use `PaperSheet` or the iPhone's `PhoneSheet` (`PhoneNavigationSheet` when its rows push subpages).
  `--update` refuses to list any iPhone case.
- `guard.yml` also runs `scripts/check_tour.py`: a PR whose app files gain a `.sheet`, `.alert`, `.confirmationDialog`, `.popover`, `.contextMenu`, `Menu`, `.fileImporter`/`.fileExporter`, `.inspector`, `.fullScreenCover`, `ContentUnavailableView` or a new `struct …Screen`/`…Page` view (comments do not count) fails unless it also changes that app's release tour (see UI; an iPhone file needs an iPhone tour file).
  When no new stop is needed, a line `Tour-not-needed: <reason>` in the PR description or a commit message lets it through.
  The same surfaces need an `Other-app:` line once that rule is on (see iPhone).
- `guard.yml` also runs `scripts/check_mockups.py`: the lists in `docs/design/approved/` stay well-formed (the files they cover, the tour stops and the tests they name exist; an `iphone-` list's stops are the iPhone tour's), and a PR that changes a file a list covers has the row-by-row comparison in its description (see UI): a done row needs a screenshot, an untouched row its reason, and a changed or not-done row the owner's answer linked.
  When the PR changes those files without touching anything the owner approved, a line `Mockups-not-affected: <reason>` in the PR description or a commit message lets it through; dropping or rewriting a row needs `Approved-list-change: <link to the owner's answer>`.
- Each message says what to change. Fix the document or the code; never loosen a check or widen its exceptions to get green.
- Finished or superseded plans, audits and acceptance records move to `docs/archive/` (in the project folder: `archive/`, keeping the original path), with a first line saying they are history and not a reason to change code, and a row in `docs/archive/README.md`.
  Move, never delete, and never change the original text.
- A docs-only edit pushed straight to `main` (see Merging) runs `python3 scripts/check_docs.py` first as well, so `main` never turns red on a stale path, and `python3 scripts/check_design.py` too when it touches `docs/design/copy.md`, whose tables are that check's rules.

## Before marking a PR ready

```sh
swift test --package-path macos/MomentsCore   # if you have a Swift toolchain
python3 -m unittest discover -s tests
python3 scripts/check_privacy.py
python3 scripts/check_docs.py --base origin/main
python3 scripts/check_design.py --base origin/main
python3 scripts/check_mockups.py --base origin/main
python3 scripts/check_high_risk.py check --base origin/main
python3 scripts/cloudkit_schema.py --base origin/main
git diff --check
```
Swift app code on a PR is verified locally on the owner's Mac in a dedicated `git worktree` through `mac-ci-turn` (incremental build and headless unit tests) and, when UI or high-risk files change, inside the local Tart virtual machine (`maple-ci-moments`); a Linux sandbox cannot build it, and `macos.yml` / `ui-tests.yml` run only on manual dispatch.
The app build command used by CI is `xcodegen generate --spec macos/project.yml` followed by `xcodebuild -project macos/Moments.xcodeproj -scheme Moments -destination 'platform=macOS' -derivedDataPath macos/.derivedData CODE_SIGNING_ALLOWED=NO build test`.

## Releases

- Tagging and publishing need the repository owner's explicit go-ahead for each step.
- **Cloud tag release (formal builds):** every formal Mac release is built, Developer ID signed, notarized, stapled and packaged in GitHub Actions by pushing a `v*` tag (after explicit owner confirmation); formal release packages are no longer built locally on the owner's Mac.
  `scripts/release_mac.sh` remains in the repository as a local reference/fallback script.
  It makes no Sparkle signature and no `appcast.xml`, so its DMG is for installing by hand only and never goes on a GitHub Release: a Release without `appcast.xml` breaks every installed copy's update check.
- **The repository secret `SPARKLE_ED_PRIVATE_KEY` must be set before any `v*` tag** (from the owner's login keychain, see PR #581): without it the Mac release fails in `validate`, while the iPhone's TestFlight workflow for the same tag runs anyway.
- No release build while any item on the owner's handover list is pending (see Verification).
- **Before every release, `python3 scripts/preflight.py`** on the commit to release (or `--local-only` before pushing).
  It runs every repository Python check locally (auto-provisioning a cached `qa/preflight/.venv` with PyYAML when the system Python lacks it), runs the local Mac build and headless unit tests through `mac-ci-turn` (`MomentsCore` tests and Date operator check, XcodeGen, Debug build + `MomentsTests` + Date symbol check, Release build + `arm64` arch check + Date symbol check, `MomentsUITests` compile-only `build-for-testing`, and localization export + `scripts/check_localization.py`), and reads (read-only) the three active GitHub checks for that exact commit (`MomentsCore tests`, `Repository checks`, `Docs and design guard`).
  It never starts disabled GitHub Mac workflows (`macos.yml`, `ui-tests.yml`, `ios.yml`, `main-batch.yml`); real-window UI tests and visual tours run separately inside the headless Tart VM on the owner's Mac when needed.
  It writes `report.md` and `result.json` into `qa/preflight/<date>-<commit>` (gitignored; pass `--out` to choose another folder).
  `scripts/release_mac.sh` goes by the run's `result.json`: it stops unless the newest run under `qa/preflight/` (or the folder `--preflight` names) checked this very commit, ran every part and passed.
  `--force` releases anyway with a warning, which `BUILD-INFO.txt` records.
  Uncommitted changes always stop it.
  When a visual tour runs, a shot the tour could not reach shows as a red card and fails the tour: fix the tour or the app, never drop the stop.
- Version: bug-fix releases bump the third number, features the second, a change in what the app fundamentally is the first.
- Release notes live in `docs/release-notes/<version>.md` (for example `docs/release-notes/0.11.0.md`) and are written for the app's two users in plain language, Chinese first then English, each item one or two sentences saying what it was like before and what it is like now.
  Every release needs them, under the headings `## 中文` and `## English` exactly: the Mac's update window shows the half in the person's language, and `release-mac.yml` stops in `validate`, before building, when the file or a half is missing.
  `release-mac.yml` loads `docs/release-notes/<version>.md` automatically (with `BUILD-INFO.txt` appended in a collapsible block) as the GitHub Release body and attaches only `Moments_macOS_arm64_<version>.dmg`, `Moments_macOS_arm64_<version>.dmg.sha256` and `appcast.xml` when a `v*` tag is pushed or an explicit manual release selects a matching tag at the checked-out commit through `release_tag` or `create_release`.
  No implementation details; leave out problems introduced and fixed within the same cycle; merge pure UI polish into one line.
  State signing and notarization from the actual build, never copied from the previous release.

## Working with the owner

- Reply in concise Chinese, lead with the outcome, and say what is done, in progress, and waiting on the owner. Keep long material in a file.
- Preserve originals and unrelated work; start file organization read-only.
- Release tags, publishing, and any external write need explicit owner approval.
