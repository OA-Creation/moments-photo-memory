---
paths:
  - "docs/release-notes/**"
  - ".github/workflows/release-*.yml"
  - "scripts/{release_mac.sh,release_ios.sh,preflight.py,sparkle_appcast.py,asc_testflight.mjs}"
  - "macos/project.yml"
  - "macos/Config/**"
---

# Releases

- Tagging, publishing, notarizing and uploading to TestFlight need the owner's explicit go-ahead for each step, and no handover item may be pending.
- **Before every release, `python3 scripts/preflight.py`** on the commit to release; it must pass.
- Every formal release is built, signed, notarized and published by GitHub Actions when a `v*` tag is pushed: one tag releases the Mac app and uploads the iPhone app to TestFlight.
  The tag must match the version of every target in `macos/project.yml`.
- `scripts/release_mac.sh` and `scripts/release_ios.sh` are local fallbacks.
  A DMG from `scripts/release_mac.sh` never goes on a GitHub Release: without `appcast.xml` every installed copy's update check breaks.
  For the same reason the secret `SPARKLE_ED_PRIVATE_KEY` must be set before any `v*` tag.
- A release is called plain "Moments"; `scripts/build_name.py check-release` stops every release path when the test name ("测试版") is anywhere in the app.
- Version: bug-fix releases bump the third number, features the second, a change in what the app fundamentally is the first.
- Release notes live in `docs/release-notes/<version>.md`, under the headings `## 中文`, `## English` and `## Deutsch` exactly, in that order; the release stops when the file or a language is missing.
  Write for the app's two users in plain language, each item one or two sentences saying what it was like before and what it is like now.
  No implementation details; leave out problems introduced and fixed within the same cycle; merge pure UI polish into one line.
  State signing and notarization from the actual build, never copied from the previous release.
- Each release keeps its debug symbols (dSYM) as the artifacts `Moments-<version>-<build>-symbols-<attempt>` and `MomentsPhone-<version>-<build>-symbols-<attempt>` of its two runs; without them its crash reports show addresses only.
  GitHub deletes them after about 90 days, so whoever does the release copies both, from the attempt whose build was published, to a folder that lasts, outside the repository, right after it.
- "How CI and releases work" in `docs/architecture.md` has the steps, the secrets and what preflight checks.

## The handover list

What goes on it: `AGENTS.md`, Verification.

- It goes to the owner through the coordinator in batches: once five items are waiting, or before a release build.
  **A release build never starts while any handover item is pending.**
  Each entry says what tiers 1 to 3 already verified, with a link; the check itself, written so the owner can mark it pass or fail; and where any file it needs is.
