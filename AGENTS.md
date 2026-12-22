# Moments · rules for coding agents

This file is the **only** place repository rules live.
Change a rule by redesigning the section it belongs to in the same change; do not add patches elsewhere (no second rules file, no progress board).
How things work in detail is in `docs/`; this file says what to do and points there.
Progress, plans and status belong to the project threads, not to the repository.

## Read first

Read only what the change needs.
`docs/architecture.md` is long: list its headings (`grep -n '^##' docs/architecture.md`) and open the sections you need.

| Before you change | Read | Checked by |
|---|---|---|
| anything: where it lives, which shared path it must use | `docs/architecture.md`: "The shared paths", "Where to change what" | `scripts/check_docs.py`, `scripts/check_design.py` |
| a screen, sheet or control, or how anything looks | `docs/design/ui.md`, UI below, `macos/Sources/Moments/Design/Paper.swift` | `scripts/check_design.py`, `scripts/check_tour.py`, the UI tests |
| a page or state the owner approved in a mock-up | its list in `docs/design/approved/`, UI below | `scripts/check_mockups.py`, the UI tests the lists name |
| how anything moves | `docs/design/motion.md`, `Motion` in `macos/Sources/Moments/Design/Paper.swift`, `macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift` | `scripts/check_docs.py`, `scripts/check_design.py`, the UI tests |
| user-visible text | `docs/design/copy.md`; "Adding user-visible text" in `docs/architecture.md` | `scripts/check_design.py`, `scripts/check_localization.py` |
| stored data or a migration | Data compatibility below, `macos/Sources/Moments/Models.swift` | the whole UI suite (see Verification) |
| sharing or sync | Data compatibility below, `docs/sharing-lab.md`, the sharing rows of `docs/architecture.md` | the sharing lab |
| speed | Performance work below | the page probe |
| a file the iPhone app shares, or anything in the iPhone app | iPhone below, "Where iPhone code goes" in `docs/architecture.md`, the iPhone section of `docs/design/ui.md` | `scripts/check_ios_shared.sh`, `scripts/check_design.py`, `scripts/check_tour.py`, `scripts/check_mockups.py` |
| CI, a workflow or a release | CI and Releases below; "How CI and releases work" in `docs/architecture.md` | `scripts/check_docs.py`, `scripts/preflight.py` |
| what may leave the device | Privacy below; "What each flow sends off the device" in `docs/architecture.md` | `scripts/check_privacy.py` |
| a document | Docs and design checks below | `scripts/check_docs.py` |

## Project

Moments is a private app for two people to organize photos, places and shared memories, on the Mac and on the iPhone. No Windows, iPad or Android.

- The Mac app is a **native SwiftUI app** in `macos/` (Apple silicon, macOS 15+; SwiftData, Vision and a bundled SFace model for faces, MapKit, PhotoKit, CloudKit sharing with one partner).
- The iPhone app (iOS 26+, iPhone only, portrait) is a second app in the same project (`macos/project.yml`), in `macos/Sources/MomentsPhone/`.
  It builds the package and the files listed in `macos/ios-shared-sources.txt` with the Mac app and adds only its own pages.
  Both apps ship together, one version from one commit.
- The first web prototype is kept on the branch `archive/first-web-prototype` as a memento: never build, check, refer to or merge it.
- A cloud sandbox can run Python, the repository checks and the `MomentsCore` package tests (Linux), not the apps.
- The owner's Mac runs a newer macOS than GitHub's images and has no Apple Intelligence, so some problems appear only there.
  Reproduce with automated tests first; if that is impossible, say the fix is a guess and put the check on the owner's handover list (see Verification).

## Who decides

- **The owner decides product questions**: adding or removing features, visible UI style and interaction trade-offs, any user-visible text (even one word), defaults, and what data leaves the device.
  Test: would the owner notice it and possibly disagree?
  If so, ask once, with a recommendation.
- **Everything else is technical** (bug fixes, optimizations, refactors, tests, CI) and goes ahead once evidence and checks pass.
  Never ask "can I merge?" for these.
- Never invent a product-level acceptance threshold (for example a performance target). Propose one with evidence and let the owner confirm it.
- A feature that is unfinished or not yet decided stays behind a flag that is off; once it is decided, finished and tested it is on by default.
- If a request can be read two ways, start on the most likely reading and say which one you chose.

## Threads and work split

- The project coordinator talks with the owner and starts threads with a brief: the owner's words, done criteria, background and hard limits.
  The brief sets the model and effort; do not use Fable unless the owner names it.
  Threads message each other only when their work depends on each other.
- A large request gets a planning thread first, which only plans.
  The plan is split into work packages that do not overlap (different screens, files or modules), each with its own thread and branch.
  Before opening a thread, compare its files with every open PR and working thread; if they would change the same files or the same PR, queue it behind that thread.
  Never give one module to two threads at once.
  Cloud threads have no fixed limit.
- **iPhone work is split by folder.** A page thread changes only its page's folder in the iPhone app, its own test and tour files, and its `docs/design/approved/iphone-<page>.md`.
  Everything else has one owner thread at a time, asked through the coordinator: the iPhone app's `App/` folder and the iPhone part of `macos/project.yml`; its `Design/` folder, the colour pairs in `Paper.swift` and the iPhone section of `docs/design/ui.md`; the package's `Sync/`, the app's `Sharing/`, `SyncSchema.swift` and the CloudKit schema; the iPhone test targets, their tour framework and the iPhone workflow; `PhotoReplica.swift` and `ReplicaRecords.swift`.
- Each thread writes, tests and checks its own code; work is not handed to coding agents or services outside the project.
  Should any outside service ever see project content, it may only receive what is already in this public repository, never anything Privacy forbids and never gitignored files such as `macos/Config/Local.xcconfig`.

## The owner's Mac

Everything that needs macOS runs here, not on GitHub's Macs: builds, unit tests, simulator tests, UI tests, timing.
Cloud threads reach it only through the coordinator, who asks a Claude Code session there.

- Work in a separate `git worktree`, never in the main clone, with build products in a `.noindex` folder inside the worktree.
  Queue every build and test through `mac-ci-turn`, at most 3 heavy tasks at a time:

| What | Command |
|---|---|
| builds and Mac unit tests (`MomentsTests`, `MomentsCore`) | `mac-ci-turn --build <command>` |
| iPhone simulator tests | `mac-ci-turn --window <command>` |
| Mac UI tests, in a clone of the Tart virtual machine image `maple-ci-moments` | `mac-ci-turn --vm --vm-name <name> <command>` |

- **Nothing opens a window or takes focus on the Mac's own screen.** Real-window UI tests run only in the virtual machine.
  Delete your clone after the run, and do not run `tart list` or `tart get` while a virtual machine may be starting: it makes the start fail.
- Simulators are shared: use one that is already booted, leave it running, at most 2 at once, and never erase one.
- **Tests never touch real data**: not the owner's Moments store, settings, containers, photo library, Keychain or sign-ins.
  Use in-memory stores or temporary folders, leave nothing in `~/Library`, never start the owner's own copy of the app, and never run a program with a window under a fake home folder.
  Only `scripts/sharing_lab.py` and its helper use the sharing lab's folders.
- Install into /Applications only when the owner asks for that build.
- Logs, screenshots and drafts stay in the gitignored `local-data/`; report only failures and totals.

## Pull requests

- `main` changes only through a PR and the merge queue, documents included.
- Keep PRs small, one concern each: aim for at most 500 changed lines, and split one that passes 800.
  Split a PR that mixes fixes with a product decision, so the fixes can merge while the decision waits.
- Base a PR on `main`.
  When one must build on another, stack at most 3 and merge from the bottom up.
  There is no integration or "assemble the preview" thread.
- **Never take in `main` just to be current.** A PR merges when it has no conflict; take in `main` only to settle a conflict (whoever merges second does it), without touching the PR's own lines in `macos/` when the conflict is elsewhere, so the Mac checks need not run again.
- **A coding thread only writes code:** it runs unit tests, type check and lint, pushes the branch and ends.
  A per-batch check thread opens the PR, queues it, reads failures, fixes small things and merges; a one- or two-file fix is pushed and queued by its own author.
- Open the PR as a **draft** while iterating, and push when a round is finished rather than half-done edits.
  Once the local checks and the three required checks pass, mark it ready and enable squash `auto-merge`, then confirm it really entered the queue.
- Whoever holds the PR subscribes to its activity (`subscribe_pr_activity`) and ends the turn: results, reviews and conflicts wake the thread.
  Never sleep, poll, or schedule a "check CI every few minutes" routine; a scheduled check-in is only for something no event announces, further apart each time, and stops after a few with no change.
- Tell the owner about a PR at most twice: when it is up, and when it needs them.
- After a thread's PR merges, reset its branch to the latest `main` before the next PR on that branch.

## Merging

- Merge once all of these hold on the head commit; no one is asked:
  - the three required checks passed: `MomentsCore tests`, `Repository checks`, `Docs and design guard`;
  - for any Swift change, the session on the owner's Mac reported the tier-2 checks of Verification passing on that same commit (a new push needs a new report);
  - for the changes named in Review, the review is done and its findings are settled.
- Use the PR title with its number as the commit title.
- A PR with no checks yet, or whose checks were skipped, is not green. Never claim a check passed when it was skipped.
- PRs that wait for the owner: a product decision (see Who decides) and any release step.
- Red checks: first see whether `main` is red too; if so, fix `main` in its own small PR.
  Otherwise read the log, fix and push until green.
  A run shown as cancelled because a newer one replaced it is not a failure.
- A job that died before any test ran (checkout, install, runner loss) may be re-run once. A second failure is real.
- Never skip, disable, delete or quarantine a test to get green; a PR that changes an existing test's expectation says why.
  Never push an empty commit or close and reopen a PR to re-run CI; never rewrite history on someone else's branch.

## Review

Default quality comes from the author's self-test plus the checks.
An independent review is required, at most one round, for sync, CloudKit, data structures and migrations, deletion, privacy and secrets.
The reviewer is read-only and reads the whole diff: it checks it against `main`, the acceptance criteria, the privacy rules and the named tests, reports findings with file and line references (most severe first), lists missing tests and risks, and ends with exactly one verdict: `APPROVED` or `CHANGES_REQUESTED`.

## CI

Details of each workflow, caching, signing and the disabled Mac workflows: "How CI and releases work" in `docs/architecture.md`.

| Workflow | Runs on | When | What |
|---|---|---|---|
| `linux.yml` | ubuntu | every push to a PR (drafts included) and to `main` | `MomentsCore` tests; the scripts' tests (`tests/`), privacy, CloudKit schema and whitespace checks |
| `guard.yml` | ubuntu | every PR (drafts included) when opened, pushed, marked ready or its description is edited, and every push to `main` | `scripts/check_docs.py`, `scripts/check_design.py`, `scripts/check_tour.py`, `scripts/check_mockups.py`, `scripts/check_high_risk.py` |
| `macos.yml` | GitHub Mac | disabled; by hand only, after enabling it | Mac build, `MomentsTests`, UI test compile, translation check, macOS 15 `daily_check` |
| `ios.yml` | GitHub Mac | disabled; by hand only, after enabling it | shared-source check, iPhone builds, `MomentsPhoneTests`, `MomentsPhoneUITests`, `suite: tour` |
| `ui-tests.yml` | GitHub Mac | disabled; by hand only, after enabling it | Mac UI tests (`only_testing`), `suite: tour` |
| `main-batch.yml` | ubuntu | disabled | old batch check of `main` |
| `release-mac.yml` | ubuntu, then GitHub Mac | a `v*` tag, or by hand (an unsigned test build unless a matching tag is named) | builds, signs, notarizes and publishes the Mac app |
| `release-ios-testflight.yml` | ubuntu, then GitHub Mac | a `v*` tag, or by hand (unsigned unless asked) | builds and signs the iPhone app and uploads it to TestFlight |

- No GitHub Mac runs on a PR or in the merge queue; they are for `v*` releases and explicit on-demand runs.
- Logic that needs no AppKit, SwiftUI, SwiftData, CoreGraphics or ImageIO belongs in the `MomentsCore` package with its tests there, so Linux checks it for both apps.
  Guard any Apple-only API in the package with `#if canImport(...)`.
- When a Mac workflow starts depending on a file outside `macos/`, add it to that workflow's list in `.github/ci-paths/` in the same change; the high-risk check reads these lists.
- Pin every outside action to a commit, give a workflow only the permissions it needs, cache what CI repeats, and never cache signing or release outputs.
- The bundle identifier `com.momentsphotomemory.Moments` and the iCloud container `iCloud.com.momentsphotomemory.Moments` are registered with Apple and final; never rename them.

## Verification before handing over

Every check runs in the cheapest place that can prove it, and moves to a later tier only when the earlier one truly cannot.

1. **Anywhere (every PR):** the commands under "Before marking a PR ready".
2. **The owner's Mac (every Swift change):** the Mac build, `MomentsTests` and `MomentsCore`; the iPhone build when iPhone below asks for it, and the iPhone unit and UI tests for changes that touch the iPhone app.
   UI tests: the core list in `scripts/ui_core_tests.txt` when the change touches anything a window shows; the **whole suite** when it is high-risk (`python3 scripts/check_high_risk.py changes origin/main HEAD` prints why) or changes the UI tests, that list or `ui-tests.yml` (not when the only test files it changes are the page probe or the release tour).
   Two-person sharing is checked with the sharing lab (`docs/sharing-lab.md`), against CloudKit's development environment.
   The report names the commit, each command, and pass or fail with the failing tests.
3. **GitHub's Macs:** release builds, and an on-demand run when the owner's Mac cannot do it.
4. **The owner's handover list (only what automation cannot prove):** the real photo library and data, anything that needs a real iPhone, the final sharing check with both real accounts on the signed release build, upgrading a copy of the real store before a release, and problems seen only on the owner's newer macOS.
   Before an item goes on the list, try a substitute (synthetic data, headless tests, a simulated service).

- The handover list goes to the owner through the coordinator in batches: once five items are waiting, or before a release build.
  **A release build never starts while any handover item is pending.**
  Each entry says what tiers 1 to 3 already verified, with a link; the check itself, written so the owner can mark it pass or fail; and where any file it needs is.
- A build or static check alone is not verification: run at least one test that exercises the change and name it in the PR (docs-only changes are exempt).
- State plainly what you did not run, why, and what could break. "Should be fine" is not verified.
  Never say something got faster without a before/after measurement.
- Test data is public or synthetic. In tests of the app in several languages, write the expected words out instead of looking them up by the same key.
- When fixing a UI bug, check every screen the change touches; when the same kind of bug shows up a second time, fix the shared mechanism and sweep all screens.
- Design and test for a first import of 20,000 to 50,000 photos, not only a few thousand.

## Bug reports

The owner's description is a hint for locating the bug, not a diagnosis.
If what or where is unclear (which screen, which control, when), ask briefly; do not guess click positions, and do not ask the owner to diagnose.
If the bug is hard to describe (flashes, jitter, timing, visual glitches), reproduce it and confirm the cause with evidence (test output, logged values, recorded frames) before fixing, then show the same check passing after the fix.
Do not fix on a guess, and do not state why something is slow or failing until the cause is checked.

## Performance work

- Evidence first: measure each phase before choosing fixes; suspects are directions, not conclusions.
- The page probe measures synthetic libraries of 5,000, 20,000 and 50,000 items ("The page probe" in `docs/architecture.md` says what).
  It runs on the owner's Mac at night, in the virtual machine; a GitHub Mac only when that Mac is unavailable.
- Each performance fix carries a focused test, and fixes the shared mechanism when the same slowness appears on several pages.
  It merges once its unit tests and core UI tests pass; speed is measured in batches: after every 3 to 5 merged performance PRs, one before/after probe run on `main`.
  Only when the batch is slower are its PRs measured one by one.
  A high-risk change (for example opening a copy of the real store) is measured on its own before merging.

## People and iCloud

- People prominence follows Apple Photos' actual behavior as far as it can be observed or is publicly documented; do not invent a ranking rule from a phrase like "main people".
  Observation notes and screenshots of the owner's library stay outside the repository.
- Original photos are downloaded from iCloud only when the owner opens a large view or plays a video, with two exceptions the owner made: packing a chapter film, and saving a memory book PDF ("What each flow sends off the device" in `docs/architecture.md`).
  Face scanning, burst detection and every other background job use only images already on the device; missing a very small face is an accepted cost.
- Face-scanning changes live in one task at a time; two implementers never edit them concurrently.

## Data compatibility

- Every schema change ships a migration and a test that opens a store from the previous schema with data in it.
- Devices of different app versions sync the same zone for days.
  A new synced field or record type needs nothing more, but don't rely on it surviving a save by an older version until the sharing lab has confirmed that.
  A change in what a synced field means, or in who may write it, raises the sync format: follow "Raising the sync format" in `docs/architecture.md`.
- A change to `SyncSchema.swift` regenerates `macos/Config/CloudKitSchema.ckdb` (`scripts/cloudkit_schema.py`); Production only grows, and deploying to it needs the owner's go-ahead, before any build that writes it ships.
- A store that cannot be opened is never deleted or overwritten.
  Copy it to a timestamped backup path, start a usable store, and tell the user where the backup is.
- Before a release, upgrade a copy of the previous version's real store on the Mac, never the original (on the handover list).
- A file that keeps people's data says so in a comment line of its own, `// high-risk: <what it keeps>`; `guard.yml` fails when a new one does not say ("High-risk files" in `docs/architecture.md`).
- `macos/Sources/Moments/Sharing/CloudSyncEngine.swift` is close to the 300,000-byte limit of `scripts/check_privacy.py`: put new code in its extension files.

## Privacy (hard rules)

- Never commit photos, videos, previews, EXIF, real GPS, real place history, real paths, Apple Photos data, pairing tokens, credentials, personal memories, or personal details about the owner or their partner.
  The repository is public (only to use free hosted Macs): add no README, description or topics.
  This holds for commit messages, PR text and screenshots too.
- API keys live only in the Keychain, never in code, docs or logs; signing credentials only in GitHub Secrets, the Mac's login keychain and the gitignored `Local.xcconfig`.
- Personal data lives only in the gitignored `private-data/` or the app's Application Support folder on the Mac, and never goes to the runners.
- `demo/sample-data.json` stays synthetic (`kind: synthetic-demo-only`, coordinates near 0,0).
- When adding a new file type or folder, extend the allowlist in `scripts/check_privacy.py` narrowly.
- **What the app sends to an AI or any other third party** is the owner's decision, one flow at a time (the people's own iCloud and the partner are not third parties here).
  Originals, videos, file names, paths, EXIF and exact coordinates never go out.
  Face data (people's names, who is in which photo, face positions, embeddings, face crops) never goes to an AI or any third party, except who is in each photo for chapter films.
  The table is a summary: the exact limits, exceptions and tests of each flow are in "What each flow sends off the device" in `docs/architecture.md`, and that text is the rule.
  Nothing it does not list may be sent.

| Flow | What may go, and where |
|---|---|
| memory organizing | the user's own words, the photo's date and place name, to the AI the user set up |
| judging a chapter's kind | a text description of the chapter, to that AI |
| chapter covers | once, thumbnails (≤512 px) of at most 12 photos and the words written on the chapter, to that AI |
| chapter films | the chapter's package (words, days, rough places, who is in each photo, thumbnails, some copies ≤2048 px), through the owner's relay |
| translation | on the device; with My AI, single texts with the terms to keep (a refinement the person asks for adds a little context), to that AI |
| historical weather | a coordinate rounded to 0.1° and the day, to WeatherKit |
| slideshow music, update checks | plain downloads from this repository's Releases, no user data |
| journaling suggestions | nothing |
| voice memories | audio stays on the person's devices and in iCloud; a partner's transcript only as text, when the person asks to refine its translation |

- **Face data stays with its person:** it syncs only between one person's own devices, through their own zone in their own iCloud private database, encrypted; never into the shared zone, to the partner or into this repository.
- **One's own zone holds one's own library, never the other person's:** a photo the other person takes out of the share leaves every device.

## UI

- Follow `docs/design/ui.md` and use the shared Paper design layer in `macos/Sources/Moments/Design/Paper.swift`.
  A look the spec does not cover (a new colour, size, corner or shared component) goes to the owner first, with a before/after picture.
- The Mac interface is locked to light appearance.
  Check every Mac UI change at a small window (about 900×600) as well as a large one; when space is tight show icons only, otherwise icon and label.
  The iPhone app has light and dark (colours come in pairs in `Paper.swift`) and follows the system text size; check both appearances.
- Every user-visible string needs German and Chinese (Simplified) as well as English.
  Add new keys to their feature's String Catalog with `scripts/add_translations.py`, never by hand at a catalog's end, and never move existing keys ("Adding user-visible text" in `docs/architecture.md`).
  Before committing, undo what Xcode changed in the catalogs by itself.
- **Big UI changes need a mock-up before implementation.** Make a single-file static HTML sample (synthetic data only, no build step) that shows the states that matter: empty, loading, normal or expanded, and any dangerous confirmation.
  Show it to the owner and implement after they agree.
  Big means any of: a new screen, sheet or panel; a changed layout or navigation structure; a new interaction pattern (gesture, drag, multi-step flow); or a change to how a whole page looks.
  Small means no mock-up: bug fixes, spacing or alignment, wording of existing strings (still the owner's call), icon swaps, moving one control within the same container, and adding a state to an existing view in the existing style.
  When unsure, treat it as small if the owner can judge it from one screenshot after the fact, otherwise as big.
- **What the owner approves in a mock-up is written down and compared, row by row.** The thread that made the mock-up writes it into a list in `docs/design/approved/` the same day (format: its `README.md`).
  A PR that changes a file a list covers puts a comparison table in its description, one row per list row:
  - done: the look changed as approved. Screenshots are sampled: per batch the 2 or 3 most changed screens, one phone (from the iOS simulator) and one desktop each;
  - untouched, with the reason: the PR leaves that look alone. Any visible change, however small, is not untouched, and neither is a state that merely could not be screenshotted;
  - changed or not done, with the reason: goes to the owner on a decision card first, and the PR merges only after their answer is linked in the table.

  A design the owner has seen merges once green without asking again only when every row is done or untouched.
  Dropping or rewriting an approved row also needs the owner's answer.
- Respect reduced motion. Never lose user input, memories, tags or filter state on view switches.
- A new page, sheet, alert, confirmation, popover, menu or empty state gets a stop in the release tour: `macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift` (open it, `shot` it with its Chinese name, close it), or that page's tour file in macos/Tests/MomentsPhoneUITests/.

## iPhone

- Before merging a PR that changes `macos/MomentsCore/`, a file listed in `macos/ios-shared-sources.txt`, or a source in `macos/Sources/MomentsPhone/`, run `mac-ci-turn --build scripts/check_ios_shared.sh --build`.
  `scripts/check_ios_shared.sh --needed` prints whether the diff from the local `origin/main` needs it (fetch first).
- One code base, two sets of pages: new code goes into the package if it can be pure logic, into a shared file if it needs the store or the system, and into a page only if it is layout.
  iPhone pages never read or write the store, iCloud or Photos, hold business rules, define colour values or show text the String Catalog lacks; when the shared layer lacks something, it is extended for both apps.
- **The iPhone only pushes (stages 1 and 2 of the iPhone plan).** Every zone it syncs must follow `PhoneWriteRule` through `PhoneSyncWriter`: it sends only its person's own words and choices, and deletes only what its person deleted by hand.
  It never works out what is shared and never reads a difference between its library and a zone as a deletion, so a record missing on the phone stays in the zone.
  The rest of the rule: "What the iPhone may write" in `docs/architecture.md`.
- iPhone code is clean from its first line: it never goes on `scripts/design_baseline.json`, and the iPhone's own components live in its `Design/` folder.
- **Both apps stay alike:** a PR that adds or changes something visible in one app says, in a line `Other-app: <what>` (or `另一端：…`) in its description or a commit message, what the other app does about it: the same change in this PR, a named later package, or why it belongs to one app only.
  `scripts/check_tour.py` only suggests the line until the thread that passes stage-1 acceptance turns it on (`ONE_RELEASE`).
- iPhone UI tests go in macos/Tests/MomentsPhoneUITests/, on `PhoneUITestCase` (an in-memory library in a synthetic state, `-MomentsPhoneScenario`, and a page link, `-MomentsPhoneOpen`); tour stops go in `<Page>TourUITests.swift` on `PhoneTourCase`, with a group number of its own.
  Keep each to a launch or two.

## Docs and design checks

What each check stops, and how its lists and exceptions work: "Repository checks" in `docs/architecture.md` and section 9 of `docs/design/ui.md`.

- Each message says what to change. Fix the document or the code; never loosen a check or widen its exceptions to get green.
- A change to code that a document describes changes that document too, and `docs/architecture.md` when it adds or removes a directory of Swift sources, a top-level folder or a `scripts/check_*` check, or moves a shared path.
- When a check truly does not apply, say so on a line of its own in the PR description or a commit message:

| Line | Says |
|---|---|
| `Docs-not-needed: <reason>` | the document that describes this code needs no change |
| `Tour-not-needed: <reason>` | a new surface needs no tour stop |
| `Mockups-not-affected: <reason>` | files a list covers changed, nothing approved did |
| `Approved-list-change: <link to the owner's answer>` | an approved row was dropped or rewritten |
| `Glossary-removed: <when the owner changed it>` | a term left the glossary in `docs/design/copy.md` |

- One line of code that needs an exception says why at its end or just above it: `// design-allow: <rule> <reason>`.
- `scripts/design_baseline.json` lists code older than a rule and only shrinks: `python3 scripts/check_design.py --update`.
- Write prose in this file and in `docs/` one sentence per line (a bullet's further sentences indented under it), because two edits to one long line always conflict.
- Finished or superseded plans, audits and acceptance records move to `docs/archive/`, with a first line saying they are history and not a reason to change code, and a row in `docs/archive/README.md`.
  Move, never delete, and never change the original text.

## Before marking a PR ready

```sh
swift test --package-path macos/MomentsCore   # if you have a Swift toolchain
python3 -m unittest discover -s tests
python3 scripts/check_privacy.py
python3 scripts/check_docs.py --base origin/main
python3 scripts/check_design.py --base origin/main
python3 scripts/check_tour.py --base origin/main
python3 scripts/check_mockups.py --base origin/main
python3 scripts/check_high_risk.py check --base origin/main
python3 scripts/cloudkit_schema.py --base origin/main
git diff --check
```

The Mac app builds with `xcodegen generate --spec macos/project.yml`, then `xcodebuild -project macos/Moments.xcodeproj -scheme Moments -destination 'platform=macOS' -derivedDataPath macos/.derivedData CODE_SIGNING_ALLOWED=NO build test`.

## Releases

- Tagging and publishing need the owner's explicit go-ahead for each step, and no handover item may be pending.
- **Before every release, `python3 scripts/preflight.py`** on the commit to release; it must pass.
- Every formal release is built, signed, notarized and published by GitHub Actions when a `v*` tag is pushed: one tag releases the Mac app and uploads the iPhone app to TestFlight.
  The tag must match the version of every target in `macos/project.yml`.
- `scripts/release_mac.sh` and `scripts/release_ios.sh` are local fallbacks.
  A DMG from `scripts/release_mac.sh` never goes on a GitHub Release: without `appcast.xml` every installed copy's update check breaks.
  For the same reason the secret `SPARKLE_ED_PRIVATE_KEY` must be set before any `v*` tag.
- Version: bug-fix releases bump the third number, features the second, a change in what the app fundamentally is the first.
- Release notes live in `docs/release-notes/<version>.md`, under the headings `## 中文` and `## English` exactly, Chinese first; the release stops when the file or a half is missing.
  Write for the app's two users in plain language, each item one or two sentences saying what it was like before and what it is like now.
  No implementation details; leave out problems introduced and fixed within the same cycle; merge pure UI polish into one line.
  State signing and notarization from the actual build, never copied from the previous release.
- "How CI and releases work" in `docs/architecture.md` has the steps, the secrets and what preflight checks.

## Working with the owner

- Reply in concise Chinese, lead with the outcome, and say what is done, in progress, and waiting on the owner. Keep long material in a file.
- Preserve originals and unrelated work; start file organization read-only.
- Release tags, publishing, and any external write need explicit owner approval.
