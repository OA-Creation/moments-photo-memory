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
| a release | Releases below | `scripts/preflight.py`: every check, and an overview image of every page and sheet |

## Project

Moments is a private app for two people to organize photos, places and shared memories, on the Mac and on the iPhone. No Windows, iPad or Android.

- The Mac app is a **native SwiftUI app** in `macos/` (macOS 15+, SwiftData, Vision and a bundled SFace model for faces, MapKit, PhotoKit; CloudKit sharing of chosen trips with one partner, sync layer in `MomentsCore/Sync`).
- The iPhone app (being built, iOS 26+, iPhone only, portrait) is a second app in the same project (`macos/project.yml`), in `macos/Sources/MomentsPhone/`.
  It builds the package and the shared files listed in `macos/ios-shared-sources.txt` with the Mac app, and adds only its own pages; see iPhone below.
  Both apps ship together, one version from one commit.
- The first web prototype is kept on the branch `archive/first-web-prototype` as a memento: it is not built, checked or referred to, and never merged back into `main`.
- A cloud sandbox can run Python, the privacy check and the `MomentsCore` package tests (Linux).
  It cannot build the Swift app; the GitHub macOS runner does that.
- The owner's Mac runs a newer macOS than the GitHub runner and has no Apple Intelligence, so some problems appear only there.
  Reproduce on the runner first; if that is impossible, say the fix is a guess and put the check on the owner's handover list (see Verification).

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
- Sessions on the owner's Mac (started by the coordinator; cloud threads reach them only through it): at most 3 at a time, so one can stay free for the owner's own requests.
  Only one at a time runs anything that opens a window or measures speed (UI tests, the page probe, timing runs), because the Mac runs one UI test at a time and a second build skews the numbers; the others do only work that opens no window, and pause builds while a measurement runs.
  While the owner is using the Mac, nothing takes the foreground.
- Model and effort when starting a thread: code threads: Opus 5.5 (bug fixes and small features medium; cross-module work, performance, algorithms and planning xhigh); per-batch check threads (open the PR, queue it, read failures, fix small things, merge): Sonnet 5.5; purely mechanical work (watching checks, re-running a flaky job, queueing, changing a setting): Haiku subtasks of the check thread; lookups and setup guidance: Sonnet 5.5 medium; documentation and copy: Sonnet 5.5 high;.
  A mixed task takes the highest tier it needs. Open no new threads for polish, animation or performance work until the Mac version is released (owner, 12-08); the per-batch check threads still open as usual.
  The independent review (see Review) is a separate job at Opus 5.5 high, at most one round.
  Do not use Fable unless the owner names it.
- After a thread's PR merges, reset its branch to the latest `main` before the next PR on that branch.
- **iPhone work is paused** until the Mac version is released and the owner and partner have tried it (owner, 12-08): open no iPhone page threads and do not run iPhone-only checks for it. When it resumes, **iPhone work is split by folder.** A page thread changes only its page's folder in the iPhone app (`Chapters`, `ChapterRead`, `Writing`, `Comments`, `Recent`, `Welcome`, `Status`, `Settings`, later `People`, `Moments`, `Map`), its own test and tour files, and its `docs/design/approved/iphone-<page>.md`.
  Everything else has one owner thread at a time, and other threads ask it through the coordinator: the iPhone app's `App/` folder and the iPhone part of `macos/project.yml` (the app thread); its `Design/` folder, the colour pairs in `Paper.swift` and the iPhone section of `docs/design/ui.md` (the design-foundation thread); the package's `Sync/`, the app's `Sharing/`, `SyncSchema.swift` and the CloudKit schema (the sync thread, alone); the iPhone test targets, their tour framework and the iPhone workflow (the test-foundation thread); `PhotoReplica.swift` and `ReplicaRecords.swift` (the replica thread).
  Where a package needs a change in someone else's file, it queues behind that thread.
- Each thread writes, tests and checks its own code; work is not handed to coding agents or services outside the project.
  Should any outside service ever see project content, it may only receive what is already in this public repository: never photos, EXIF, GPS, real paths, Apple Photos data, personal memories or credentials, and never gitignored files such as `macos/Config/Local.xcconfig`.

## Pull requests

- Every PR is based on `main`. Never base a PR on another PR's branch, and there is no integration or "assemble the preview" thread.
- Keep PRs small, one concern each. When two PRs touch the same file, whoever merges second merges `main` into the branch and resolves the conflict.
- Split a PR that mixes fixes with a product decision, so the fixes can merge while the decision waits.
- Open the PR as a **draft** while iterating: drafts get only the fast Linux checks.
  Mark it ready once Linux is green and your own checks have run; that starts the Mac checks, once per push (see CI).
- **A coding thread only writes code:** it runs unit tests, type check and lint, pushes the branch and ends. A per-batch check thread then opens the PR, queues it, reads failures, fixes small things and merges; a one- or two-file fix is pushed and queued by its own author with no check thread. **Whoever holds the PR subscribes to its activity (`subscribe_pr_activity`) right after opening it and ends the turn.** CI results, reviews and merge conflicts wake the thread.
  Never sleep, poll, or schedule a "check CI every few minutes" routine.
  A scheduled check-in is only for something time-based that no event announces; space such check-ins further apart each time and stop after a few with no change.
- Tell the owner about a PR at most twice: when it is up, and when it needs them. Fixes in between go on the checklist.
- A PR that has no checks yet, or whose checks are skipped, is not green.
  Never claim a check passed when it was skipped.
  The one exception is a Mac job skipped because the same change already passed (its run summary says "Mac checks skipped" and names the run; see CI): that earlier pass counts.

## Merging

- The check thread (the author, for a one- or two-file fix) squash-merges the PR once every check is green on the head commit and its self-test passed, then tells the owner.
  Use the PR title with its number as the commit title.
- Before merging confirm that every workflow finished successfully on the head commit **after** the PR was marked ready, and that `main`'s latest batch is not red (the `batch-checks` status on `main`'s commits).
  `macos.yml`, `ui-tests.yml` and `ios.yml` run on every ready PR; the jobs "Mac checks passed", "UI checks passed" and "iPhone result" say whether they are green.
  Their Mac jobs are skipped when the PR touches none of the workflow's files (`.github/ci-paths/<workflow>.txt`) or the same change already passed (see CI); a skip with that summary counts as green.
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
| `macos.yml` | the owner's Mac, parallel lane (see below); the daily check on GitHub's macOS 15 image | every ready (non-draft) PR and merge-queue group, with `native` skipped unless they touch `macos/`, the bundled demo seed, or a script or check it runs (`.github/ci-paths/macos.txt`), and `main` in batches | app build + `MomentsTests`, UI test compile, `MomentsCore` tests (also on an iPhone simulator when the package or the workflow changed, and on manual runs), translation check; the daily check (`daily_check`) runs only what can differ on another macOS: `MomentsTests` (without the app icon's tests: that build leaves the icon out), the check of the built app's Date calls and the `MomentsCore` tests; main's batch starts it once a day (see `main-batch.yml`) |
| `ios.yml` | the owner's Mac, parallel lane (see below) | every ready PR and merge-queue group, taking a Mac only when they touch what the iPhone app is built from: its sources and tests, a file listed in `macos/ios-shared-sources.txt`, `MomentsCore`, the project or its configuration, the synthetic demo seed its Debug build carries (`demo/sample-data.json`) (`scripts/ios_ci.py changed`; otherwise its `iPhone result` passes at once); `main` in batches (`.github/ci-paths/ios.txt`); the release tour only by hand | the generated shared-source list matches `macos/ios-shared-sources.txt`; the iPhone app's Debug build, `MomentsPhoneTests` and the iPhone UI tests (`MomentsPhoneUITests`, without the tour) on a simulator of the job's own, a launch in three languages in light and dark (screenshots only on GitHub's Macs), the Release build for iPhone, and a type-check of the self-check's Mac helper (`scripts/iphone_selfcheck_mac.swift`). Wait for its `iPhone result` job. Suite `tour`: the iPhone release tour on a GitHub Mac, every page in Chinese and English, light and dark, on four overview images (see Releases) |
| `ui-tests.yml` | the owner's Mac, window lane (see below); the daily check on GitHub's macOS 15 image | every ready (non-draft) PR and merge-queue group, with the UI jobs skipped unless they touch what the app is built from, the UI tests, their fixtures or lists (`.github/ci-paths/ui-tests.txt`; not the package's own tests), and `main` in batches; the release tour only by hand | PRs and merge-queue groups: the core smoke list in `scripts/ui_core_tests.txt` (excluding flaky tests quarantined in `scripts/ui_quarantine_tests.txt`; high-risk PRs and PRs changing the UI workflow or test lists still run the full 2-part suite on the PR, while merge-queue groups always run the fast smoke list); `main`: the whole UI suite with synthetic data, as two window jobs of about 25 minutes (`ui-part-1` for the `MomentsUITests` class, `ui-part-2` for every other class, plus a non-blocking post-merge pass of `scripts/ui_quarantine_tests.txt` in part 2 for observability), after an ubuntu job picks the tests; the daily check (`daily_check`, only on GitHub's Macs): the core list with the app keeping the Release build's defaults (the photo replica off); suite `tour`: the release tour on a GitHub Mac, every page and sheet in Chinese and English laid out on one overview image per language (see Releases) |
| `mac-heartbeat.yml` | the owner's Mac, parallel lane | every 15 minutes, or by hand | downloads 256 KB from GitHub's action host (job `mac-health`, exempt from the Mac guard's queue; 12 s threshold); Mac jobs read it to decide between the owner's Mac and GitHub's Macs (`scripts/mac_pick.py`) |
| `mac-rescue.yml` | ubuntu | whenever `macOS`, `macOS UI tests`, `iPhone` or `main batch` ends, every 15 minutes (rarely fired), or by hand | when a lane of the owner's Mac has taken none of our jobs for 20 minutes, cancels and re-runs the runs waiting on it (never a busy lane still making progress), so they go to GitHub's Macs; re-runs a UI run a silent screen stopped |
| `main-batch.yml` | ubuntu | every merge to `main`, when a `main` run of `macos.yml`, `ui-tests.yml` or `ios.yml` ends, hourly as a fallback, or by hand with `force` | closes the last batch (status `batch-checks` on its commit: pending, then success or failure; a red batch fails this job) and starts the next on `main`, `macos.yml`, the whole UI suite and `ios.yml`, each only when its own list in `.github/ci-paths/` matches: once 3 merges are waiting, or the oldest has waited 3 hours (up to about 4, as it checks hourly, and longer while the previous batch still runs); one batch at a time (`scripts/main_batch_gate.py`). About once a day (20 hours after the last), a batch that starts `ui-tests.yml` or `macos.yml` also runs its daily check on GitHub's macOS 15 image, the oldest macOS the app supports, and waits for it too: runs titled "Daily check on macos-15" (`DAILY_STARTED` in the script) |

- A new push cancels the older run of the same PR, so each PR head is checked once.
- **A PR's Mac checks are not repeated for the same change.** When a PR's own change to the files a Mac workflow uses (`.github/ci-paths/<workflow>.txt`) is the same as in an earlier passing run of that workflow on the PR (it only took in `main`, or settled a conflict in AGENTS.md, docs or other files the workflow does not use), `native` or the UI jobs are skipped, and the run's summary names the run that passed (`scripts/already_passed.py`).
  A skipped `native` or UI job with that summary counts as passed.
  This is what a merge queue with "require branches to be up to date" off would do; the repository moved to the OA-Creation organization (12-06) to use GitHub's merge queue itself.
  What came in from `main` was checked there, and main's batch runs the whole suite after merges.
- **Never take in `main` just to be current.** A PR merges when it has no conflict; take in `main` only to settle a conflict, and settle it without touching the PR's own lines in `macos/` when the conflict is elsewhere, so the Mac checks need not run again.
- Each Mac workflow starts only for the files it can be affected by.
  When a workflow starts depending on a new file outside `macos/` (a script, fixture or check), add that file to its list in `.github/ci-paths/` in the same change; when unsure whether a file matters, list it.
  The lists replaced the workflows' `paths` filters so that the checks the merge queue requires report on every PR.
- **`main` is checked in batches, not after every merge:** each PR already passes the Mac build, unit tests and core UI tests before it merges, and the hosted Macs are shared with every open PR.
  Nobody is mailed when a batch fails (the bot starts it), so the `batch-checks` status on `main` is where a red batch shows.
  A red batch blocks further merges until it is located; when it died before any test ran or the failure is not reproducible, re-run its failed run once (as for a PR), and the next hourly check turns it green if the re-run passes.
  Otherwise locate it: run the failing check on the merges in between, halving the range each time (dispatch on your own branch reset to that commit, or on the owner's Mac at night), then fix it in its own small PR.
- **High-risk PRs run the whole UI suite themselves** and never wait for a batch.
  A file says it is high-risk in a comment line of its own, `// high-risk: <what it keeps>` (`#` in scripts, `<!-- … -->` in plists), so the list moves with the files: stored data and its migrations (`Models.swift`, the frozen schemas, `AppIdentityMigration.swift`), the library's decisions and the files kept beside the store, sharing and the sync format (`Sharing/`, `MomentsCore` `Sync/`), backups, and the app's identity and signing (`Signing.xcconfig`, `Moments-Info.plist`, entitlements, `scripts/release_mac.sh`); `python3 scripts/check_high_risk.py list` shows them all.
  Any file declaring a SwiftData `@Model`, a version bump and the two CloudKit schema files (`macos/Config/CloudKitSchema.ckdb` and `CloudKitSchema.deployed.ckdb`, which cannot hold a comment and are listed in the script) count without a line.
  `ui-tests.yml` asks `scripts/check_high_risk.py` (a file that loses its line in the PR still counts, and the whole suite runs when the script fails).
  Add or remove a `high-risk:` line only in a PR, never in a direct push to `main`; `tests/test_check_high_risk.py` keeps everything the old hand-written list covered high-risk.
  `guard.yml` fails when an app file writes encoded data to a file or opens a SwiftData store without saying which it is (a cache rebuilt when lost, or a test's own files, says `// not-high-risk: <why>`), when a new file joins a folder whose Swift files are all high-risk without saying, and when a high-risk file would not start `ui-tests.yml` (`.github/ci-paths/ui-tests.txt`).
- A PR that changes `scripts/ui_core_tests.txt`, `scripts/ui_quarantine_tests.txt`, `scripts/ui_machine_failure.py` or `.github/workflows/ui-tests.yml` also runs the whole suite; ordinary PRs that add or edit UI test files in `macos/Tests/MomentsUITests/` keep the fast core smoke list (the full 2-part suite runs post-merge in `main`'s batches), and merge-queue groups always run the fast core smoke list.
- Empirically flaky UI tests are never deleted or marked `XCTSkip`: they are quarantined in `scripts/ui_quarantine_tests.txt` (validated alongside `scripts/ui_core_tests.txt` by `scripts/check_ui_core_tests.py` with no overlap), skipped in PR and merge-queue blocking passes, and run post-merge in `main`'s full suite (part 2, `test-without-building`, up to 2 iterations, non-blocking with a step summary) for observability.
- For a quick UI probe, dispatch `ui-tests.yml` by hand with `only_testing` (for example `MomentsUITests/MomentsUITests/testDoubleClickRenamesATripInPlace`).
  Manual runs are never cancelled.
- The log API returns only about the last 5,000 lines: look for the `FAILURES-BEGIN`/`FAILURES-END` block, and rerun a single test with `only_testing`.
  Artifact zips may fail to download.
- Logic that needs no AppKit, SwiftUI, SwiftData, CoreGraphics or ImageIO belongs in the `MomentsCore` package (`macos/MomentsCore`) with its tests there, so Linux checks it in minutes.
  Guard any Apple-only API in the package with `#if canImport(...)`.
- **What CI runs is pinned and read-only.**
  Every action from outside the repository is pinned to a commit, with its version beside it (`actions/checkout@<commit> # v4`); `.github/dependabot.yml` proposes newer ones once a month (Actions only): minor and patch versions in one PR, a new major version in its own, since it can need a newer runner on the owner's Mac.
  A workflow's token only reads the repository unless the workflow or one of its jobs asks for more in its own `permissions`: `main-batch.yml` starts the batch's runs and sets its status, `mac-rescue.yml` re-runs waiting runs, and the job that picks a Mac (`pick` in `macos.yml` and `ios.yml`, `plan` in `ui-tests.yml`) may start a heartbeat run (`scripts/mac_pick.py`).
  Checkouts keep no credentials (`persist-credentials: false`), since nothing in CI pushes; CI's later git reads work without a token only because the repository is public: the page probe's fetch of `measure_ref`, and the files the sparse checkout of `macos.yml`'s `pick` leaves out, which git fetches when `scripts/already_passed.py` diffs them (should that fail, the script runs the Mac checks).
  `.github/actions/setup-xcodegen` uses XcodeGen's release zip only when its SHA-256 matches the one pinned beside the version (a new version needs both).
  The zip is kept in a folder named after both, which is never changed once it exists, as jobs on the owner's Mac share it; each job copies the zip into its own temporary folder and checks the copy before unzipping it there, so a cache hit is checked too.
- Cache every download or build that CI repeats (tools, packages, build products, test fixtures), keyed by runner OS plus the hash of the lock file or tool version, with restore keys.
  Never cache signing or release outputs.
  A new cache is accepted after two runs where the second hits the cache, with both times in the PR.
- **The owner's Mac as a runner.** maple's Mac runs this repository's Mac jobs (account `macci`, no sudo or Homebrew), shared with Lantern and XL_Translator.
  Its rules live on the Mac in a guard that Lantern's runner thread maintains; never change anything under `/usr/local/libexec/maple-mac-ci/` or `/tmp/maple-mac-ci.d`, never install another runner, and send rule changes to Lantern's thread.
  Two lanes, chosen by label: `moments-photo-memory-mac-build` (parallel lane: builds, unit tests, checks that open no window; up to 2 jobs on the Mac) for `macos.yml`'s `native` and `ios.yml` (the unit-test host stays invisible, and the iPhone simulator runs headless, so iPhone UI tests on it count as parallel-lane work), and `moments-photo-memory-mac-window` (window lane: real windows, UI tests; 1 at a time, beside 1 parallel job; the old label `moments-photo-memory-mac` is the same lane) for the UI suite and a page probe run by hand on the Mac.
  The guard drops to one job when maple is using the Mac or it runs hot, and takes turns between repositories.
  Keep window jobs under about 30 minutes where possible: another repository's window job waits for them.
  It sets `MAPLE_MAC_CORES` (half the cores) for each job; every `xcodebuild` passes `-jobs "$MAPLE_MAC_CORES"` and `swift test` passes `--jobs` when it is set (two full-speed builds once overheated the Mac into sleep).
  Mac jobs go there while it is reachable and to GitHub's Macs while it is not (maple, 12-05): a small ubuntu job (`scripts/mac_pick.py pick`) reads `mac-heartbeat.yml`, a few-second job (`mac-health`, exempt from the Mac guard's queue) on the parallel lane every 15 minutes that downloads 256 KB within 12 seconds from the host every "Set up job" uses; GitHub fires schedules rarely here (12-05: about once a day), so when the newest heartbeat is older than 40 minutes the pick asks for one and waits up to 4 minutes; the Mac counts as unreachable when that one does not pass, a heartbeat has waited 20 minutes, or the download was too slow, unless one of this repository's jobs is running there.
  A lane also counts as down when one of our jobs has waited 20 minutes for it while none of ours ran there (a job counts as running for up to 60 minutes on the parallel lane and 90 on the window lane) or finished there in the last 20 minutes, or for an hour after `mac-rescue.yml` moved jobs off it.
  A lane that works but has fallen behind (one of our jobs has waited 30 minutes for it; 12-06 the window lane ran one UI job about every 50 minutes while 15 of ours waited up to 5 hours) also sends new jobs to GitHub's Macs until it catches up.
  Not while GitHub's Macs are behind too (one of our jobs has waited 30 minutes there; the account runs 5 macOS jobs at a time, and on 12-06 a UI part moved there waited 110 minutes): then jobs stay on the Mac, which maple prefers.
  A job waiting over 4 hours counts for neither.
  UI tests also go to GitHub's Macs for two hours after a UI job there found the runner session silent (`scripts/ui_screen_watch.py`), until a later UI job there ran its tests and passed; the pick reads the UI runs that changed in those two hours, since a re-run of an older run sits below newer queued ones (12-06 night: the pause was missed and UI jobs kept going to a silent Mac).
  `mac-rescue.yml` runs whenever one of our Mac CI workflows ends (and on its schedule): it cancels and re-runs (all jobs, so the pick runs again; at most twice per run) every run waiting on a stuck lane (never a busy lane that is still making progress, and never a run with a job already running on the Mac, checked again just before each cancel; 12-06: a rescue cancelled a UI run whose part 2 was 54 minutes in).
  A re-run whose previous try was cancelled goes to GitHub's Macs, because by the time it is picked the queue it left may look empty.
  A job on the Mac that failed in "Set up job" could not download its actions (12-06 evening: codeload.github.com timed out after 100 seconds, three times, on both lanes): for 30 minutes after that job failed new jobs go to GitHub's Macs, and the rescue runs such a run again (all jobs, at most twice; only the newest run of its workflow, event and branch, never a merge-queue run or a heartbeat), which its pick then sends to GitHub's Macs.
  Only finished runs are read, so such a failure counts once its whole run has ended.
  The lasting fix is the runner's own action cache on the Mac (`ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`), which is Lantern's to set up.
  It scans at most every 5 minutes, and the pick and rescue read only runs of the Mac workflows: the workflows' token may make 1,000 API calls an hour for the whole repository, and on 12-06 a rescue on every event used them all up.
  GitHub's Macs also for a fork's pull request (enforced in the end by the guard on the Mac, since a fork can edit workflows), a manual run with `runner: hosted` (or a GitHub image), or when maple sets `MAC_RUNNER` (App checks) or `MAC_UI_RUNNER` (UI suite) to `hosted`; threads cannot change those variables.
  Merge-queue groups use the owner's Mac only while it is known to work, since an infrastructure failure in the queue throws the pull request out of it (12-07: two were thrown out by a test runner that hung there), and GitHub's Macs otherwise: for an hour after a queue run's job on the same lane failed on the Mac without giving a test verdict (also when that run then passed on GitHub's Macs; real test failures do not pause the queue), besides every reason above (the window lane tries the Mac again once any screen-silent pause expires).
  As merge queues do (Mergify, Trunk), a failure of the machine is retried once rather than failing the check: a `native` or iPhone job that failed on the Mac before its tests gave a verdict (its runner lost contact, it could not download its actions, the test runner never connected) runs once more in the same run on GitHub's Macs (`native-again`, `iphone-again`, the same steps through a YAML alias), and the summary check passes when that one does; a failure of the code is not run again, nor anything in a manual run.
  The UI suite does the same: inside the step, `scripts/ui_machine_failure.py` detects xcodebuild/testmanagerd startup or connection failures (never real build or test assertion failures) and retries once; at the job level, `ui`, `ui-part-1` and `ui-part-2` share `&ui-steps` with `ui-again`, `ui-part-1-again` and `ui-part-2-again` on `macos-latest` when a job ends without a test verdict (runner loss, `Set up job` failure, silent Mac session, or repeated startup failure), and `UI checks passed` succeeds when the retry does.
  Before tests there, `scripts/stop_stale_app.py` stops copies of the app or its UI test runner left running longer than any job (100 minutes); the runners share one account, so younger copies belong to running jobs and stay.
  When `native`'s test runner there never connects to the test host ("hung before establishing connection", after a timed-out control session with the test daemon; 12-07, both parallel-lane runners at once), the step restarts the account's `testmanagerd` and runs the tests once more; if it still does not connect, "Check that the Mac's test runner connected" fails and the parallel lane's jobs go to GitHub's Macs for two hours (the rescue runs that run again there), until a later `native` there passes.
  The page probe stays on GitHub's Macs unless a manual run asks for `self`, because earlier probe results were measured there.
  UI tests run there since Lantern's install command granted `macci` UI automation (12-04; a single test passed).
  There the first keystroke or click of a run often waits 30 seconds and fails ("Timed out while synthesizing event"), while every later test passes (12-06), so the UI suite runs there with Xcode's `-retry-tests-on-failure -test-iterations 2`; "Print test failures" says when a run passed that way.
  A Command-comma typed right after launch failed there on the retry too (12-06), so UI tests open Settings with `app.openSettings()` (the sidebar's gear) rather than the shortcut.
  The runner there does not always empty `$RUNNER_TEMP` between jobs, so a step deletes the result bundle and marker files it will write before it starts (12-06: a leftover bundle stopped xcodebuild with exit 64).
  The runner account (`macci`) is not the account the owner works in: its login session runs in the background, and UI tests need that session logged in and unlocked, whatever the owner's own screen shows.
  `scripts/ui_screen_watch.py` stops a run there whose session does not answer (two query timeouts, or two failed tests that lost the app's focus or timed out on input, before any test passed), and UI tests then go to GitHub's Macs for two hours; `scripts/mac_session_state.py` prints that session's state before the suite and after such a stop.
  Do not report this as the owner's screen being locked: on 12-06 it was not, while the runner session stopped answering from 07:07 to 09:47 UTC.
  Nothing captured on that Mac goes into the public logs or artifacts: evidence screenshots, the flash images and the UI screenshot upload run only on GitHub's Macs, and a page probe there drops its screen capture and process list before upload (a capture there shows `macci`'s desktop); rerun on GitHub's Macs (`runner: hosted`) when a screenshot is needed.
  On that Mac the build folders live in `~/ci/moments-photo-memory/<runner name>` outside the checkout (one set per runner: two jobs sharing one build database failed with "database is locked"), and the Actions build caches are skipped.
  Before tests there, `scripts/trim_app_defaults.py` drops the window-size keys (`NSWindow Frame …`, `NSSplitView Subview Frames …`) that test launches pile into the app's defaults in `macci`: on 12-06 4,601 of them took the domain past 4 MB, and macOS refused every write to it.
  `defaults delete` left that domain as it was, so the script rewrites the plist file and restarts `macci`'s `cfprefsd` (12-06: 192 keys dropped, 0 left).
  Each runner there tests MomentsCore on its own iPhone simulator (`Moments CI <runner name>`, made fresh and deleted after the step), because two jobs on one simulator once shut it down under each other's tests.
  It runs a newer macOS and Xcode than GitHub's Macs, so a test that fails only there may be environmental: rerun it with `runner: hosted` before blaming the change.
  `timeout-minutes` includes the wait in the Mac's queue, so keep it at 60 or more.
  Heavy work by hand on that Mac goes through `mac-ci-turn <command>` (`--alone` for the whole Mac).
  Signing and release builds never run there through CI.
- Hosted Macs are scarce: no extra macOS jobs or workflows without a reason; prefer adding steps to `macos.yml`.
  A temporary switch to another runner image to reproduce a problem is fine; switch back afterwards.
- CI builds without signing.
  Signing and packaging happen locally on the Mac with `scripts/release_mac.sh` (Developer ID, optional notarization, arm64 only; `--dry-run` prints the plan).
  Entitlements and the hardened runtime are off in committed builds, because CI signs UI-test builds ad hoc and macOS kills an ad-hoc app that claims iCloud; the script and `Local.xcconfig` turn them on.
  Developer credentials stay in the Mac's keychain and the gitignored `Local.xcconfig`.
- The iPhone app is signed and sent to TestFlight the same way, on the Mac, with `scripts/release_ios.sh` (the real identity, iCloud Production; it checks the exported app; `--dry-run` prints the plan).
  It uploads only with `--upload`, after the owner's go-ahead.
  Committed and CI builds are the test app (`.dev`, "Moments 测试", no iCloud).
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

1. **The thread's own cloud container (default, no queue):** the `MomentsCore` package tests (`swift test`), the privacy and repository checks, scripts and their tests.
   New logic goes into `MomentsCore` so that it is checked here, for both apps at once.
2. **GitHub hosted Mac (on demand):** whatever needs AppKit, UIKit, SwiftUI, SwiftData, Vision, MapKit or PhotoKit: the Mac app build, `MomentsTests`, the UI suite on synthetic data, the Release build and its architecture check, translations; and the iPhone app on the iOS simulator: its build, unit and UI tests, its release tour, both appearances.
   A change to a shared file or the package builds and tests both apps.
   The Mac app ships for Apple silicon Macs on macOS 15 and later: every check runs on the newest macOS (`macos-latest`, or the owner's Mac), and main's daily check runs the core UI tests, `MomentsTests` and the `MomentsCore` tests on GitHub's macOS 15 image, built with the newest Xcode that image has and without the app icon or its tests, as that Xcode cannot compile the icon on macOS 15 (`.github/actions/newest-xcode`; see CI).
   To reproduce something on macOS 15, dispatch `macos.yml` or `ui-tests.yml` with `runner: macos-15`.
3. **Sessions on the owner's Mac (through the coordinator, see Threads and work split):** what needs a real Mac of the owner's kind but not the owner in person: page-probe and timing runs (at night, when it is the checking machine), the large map, UI or unit tests only when no runner can do them (the runner pick sends jobs to the owner's Mac or GitHub's Macs by itself; do not hand queue-stuck checks over by hand), and two-person sharing as a run of the sharing lab (`docs/sharing-lab.md`): one script runs the whole flow between two macOS users set aside for it, on CloudKit's development environment with synthetic photos, and writes a report.
   Hand one over for any change to sharing or sync.
   Nothing there opens a window while the owner is using the Mac.
4. **The owner's handover list (only what no runner can do):** the real Photos library and real user data, anything that needs a real iPhone (a device install, background sync and notifications over time, the camera roll, TestFlight), signing and notarization with `scripts/release_mac.sh`, the final check of sharing with both real accounts and the release build (the only part of sharing that needs the two people), upgrading a copy of the real store before a release, and problems seen only on the owner's newer macOS.
   Before an item goes on the list, try a substitute (synthetic data, a runner, a simulated service); it goes on the list only when none can prove it.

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
- Tests never take over a screen (UI tests run on the runner, or on the owner's Mac only while the owner is away from it; unit-test hosts open no windows) and never read or write the real store, settings or the app's Application Support folder; use in-memory stores or temporary directories.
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
  Performance work other than real bugs waits until the Mac version is released (owner, 12-08). It merges once its unit tests and core UI tests pass; speed is measured in batches: after every 3 to 5 merged performance PRs, one before/after page-probe run on `main` (batch before against batch after).
  Only when the batch is slower are its PRs measured one by one.
  A high-risk change (for example opening a copy of the real store) is measured on its own before merging.
- Page-probe and timing runs go to the owner's Mac at night (it is the checking machine then), not to the hosted Macs, which the PRs need; the large map is measured only there.
  A hosted-Mac probe is for when the owner's Mac is unavailable.
- The responsiveness threshold is the owner's decision (see Who decides).

## People and iCloud

- People prominence follows Apple Photos' actual behavior as far as it can be observed or is publicly documented; do not invent a ranking rule from a phrase like "main people".
  Observation notes and screenshots of the owner's library stay outside the repository.
- Original photos are downloaded from iCloud only when the owner opens a large view or plays a video.
  One exception (owner, 2026-12-05): while packing a chapter film, a clear copy that is not on the Mac may be fetched from iCloud once at 2048 px, never the original.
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
  Face data (people's names, who is in which photo, face positions, embeddings, face crops) never goes to an AI or any third party, except for chapter films below.
  Memory organizing sends only the user's own words, the photo's date and its place name to the AI the user set up.
  Judging a chapter's kind (owner, 2026-12-05 review, item 21) sends that AI only a text description of the chapter: its dates and weekend days, how many photos and how many were taken in working hours, its place name, how far it is from home or work and from the home town, whether it is abroad, how many of the photos looked at show work or leisure and what they show most, the name the person gave it, the kinds to choose from (with the ones the person named), and the person's earlier decisions on the chapters most like it, summed up the same way.
  Never photos, coordinates or the names of the person's own places; `ChapterJudgeTests.testThePromptSendsOnlyTheListedFacts` pins these facts, and Settings › AI says what each of these sends.
- **Chapter films (owner, 2026-12-05):** to make one chapter's animated film, the app may send that chapter's package to Claude only, through the owner's own relay: both people's memories, comments and place notes; the chapter's days, places and route as the app already grouped them (coordinates rounded to about 1 km, private places such as home and work left out); who is in each photo; a thumbnail of at most 512 px on the long edge for every photo; and clear copies of at most 2048 px on the long edge for up to about 60 photos most likely to appear, plus any single photo Claude asks for while drawing.
  Never originals, videos, file names, paths, other EXIF, face embeddings or face crops.
  The relay deletes a package once its film is collected, and nothing from a package, a character design or a finished film is committed to any repository.
- **Chapter covers (owner, 2026-12-06):** a chapter's cover is first picked on the device (Vision scores, no upload).
  Only when AI is on with a cloud model (Settings › AI) may the app then send that chapter, **once**, to the model the person set up, to choose the cover among the on-device shortlist: thumbnails of at most 512 px on the long edge of at most 12 shortlisted photos, re-encoded from images already on the device (no EXIF, nothing downloaded for this), numbered only; and the words written on that chapter (both people's memories on its photos, its days and the chapter itself).
  Nothing else: no names, no who is in which photo, no places, dates, coordinates, file names, originals or videos.
  A cover the person chose by hand is never sent.
  With AI off, the on-device model chosen or no network, the on-device first choice stands.
  In code, an image goes into a request to a language model only from the files `scripts/check_privacy.py` lists in `IMAGE_SENDERS`.
- **Face data stays with its person (owner, 2026-12-03).** Face data (people's names and relations, who is in which photo, confirmed and rejected matches, face positions, embeddings, face crops, which photos were scanned) syncs only between one person's own devices, through that person's own zone in their own iCloud private database, stored as encrypted fields or assets.
  It never goes into the shared zone or to the partner, never to an AI (the chapter-film exception above is the only one), never into this repository and never to any third party.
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
  Add them with `scripts/add_translations.py`; the translation check in `macos.yml` fails on any string missing de or zh-Hans.
  The catalog is kept sorted by key (case-insensitive); the script inserts each new string at its sorted place. Never append strings to the end of `Localizable.xcstrings` by hand: every other PR that adds text then conflicts at the file's tail.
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

- One code base, two sets of pages: new code goes into the package if it can be pure logic, into a shared file (listed in `macos/ios-shared-sources.txt`) if it needs the store or the system, and into a page only if it is layout. iPhone pages never read or write the store, iCloud or Photos, hold business rules, define colour values or show text the String Catalog lacks; they show what the shared layer works out, and when it lacks something, it is extended for both apps (`docs/architecture.md`, "Where iPhone code goes").
- **The iPhone only pushes (stages 1 and 2 of the iPhone plan).** Every zone the iPhone app syncs must follow `PhoneWriteRule` through `PhoneSyncWriter` (both in `macos/MomentsCore/Sources/MomentsCore/Sync/PhoneWriteRule.swift`), the same objects its tests use.
  The phone sends only its person's own words and choices (memories, comments, notes, favorites, personal place names), new ones into the shared zone only when the zone holds what they rest on, and deletes only what its person deleted by hand (a memory takes its earlier versions with it).
  Adding photos, chapters, places and tags to a zone, taking them out, and creating or deleting a zone stay with the Macs.
  The phone never works out what is shared and never reads a difference between its library and a zone as a deletion, so a record missing on the phone stays in the zone.
  Stage 3 widens what it may add and change, never that last line.
  Until S3 part 2 turns round every `testKnownGap…` test in `PhoneWriteRuleModelTests`, nothing in the app syncs through `PhoneSyncWriter`.
- iPhone code is clean from its first line: it never goes on `scripts/design_baseline.json`, and the iPhone's own components live in its `Design/` folder (`docs/design/ui.md`, iPhone).
- Mock-ups the owner approved for the iPhone are listed in `docs/design/approved/iphone-<page>.md`; a PR that builds one compares row by row with sampled screenshots from the iOS simulator on a GitHub Mac (the iPhone app is paused, see Threads and work split).
- **Both apps stay alike** (from the iPhone app's stage-1 acceptance on): a PR that adds or changes something visible in one app says, in a line `Other-app: <what>` (or `另一端：…`) in its description or a commit message, what the other app does about it: the same change in this PR, a named later package, or why it belongs to one app only (no camera on the Mac, no menu bar on the iPhone).
  `scripts/check_tour.py` enforces it for a new page, sheet, alert, menu or other surface the tour counts; a changed one is on the author.
  The thread that passes stage-1 acceptance turns the check on (`ONE_RELEASE`); until then it only suggests the line.
- One release carries both apps: the same version number from the same commit.
  The release check below covers both apps: the Mac's two overview images and the iPhone's four, and both apps' approved lists.
- iPhone UI tests go in macos/Tests/MomentsPhoneUITests/, on `PhoneUITestCase` (the test app on an in-memory library in one of the synthetic states, `-MomentsPhoneScenario`, and a page link, `-MomentsPhoneOpen`); a page's tour stops go in its `<Page>TourUITests.swift` on `PhoneTourCase`, with a group number of its own.
  Every iPhone UI test but the tour runs on each ready PR that touches the iPhone app, so keep each to a launch or two.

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
- The same checks hold in the iPhone app (`macos/Sources/MomentsPhone/`), outside its `Design/` folder, with three more (`ui-alert` outside `Design/`, the other two in every folder they name): an iPhone page (any folder but `App/` and `Debug/`) that imports SwiftData, CoreData, CloudKit or Photos, or uses a model context or container, `@Query`, a fetch descriptor or a CloudKit or Photos object (`phone-data`); a `UIAlertController` (`ui-alert`); and text written as a literal in `Text`, `Button`, `Label`, a navigation title and the like that `macos/Sources/Moments/Resources/Localizable.xcstrings` does not have as a key (`phone-copy`; `Text(verbatim:)` for text nobody reads).
  Colours are stopped in the iPhone's `Design/` folder too. iPhone sheets may use `PaperSheet` or the iPhone's `PhoneSheet`.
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
Swift app code is verified by `macos.yml` and `ui-tests.yml`; a Linux sandbox cannot build it.
The app build command used by CI is `xcodegen generate --spec macos/project.yml` followed by `xcodebuild -project macos/Moments.xcodeproj -scheme Moments -destination 'platform=macOS' -derivedDataPath macos/.derivedData CODE_SIGNING_ALLOWED=NO build test`.

## Releases

- Tagging and publishing need the repository owner's explicit go-ahead for each step.
- No release build while any item on the owner's handover list is pending (see Verification).
- **Before every release, `python3 scripts/preflight.py`** on the pushed commit to release (a cloud thread runs it in the background; it waits for GitHub).
  It runs every Linux check here, reads or starts the Mac build, unit tests and whole UI suite for that exact commit, and starts both release tours (the Mac's: `ui-tests.yml`, suite `tour`; the iPhone's: `ios.yml`, suite `tour`; always on a GitHub Mac with synthetic data), whose overview images it reads back from the job logs.
  It writes `report.md`, `overview-zh-Hans.jpg` / `overview-en.jpg` for the Mac and `overview-iphone-<zh-Hans|en>-<light|dark>.jpg` for the iPhone (default folder `qa/preflight/<date>-<commit>`, gitignored; a thread passes `--out` into the project's shared files so the owner can open them).
  Send the owner all six images with the report; release only when the report is green and the owner has looked them over.
  `scripts/release_mac.sh` goes by the run's `result.json`: it stops unless the newest run under `qa/preflight/` (or the folder `--preflight` names, such as a copy of a cloud thread's run) checked this very commit, ran every part and passed.
  `--force` releases anyway with a warning, which `BUILD-INFO.txt` records.
  Uncommitted changes always stop it.
  A shot the tour could not reach shows as a red card and fails the tour: fix the tour or the app, never drop the stop.
- The release check also lays each approved mock-up (`docs/design/approved/`) beside the tour's shot of it (`mockups.md` and `mockups/` in the same folder).
  The thread running it compares them one by one and lists every difference for the owner with the two images.
- Version: bug-fix releases bump the third number, features the second, a change in what the app fundamentally is the first.
- Release notes are written for the app's two users in plain language, Chinese first, each item one or two sentences saying what it was like before and what it is like now.
  No implementation details; leave out problems introduced and fixed within the same cycle; merge pure UI polish into one line.
  State signing and notarization from the actual build, never copied from the previous release.

## Working with the owner

- Reply in concise Chinese, lead with the outcome, and say what is done, in progress, and waiting on the owner. Keep long material in a file.
- Preserve originals and unrelated work; start file organization read-only.
- Release tags, publishing, and any external write need explicit owner approval.
