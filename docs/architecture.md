# Architecture map

Where everything in this repository lives, which shared paths every change
goes through, and which file to open for a given kind of change, so that
nobody has to read the whole repository first. Rules live in `AGENTS.md`;
this file only says where things are. `scripts/check_docs.py` keeps it
true: every path named here must exist, and the directory tables below must
list exactly the directories that hold Swift sources.

## The parts

| Part | Where | Builds and tests on |
|---|---|---|
| Logic with no UI or Apple frameworks: trip finding, places, people maths, sync rules, search, layouts, motion tempos | `macos/MomentsCore` (Swift package) | Linux in every PR (`linux.yml`), and the Mac |
| The Mac app: SwiftUI screens, the SwiftData store, Vision, MapKit, PhotoKit, CloudKit | `macos/Sources/Moments` | the Mac only (`macos.yml`, `ui-tests.yml`) |
| The iPhone app's own screens | `macos/Sources/MomentsPhone`, its unit tests in `macos/Tests/MomentsPhoneTests` | the Mac, on an iPhone simulator (`ios.yml`) |
| The iPhone Share Extension | `macos/Sources/MomentsShareExtension` (embedded into `MomentsPhone`; stages 1–9 images into the shared App Group inbox for `ShareExtensionInbox`) | the Mac, on an iPhone simulator (`ios.yml`) |
| App files the iPhone app shares with the Mac app | listed in `macos/ios-shared-sources.txt`; `scripts/ios_shared_sources.py` writes them into `macos/MomentsPhone-shared.yml` for the project | built into both apps (`macos.yml`, `ios.yml`); `ios.yml`'s Debug and Release builds catch a Mac-only API in them |
| Unit tests of the package | `macos/MomentsCore/Tests/MomentsCoreTests`, one folder per package folder | Linux and the Mac |
| Unit tests of the app | `macos/Tests/MomentsTests`, mostly in a folder named after the app folder they test | the Mac |
| UI tests | `macos/Tests/MomentsUITests`; the tests a PR runs are listed in `scripts/ui_core_tests.txt` | the Mac |
| Repository checks and tools | `scripts/`, their tests in `tests/` | Linux |
| The app's sample data (synthetic, bundled into the app) | `demo/sample-data.json` | `scripts/check_privacy.py` keeps it synthetic |

New logic that needs none of AppKit, SwiftUI, SwiftData, CoreGraphics or
ImageIO goes into `macos/MomentsCore`, so Linux checks it in minutes.

## The shared paths

Each of these is the one way the app does something. Use it instead of
writing a second one; when it cannot do what you need, extend it.
`scripts/check_design.py` stops new code that goes around saving, logging,
image decoding, the photo lists (an `@Query` of every photo or face), the
Paper design layer, motion, and the boundary of `MomentsCore`.

| What | The one way | Where |
|---|---|---|
| Stored data | SwiftData models of the current schema version, with every older version kept and a migration stage for each step | `macos/Sources/Moments/Models.swift` (`SchemaV1` … `SchemaV14`, `MomentsMigrationPlan`), frozen older shapes in `SchemaV7Frozen.swift`, `SchemaV10Frozen.swift` and `SchemaV11Frozen.swift` |
| Saving | `context.saveOrReport()`: a failed save is logged and shown, never dropped | `macos/Sources/Moments/Diagnostics/SaveProblems.swift` |
| Logging | `MomentsLog`, the app's one logger | `macos/Sources/Moments/Diagnostics/MomentsLog.swift` |
| Asking a cloud AI model (organizing a memory, judging a chapter, testing the connection, choosing a chapter's cover) | one request and answer reader for every service, and one reading of its failures by what the person has to do (`AIService`, `AIFailure`); every request through the app's one throttle for its service (`AIThrottle.shared`: background work waits in line, a person's request never does), and many questions through `AIBatch`; the words for each failure in the app | `macos/MomentsCore/Sources/MomentsCore/AI/`, `macos/Sources/Moments/Notes/NoteOrganizers.swift`, `AIFailureWords.swift` |
| The library's photos, faces and places for every page | `LibraryStore`: fetched once for all pages, then patched from each save | `macos/Sources/Moments/Library/LibraryStore.swift` |
| Reading photos to build a page off the main thread | the photo replica's records and snapshots; pages only read it, and a missing field is added there | `macos/Sources/Moments/Library/PhotoReplica.swift`, `ReplicaRecords.swift`, `ReplicaSnapshotFile.swift` |
| Background work on the main thread | ask the shared turn budget before each unit of work | `macos/Sources/Moments/MainThreadTurns.swift`, `macos/MomentsCore/Sources/MomentsCore/Scheduling/` |
| Vision requests (chapter scenes, cover looks, stacks, screen images) | on `VisionLane`, two at a time on threads of its own, the task waiting through a continuation: a request run on a task's own thread holds it while Vision works, and once every task thread waited that way nothing in the app went on (12-07); the face scan still runs on its own actor and moves to the lane in its next change | `macos/MomentsCore/Sources/MomentsCore/Scheduling/VisionLane.swift` |
| Background scans of photos (faces, stacks, screen images) | an error from Vision or the face model is not a result: the photo is tried again, up to three tries, and only its last try is recorded as read | `ScanRetry` in `macos/MomentsCore/Sources/MomentsCore/Scheduling/ScanRetry.swift` |
| Images | decoded off the main thread; thumbnails from the cache; loads from Apple Photos through one source | `macos/Sources/Moments/Library/ImageDecoding.swift`, `ThumbnailCache.swift`, `macos/Sources/Moments/Import/Photos/PhotoKitAssetSource.swift` |
| Deleting photos | every way of deleting goes through one place, into Recently Deleted | `macos/Sources/Moments/Library/DeletionViews.swift`, `RecentlyDeleted.swift` |
| Hand corrections | one undoable correction each | `macos/Sources/Moments/Corrections/CorrectionUndo.swift` |
| Trip and chapter edits | on a context of their own, off the main thread | `macos/Sources/Moments/Timeline/TripEditWorker.swift`, `TripEdits.swift` |
| Pages and navigation | the sidebar's destinations and the back button's stops | `macos/Sources/Moments/SelectionModel.swift`, the window in `macos/Sources/Moments/Views.swift` |
| Look: colours, type, corners, spacing, fields, cards, sheets, banners, empty states, status lines, waiting, confirmations | the Paper design layer | `macos/Sources/Moments/Design/Paper.swift`; the spec in `docs/design/ui.md` |
| Motion | the eight tempos, shared with the iPhone app, through `Motion`; the rules in `docs/design/motion.md` | `macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift`, `Motion` in `Paper.swift` |
| User-visible text | String Catalogs with English, German and Chinese (existing keys stay in `Localizable.xcstrings`; new keys go into per-feature catalogs `MainWindow.xcstrings`, `Recent.xcstrings`, `Review.xcstrings`, `Settings.xcstrings`, `Translation.xcstrings`, `Voice.xcstrings`); add with `scripts/add_translations.py --table <Name>`; names, glossary and punctuation in the copy guide | `macos/Sources/Moments/Resources/Localizable.xcstrings`, `macos/Sources/Moments/Design/L10nTable.swift`, `scripts/add_translations.py`, `docs/design/copy.md` |
| Comparing dates | `<` only, or `isOnOrAfter` / `isOnOrBefore` | `macos/Sources/Moments/Design/DateOrder.swift`, checked by `scripts/check_date_operators.sh` |
| A chapter's days, photo and video counts, and how a run of days is written | `ChapterDays` (calendar days from the first photo day to the last, widened by dates set by hand), `MediaCounts` and `ChapterSummary` (photos and videos apart), `ChapterDateRange` (one wording on every page); the app turns them into words with `TripText` | `macos/MomentsCore/Sources/MomentsCore/Chapters/ChapterSummary.swift`, `TripText` in `macos/Sources/Moments/Timeline/TripsScreen.swift` |
| Sharing with the partner | sync rules and the record schema in the package; CloudKit and SwiftData in the app; the CloudKit schema generated from the package, beside what Production holds | `macos/MomentsCore/Sources/MomentsCore/Sync/`, `macos/Sources/Moments/Sharing/`, `macos/Config/CloudKitSchema.ckdb` from `scripts/cloudkit_schema.py`, `macos/Config/CloudKitSchema.deployed.ckdb` |
| Old and new app versions in one zone | the sync format, the zone's device list and when a device writes a newer format or stops | `macos/MomentsCore/Sources/MomentsCore/Sync/SyncFormat.swift`, `SyncDeviceRegistry.swift` |
| What the iPhone may send to iCloud | one rule for the app and its tests: only its person's own words and choices, deletions only of what they deleted by hand, never a clean-up from what is missing on the phone | `macos/MomentsCore/Sources/MomentsCore/Sync/PhoneWriteRule.swift` |
| App identity and signing | fixed identifiers; formal Mac releases packaged as Developer ID-signed, notarized and stapled `Moments_macOS_arm64_<version>.dmg` + `.dmg.sha256` + Sparkle `appcast.xml` (`scripts/sparkle_appcast.py`; the Mac app's built-in updates in `macos/Sources/Moments/Settings/AppUpdates.swift` read it) in GitHub Actions on `v*` tag push or manual `workflow_dispatch` `release_tag` (`scripts/release_mac.sh` kept for local fallback), and iPhone manual runs unsigned by default, with Apple Distribution signing from a saved certificate and three profiles for verification or TestFlight, and ASC credentials only for upload and internal assignment (`release-ios-testflight.yml`, `scripts/asc_testflight.mjs`; `scripts/release_ios.sh` kept for local fallback) | `macos/Config/`, `scripts/release_mac.sh`, `scripts/sparkle_appcast.py`, `scripts/release_ios.sh`, `scripts/asc_testflight.mjs` |

## Where iPhone code goes

The iPhone app is a second app in the same project (`macos/project.yml`), not
a second copy of the Mac app. Everything below the pages is the same files,
so a rule changed once changes on both. Three layers, one rule for where new
code goes:

| Layer | What | Where | Checked by |
|---|---|---|---|
| Package | pure logic with no Apple UI framework: chapters, places, people maths, sync rules, search, what each page shows when it can be worked out without the store, motion tempos | `macos/MomentsCore` | Linux on every PR, and the Mac |
| Shared | code that needs the store, iCloud, Photos or Vision but is not a page: the data model, sync, import, memories and AI, `LibraryStore`, the photo replica, `TimelineDocument`, the design values in `Paper.swift` | the files of `macos/Sources/Moments` listed in `macos/ios-shared-sources.txt` (the one list both apps build from) | the Mac build and the iPhone build |
| Pages | layout and gestures only | Mac: the rest of `macos/Sources/Moments`; iPhone: `macos/Sources/MomentsPhone/`, one folder per page | each app's UI tests and release tour |

- Can it be pure logic? Into the package. Does it touch the store or the system? Into the shared layer (list the file). Is it only layout? A page.
- An iPhone page reads what it shows from the shared layer and never opens the store, iCloud or Photos itself; when the shared layer lacks something, extend it, so the Mac gets it too.
  Wiring the data and sync in lives in the iPhone app's App folder (and its Debug folder for the debug-only self-check page).
  `scripts/check_design.py` stops a page that imports SwiftData, CloudKit or Photos, or uses a model context, `@Query`, a fetch descriptor or a CloudKit or Photos object (`phone-data`), and shown text the String Catalog does not have (`phone-copy`), besides every look rule that holds for the Mac.
- Colours are defined only in `Paper.swift`, as light and dark pairs; the iPhone's shared components (glass controls, tab bar, bottom panels) live in the iPhone app's Design folder, and changing them updates the iPhone section of `docs/design/ui.md`.
- Strings: shared catalogs for both apps under `macos/Sources/Moments/Resources/`; reuse existing entries in `Localizable.xcstrings` where the words fit, and put new keys into their feature catalog (`MainWindow.xcstrings`, `Recent.xcstrings`, `Review.xcstrings`, `Settings.xcstrings`, `Translation.xcstrings`, `Voice.xcstrings`) with `table:` / `tableName:`.
- Each iPhone page has its own folder, its own tests and its own release-tour file (in macos/Tests/MomentsPhoneUITests/, with `Tour` in the name; `scripts/check_tour.py`), and its approved list `docs/design/approved/iphone-<page>.md`.
  A page thread changes only those; the App and Design folders, the shared layer and the package's sync folder have owner threads (`AGENTS.md`, Threads and work split).

(Paths without backticks above are folders that are not built yet; the thread that creates one puts its backticks back so `scripts/check_docs.py` checks it.)

### How a page gets its data

- At launch `PhoneSession` (`macos/Sources/MomentsPhone/App/PhoneSession.swift`) opens one set for every page, wired as on the Mac: the store (`MomentsPersistence`), the decisions kept in it, the memory service (`PhotoNoteService`), `LibraryStore` with its photo replica, sharing with its sync, the chapters built from the replica, and the shared thumbnail cache (`ThumbnailCache`).
- A page reads products and actions from the environment, never the store: `ChapterShelf` (`macos/Sources/Moments/Timeline/ChapterShelf.swift`, shared) for the chapters, their cards and their photos, `PhoneStatus` for how iCloud stands, `PhoneThumbnails` (`macos/Sources/MomentsPhone/App/PhoneThumbnails.swift`) for photo thumbnails by ID (`ThumbnailImage`), `PhoneActions` (`macos/Sources/MomentsPhone/App/PhoneActions.swift`) for writing memories (with debounced drafts, leave-without-loss and finishing through `PhotoNoteService`), comments and favorites, and `PhoneRouter` for where to go.
  What status and links mean is worked out in the package (`macos/MomentsCore/Sources/MomentsCore/Pages`): `PhoneStatusRule` reads `SyncStatusFacts` into the first screen, the Chapters page's state and the notices; `PageLink` reads a notification or a launch argument into a page to open; `LibraryOwnership` decides whose library is on the phone.
  In stage 1, writes through `PhoneActions` stay local in SwiftData (working offline too) and are not sent to iCloud until `PhoneSyncWriter` is wired in S3 part 2.
- The Chapters page is the example: `macos/Sources/MomentsPhone/Chapters/ChaptersPage.swift` lays out the shelf's cards and holds no store code.
  A new page follows it, and when the products lack something, the shared layer grows for both apps.
- Every page is pushed from the root (`PhoneRoute`), so a tapped notification about a memory opens its photo inside its chapter (`PhoneNotifications.swift`); a link the chapters do not hold yet waits for their next build.
- The photo replica is on by default on both the Mac (Debug and Release) and the iPhone; the iPhone app also registers its setting (`PhotoReplica.defaultsKey`) as on at launch.
- The session opens as the launch begins (`PhoneAppDelegate`), not when the first page appears, so a launch the system makes in the background for iCloud's push or a booked refresh (`PhoneBackground`) has its sync engine; the launch asks the system for time until one sync pass is in, and a refresh waits for one pass too, both within the time the system allows and stopping when it is up. A refresh also reads the zone directly, as Sync now does, because the engine's own fetch asks the server nothing when no push came. A launch that could not open in the background opens again when the app comes to the front, and coming to the front reads the zone, as on the Mac. What the other person wrote is notified by the shared `PartnerNotifier`; the system's question about notifications comes only once the first shared chapter is on show (`PhoneStatusRule.asksForNotifications`), never at first launch, and never in a demo state.
- The library lives in the app's own folder and stays out of the phone's backups, since iCloud can always fill it again.
  It is marked with the iCloud account it belongs to (a hash of the account, never a name).
  When iCloud says another account is signed in, the library is moved aside before it opens, never deleted, into a timestamped folder under Backups beside it, together with what belongs to it (its sync state, the shared photos' previews, the replica's snapshot), and a new library starts; a damaged store that `openWithRecovery` moves aside takes the same along, so the new one fetches everything again.
  A library is never moved aside on a guess: without an answer it opens as it is (the first screen waits longer when the last account seen is not the library's).
  Sharing connects only once iCloud confirms that the library is the signed-in account's: if iCloud answers late and names another account, the library shows without syncing until a launch that hears the answer in time moves it aside, and signed out, the welcome shows until someone signs in (asked again when the account changes, the network returns or the app comes back to the front).
- Debug builds start in a synthetic state with `-MomentsPhoneScenario <name>` (`DemoScenario`: empty, threeChapters, signedOut, notShared, joining, offline, syncing, updateNeeded; `-MomentsUITesting` alone means threeChapters).
  The library is in memory, seeded from `demo/sample-data.json` by `macos/Sources/Moments/DemoChapters.swift` with pictures drawn at run time, and never reaches iCloud or the phone's own library.
  `-MomentsPhoneOpen <kind>/<id>` (chapter, photo or memory) opens a page the way a notification tap would.

## Where to change what

| To change | Open |
|---|---|
| A colour, type or corner tier, field, card, sheet shell, banner, empty state or confirmation | `macos/Sources/Moments/Design/Paper.swift`, then `docs/design/ui.md` (a new look goes to the owner first) |
| How long or how springy something moves | `macos/MomentsCore/Sources/MomentsCore/Design/MotionTempo.swift` and the tables in `docs/design/motion.md` |
| A page in the sidebar | `macos/Sources/Moments/SelectionModel.swift` and `macos/Sources/Moments/Views.swift` |
| The Library page, its grid, filters or search | `macos/Sources/Moments/Library/` (`LibraryView.swift`, `LibraryFilterBar.swift`, `LibrarySearchIndex.swift`) |
| The large photo viewer and its info column | `macos/Sources/Moments/Library/PhotoViewer.swift`, `PhotoInfoPanel.swift`, `ViewerFlight.swift` |
| The Chapters page | `macos/Sources/Moments/Timeline/TripsScreen.swift` and the views beside it |
| How trips are found | `macos/MomentsCore/Sources/MomentsCore/Places/TripSegmenter.swift` |
| What kind of chapter a trip is | `macos/MomentsCore/Sources/MomentsCore/Chapters/` and `macos/Sources/Moments/Timeline/ChapterJudging.swift` |
| The map | `macos/Sources/Moments/Map/`, with the camera maths in `macos/MomentsCore/Sources/MomentsCore/Places/` |
| People and faces | `macos/Sources/Moments/People/`, with the grouping maths in `macos/MomentsCore/Sources/MomentsCore/People/` |
| The memory under a photo, and AI organizing | `macos/Sources/Moments/Notes/` |
| What an AI service's error means, or what the person is told about it | `macos/MomentsCore/Sources/MomentsCore/AI/AIFailure.swift`, then the words in `macos/Sources/Moments/Notes/AIFailureWords.swift` |
| Importing | `macos/Sources/Moments/Import/` (folders) and `macos/Sources/Moments/Import/Photos/` (Apple Photos) |
| Settings | `macos/Sources/Moments/Settings/SettingsView.swift` (one page) and the section's own file |
| The Mac app's built-in updates (Sparkle 2; the iPhone app has none) | `macos/Sources/Moments/Settings/AppUpdates.swift`, the `SU` keys in `macos/Config/Moments-Info.plist`, the Sparkle package in `macos/project.yml`, and the appcast step of `.github/workflows/release-mac.yml` (`scripts/sparkle_appcast.py`) |
| A stored field | `macos/Sources/Moments/Models.swift`: a new schema version, a migration stage and a test that opens the previous version's store (see Data compatibility in `AGENTS.md`) |
| A field that is shared with the partner | `macos/MomentsCore/Sources/MomentsCore/Sync/SyncSchema.swift`, then regenerate `macos/Config/CloudKitSchema.ckdb` (deployed to Production with the owner's go-ahead before a build that writes it ships) |
| What a synced field means, or who may write it | raise the sync format in `macos/MomentsCore/Sources/MomentsCore/Sync/SyncFormat.swift` (see Data compatibility in `AGENTS.md`) |
| What goes into each person's own zone, and which spaces a record type may reach | `macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneScope.swift` |
| A new file that keeps people's data (a store, a file beside it, a backup) | the file itself: a line `// high-risk: <what it keeps>`, so the PRs that change it run the whole UI suite (`scripts/check_high_risk.py`) |
| A user-visible string | the view, then `scripts/add_translations.py` for German and Chinese; the words to use in `docs/design/copy.md` |
| A file the iPhone app will share | `macos/ios-shared-sources.txt` |
| A UI test that every PR runs | `scripts/ui_core_tests.txt` |
| What the owner approved in a mock-up, row by row | `docs/design/approved/` (one list per mock-up; how in its `README.md`) |
| A stop in the release tour (a new page, sheet, menu or empty state) | Mac: `macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift`; iPhone: the page's `<Page>TourUITests.swift` in macos/Tests/MomentsPhoneUITests/ (on `PhoneTourCase`); `scripts/preflight.py` runs both before a release and `scripts/contact_sheet.py` lays out their overviews |
| A CI job | `.github/workflows/`, and the CI table in `AGENTS.md` |
| Bilingual release notes for a version | `docs/release-notes/<version>.md` (read automatically by `.github/workflows/release-mac.yml`, e.g. `docs/release-notes/0.11.0.md`) |
| A page probe phase or measurement | `macos/Sources/Moments/PageProbe.swift`, `scripts/page_probe_summary.py` |

## Repository checks

Every `scripts/check_*` check, what it stops and where it runs. A new check
gets a row here (checked).

<!-- checks: scripts/check_* -->
| Check | Stops | Runs in |
|---|---|---|
| `scripts/check_docs.py` | a current document naming a path, file or test that is gone (iPhone test targets included); a CI table, a table here, a motion table in `docs/design/motion.md` or a table in `docs/design/ui.md` that no longer matches the code; code a document describes changing without that document | `guard.yml`, every PR and `main` |
| `scripts/check_design.py` | new hard-coded colours, font sizes and animations; text styles, corners and spacing off the tiers in `docs/design/ui.md`, white surfaces and outlines; bypassing the shared spinner, text field, sheet shell, empty state, alerts and shadows; logging, saving, image decoding, whole-table photo queries, `MomentsCore` imports and shared-with-iPhone files going around the shared paths above; catalog entries without German or Chinese, words and marks the glossary in `docs/design/copy.md` rules out, half-width punctuation or missing spaces in Chinese. The same in the iPhone app, plus pages that read the store, iCloud or Photos, `UIAlertController`, and shown text missing from the String Catalog. Older Mac cases are listed in `scripts/design_baseline.json` and may only go down; iPhone code is never listed | `guard.yml`, every PR and `main` |
| `scripts/check_privacy.py` | a file outside the source allowlist, real paths, credentials, embedded media, a changed pinned binary; an image put into a language-model request outside the files it lists for the flows the owner allowed | `linux.yml` |
| `scripts/check_date_operators.sh` | `>=` or `<=` between two `Date`s in source (it runs `scripts/check_date_operators.py` on the type-checked syntax tree) | `linux.yml` for the package, `macos.yml` for the app |
| `scripts/check_date_operators.py` | the same, called by the shell script above | as above |
| `scripts/check_date_symbols.sh` | a built app that imports Foundation's `Date.>=` or `Date.<=` | `macos.yml` |
| `scripts/check_app_archs.sh` | a binary in the app bundle that is not arm64 only | `macos.yml` |
| `scripts/check_ios_shared.sh` | a file listed in `macos/ios-shared-sources.txt` that does not type-check for iOS; `--survey` lists the errors of every app file | by hand (CI builds the shared files in `ios.yml`) |
| `scripts/check_localization.py` | a user-visible string without German or Chinese, a key listed twice in a catalog | `macos.yml` |
| `scripts/check_ui_core_tests.py` | a test in `scripts/ui_core_tests.txt` that no longer exists | `ui-tests.yml` |
| `scripts/check_tour.py` | a pull request that adds a page, sheet, alert, popover, menu, file panel, inspector, full-screen cover or empty state to the Mac or iPhone app without a stop for it in that app's release tour; once the iPhone app's stage 1 is accepted, also one that adds such a surface without an `Other-app:` line saying what the other app does | `guard.yml`, every PR |
| `scripts/check_high_risk.py` | an app file that writes encoded data to a file or opens a SwiftData store without saying whether it is high-risk (`// high-risk: <what it keeps>` or `// not-high-risk: <why>`); a new file in a folder whose Swift files are all high-risk without saying; a mark without a reason; a high-risk file (marked, or listed in the script because it cannot hold a comment, such as the CloudKit schema) that would not start `ui-tests.yml`. It also tells `ui-tests.yml` which pull requests run the whole UI suite | `guard.yml`, every PR and `main`; `ui-tests.yml` |
| `scripts/check_mockups.py` | a list in `docs/design/approved/` that is malformed or names files, tour stops (an `iphone-` list: the iPhone tour's) or tests that are gone; a pull request that changes a file such a list covers without a row-by-row comparison with the owner's approved mock-up in its description (a changed or dropped row needs the owner's answer linked), or that drops or rewrites an approved row without the owner's answer | `guard.yml`, every PR and `main` |
<!-- end checks -->

## Test-only code inside the app

Debug builds carry measuring and seeding code that only runs when a UI test
passes its launch argument (see `macos/Sources/Moments/MomentsApp.swift`):
`DemoSeeder.swift` and `StressLibrary.swift` make synthetic libraries
(`DemoChapters.swift` the iPhone's shared chapters, for its demo states);
`PageProbe.swift`, `ScrollProbe.swift`, `ResizeProbe.swift`, `FlashProbe.swift`
and `MainThreadSampler.swift` measure (Mac only: on the iPhone,
`ProbeStandIns.swift` takes the probe calls of shared files and does
nothing); `UnitTestHost.swift` keeps the unit-test host windowless;
`macos/Sources/Moments/Sharing/SharingLab.swift` lets the sharing lab
(`docs/sharing-lab.md`) drive the app. Under UI testing, AI keys
are kept in memory instead of the keychain (`AIKeychain` in
`macos/Sources/Moments/Notes/NoteOrganizers.swift`), and the AI settings live
in a defaults suite of their own (`AISettings.store`), emptied at each launch,
so a test never changes the Mac's real AI setup.

## Directories of the app

<!-- directories: macos/Sources/Moments -->
| Directory | What lives here |
|---|---|
| `macos/Sources/Moments` | The app and its window (`MomentsApp.swift`, `Views.swift`), pages and navigation (`SelectionModel.swift`), the stored data model and its migrations (`Models.swift`, the frozen schemas, `AppIdentityMigration.swift`), the main-thread budget, and the test-only seeders and probes |
| `macos/Sources/Moments/Backup` | The automatic daily backup, restoring a library, and Settings' backup rows |
| `macos/Sources/Moments/Corrections` | Hand corrections to dates, places and people, each undoable |
| `macos/Sources/Moments/Decisions` | Choices the person made about their library, kept in the store |
| `macos/Sources/Moments/Design` | The shared look (`Paper.swift`: palette in light and dark pairs, type and corner tiers, motion, fields, cards, sheets, banners, empty states, status lines, waiting, confirmations, ink reveal; `WaitingLine.swift`: waiting inside a line of text), the app icon's paper plane for both apps, date comparison helpers, per-feature String Catalog table names (`L10nTable.swift`), the title bar's double click |
| `macos/Sources/Moments/Diagnostics` | The one logger and the save guard |
| `macos/Sources/Moments/Export` | Memory books as PDF and "Export All Memories" |
| `macos/Sources/Moments/Film` | Chapter films: this Mac's link to the film relay (the device key in the Keychain), the Settings section (including default director model when the relay offers several), packing a chapter, starting and following runs with per-run model choice, and the chapter page's film button, progress line, panels (characters, style, script, restyle, player with version/model switching) and poster |
| `macos/Sources/Moments/Footprints` | City-level place names for the footprint counts |
| `macos/Sources/Moments/Import` | Folder import (one folder at a time, the rest waiting their turn) and its status rows, metadata reading, organizing photos into trips after an import, duplicates, screenshots and screen images, filling in place names |
| `macos/Sources/Moments/Import/Photos` | Importing from Apple Photos, image loads from Photos, catching up with Photos' changes, the import status rows |
| `macos/Sources/Moments/Library` | The Library page (grid, filters, search, selection, keyboard), the large viewer, the shared photo lists (`LibraryStore`), the read-only photo replica, thumbnails and decoding, deletion and Recently Deleted, comments under memories |
| `macos/Sources/Moments/Map` | The large map, the small map growing into it, where the map reads its photos |
| `macos/Sources/Moments/Memories` | Mac couple ritual views: days-together capsule, important dates sheet with opt-in local reminders, time capsule seal / 24-hour retract / open-read sheets (`MacMilestonesAndCapsuleViews.swift`), five warm-paper memory stamps (`MemoryStamp`) and the opt-in "Reveal together" blind-box veil and grid preview (`CoupleRitualRules`, gated by `CoupleRitualsFlag`) |
| `macos/Sources/Moments/Notes` | The memory field under a photo, AI organizing of what was written, applying it with undo, AI settings, author names |
| `macos/Sources/Moments/People` | Finding and recognizing faces (bundled SFace model), the People screen, relations, groups, the stored People answers |
| `macos/Sources/Moments/Places` | Known and frequent places, Set Location, place names as shown, place search, the Places view model, loading the built-in offline map |
| `macos/Sources/Moments/Postcards` | The print-ready postcard sheet and its renderer |
| `macos/Sources/Moments/Recent` | Mac Recent page (`MacRecentView.swift`, centralised landing/single-person rules in `MacRecentPolicy`), light daily feed (`MacDailyFeedModel.swift`, `MacDailyFeedView.swift`, `MacDailyCirclesSheet.swift`, `MacDailyPromoteSheet.swift`), and shared `OnThisDayCard.swift` / `OnThisDayEngine` driven by `TodayCardPolicy` |
| `macos/Sources/Moments/Settings` | The Settings window (one page), app language, About, Send Diagnostics |
| `macos/Sources/Moments/Sharing` | Two-person sharing over CloudKit: the sync engine per database and its direct read of the zone (Sync now, coming to the front), record coding, applying what arrives, previews sent to the partner, the Sharing settings page, notifications, the sharing lab's remote |
| `macos/Sources/Moments/Stacks` | Bursts of near-identical photos shown as one stack |
| `macos/Sources/Moments/Timeline` | The Chapters page and its cards, trip grouping and edits, chapter kinds and judging, long stays, events, route maps, building the page ahead of time |
| `macos/Sources/Moments/Translation` | On-device language detection (`NaturalLanguageDetector`), Apple `Translation` offline engine and root session host (`AppleTranslationEngine`, `TranslationSessionHost`), single-item user-triggered cloud AI refinement (`CloudAITranslationEngine`), rebuildable local cache (`TranslationCache`), L0/L1 coordinator (`TranslationCoordinator`), shared reading block (`TranslatedTextBlock`), background sync pre-warm, notification translation bridge, and search cache feeder (`TranslationSyncBridge`, `TranslationSearchFeeder`), and Language-section toggle (`TranslationSettings`), shared with the iPhone app |
| `macos/Sources/Moments/Voice` | Shared voice memories engine and UI gated behind `VoiceMemoriesFlag`: two-zone local `.m4a` storage with pinned own-audio protection (`VoiceAudioStore`), AAC-LC capture with interruption and background auto-finalization (`VoiceRecorder`), exclusive playback coordinator (`VoicePlayer`), `SpeechAnalyzer`-only on-device transcription (`VoiceTranscriber`), shared warm-paper waveform and playback/transcript strip (`VoiceWaveformView`, `VoiceMemoryStrip`), and Mac inline recorder bar (`MacVoiceRecorderBar`) |
| `macos/Sources/Moments/Weather` | On-demand Apple `WeatherKit` historical daily weather lookup (`WeatherKitService`, protocol `WeatherFetching`), permanent local rebuildable cache (`WeatherCache`), feature flag (`WeatherSettings`), and quiet inline badge (`WeatherBadge`), shared with the iPhone app |
<!-- end directories -->

## Directories of the iPhone app

The iPhone app (target `MomentsPhone` in `macos/project.yml`) compiles its own
screens from here together with the shared app files listed in
`macos/ios-shared-sources.txt`. Committed builds are the unsigned test app
(`macos/Config/MomentsPhone.xcconfig`: identifier ending in `.dev`, no iCloud).

<!-- directories: macos/Sources/MomentsPhone -->
| Directory | What lives here |
|---|---|
| `macos/Sources/MomentsPhone/App` | Start-up and the system's calls (`PhoneAppDelegate`, the background refresh), the one set every page reads (`PhoneSession`: the library and whose it is, iCloud's account, sharing and own-zone sync, status, on-demand own preview thumbnails in `PhoneThumbnails`, synced people and avatars in `PhonePeople`, local memory/comment/favorite actions in `PhoneActions`, the router, notification taps), the tab bar with the three ways in (Recent, Chapters, Moments), and the privacy manifest |
| `macos/Sources/MomentsPhone/ChapterRead` | Reading one chapter (U2; a placeholder until then) |
| `macos/Sources/MomentsPhone/Chapters` | The Chapters tab, the shared chapters newest first (U1; a placeholder until then) |
| `macos/Sources/MomentsPhone/Comments` | Replies under a photo's memories (U4; a placeholder until then) |
| `macos/Sources/MomentsPhone/Debug` | Debug builds only: the test app's self-check page (looks up the Mac's photos by iCloud Photos identifier and times a new photo, for `scripts/iphone_selfcheck.sh`) and the design showcase (every shared piece in light, dark and any text size, opened at launch for `-MomentsPhoneShowcase` via `PhoneShowcase.isRequested`) |
| `macos/Sources/MomentsPhone/Design` | The iPhone's own look on top of `Paper.swift`: its corners and distances, glass buttons, chips, panels and notices, the tab bar, cards, sheets, avatars, the writer dot, the sent paper plane, the two haptic taps (`docs/design/ui.md`, iPhone) |
| `macos/Sources/MomentsPhone/Export` | Native half-height export sheets for iPhone ending in the system share sheet (`PhonePostcardSheet`, `PhoneStoryCardSheet`, `PhoneChapterBookSheet`, public `PhoneYearRecapPDFSheet`, and shared `PhoneShareActivityBridge` / `PhoneExportFooter` / `PhoneSpreadPreview`), reusing the shared Core Graphics renderers with zero new permissions and automatic temp-file cleanup |
| `macos/Sources/MomentsPhone/Moments` | The Moments tab: all-photos 3-column grid grouped newest-first by chapter (and daily life), full-text search, filter sheet integration, and warm-paper empty states |
| `macos/Sources/MomentsPhone/Recent` | The Recent tab (U5; a placeholder until then) |
| `macos/Sources/MomentsPhone/Settings` | Settings, opened from the avatar (U7; a placeholder until then) |
| `macos/Sources/MomentsPhone/Status` | The notices over every page: offline, syncing, update needed (U7; a placeholder until then) |
| `macos/Sources/MomentsPhone/Welcome` | Signed out of iCloud, nothing shared yet, joining a share (U6; placeholders until then) |
| `macos/Sources/MomentsPhone/Writing` | One photo with its memories, where this person writes (U3; a placeholder until then) |
<!-- end directories -->

## Directories of the package

<!-- directories: macos/MomentsCore/Sources/MomentsCore -->
| Directory | What lives here |
|---|---|
| `macos/MomentsCore/Sources/MomentsCore/AI` | Asking a cloud AI model: the request for each kind of service, reading its answer, and what its failures mean |
| `macos/MomentsCore/Sources/MomentsCore/Backup` | Which backups are kept |
| `macos/MomentsCore/Sources/MomentsCore/Chapters` | Chapter kinds, the rule judge, the question put to a language model, the person's own decisions, a chapter's days, counts and date wording |
| `macos/MomentsCore/Sources/MomentsCore/Collections` | Grouping related media, screenshots and screen images |
| `macos/MomentsCore/Sources/MomentsCore/Design` | The eight motion tempos and timings shared by the Mac and iPhone apps, removal motion, the viewer's zoom path |
| `macos/MomentsCore/Sources/MomentsCore/Diagnostics` | The diagnostics journal, report and upload, the save guard's core, sync diagnostics |
| `macos/MomentsCore/Sources/MomentsCore/Film` | Chapter films: the relay invite, device-signed requests to the relay (including model selection and returned model IDs), the chapter package (what goes in, which photos get a clear copy, the zip), the script the two people edit before drawing, the progress steps, where films and per-version model labels are kept on the Mac, and an in-memory relay for tests |
| `macos/MomentsCore/Sources/MomentsCore/Import` | Which files a folder import reads, the line of folder imports (`FolderImportQueue`: waiting, stopped, failed), Apple Photos' change history, progress throttling, duplicates across sources |
| `macos/MomentsCore/Sources/MomentsCore/Library` | Year recaps and the seasonal shelf-hint policy (`YearRecapBuilder.swift`), the three automatic collections (`SmartCollectionsBuilder.swift`), month calendar aggregation with the gentle four-season tone scale (`CalendarMemorySummary.swift`), and one-tap date quick presets (`DateQuickPreset.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/Media` | The paper plane's arrival, where the memory card floats, QuickTime metadata |
| `macos/MomentsCore/Sources/MomentsCore/Memories` | Couple ritual pure logic: the 5 heart stamps, blind-box open-together mask state machine, days-together and milestone countdowns, time capsule 24-hour undo rule, and centralized policy/copy keys |
| `macos/MomentsCore/Sources/MomentsCore/MemoryBook` | What goes into a memory book, its page layout and Markdown, "Export All Memories" |
| `macos/MomentsCore/Sources/MomentsCore/Pages` | What pages show worked out without the store: the single-slot Today card policy (`TodayCardPolicy.swift`) shared by Mac and iPhone Recent, how iCloud and sharing read on the first screen, the Chapters page and the notices, links to a page, whose library is on the phone, the synthetic demo states |
| `macos/MomentsCore/Sources/MomentsCore/People` | Face grouping maths, assigning faces to people, the face index, relations |
| `macos/MomentsCore/Sources/MomentsCore/Places` | Finding trips (`TripSegmenter.swift`), clustering places, routes, the map's viewport, camera flight and pins, known places, long stays, big days, Set Location rules, the built-in offline map of countries, towns and time zones (`OfflinePlaces.swift`, data built by `scripts/build_offline_places.py`), photos taken on the way (`InTransitPhotos.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/Postcards` | Where everything sits on a postcard |
| `macos/MomentsCore/Sources/MomentsCore/Scheduling` | The main thread's turn budget and slice sizes; how often a photo scan that failed is tried again; the lane Vision's requests run on |
| `macos/MomentsCore/Sources/MomentsCore/Search` | How search folds and compares words, the search index, the index of everything written |
| `macos/MomentsCore/Sources/MomentsCore/Sharing` | On-device trip share suggestion policy (`SmartShareSuggestionPolicy.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/SharingLab` | The mailbox the sharing lab and the app talk through |
| `macos/MomentsCore/Sources/MomentsCore/Stacks` | Which photos form a burst |
| `macos/MomentsCore/Sources/MomentsCore/Sync` | The sync model: record schema, records, merge rules, the coordinator, the pending queue, engine state, what is shared, joining the partner's photos, what each person's own zone holds and how it is spelled in CloudKit, the order of leaving or ending a share, an in-memory server for tests |
| `macos/MomentsCore/Sources/MomentsCore/Translation` | Translation pure logic: target-language resolution, language-detection guards, mixed-language splitting, glossary and emoji protection, cache keys, translation engine protocol, strict cloud AI prompt (`AITranslationPrompt`), and output integrity guard (`AITranslationGuard`) |
| `macos/MomentsCore/Sources/MomentsCore/Voice` | Voice memories pure logic: duration and byte caps (`VoiceMemoryRules`), 48-bin waveform normalization (`WaveformBins`), own-vs-cache backup and pinned LRU eviction policy (`VoiceCachePolicy`), and local-only transcript working state (`VoiceTranscriptState`) |
| `macos/MomentsCore/Sources/MomentsCore/Weather` | Historical weather pure logic: 0.1-degree (~10 km) coarse coordinate truncation (`CoarseGeoCoordinate`), calendar-day cache keys and minimal outbound request (`WeatherQueryKey`, `WeatherRequest`), and normalized weather condition/day snapshot (`WeatherConditionKind`, `DayWeatherSnapshot`) |
| `macos/MomentsCore/Sources/MomentsCore/Widgets` | App Group channel layout, versioned widget snapshot model, strict lock-screen privacy redaction (`LockScreenRedactedWidgetSnapshot`), deep links, and read-only snapshot loader shared by both apps and widget extensions |
<!-- end directories -->

## Top-level folders

<!-- directories: . -->
| Directory | What lives here |
|---|---|
| `.agents` | Antigravity coordinator rules (companion entrypoint to `AGENTS.md`) |
| `.github` | CI workflows and their shared setup actions (see CI in `AGENTS.md`) |
| `demo` | The app's synthetic sample data |
| `docs` | This map, design rules, the sharing lab and bilingual release notes (`docs/release-notes/`); `docs/archive/` keeps finished plans and records (history, never a reason to change code) |
| `macos` | The app, its package, tests, configuration and project spec (`macos/project.yml`) |
| `scripts` | Repository checks, CI helpers, release and measuring tools |
| `tests` | Tests of the scripts |
<!-- end directories -->
