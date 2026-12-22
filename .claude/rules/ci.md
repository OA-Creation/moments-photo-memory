---
paths:
  - ".github/**"
  - "scripts/**"
  - "tests/**"
  - "macos/project.yml"
---

# CI, scripts and workflows

The table of workflows is in `AGENTS.md` (CI).
A change to a workflow, or to a check that a merge waits for, is a high-risk change (`AGENTS.md`, Review).

- No GitHub Mac runs on a PR or in the merge queue; they build `v*` releases, and nothing in daily work.
  Do not enable a disabled Mac workflow or start one by hand unless the owner asks for that run.
- Logic that needs no AppKit, SwiftUI, SwiftData, CoreGraphics or ImageIO belongs in the `MomentsCore` package with its tests there, so Linux checks it for both apps.
  Guard any Apple-only API in the package with `#if canImport(...)`.
- When a Mac workflow starts depending on a file outside `macos/`, add it to that workflow's list in `.github/ci-paths/` in the same change; the high-risk check reads these lists.
- Pin every outside action to a commit, give a workflow only the permissions it needs, cache what CI repeats, and never cache signing or release outputs.

## When a check is red

- First see whether `main` is red too; if so, fix `main` in its own small PR.
  Otherwise read the log, fix and push until green.
  A run cancelled because a newer one replaced it is not a failure.
  A job that died before any test ran (checkout, install, runner loss) may be re-run once; a second failure is real.
