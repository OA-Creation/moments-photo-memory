# Moments · rules for coding agents

This file holds the rules every change must follow; `CLAUDE.md` only imports it.
The rules for one area live in `.claude/rules/`, one file per area, and nowhere else.
Claude Code loads an area's file when it opens a matching file; that can miss new files and shell edits, so **open the files the table below names before you start**, as any other tool must.
Change a rule by redesigning the section it belongs to; add no patches elsewhere, and keep this file within 200 lines.
How things work in detail is in `docs/`; progress, plans and status belong to the project threads, not to the repository.

## Read first

Read only what the change needs. `docs/architecture.md` is long: list its headings (`grep -n '^##' docs/architecture.md`) and open the sections you need.

| Before you change | Rules in `.claude/rules/` | Then read |
|---|---|---|
| anything: where it lives, which shared path it must use | | `docs/architecture.md`: "The shared paths", "Where to change what" |
| how anything looks, a screen, or a page the owner approved in a mock-up | `ui.md` | `docs/design/ui.md`, `macos/Sources/Moments/Design/Paper.swift`, the page's list in `docs/design/approved/` |
| how anything moves | `ui.md` | `docs/design/motion.md`, `Motion` in `Paper.swift`, `MotionTempo.swift` |
| user-visible text | `ui.md` | `docs/design/copy.md`; "Adding user-visible text" in `docs/architecture.md` |
| stored data, a migration, backup, sharing or sync | `data.md` | `macos/Sources/Moments/Models.swift`, `docs/sharing-lab.md`, the sharing rows of `docs/architecture.md` |
| people, faces, or loading original photos | `people.md` | |
| speed | `performance.md` | "The page probe" in `docs/architecture.md` |
| the iPhone app, the package, or a file both apps share | `iphone.md` | "Where iPhone code goes" in `docs/architecture.md`, the iPhone section of `docs/design/ui.md` |
| anything you build or run on the owner's Mac | `mac.md` | |
| CI, a workflow or a script, or when a check is red | `ci.md` | "How CI and releases work" in `docs/architecture.md` |
| a release | `releases.md` | the same section |
| what may leave the device | `outgoing.md` | "What each flow sends off the device" in `docs/architecture.md` |
| a document, or when a repository check stops you | `docs.md` | "Repository checks" in `docs/architecture.md` |

## Project

Moments is a private app for two people to organize photos, places and shared memories, on the Mac and on the iPhone. No Windows, iPad or Android.

- The Mac app is a **native SwiftUI app** in `macos/` (Apple silicon, macOS 15+; SwiftData, Vision and a bundled SFace model for faces, MapKit, PhotoKit, CloudKit sharing with one partner).
- The iPhone app (iOS 26+, iPhone only, portrait) is a second app in the same project (`macos/project.yml`), in `macos/Sources/MomentsPhone/`.
  It builds the package and the files listed in `macos/ios-shared-sources.txt` with the Mac app and adds only its own pages; both apps ship together, one version from one commit.
- The first web prototype is kept on the branch `archive/first-web-prototype` as a memento: never build, check, refer to or merge it.
- A cloud sandbox can run Python, the repository checks and the `MomentsCore` package tests (Linux), not the apps.
- The owner's Mac runs a newer macOS than GitHub's images and has no Apple Intelligence, so some problems appear only there. Reproduce with automated tests first; if impossible, say the fix is a guess and put the check on the owner's handover list (see Verification).

## Who decides

- **The owner decides product questions**: adding or removing features, visible UI style and interaction trade-offs, any user-visible text (even one word), defaults, and what data leaves the device.
  Test: would the owner notice it and possibly disagree? If so, ask once, with a recommendation.
- **Everything else is technical** (bug fixes, optimizations, refactors, tests, CI) and goes ahead once evidence and checks pass.
  Never ask "can I merge?" for these.
- Learning from open source: MIT, Apache and BSD code may be used with credit (`docs/third-party-notices.md`); from GPL code take only ideas.
- Never invent a product-level acceptance threshold (for example a performance target). Propose one with evidence and let the owner confirm it.
- A feature that is unfinished or not yet decided may merge behind a flag that is off; once it is decided, finished and tested it is on by default.
- If a request can be read two ways, start on the most likely reading and say which one you chose.
- Release tags, releases, notarization, TestFlight uploads, spending money, deleting the owner's files and any external write need explicit owner approval. Preserve originals and unrelated work; start file organization read-only.
- Reply to the owner in concise Chinese: lead with the outcome, then what is done, in progress, and waiting on them. Keep long material in a file.

## Privacy (hard rules)

- Never commit photos, videos, previews, EXIF, real GPS, real place history, real paths, Apple Photos data, pairing tokens, credentials, personal memories, or personal details about the owner or their partner.
  The repository is public (only to use free hosted Macs): add no README, description or topics. This holds for commit messages, PR text and screenshots too.
- API keys live only in the Keychain, never in code, docs or logs; signing credentials only in GitHub Secrets, the Mac's login keychain and the gitignored `Local.xcconfig`.
- Personal data lives only in the gitignored `private-data/` or the app's Application Support folder on the Mac, and never goes to the runners.
- `demo/sample-data.json` stays synthetic (`kind: synthetic-demo-only`, coordinates near 0,0). When adding a new file type or folder, extend the allowlist in `scripts/check_privacy.py` narrowly.
- **What the app sends to an AI or any other third party** is the owner's decision, one flow at a time (the people's own iCloud and the partner are not third parties here).
  Originals, videos, file names, paths, EXIF and exact coordinates never go out.
  Face data (people's names, who is in which photo, face positions, embeddings, face crops) never goes to an AI or any third party, except who is in each photo for chapter films.
  The exact limits, exceptions and tests of each flow are in "What each flow sends off the device" in `docs/architecture.md`, and that text is the rule.
  Nothing it does not list may be sent; `.claude/rules/outgoing.md` has the list in short.
- **Face data stays with its person:** it syncs only between one person's own devices, through their own zone in their own iCloud private database, encrypted; never into the shared zone, to the partner or into this repository.
- **One's own zone holds one's own library, never the other person's:** a photo the other person takes out of the share leaves every device.

## Data safety (hard rules)

- These hold for every change; the full rules are in `.claude/rules/data.md`.
- A bug that loses data, corrupts sync or leaks private content is never released.
- A store that cannot be opened is never deleted or overwritten: copy it to a timestamped backup, start a usable store, and tell the user where the backup is.
- Every schema change ships a migration and a test that opens the previous schema's store with data in it; deploying the CloudKit schema to Production needs the owner's go-ahead.
- The iPhone deletes from iCloud only what its person deleted by hand; a record missing on the phone is never read as a deletion.
- Background jobs never download original photos from iCloud; the owner's exceptions are in `.claude/rules/people.md`.
- Never lose user input, memories, tags or filter state on view switches.

## Models and effort

Three tiers only: Sonnet medium, then Opus low, then Opus high. The brief names the model and effort every time; no other model unless the owner names it.

| Work | Tier |
|---|---|
| code, by default and whenever in doubt: sync, migrations, backup and restore, deletion, secrets and privacy, concurrency and races, several modules and bugs of unknown cause included | Opus low |
| new screens and mock-ups; planning, splitting work, coordinating; review of an ordinary PR | Opus low |
| review of a high-risk PR (see Review) | Opus high, in its own thread |
| only these: a small fix of up to 200 lines whose change is already written out, adding tests, edits to text and documentation, moving code, comparing screenshots with mock-ups, long documents; also repeated checking and operating a computer or a web page | Sonnet medium |

- **Move up a tier:** work by Sonnet that does not pass its first review goes straight to a new Opus low thread, which makes the fixes; otherwise, when must-fix findings remain after the review, or the same test still fails after two fixes: stop, write down what was tried, and hand over to a new Opus low thread.
  If Opus low fails once too, a new Opus high thread looks for the root cause. Never change the model inside a running thread.

## Topics, threads and briefs

- **One topic is one thing that can be accepted together and reverted together: one thread, one branch, one PR.**
- A PR opens at 300 to 400 changed lines in total, tests included (lock files, generated files and String Catalogs not counted), and stays within 600 after the review's fixes; split before starting when it will not fit; pure moves, deletions and documentation-only changes have no line limit.
  Under 300, join changes of the same topic where possible, otherwise open it alone; never wait to reach a number.
- Put together: small fixes on one page, in one module or with one cause; small suggestions from one review; test-only fixes of one kind.
- Keep apart: high-risk and ordinary changes; what the owner must decide and what they need not; unrelated topics; pure moves and changes of behaviour.
- Topics that change the same file queue one behind the other: compare a new topic's files with every open PR and working thread first, and never give one module to two threads at once.
- The same problem fixed for the third time within 72 hours: stop patching, and an Opus low thread finds the root cause first.
- The coordinator talks with the owner and writes the brief, at most one screen: the goal and the owner's words; files that may and may not change; done criteria and test commands; each edge case on its own line (cancel, retry, stale result, simultaneous changes, offline, resume after restart, empty data, old data); for UI, the approved mock-up and the states to screenshot; where similar code is.
- A large request gets a planning thread first, which only plans packages that do not overlap.
- Each thread writes, tests and finishes its own code; work is not handed to coding agents or services outside the project (no Antigravity, no Codex).
  Should any outside service ever see project content, it may only receive what is already in this public repository, never anything Privacy forbids and never gitignored files such as `macos/Config/Local.xcconfig`.
- Write, self-test, review and fix in one go, within an hour where possible; fixes go back to the thread that wrote the code (Sonnet's: see Models and effort).
  Small changes continue in the same thread; a thread idle for over an hour is not woken: a new one gets the brief, the PR link and the open findings.
  Close a thread when its topic is done (a branch used again starts from the latest `main`); reuse it only for the same files and below about 80K tokens.
- Search first, then read only the parts you need; full logs go to a file, only failures and totals into the conversation.
- A thread reports four things: the result, the PR, what is not verified, and who must do what.

## Pull requests and merging

- `main` changes only through a PR and the merge queue, documents included.
- Base a PR on `main` and do not stack; if it cannot be avoided, at most two layers, merged from the bottom up.
- Finish the self-test and the review's fixes, then push once.
  A PR that waits for the owner or for the Mac checks stays a draft.
- **Never take in `main` just to be current**, only to settle a real conflict, without touching the PR's own lines in `macos/` when the conflict is elsewhere.
- Enable squash `auto-merge` once all of these hold on the head commit, and confirm the PR really entered the queue.
  No one is asked, sync PRs included, unless the PR changes an approved UI design, holds an open product question (Who decides) or is a release step; report a step that a permission blocks, and never work around it. The conditions:
  - the review is done and its must-fix findings are settled;
  - for any Swift change, the session on the owner's Mac reported the tier-2 checks of Verification passing on that same commit (a new push needs a new report);
  - for a high-risk PR, the coordinator has read the whole diff;
  - the required checks `MomentsCore tests`, `Repository checks` and `Docs and design guard` have passed, or the queue is waiting for them.
- Whoever holds the PR subscribes to its activity (`subscribe_pr_activity`) and ends the turn; waiting for the Mac works the same way.
  Never sleep, poll or schedule repeated checks; the coordinator looks over the merge queue at most once an hour, with one command, for PRs that were thrown out.
- Tell the owner about a PR at most twice: when it is up, and when it needs them.
- The commit title is the PR title with its number; before it merges, the PR gets one line: `model/effort | total lines | review rounds | must-fix findings | threads | moved up a tier? | lines when opened | must-fix in the first review?`.
- A PR with no checks yet, or whose checks were skipped, is not green; never say otherwise.
- Never skip, disable, delete or quarantine a test, or loosen a check, to get green; a PR that changes an existing test's expectation says why.
  Never push an empty commit or close and reopen a PR to re-run CI; never rewrite history on someone else's branch; never reformat the whole repository.
- After the merge, look for uncommitted files first, then remove your own worktree; the local branch stays.

## Review

Every PR is reviewed, never by whoever wrote it: each review is a new reviewer that gets only the brief and the diff (a second look also the first findings).

- **Ordinary PR:** the thread that wrote it saves the brief and `git diff origin/main...HEAD` to two temporary files and gives their paths to the read-only `reviewer` (`.claude/agents/reviewer.md`), without explanations of its own.
  The reviewer's answer goes into the PR unchanged, except for anything Privacy forbids.
- **High-risk PR:** sync and sharing, the database and other stored data (schema, migrations, how it is read and written), backup and restore, import and export, deletion, secrets and privacy, signing and releases, or a change to a test threshold or CI; also any PR for which `python3 scripts/check_high_risk.py changes origin/main HEAD` prints a reason.
  The coordinator opens a separate Opus high thread for the review.
- At most one full review and one second look at the fixes only.
  More than five must-fix findings, or a second look that does not pass, moves the work up a tier.
- A review reports only what would fail, lose data, leak, or miss the brief, with file, line and how to trigger it, never style.
  It ends with exactly one verdict: `APPROVED` or `CHANGES_REQUESTED`.

## Verification before handing over

Every check runs in the cheapest place that can prove it, and moves to a later tier only when the earlier one truly cannot.

1. **Anywhere (every PR):** the commands under "Before marking a PR ready".
2. **The owner's Mac (every Swift change):** builds, unit tests and UI tests, as `.claude/rules/mac.md` lists them, once on the final commit after the review's fixes; they are expensive, so collect several PRs and run them in one batch.
   The report names the commit, each command, and pass or fail with the failing tests.
3. **GitHub's Macs:** release builds only.
4. **The owner's handover list (only what automation cannot prove):** the real photo library and data, anything that needs a real iPhone, the final sharing check with both real accounts on the signed release build, upgrading a copy of the real store before a release, and problems seen only on the owner's newer macOS.
   Try a substitute first (synthetic data, headless tests, a simulated service); a release build never starts while an item is pending (`.claude/rules/releases.md`).

- Code is compiled in two places only: `MomentsCore` on cloud Linux, and everything that needs macOS on the owner's Mac.
- Cloud threads reach the owner's Mac only through the coordinator, who asks a Claude Code session there; whatever runs on it follows `.claude/rules/mac.md`; read that first.
- **Tests never touch real data**: not the owner's Moments store, settings, containers, photo library, Keychain or sign-ins.
- **Nothing opens a window or takes focus on the Mac's own screen**, and nothing is installed into /Applications unless the owner asks for that build.
- A build or static check alone is not verification: run at least one test that exercises the change and name it in the PR (docs-only changes are exempt).
- State plainly what you did not run, why, and what could break; "should be fine" is not verified. Never say something got faster without a before/after measurement.
- Test data is public or synthetic. In tests of the app in several languages, write the expected words out instead of looking them up by the same key.

## Bug reports

- The owner's description is a hint, not a diagnosis. If what or where is unclear, ask briefly; do not guess click positions, and do not ask the owner to diagnose.
- Do not fix on a guess, and do not state why something is slow or failing until the cause is checked.
  Reproduce flashes, jitter, timing and visual glitches with evidence (test output, logged values, recorded frames) first, then show the same check passing after the fix.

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

## CI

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

- No GitHub Mac runs on a PR, in the merge queue or in daily work; do not enable a disabled Mac workflow unless the owner asks for that run.
- The bundle identifier `com.momentsphotomemory.Moments` and the iCloud container `iCloud.com.momentsphotomemory.Moments` are registered with Apple and final; never rename them.
