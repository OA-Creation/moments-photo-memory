---
paths:
  - "macos/Sources/Moments/{PageProbe,PageProbeSync,ScrollProbe,ResizeProbe,FlashProbe,StressLibrary,MainThreadSampler,MainThreadTurns}.swift"
  - "macos/Sources/Moments/{Library,Import}/**"
  - "macos/MomentsCore/**/Scheduling/**"
  - "scripts/page_probe_*.py"
  - "scripts/run_page_probe_local.sh"
---

# Performance work

- Evidence first: measure each phase before choosing fixes; suspects are directions, not conclusions.
- The page probe measures synthetic libraries of 5,000, 20,000 and 50,000 items ("The page probe" in `docs/architecture.md` says what).
  It runs on the owner's Mac at night, in the virtual machine.
- Each performance fix carries a focused test, and fixes the shared mechanism when the same slowness appears on several pages.
  It merges once its unit tests and core UI tests pass; speed is measured in batches: after every 3 to 5 merged performance PRs, one before/after probe run on `main`.
  Only when the batch is slower are its PRs measured one by one.
  A high-risk change (for example opening a copy of the real store) is measured on its own before merging.
- Design and test for a first import of 20,000 to 50,000 photos, not only a few thousand.
