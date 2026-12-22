---
paths:
  - "macos/Sources/Moments/**/*.swift"
  - "macos/Sources/MomentsPhone/**/*.swift"
  - "macos/Sources/MomentsWidgets/**/*.swift"
  - "macos/Sources/MomentsShareExtension/**/*.swift"
  - "macos/Sources/Moments/Resources/*.xcstrings"
  - "macos/Tests/MomentsUITests/**"
  - "macos/Tests/MomentsPhoneUITests/**"
  - "docs/design/**"
---

# UI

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
  - done: the look changed as approved. Screenshots are sampled as under Comparing screens with the mock-up;
  - untouched, with the reason: the PR leaves that look alone. Any visible change, however small, is not untouched, and neither is a state that merely could not be screenshotted;
  - changed or not done, with the reason: goes to the owner on a decision card first, and the PR merges only after their answer is linked in the table.

  A design the owner has seen merges once green without asking again only when every row is done or untouched.
  Dropping or rewriting an approved row also needs the owner's answer.
- Respect reduced motion. Never lose user input, memories, tags or filter state on view switches.
- A new page, sheet, alert, confirmation, popover, menu or empty state gets a stop in the release tour: `macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift` (open it, `shot` it with its Chinese name, close it), or that page's tour file in macos/Tests/MomentsPhoneUITests/.
- **Both apps stay alike:** a PR that adds or changes something visible in one app says, in a line `Other-app: <what>` (or `另一端：…`) in its description or a commit message, what the other app does about it: the same change in this PR, a named later package, or why it belongs to one app only.
  `scripts/check_tour.py` only suggests the line until the thread that passes stage-1 acceptance turns it on (`ONE_RELEASE`).
- When fixing a UI bug, check every screen the change touches; when the same kind of bug shows up a second time, fix the shared mechanism and sweep all screens.

## Comparing screens with the mock-up

1. After the self-test and before the review, take real screenshots at a fixed window size, with fixed synthetic data, language and appearance.
   A session on the owner's Mac takes them in the simulator or the virtual machine, in one batch, never of the Mac's own screen; how they get a link is in `docs/design/approved/README.md`.
   Pick the 2 or 3 most changed screens, one phone and one desktop each.
2. Give `ui-check` (`.claude/agents/ui-check.md`) one screenshot and one approved mock-up at a time.
3. Fix what differs, take the screenshots once more, check once more, then hand the diff to the reviewer.
   The mock-up, the real screenshot and the table of differences go into the PR.
4. A still picture proves nothing about animation, gestures, scrolling or focus: use a run of frames, a UI test or a real device.
