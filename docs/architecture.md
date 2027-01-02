# Architecture map

Where everything in this repository lives, which shared paths every change
goes through, and which file to open for a given kind of change, so that
nobody has to read the whole repository first. Open only the section you
need (`grep -n '^##' docs/architecture.md` lists them). Rules live in
`AGENTS.md` and `.claude/rules/`; this file says where things are and how they work in detail. `scripts/check_docs.py` keeps it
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
| Asking a cloud AI model (organizing a memory, judging a chapter, testing the connection, choosing a chapter's cover) | one request and answer reader for every service, and one reading of its failures by what the person has to do (`AIService`, `AIFailure`); an answer read while it is written goes through `AIService.stream`; every request through the app's one throttle for its service (`AIThrottle.shared`: background work waits in line, a person's request never does), and many questions through `AIBatch`; the words for each failure in the app | `macos/MomentsCore/Sources/MomentsCore/AI/`, `macos/Sources/Moments/Notes/NoteOrganizers.swift`, `AIFailureWords.swift` |
| The library's photos, faces and places for every page | `LibraryStore`: fetched once for all pages, then patched from each save | `macos/Sources/Moments/Library/LibraryStore.swift` |
| Reading photos to build a page off the main thread | the photo replica's records and snapshots; pages only read it, and a missing field is added there | `macos/Sources/Moments/Library/PhotoReplica.swift`, `ReplicaRecords.swift`, `ReplicaSnapshotFile.swift` |
| Background work on the main thread | ask the shared turn budget before each unit of work | `macos/Sources/Moments/MainThreadTurns.swift`, `macos/MomentsCore/Sources/MomentsCore/Scheduling/` |
| Vision requests (chapter scenes, cover looks, stacks, screen images) | on `VisionLane`, two at a time on threads of its own, the task waiting through a continuation: a request run on a task's own thread holds it while Vision works, and once every task thread waited that way nothing in the app went on (12-07); the face scan still runs on its own actor and moves to the lane in its next change | `macos/MomentsCore/Sources/MomentsCore/Scheduling/VisionLane.swift` |
| Background scans of photos (faces, stacks, screen images) | an error from Vision or the face model is not a result: the photo is tried again, up to three tries, and only its last try is recorded as read | `ScanRetry` in `macos/MomentsCore/Sources/MomentsCore/Scheduling/ScanRetry.swift` |
| The iPhone's audio session | a video switches it off the main thread, in the order asked (`AudioSessionOrder`); whoever switches it on, or resumes a voice memory, waits for the earlier changes first | `macos/MomentsCore/Sources/MomentsCore/Diagnostics/AudioSessionOrder.swift`, `PhoneMediaAudioSessionController` in `macos/Sources/MomentsPhone/Writing/PhoneMediaPlayerViews.swift` |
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
| Whether a picture in Apple Photos was saved from a chapter shared with friends (not switched on yet) | one rule for every import and list, answering yes, no or not known yet; its marks are the file name, the synced ID in the person's own list, and what this device wrote itself | `FriendSavedPicture` in `macos/MomentsCore/Sources/MomentsCore/Sharing/FriendSavedPicture.swift`, `FriendSavedPictures` in `macos/Sources/Moments/Sharing/FriendSavedPictures.swift` |
| With whom a couple's own things were shared | posts to "Just us", letters without a photo, dates and places to go stay with the person when a share ends, and go again only to the partner of the time they were made. A short list of when each partner (a digest) joined and when the share ended says so: in the person's own list, which their other devices get, and beside the sharing settings (`share-history.json`), which a restored library keeps | `macos/MomentsCore/Sources/MomentsCore/Sync/ShareHistory.swift`, `macos/Sources/Moments/Sharing/ShareHistoryMarks.swift` |
| Whose photos a shared chapter sends | a chapter shares your own photos, from the Mac as from the iPhone; the other person's go again only while they are in the share, and what the zone holds already stays | `SharingScopeResolver.ownerKeys` in `macos/MomentsCore/Sources/MomentsCore/Sync/SharingScope.swift`, `ZoneSlot.ownerKeys` in `macos/Sources/Moments/Sharing/ShareHistoryMarks.swift` |
| Whose library a Mac has | the Mac keeps its library when another Apple Account signs in, and that account gets nothing of it by itself: nothing is sent, fetched or removed until the earlier account is back. As soon as iCloud says that the account changed or may have, the Mac lets go of it in one step, as after signing out (`letGoOfAccount`), and loads it from disk again once iCloud says who is signed in; an answer asked for before that is dropped (`accountEra`). The iPhone locks instead and has a library for each account | `macos/MomentsCore/Sources/MomentsCore/Sync/LibraryAccount.swift`, `macos/Sources/Moments/Sharing/LibraryOfAnotherAccount.swift`, `libraryMaySync` in `SharingController` |
| Words still being written | autosave keeps them in the library, but they leave the device only when their box is left; an editor that saves while someone types names the records here first (a photo's memory through `WritingBox`) and never deletes on a pause what others may have; a paused draft of a Recent photo not in the library is not merged into the photo either until its box is left; the iPhone's way to the background closes the box and lets the words go, but sets it aside (`SetAsideBox` in `PhoneActions`): until the person leaves it a daily-only send takes them back, and the AI reads them only then, or at the next launch | `macos/MomentsCore/Sources/MomentsCore/Sync/UnfinishedWords.swift`, `macos/Sources/Moments/Library/WritingBox.swift` |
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
- Strings: shared catalogs for both apps under `macos/Sources/Moments/Resources/`; reuse existing entries in `Localizable.xcstrings` where the words fit, and put new keys into their feature catalog (`Friends.xcstrings`, `MainWindow.xcstrings`, `Recent.xcstrings`, `Review.xcstrings`, `Settings.xcstrings`, `Translation.xcstrings`, `Voice.xcstrings`) with `table:` / `tableName:`.
- Each iPhone page has its own folder, its own tests and its own release-tour file (in macos/Tests/MomentsPhoneUITests/, with `Tour` in the name; `scripts/check_tour.py`), and its approved list `docs/design/approved/iphone-<page>.md`.
  A page thread changes only those; the App and Design folders, the shared layer and the package's sync folder have owner threads (`.claude/rules/iphone.md`, Who changes what).

(Paths without backticks above are folders that are not built yet; the thread that creates one puts its backticks back so `scripts/check_docs.py` checks it.)

### How a page gets its data

- At launch `PhoneSession` (`macos/Sources/MomentsPhone/App/PhoneSession.swift`) opens one set for every page, wired as on the Mac: the store (`MomentsPersistence`), the decisions kept in it, the memory service (`PhotoNoteService`), `LibraryStore` with its photo replica, sharing with its sync, the chapters built from the replica, and the shared thumbnail cache (`ThumbnailCache`).
- A page reads products and actions from the environment, never the store: `ChapterShelf` (`macos/Sources/Moments/Timeline/ChapterShelf.swift`, shared) for the chapters, their cards and their photos, `PhoneStatus` for how iCloud stands, `PhoneThumbnails` (`macos/Sources/MomentsPhone/App/PhoneThumbnails.swift`) for photo thumbnails by ID (`ThumbnailImage`), `PhoneActions` (`macos/Sources/MomentsPhone/App/PhoneActions.swift`) for writing memories (with debounced drafts, leave-without-loss and finishing through `PhotoNoteService`), comments and favorites, and `PhoneRouter` for where to go.
  What status and links mean is worked out in the package (`macos/MomentsCore/Sources/MomentsCore/Pages`): `PhoneStatusRule` reads `SyncStatusFacts` into the first screen, the Chapters page's state and the notices; `PageLink` reads a notification or a launch argument into a page to open; `LibraryOwnership` decides whose library is on the phone.
  Writes through `PhoneActions` go into SwiftData first (working offline too), then to `PhoneSyncWriter` by key (`SharingController.notePhoneSave`), which decides what leaves the phone.
- The Chapters page is the example: `macos/Sources/MomentsPhone/Chapters/ChaptersPage.swift` lays out the shelf's cards and holds no store code.
  A new page follows it, and when the products lack something, the shared layer grows for both apps.
- Every page is pushed from the root (`PhoneRoute`), so a tapped notification about a memory opens its photo inside its chapter (`PhoneNotifications.swift`); a link the chapters do not hold yet waits for their next build.
- A line written on a notification (`NotificationReplyFlag`, on by default) is kept in a small file before the library opens, then written as an ordinary comment or daily reply with the id it was given, and sent by the ordinary sync (`PhoneNotificationReplies.swift`, `NotificationReplyInbox`); every launch and every coming to the front goes through what still waits.
  An answer that is not out within the system's time gets one quiet notice that it is saved (`SavedReplyNotice`, `PhoneSavedReplies.swift`), taken away once a zone the other person reads has it (`CloudSyncEngine.hasDelivered`) or it is no longer shared (for an invited person, once the shared zone was read: `SharingController.knowsSharedChapters`); `SavedReplies` decides both, and `RepliesOnTheWay` keeps the ids across launches, so every launch, return and sync step looks again; its comment says "Not synced yet" (`PhoneStatus.unsentCommentIDs`).
  On the Mac `MacNotificationReplies` does the same with the open library: the delegate is set before launching ends, no window comes to the front, and the save starts the ordinary sync. What will not be sent is shown over the main window (`MacUnsentReplySheet`), once per opened window.
  All notification categories are registered through `NotificationCategories` (shared), because the system keeps only the last set it is given.
- What cannot be sent (its target is gone, which only a whole read of the shared zones since the words were written can say, so an app already running waits for its next launch: `SharingController.hasReadSharedZones(since:)`; or the library refused it twice) keeps its words: a notice without them, and a sheet that shows them until they are copied or let go (`UnsentReplies` in the package, `Comments/UnsentReplySheet.swift`). When the disk refuses even the small file, the words travel in the notice itself (`UnsentReplyNotice.swift`) from the start until they are in the library, on disk or let go; every pass moves them back to the disk if it can. What is on show is only a copy, and never another account's.
- The photo replica is on by default on both the Mac (Debug and Release) and the iPhone; the iPhone app also registers its setting (`PhotoReplica.defaultsKey`) as on at launch.
- The session opens as the launch begins (`PhoneAppDelegate`), not when the first page appears, so a launch the system makes in the background for iCloud's push or a booked refresh (`PhoneBackground`) has its sync engine; the launch asks the system for time until one sync pass is in, and a refresh waits for one pass too, both within the time the system allows and stopping when it is up. A refresh also reads the zone directly, as Sync now does, because the engine's own fetch asks the server nothing when no push came. A launch that could not open in the background opens again when the app comes to the front, and coming to the front reads the zone, as on the Mac. What the other person wrote is notified by the shared `PartnerNotifier`; the system's question about notifications comes only once the first shared chapter is on show (`PhoneStatusRule.asksForNotifications`), never at first launch, and never in a demo state.
- The library lives in the app's own folder and stays out of the phone's backups, since iCloud can always fill it again.
  It is marked with the iCloud account it belongs to (a hash of the account, never a name).
  When iCloud says another account is signed in, the library is moved aside before it opens, never deleted, into a timestamped folder under Backups beside it, together with what belongs to it (its sync state, the shared photos' previews, the replica's snapshot, the drawn films and the person's slideshow songs), and a new library starts; a damaged store that `openWithRecovery` moves aside takes the same along except the films and the songs, which iCloud does not have, so the new one fetches everything again.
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
| A stored field | `macos/Sources/Moments/Models.swift`: a new schema version, a migration stage and a test that opens the previous version's store (see `.claude/rules/data.md`) |
| A field that is shared with the partner | `macos/MomentsCore/Sources/MomentsCore/Sync/SyncSchema.swift`, then regenerate `macos/Config/CloudKitSchema.ckdb` (deployed to Production with the owner's go-ahead before a build that writes it ships) |
| What a synced field means, or who may write it | raise the sync format in `macos/MomentsCore/Sources/MomentsCore/Sync/SyncFormat.swift` (see `.claude/rules/data.md`) |
| What goes into each person's own zone, and which spaces a record type may reach | `macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneScope.swift` |
| A new file that keeps people's data (a store, a file beside it, a backup) | the file itself: a line `// high-risk: <what it keeps>`, so the PRs that change it run the whole UI suite (`scripts/check_high_risk.py`) |
| A user-visible string | the view, then `scripts/add_translations.py` for German and Chinese; the words to use in `docs/design/copy.md` |
| A file the iPhone app will share | `macos/ios-shared-sources.txt` |
| A UI test that every PR runs | `scripts/ui_core_tests.txt` |
| What the owner approved in a mock-up, row by row | `docs/design/approved/` (one list per mock-up; how in its `README.md`) |
| A stop in the release tour (a new page, sheet, menu or empty state) | Mac: `macos/Tests/MomentsUITests/MomentsVisualTourUITests.swift`; iPhone: the page's `<Page>TourUITests.swift` in macos/Tests/MomentsPhoneUITests/ (on `PhoneTourCase`); `scripts/preflight.py` runs both before a release and `scripts/contact_sheet.py` lays out their overviews |
| A CI job | `.github/workflows/`, and the CI table in `AGENTS.md` |
| Release notes for a version (Chinese, English, German) | `docs/release-notes/<version>.md` (read automatically by `.github/workflows/release-mac.yml`, e.g. `docs/release-notes/0.11.0.md`) |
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
| `scripts/check_localization.py` | a user-visible string without German or Chinese, a key listed twice in a catalog, plural forms without the number | `macos.yml`; the last one also in `tests/` |
| `scripts/check_ui_core_tests.py` | a test in `scripts/ui_core_tests.txt` that no longer exists | `ui-tests.yml` |
| `scripts/check_tour.py` | a pull request that adds a page, sheet, alert, popover, menu, file panel, inspector, full-screen cover or empty state to the Mac or iPhone app without a stop for it in that app's release tour; once the iPhone app's stage 1 is accepted, also one that adds such a surface without an `Other-app:` line saying what the other app does | `guard.yml`, every PR |
| `scripts/check_high_risk.py` | an app file that writes encoded data to a file or opens a SwiftData store without saying whether it is high-risk (`// high-risk: <what it keeps>` or `// not-high-risk: <why>`); a new file in a folder whose Swift files are all high-risk without saying; a mark without a reason; a high-risk file (marked, or listed in the script because it cannot hold a comment, such as the CloudKit schema) that would not start `ui-tests.yml`. It also tells `ui-tests.yml` which pull requests run the whole UI suite | `guard.yml`, every PR and `main`; `ui-tests.yml` |
| `scripts/check_mockups.py` | a list in `docs/design/approved/` that is malformed or names files, tour stops (an `iphone-` list: the iPhone tour's) or tests that are gone; a pull request that changes a file such a list covers without a row-by-row comparison with the owner's approved mock-up in its description (a changed or dropped row needs the owner's answer linked), or that drops or rewrites an approved row without the owner's answer | `guard.yml`, every PR and `main` |
<!-- end checks -->

### How the checks work

- `guard.yml` runs `scripts/check_docs.py` on every PR and on `main`, in about a second.
  It fails when a current document (`AGENTS.md`, `.claude/rules/` and `docs/`) names a path, file or test that does not exist; when the CI table in `AGENTS.md` or a checked table in this file (directories, checks) no longer matches the repository; when the tempo or number tables in `docs/design/motion.md` no longer match the code (`MotionTempo.swift`, `Motion` in `Paper.swift`, `MotionTiming`, `RemovalMotion`, `ViewerZoomPath`, the paper plane); when the colour, type, corner or rule tables, the spacing steps or the named insets in `docs/design/ui.md` no longer match `Paper.swift` and `scripts/check_design.py`; or when a PR changes code that a document describes without changing that document (workflows: the CI section of `AGENTS.md`; the sharing lab: `docs/sharing-lab.md`; the tempos in `MotionTempo.swift`: `docs/design/motion.md`; `Paper.swift`: `docs/design/ui.md`).
  If the document truly needs no change, add a line `Docs-not-needed: <reason>` to the PR description or to a commit message; editing the description runs the check again.
  This and the other guard checks read a commit message only while that commit's change is still in the PR (`scripts/pr_commits.py`): a branch used again after a squash merge keeps its old commits, and their reasons no longer count.
- `guard.yml` also runs `scripts/check_design.py`, in about a second, on the Swift sources and String Catalogs.
  In app code outside `Design/` it stops a hard-coded colour or system colour, a hard-coded font size, an animation with its own duration or curve (use `Motion`), a bare `ProgressView` spinner (use `WaitingIndicator`), a rounded-border text field (use `.paper`), a `*Sheet` view in a file that never uses `PaperSheet`, an `NSAlert`, and a shadow not in `Paper.shadow`; also a text style or corner radius off the tiers in `docs/design/ui.md` (`PaperType`, `PaperRadius`, continuous corners), spacing above 8 points off `PaperMetrics.steps`, white as a surface, an outline in `Paper.line`, `ContentUnavailableView` (use `PaperEmptyState`), and a colour added to `Paper` outside `Design/`.
  It also stops two kinds of flicker in app code (Mac and iPhone): a thumbnail cell that clears its picture before reloading or has no stand-in of any size (`thumb-fallback`; use `ThumbnailSlot` with `bestCachedImage`), and a page that corrects itself after its first frame, a `scrollTo` in `onAppear` or a state write after `DispatchQueue.main.async` (`deferred-fix`).
  `python3 scripts/check_design.py --advisory` lists further places worth a look by hand (task keys that re-run, loading branches); it never fails and the guard does not run it (`docs/design/motion.md`, 防闪三问).
  In app code it also stops `try? context.save()` (use `saveOrReport()`), image decoding outside the shared decoders, and an `@Query` of photos or faces (use `LibraryStore` or `PhotoReplica`); in app and package code, logging around `MomentsLog`; an import of UI or Apple-only frameworks that the Linux build of `MomentsCore` would reach, and an `import AppKit` that the iPhone build of a file listed in `macos/ios-shared-sources.txt` would reach (both read the `#if` branches).
  In the catalogs it stops an entry without German or Chinese; a word or mark that the glossary in `docs/design/copy.md` rules out (章节 for Chapters, straight quotes, three dots for an ellipsis…), read from that table so the guide and the check always agree; and, in Chinese, half-width punctuation or no space between Chinese and Latin letters or digits.
  The glossary only grows: a term comes out only through a PR, with a commit message line `Glossary-removed: <when the owner changed it>`.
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
- `guard.yml` also runs `scripts/check_tour.py`: a PR whose app files gain a `.sheet`, `.alert`, `.confirmationDialog`, `.popover`, `.contextMenu`, `Menu`, `.fileImporter`/`.fileExporter`, `.inspector`, `.fullScreenCover`, `ContentUnavailableView` or a new `struct …Screen`/`…Page` view (comments do not count) fails unless it also changes that app's release tour (`.claude/rules/ui.md`; an iPhone file needs an iPhone tour file).
  When no new stop is needed, a line `Tour-not-needed: <reason>` in the PR description or a commit message lets it through.
  The same surfaces need an `Other-app:` line once that rule is on (`.claude/rules/ui.md`).
- `guard.yml` also runs `scripts/check_mockups.py`: the lists in `docs/design/approved/` stay well-formed (the files they cover, the tour stops and the tests they name exist; an `iphone-` list's stops are the iPhone tour's), and a PR that changes a file a list covers has the row-by-row comparison in its description (`.claude/rules/ui.md`): a done row needs a screenshot, an untouched row its reason, and a changed or not-done row the owner's answer linked.
  When the PR changes those files without touching anything the owner approved, a line `Mockups-not-affected: <reason>` in the PR description or a commit message lets it through; dropping or rewriting a row needs `Approved-list-change: <link to the owner's answer>`.

## Test-only code inside the app

Debug builds carry measuring and seeding code that only runs when a UI test
passes its launch argument (see `macos/Sources/Moments/MomentsApp.swift`):
`DemoSeeder.swift` and `StressLibrary.swift` make synthetic libraries
(`DemoChapters.swift` the iPhone's shared chapters, for its demo states);
`macos/Sources/Moments/Sharing/FriendChaptersDemo.swift` makes up chapters with friends, without iCloud
and with the switch left off (`-MomentsFriendDemo`, `-MomentsFriendDemoLink`), `FriendReadingDemo.swift` beside it
what one of them holds (`-MomentsFriendReadDemo`), `FriendWritingDemo.swift` what becomes of words written there, and
`macos/Sources/Moments/FriendChapters/FriendStartDemo.swift` starting one on the Mac (`-MomentsFriendStartDemo`);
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

## Feature map: chapters with friends

For whoever checks this feature, person or agent: what each part is, how someone reaches it, how a test drives it, and what on the screen proves that it works.
Only friend sharing is here, and only what both apps already have.
All of it is behind `FriendChapterFlag`, which is off: without a demo argument neither app shows any of it.

Everything here runs on made-up chapters in a Debug build (`macos/Sources/Moments/Sharing/FriendChaptersDemo.swift`): no iCloud, no real request, no real person.
Launch with `-MomentsUITesting -MomentsFriendDemo <state>`, where the state is `empty`, `list`, `asks`, `asked`, `unknown` or `incomplete`.
`-MomentsFriendDemoLink https://www.icloud.com/share/<token>` also opens a link, as if it had been tapped in a message.
The token `demo-yes` is a link whose owner has said yes, `demo-gone` leads nowhere, `demo-offline` has no connection, `demo-newer` needs a newer app, `demo-lost` is sent without an answer, and any other token may be asked with.
The tests are `FriendChaptersUITests`, `FriendWritingUITests`, `FriendPeopleUITests`, `FriendLeaveUITests`, `FriendMyWordsUITests` and `FriendBringUITests` (iPhone), `MomentsFriendChaptersUITests`, `MomentsFriendWritingUITests`, `MomentsFriendPeopleUITests`, `MomentsFriendEndUITests`, `MomentsFriendMyWordsUITests` and `MomentsFriendBringUITests` (Mac); the pictures are tour group 13 on the iPhone and 21 on the Mac.
What the pages must look like is in `docs/design/approved/iphone-friend-chapters.md` and `docs/design/approved/mac-friend-chapters.md`.

"Who reads and sends" names the object that does it, all in `macos/MomentsCore/Sources/MomentsCore/Friends`, and after the arrow the file in `macos/Sources/Moments/Sharing` that asks iCloud for it.
Every whole chapter is read by one object, `FriendChapterReader` in the `Sync` folder beside it → `FriendChapterCloud.swift`.
`FriendChaptersHost` holds all of them for the account that is signed in and lets go of them when it changes.

### The list

- **What it is:** the chapters friends share with this person, in a section of their own below the person's own chapters.
- **How a user reaches it:** the Chapters tab on the iPhone, Chapters in the Mac's sidebar, then scrolling down.
- **How a test drives it:** state `list` or `asks`; open `tab.chapters` (iPhone) or `sidebar.trips` (Mac) and scroll until `friends.card` exists.
- **What proves it:** the card shows the name, "16 photos · 3 people" and small faces; with `asks` it also says that someone wants to join.
- **Who reads and sends:** `FriendShelf` reads each chapter and its cover → `FriendShelfCloudKit.swift`; it sends nothing. `FriendChaptersModel` is what the page shows of it.

### Reading a chapter

- **What it is:** one chapter's photos by day and time, each with who added it and what everybody wrote under it; one photo large. Photos without a date come last. No place is shown anywhere.
- **How a user reaches it:** presses the chapter's card; presses a photo there. Swipes (iPhone) or the arrow keys (Mac) go to the next one.
- **How a test drives it:** state `list` and `-MomentsFriendReadDemo <state>` (`FriendReadingDemo.swift`): `whole`, `missing`, `offline`, `never`, `closed`, `closedLater` (the second read finds it closed), `newer`, `nameless`, `account` (somebody else signs in after two seconds) or `many` (60 more photos).
  Press `friends.card`, then `friends.read.photo`; back with `friends.read.back` (iPhone) or `window.back` (Mac), and `friends.photo.close`.
- **What proves it:** `friends.read.range` says how much there is only after a complete read; `friends.read.removed` keeps the place of a photo that was taken out, with its words below.
  `missing`: `friends.read.note` says that some may be missing and `friends.read.notLoaded` stands for the photo, never "removed".
  `offline`: open, go back, open again: the chapter as it was seen, with the time; `never` was not seen and names no time.
  `account`: the page goes and nothing of the chapter stays. `closed`: the page goes, and only then the list says why, once. `nameless`: only the time under a photo. `newer`: the note asks for an update, without another try.
- **Who reads and sends:** `FriendReadingModel` reads the chapter with `FriendChapterReader`, and the names and pictures → `FriendReadingCloudKit.swift`; what is written there goes through its `FriendWritingModel` (next part). `FriendChapterPage` puts what was read in order.
  Pictures are kept in the caches folder per account and chapter (`FriendPictureFiles`), decoded at the size they are shown, and removed with the photo, the chapter or the account.

### Writing, changing and taking out

- **What it is:** the person's own words about the chapter or under a photo, changing and deleting them, and taking out photos they added themselves. Others' words under such a photo stay.
- **How a user reaches it:** "Write something…" below the opening words or below a photo that has words; an open photo has its own button (iPhone) or field (Mac). A pencil stands beside one's own words, "Remove" under or beside one's own open photo.
- **How a test drives it:** as for reading, with `whole`, `offline` (words are surely not sent), `lost` (they arrive, the answer doesn't, and nothing is reached for twelve seconds), `changed` (one's own words changed on another device), `gone` (the photo is taken out meanwhile), `goneBefore` (it went before the words could be sent) or `full`.
  Press `friends.write.chapter`, `friends.write.photo`, `friends.photo.write` or `friends.words.edit`, type into `friends.write.field`, press `friends.write.send`; `friends.write.delete` and `friends.photo.remove` ask first.
  `-MomentsFriendKeepWriting` keeps the drafts of the last start; without it each start is empty.
- **What proves it:** the words are among `friends.read.words` once, and no `friends.unsent` is left. After closing or quitting while typing, the field holds the same text.
  `offline`: `friends.unsent.status` says that they weren't added, and only `friends.unsent.again` sends them. `lost`: it says that this isn't known, and `friends.unsent.check` only looks.
  `changed`: `friends.compare.chapter` and `friends.compare.mine` stand side by side until the person chooses. `gone`: `friends.read.removedMeanwhile` stands above "Photo removed", with the words below.
  `goneBefore`: the words aren't in the chapter, and `friends.unsent.toStart` puts them at its start, once.
- **Who reads and sends:** `FriendWritingModel` (what isn't in the chapter, taking out) and `FriendWordsEditor` (one field) work through the chapter's one `FriendSender`, which `FriendChaptersHost` keeps for the whole app → `FriendChapterCloudSink.swift`.
  `MyWriting`, one for each account, owns the words from the first letter on: a field reports every change with `type` and only shows them; `MyWriting` alone saves (within 0.4 s, and again while the disk refuses).
  SwiftUI's binding (`text`) leaves out letters an input method is still composing, so `FriendWordsProbe` behind the field reports what the field shows, and `FriendWordsEditor.words` is what is kept, sent and compared; once the field closed or left the screen, nothing late shortens it.
  What was typed after a text had gone out `follows` that submission, so what it is to replace is worked out from the outcome and not carried over by anyone.
  What may have gone out is in `FriendJournal` and is settled with `finish`, never sent again. `FriendWordsRandomTests` walks through random orders of all of this; extend it with any new event.
- **Where it is:** the parts both apps show are in `FriendWritingViews.swift`, the sheets in `FriendWriteSheet.swift` (iPhone) and `FriendWordsSheet.swift` (Mac).

### Adding photos

- **What it is:** photos of one's own, picked by hand, go into a chapter as clean copies: first what goes and how much it takes, then the sending, then what became of it.
- **How a user reaches it:** "Add photos…" beside "Write something…" below the opening words. The system's own picker opens first; it asks for no access to the library.
- **How a test drives it:** as for reading, with `-MomentsFriendAddDemo <state>` (`FriendAddDemo.swift`), which takes drawn pictures in place of the picker: `plain` (three, one without a date), `slow`, `missing`, `none` or `many`; and `-MomentsFriendReadDemo` with `whole`, `offline`, `full` or `lost`.
  Press `friends.add`, then `friends.add.send`; `friends.add.cancel`, `friends.add.again`, `friends.add.check` and `friends.add.close` (iPhone) or `friends.add.notNow` (Mac).
- **What proves it:** `friends.add.fact.size` stands there before anything is sent, and `friends.read.range` counts more photos only after the press. `many`: `friends.add.left` waits for another press.
  `full` and `offline`: the page says that nothing was added and keeps the photos. `lost`: it says that this isn't known, never sends again and only looks; closed, the chapter goes on saying so with `friends.interrupted`, and `friends.add` is off until it is known, because the same photos could be added twice.
- **Who reads and sends:** `FriendAddFlow` is the page's steps; `FriendAddCopies` loads what was picked and keeps only the clean copies, in memory; `FriendWritingModel` sends them through the chapter's one `FriendSender`, in line with the words → `FriendChapterCloudSink.swift`, with `FriendStepPictures.swift` for the files.
  A post whose end isn't known is in `FriendJournal`; the chapter's next opening looks after it, and photos that didn't arrive are noted there too, before the post's own note goes, and named by `photoNotice` until the page that sent them said it or the person hides it.
- **Where it is:** the parts both apps show are in `FriendAddViews.swift`, the pages in each app's `FriendAddSheet.swift`.

### Bringing words and photos from a chapter of one's own

- **What it is:** somebody who is in the chapter picks a chapter of their own library, sees which of their words go under which photo and which of their photos aren't there yet, changes that, and adds what is ticked in one step.
- **How a user reaches it:** "Bring from my chapter…" beside "Add photos…" below the opening words.
- **How a test drives it:** as for reading, with `-MomentsFriendBringDemo <state>` (`FriendBringDemo.swift`), which uses three sample chapters and makes up which photos are alike: `plain`, `asks` (somebody else used this library), `unread`, `slow`, `missing` (one photo can't be loaded), `changed` (the words change at the first try), `none` (no chapter) or `nothing`; and `-MomentsFriendReadDemo` with `whole`, `full` or `lost`.
  Press `friends.bring`, `friends.bring.chapter`, then `friends.bring.word`, `friends.bring.photo` or `friends.bring.place` (then `friends.bring.candidate` and `friends.bring.places.done`), and `friends.bring.send`.
- **What proves it:** `plain`: four photos and one text are ticked; the words under `friends.bring.group.undecided` can't be ticked before they have a place; nothing the partner wrote is there. After the press `friends.read.range` counts 20 photos.
  `missing`: `friends.bring.round` says what can go, and nothing is sent before a second press. `changed`: nothing was sent and `friends.bring.fact.changed` says why. `asks`: no chapter shows before the answer; after "Not all" there are no words and nothing is ticked.
  `lost`: it says that this isn't known and only looks; closed, the chapter goes on saying so with `friends.interrupted`, and `friends.bring` is off until it is known.
- **Who reads and sends:** `FriendBringFlow` is the page's steps, `FriendBringChoice` what stands there and what the person decided; what is filled in comes from `FriendBringing` and `FriendPhotoMatcher`, and nowhere else. The chapters and words come from the library (`FriendOwnLibrary.swift`, `FriendWordsOffer.swift`), the looks of the pictures from `FriendPhotoLooks.swift`, on this device only.
  It is sent as one `FriendStep` through the chapter's one `FriendSender` → `FriendChapterCloudSink.swift`, after a new read of the chapter and, last of all, of the words (`isStill`). An interrupted one is settled as for added photos.
- **Where it is:** the parts both apps show are in `FriendBringViews.swift` and `FriendBringList.swift`, the pages in each app's `FriendBringSheet.swift`.

### The people of a chapter

- **What it is:** for whoever started the chapter: who asks to join and who is in, letting somebody in, saying no, putting somebody out, what somebody who is no longer on the list left behind, and taking out others' words and photos.
- **How a user reaches it:** the people button at the top right of the open chapter. Others' words: a long press (iPhone) or a right click (Mac); others' photos: "Remove" at the open photo.
- **How a test drives it:** `-MomentsFriendDemo asks -MomentsFriendReadDemo whole` and `-MomentsFriendPeopleDemo <state>` (`FriendPeopleDemo.swift`): `asks`, `unanswered` (the answer never comes), `gone`, `back` (he is there again) or `halfway` (put out, his photos not all removed).
  Press `friends.card`, `friends.people`, then `friends.people.approve`, `.decline` or `.remove`; on the page above the chapter `friends.people.goOn` and `friends.people.keep`; `friends.words.takeOut` on somebody's words.
- **What proves it:** `friends.people.person` names somebody only as far as iCloud has said it: with `unanswered` the asker stays and `friends.people.goOn` only looks. `.remove` asks first and says how many photos go; after a cancel nothing has changed.
  `gone`: nothing is removed before the press. `back`: the press removes nothing and says so.
- **Who reads and sends:** `FriendPeopleModel` (with `FriendPeopleRemoval.swift`) is what the pages show; `FriendStarterCloudDoor` joins `FriendDoor` and `FriendDeparture` for it → `FriendDoorCloudKit.swift`, `FriendChapterCloudHost.swift`. `FriendChaptersHost` keeps one for each chapter, so two windows never send twice. Names and addresses of people who ask are only shown, never stored.
- **Where it is:** the parts both apps show are in `FriendPeopleViews.swift`, the pages in `FriendPeopleSheet.swift` (iPhone) and `FriendPeoplePopover.swift` (Mac).

### Leaving a chapter, coming back, stopping it

- **What it is:** for a guest, who is in the chapter, leaving it with or without their own words, and what happens to photos from an earlier stay. For whoever started it, on the Mac only, stopping it for everybody.
- **How a user reaches it:** the people button at the top right of the open chapter; at the end of its list "Leave this chapter…" or "Stop sharing…". The question about earlier photos comes by itself after going in again.
- **How a test drives it:** `-MomentsFriendReadDemo whole` and `-MomentsFriendEndDemo <state>` (`FriendEndDemo.swift`), with `-MomentsFriendDemo list` to leave (`whole`, `leaveLost`, `cameBack`) or `asks` to stop on the Mac (`whole`, `stopLost`).
  Press `friends.card`, `friends.people`, then `friends.people.leave` and `friends.stay.leave` or `.cancel`; `friends.stay.keep` or `.remove` in the question about earlier photos; `friends.people.stop` and the alert's buttons.
- **What proves it:** nothing is sent before the yes, which says how many photos go. Afterwards the page and `friends.card` are gone and no alert says that the chapter can't be opened. `leaveLost` and `stopLost`: the page stays, `friends.stay.card` or `friends.stop.card` says that it isn't known, and "Check" only looks and, if this person is still in or the chapter still there, asks again. `cameBack`: `.keep` leaves 16 photos, `.remove` 14.
- **Who reads and sends:** `FriendStayModel` → `FriendDeparture` (`FriendReturn.swift`) → `FriendChapterCloudSink.swift`; own words first go through the chapter's one `FriendSender`, and a copy of them stays in `MyWriting`. `FriendStopModel` → `FriendOwnChapter` (`FriendChapterMaker.swift`) → `FriendChapterCloudHost.swift`. `FriendChaptersHost` keeps one of each for a chapter.
- **Where it is:** the question and the guest's list in `FriendStayViews.swift`; `FriendPeopleSheet.swift` (iPhone), `FriendPeoplePopover.swift` and `FriendEndViews.swift` (Mac).

### What I wrote

- **What it is:** every text this person typed for chapters with friends that is kept on this device, also of chapters they are no longer in: what isn't settled, what was added, and what they left only here. They can copy, save or let go of them, and go on with unsent ones in their chapter.
- **How a user reaches it:** the people button at the top right of an open chapter, then "What I wrote"; "Show what I wrote" when a chapter can't be opened any more; and a row in the section itself while it lists no chapter and there are words.
- **How a test drives it:** `-MomentsFriendDemo list -MomentsFriendReadDemo whole` and `-MomentsFriendWordsDemo <state>` (`FriendMyWordsDemo.swift`): `some`, `damaged` (with a file that can't be read) or `many`; `-MomentsFriendDemo empty` for no chapter.
  Press `friends.card`, `friends.people`, `friends.mine.open`, then `friends.mine.check`, `friends.mine.continue` or `friends.mine.save`; a long press (iPhone) or a right click (Mac) on a text shows `friends.mine.copy` and `friends.mine.discard`.
- **What proves it:** `friends.mine.status` names the chapter only while it can be opened. `friends.mine.check` only looks; `friends.mine.continue` opens `friends.write.field` in the chapter, and only `friends.write.send` there adds anything. `friends.mine.discard` asks first, names the words, and isn't offered for what was added.
- **Who reads and sends:** `MyWordsModel` reads `MyWriting` and `FriendJournal` on this device; only "Check" asks iCloud, through the chapter's one `FriendSender`. The saved text has the person's own words and times, no names and no IDs. `FriendChaptersHost` closes the page with the account and opens the chapter for "Continue" once the page is gone.
- **Where it is:** the list both apps show and the file are in `FriendMyWordsViews.swift`, the pages in each app's `FriendMyWordsSheet.swift`.

### Asking to join

- **What it is:** pasting a friend's link and asking to be let in.
- **How a user reaches it:** "Join with a link…": the last row of the section on the iPhone, at the top right of Chapters on the Mac.
- **How a test drives it:** state `empty`; press `friends.join`, type a link into `friends.join.field`, press `friends.join.ask`.
- **What proves it:** the page closes and the card `friends.asked` names the day of the request.
  With `https://example.com/abc` the page stays, `friends.join.notice` says that this is no chapter link, and the button is off until the text changes.
- **Who reads and sends:** `FriendAsking` sends the request and keeps the date of it → `FriendLinkCloudKit.swift`; `FriendJoinFlow` is the page's steps.

### Going in after a yes

- **What it is:** the page before going in, which says what the people inside can see and do.
- **How a user reaches it:** by opening the link again after the owner said yes.
- **How a test drives it:** state `empty` with the link token `demo-yes`; the page opens by itself; press `friends.join.goIn` or `friends.join.notNow`.
- **What proves it:** before the press there is no `friends.card`; after `friends.join.goIn` the page is gone and the card is on the list; after `friends.join.notNow` there is still none.
- **Who reads and sends:** `FriendEntering` reads what the link leads to and accepts it → `FriendLinkCloudKit.swift`, then reads the chapter once with `FriendChapterReader` → `FriendChapterCloud.swift`.

### Starting a chapter

- **What it is:** on the Mac only, a new chapter for friends out of one of the person's own: which photos and words go in, its name, how much it takes, and then the link.
- **How a user reaches it:** opens one of their own chapters and presses "Share with friends…" at the top right, beside "Share".
- **How a test drives it:** state `empty` and `-MomentsFriendStartDemo <state>` (`FriendStartDemo.swift`): `plain`, `asks`, `restored`, `unread`, `slow`, `changed`, `full`, `unfinished`, `unknown`, `rounds`, `leftOut` or `missing`; with `interrupted` the list has the two cards of starts that were cut off (`friends.start.unfinished`, `friends.start.unknown`).
  Open `trips.card.journeyA`, press `friends.start`, then `friends.start.next`, `friends.start.create`.
- **What proves it:** `friends.start.counts` follows the ticks; `friends.start.fact.size` tells the size before anything is made; `friends.start.link` shows only after `friends.start.create`.
  With `unknown` and `unfinished` the page `friends.start.trouble` never claims that something was added, and only a press goes on.
- **Who reads and sends:** `FriendChapterMaker` makes the chapter's zone and its link → `FriendChapterCloudHost.swift`; `FriendSender` sends the photos and words, as one `FriendStep` at a time → `FriendChapterCloudSink.swift`.
- **Where it is:** the steps are `FriendStartFlow` and `FriendStartChoice` in `MomentsCore`; `FriendStarting` joins them to the library and iCloud; the pages are `FriendStartSheet.swift` and `FriendStartPages.swift`.

### A request without an answer, and a list that is not whole

- **What it is:** the cards that say what is not known: whether a request went out, whether a yes has come, whether everything was read.
- **How a user reaches it:** they appear in the section by themselves.
- **How a test drives it:** states `asked`, `unknown` and `incomplete`; press `friends.asked.hide`, `friends.asked.check`, `friends.unknown.check` or `friends.incomplete.retry`.
- **What proves it:** `friends.asked` never claims that anyone is waiting or has refused, and is gone after `friends.asked.hide`; `friends.unknown` says that it is not known whether the request went out; `friends.incomplete` offers another try, and nothing claims that there are no chapters.
- **Who reads and sends:** `FriendAsking` keeps the requests and looks again whether a yes has come → `FriendLinkCloudKit.swift`; `FriendShelf` tells whether the list is whole → `FriendShelfCloudKit.swift`. Looking sends nothing.

### Written, without a page yet

Nothing on a screen reaches these. Each gets its own part here together with its page.

- **Bringing one's own words and photos:** `FriendBringing` with `FriendPhotoMatcher` → `FriendPhotoLooks.swift` (on the device only), sent by `FriendSender`.

## Directories of the app

<!-- directories: macos/Sources/Moments -->
| Directory | What lives here |
|---|---|
| `macos/Sources/Moments` | The app and its window (`MomentsApp.swift`, `Views.swift`), pages and navigation (`SelectionModel.swift`), the stored data model and its migrations (`Models.swift`, the frozen schemas, `AppIdentityMigration.swift`), the main-thread budget, and the test-only seeders and probes |
| `macos/Sources/Moments/Backup` | The automatic daily backup, restoring a library, and Settings' backup rows |
| `macos/Sources/Moments/Corrections` | Hand corrections to dates, places and people, each undoable |
| `macos/Sources/Moments/Decisions` | Choices the person made about their library, kept in the store |
| `macos/Sources/Moments/DrawnFilm` | Chapter films the device draws itself, behind `DrawnFilmFlag` (on), in both apps. Making one: `DrawnFilmWorkshop` puts together the AI of Settings, the chapter as `DrawnFilmGathering` reads it before each request, and the try-out of what comes back. Drawing it: `DrawnFilmStage` runs the AI's code in a web view that can load nothing, in a process of its own, and replaces it when it hangs or dies; `DrawnFilmPlayer` plays a film also while it is drawn, `DrawnFilmProjection` is its picture, and `DrawnFilmVideo` makes a video of it frame by frame. The pages: `DrawnFilmPage`, `DrawnFilmParts`, `DrawnFilmWords`. The pages get the maker and the player from `DrawnFilmDesk`, which `DrawnFilmWiring` opens once a library is; `DrawnFilmTrial` (Debug only) plays an answer from a file instead of asking an AI |
| `macos/Sources/Moments/Design` | The shared look (`Paper.swift`: palette in light and dark pairs, type and corner tiers, motion, fields, cards, sheets, banners, empty states, status lines, waiting, confirmations, ink reveal; `WaitingLine.swift`: waiting inside a line of text), the app icon's paper plane for both apps, date comparison helpers, per-feature String Catalog table names (`L10nTable.swift`), the title bar's double click |
| `macos/Sources/Moments/Diagnostics` | The one logger and the save guard |
| `macos/Sources/Moments/Export` | Memory books as PDF and "Export All Memories" |
| `macos/Sources/Moments/Film` | Chapter films: this Mac's link to the film relay (the device key in the Keychain), the Settings section (including default director model when the relay offers several), packing a chapter, starting and following runs with per-run model choice, and the chapter page's film button, progress line, panels (characters, style, script, restyle, player with version/model switching) and poster |
| `macos/Sources/Moments/Footprints` | City-level place names for the footprint counts |
| `macos/Sources/Moments/FriendChapters` | Chapters with friends on the Mac, behind `FriendChapterFlag` (off): their part of the Chapters page, the page for joining by a link, one open chapter (`FriendChapterReadView.swift`) with its photos (`FriendPhotoSheet.swift`), the field for words (`FriendWordsSheet.swift`), what one wrote (`FriendMyWordsSheet.swift`) and the pages for starting one (`FriendStarting.swift`); state and words come from `FriendChaptersHost.swift` and `FriendChaptersViews.swift` in `macos/Sources/Moments/Sharing` |
| `macos/Sources/Moments/Import` | Folder import (one folder at a time, the rest waiting their turn) and its status rows, metadata reading, organizing photos into trips after an import, duplicates, screenshots and screen images, filling in place names |
| `macos/Sources/Moments/Import/Photos` | Importing from Apple Photos, image loads from Photos, catching up with Photos' changes, the import status rows |
| `macos/Sources/Moments/Library` | The Library page (grid, filters, search, selection, keyboard), the large viewer, the shared photo lists (`LibraryStore`), the read-only photo replica, thumbnails and decoding, deletion and Recently Deleted, comments under memories and their unsent words, kept on this Mac (`CommentDrafts.swift`) |
| `macos/Sources/Moments/Map` | The large map, the small map growing into it, where the map reads its photos |
| `macos/Sources/Moments/Memories` | Mac couple ritual views: days-together capsule, important dates sheet with opt-in local reminders, time capsule seal / 24-hour retract / open-read sheets (`MacMilestonesAndCapsuleViews.swift`), five warm-paper memory stamps (`MemoryStamp`) and the opt-in "Reveal together" blind-box veil and grid preview (`CoupleRitualRules`, gated by `CoupleRitualsFlag`); `FieldWords.swift` reads what a field shows while an input method composes, for buttons that keep, send or seal its words |
| `macos/Sources/Moments/Notes` | The memory field under a photo, AI organizing of what was written, applying it with undo, AI settings, author names |
| `macos/Sources/Moments/People` | Finding and recognizing faces (bundled SFace model), the People screen, relations, groups, the stored People answers |
| `macos/Sources/Moments/Places` | Known and frequent places, Set Location, place names as shown, place search, the Places view model, loading the built-in offline map |
| `macos/Sources/Moments/Postcards` | The print-ready postcard sheet and its renderer |
| `macos/Sources/Moments/Recent` | Mac Recent page (`MacRecentView.swift`, centralised landing/single-person rules in `MacRecentPolicy`), light daily feed (`MacDailyFeedModel.swift`, `MacDailyFeedView.swift`, `MacDailyCirclesSheet.swift`, `MacDailyPromoteSheet.swift`), the unsent Daily replies both apps keep (`DailyReplyDraft.swift`), and shared `OnThisDayCard.swift` / `OnThisDayEngine` driven by `TodayCardPolicy` |
| `macos/Sources/Moments/Settings` | The Settings window (one page), app language, About, Send Diagnostics, the privacy policy both apps show (`PrivacyPolicy.swift`, the same words as `docs/privacy.md`) |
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
| `macos/Sources/MomentsPhone/Comments` | Replies under a photo's memories (U4), and the sheet with a line from a notification that was not sent |
| `macos/Sources/MomentsPhone/Debug` | Debug builds only: the test app's self-check page (looks up the Mac's photos by iCloud Photos identifier and times a new photo, for `scripts/iphone_selfcheck.sh`) and the design showcase (every shared piece in light, dark and any text size, opened at launch for `-MomentsPhoneShowcase` via `PhoneShowcase.isRequested`); two notifications about a synthetic memory, delivered `-MomentsPhoneNotificationRound <seconds> -MomentsNotificationReply YES` after the launch, to try answering on a real phone (`NotificationRound`) |
| `macos/Sources/MomentsPhone/Design` | The iPhone's own look on top of `Paper.swift`: its corners and distances, glass buttons, chips, panels and notices, the tab bar, cards, sheets, avatars, the writer dot, the sent paper plane, the two haptic taps (`docs/design/ui.md`, iPhone) |
| `macos/Sources/MomentsPhone/DrawnFilm` | The film button on a chapter's cover and its page, behind `DrawnFilmFlag` (on); the state and most pieces come from `macos/Sources/Moments/DrawnFilm` |
| `macos/Sources/MomentsPhone/Export` | Native half-height export sheets for iPhone ending in the system share sheet (`PhonePostcardSheet`, `PhoneStoryCardSheet`, `PhoneChapterBookSheet`, public `PhoneYearRecapPDFSheet`, and shared `PhoneShareActivityBridge` / `PhoneExportFooter`; `PhoneAlbumBookView` shows the whole book and `PhoneAlbumPageEditor` changes one page, both drawn by the shared `AlbumPagePainter`), reusing the shared Core Graphics renderers with zero new permissions and automatic temp-file cleanup |
| `macos/Sources/MomentsPhone/FriendChapters` | Chapters with friends on the iPhone, behind `FriendChapterFlag` (off): their part of the Chapters tab, the page for joining by a link, one open chapter (`FriendChapterReadPage.swift`) and its photos (`FriendPhotoPage.swift`), what one wrote (`FriendMyWordsSheet.swift`); state and words are shared with the Mac app ("Feature map" below the test-only code) |
| `macos/Sources/MomentsPhone/Moments` | The Moments tab: all-photos 3-column grid grouped newest-first by chapter (and daily life), full-text search, filter sheet integration, and warm-paper empty states |
| `macos/Sources/MomentsPhone/Recent` | The Recent tab (U5; a placeholder until then) |
| `macos/Sources/MomentsPhone/Settings` | Settings, opened from the gear (U7; a placeholder until then) |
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
| `macos/MomentsCore/Sources/MomentsCore/DrawnFilm` | Chapter films the device draws itself, behind `DrawnFilmFlag` (on): what of a chapter goes to the person's AI (`DrawnFilmPacket`, `DrawnFilmPicture`, `DrawnFilmRequest`) and over which connection (`DrawnFilmConnection`), what it is asked (`DrawnFilmBrief`) and how a film should look (`DrawnFilmLook`), taking its answer apart as it arrives (`DrawnFilmReader`), drawing, going on and redrawing (`DrawnFilmMaker`, `DrawnFilmDrawing`), where films are kept, written so that an interrupted film goes on where it stopped (`DrawnFilmShelf`, `DrawnFilmFolder`), the list of a film's segments and its limits (`DrawnFilm`), what can be played when (`DrawnFilmTimeline`), and the kit and the shut-in page the code runs with (`DrawnFilmKit`, `DrawnFilmCanvas`; the latter's `HAND` table holds the hand-drawn look) |
| `macos/MomentsCore/Sources/MomentsCore/Film` | Chapter films: the relay invite, device-signed requests to the relay (including model selection and returned model IDs), the chapter package (what goes in, which photos get a clear copy, the zip), the script the two people edit before drawing, the progress steps, where films and per-version model labels are kept on the Mac, and an in-memory relay for tests |
| `macos/MomentsCore/Sources/MomentsCore/Friends` | Chapters shared with friends (both apps show the list, joining and one open chapter, behind `FriendChapterFlag`, off): what the list and the join page show and do (`FriendShelf`, `FriendChaptersModel`, `FriendJoinFlow`), one open chapter (`FriendReadingModel` reads it, `FriendChapterPage` orders it by day and time), the page for adding photos (`FriendAddFlow`), the one for bringing words and photos from a chapter of one's own (`FriendBringFlow`, with what is ticked in `FriendBringChoice`), and the start page (`FriendStartFlow`, with what is ticked in `FriendStartChoice` and the new chapter in `FriendStartChapter`), `MyWriting`, a person's own words for them on this device, in a folder per iCloud account beside the library folder, so that the iPhone's backup may take them although it leaves the library out; `FriendJournal`, what this device asked of iCloud there and doesn't know the end of, kept out of backups; `FriendSender`, which sends a post once, makes sure that an unanswered one can't land any more, reads and says what became of it, takes exact photos and words out again and withdraws a post (`FriendTakeOut.swift`; its iCloud side is `Sharing/FriendChapterCloudSink.swift`), and sends photos and the person's existing words in one step, asking last whether the offer still holds (`FriendStep.swift`; the files of its pictures are `Sharing/FriendStepPictures.swift`, the most for one step is `FriendPostLimit.measured`); `FriendPhotoMatcher`, which finds a person's own photo in a chapter by its second and its look, on the device only, and asks where that isn't certain, and `FriendBringing`, what is filled in from it for somebody who brings their own words and photos (`Sharing/FriendPhotoLooks.swift` looks at the pictures); `FriendChapterMaker`, which sets up a chapter in a zone of its own and stops it by deleting that zone, on the Mac (its iCloud side is `Sharing/FriendChapterCloudHost.swift`); `FriendAsking`, which asks to join with a pasted link and keeps only the date of it, and `FriendEntering`, which goes into a chapter by its link (`Sharing/FriendLinkCloudKit.swift`; `SharingController.accept` hands such links on once a page opens them), and `FriendDoor`, with which the starter lets one person in or refuses them (`Sharing/FriendDoorCloudKit.swift`); `FriendDeparture`, which ends one person's stay (they leave, or the starter removes them) in a fixed order: no more posts, then exactly the photos of that stay, then the person, and goes on after an interruption, and begins a new stay for whoever comes back (`FriendReturn.swift`: photos from before go only when that person, or for somebody who left outside the app the starter, says so); `FriendPhoneRule`, what of all this the iPhone may send. Requests to join need an entitlement value that comes with the switch; `tests/test_friend_chapter_flag.py` keeps the two together. Nothing that friends put into a chapter is stored but cached pictures, which go as soon as iCloud says that nobody or somebody else is signed in (`SharingController.friendAccountSettled`); the ways to write, send or hand something on that this code uses, the helpers it calls, and what every file outside it asks it for are listed with reasons in `tests/test_friend_ways_out.py`, which says what it can't see, and `FriendRequestCheck` (MomentsCore tests) knows all that a request may hold |
| `macos/MomentsCore/Sources/MomentsCore/Import` | Which files a folder import reads, the line of folder imports (`FolderImportQueue`: waiting, stopped, failed), the ID of a photo from a folder (`FolderPhotoID`: its checksum and the person), Apple Photos' change history, progress throttling, duplicates across sources |
| `macos/MomentsCore/Sources/MomentsCore/Library` | Year recaps and the seasonal shelf-hint policy (`YearRecapBuilder.swift`), the three automatic collections (`SmartCollectionsBuilder.swift`), month calendar aggregation with the gentle four-season tone scale (`CalendarMemorySummary.swift`), and one-tap date quick presets (`DateQuickPreset.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/Media` | The paper plane's arrival, where the memory card floats, QuickTime metadata |
| `macos/MomentsCore/Sources/MomentsCore/Memories` | Couple ritual pure logic: the 5 heart stamps, blind-box open-together mask state machine, days-together and milestone countdowns, time capsule 24-hour undo rule, and centralized policy/copy keys |
| `macos/MomentsCore/Sources/MomentsCore/MemoryBook` | What goes into a memory book, its page layout (rules: `docs/design/album-layout.md`) and Markdown, "Export All Memories" |
| `macos/MomentsCore/Sources/MomentsCore/Networking` | Connections for requests to an AI service, which never follow a redirect (`DirectSession`) |
| `macos/MomentsCore/Sources/MomentsCore/Pages` | What pages show worked out without the store: the single-slot Today card policy (`TodayCardPolicy.swift`) shared by Mac and iPhone Recent, the chapters a time capsule letter can be about (`CapsuleChapterPicker.swift`), how iCloud and sharing read on the first screen, the Chapters page and the notices, links to a page, whose library is on the phone, the synthetic demo states, whether a new small group is offered (`NewCircleFlag`, off: both ways to one in the iPhone's recipient picker are hidden, groups that exist stay as they are) |
| `macos/MomentsCore/Sources/MomentsCore/People` | Face grouping maths, assigning faces to people, the face index, relations |
| `macos/MomentsCore/Sources/MomentsCore/Places` | Finding trips (`TripSegmenter.swift`), clustering places, routes, the map's viewport, camera flight and pins, known places, long stays, big days, Set Location rules, the built-in offline map of countries, towns and time zones (`OfflinePlaces.swift`, data built by `scripts/build_offline_places.py`), photos taken on the way (`InTransitPhotos.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/Postcards` | Where everything sits on a postcard |
| `macos/MomentsCore/Sources/MomentsCore/Scheduling` | The main thread's turn budget and slice sizes; how often a photo scan that failed is tried again; the lane Vision's requests run on |
| `macos/MomentsCore/Sources/MomentsCore/Search` | How search folds and compares words, the search index, the index of everything written |
| `macos/MomentsCore/Sources/MomentsCore/Sharing` | On-device trip share suggestion policy (`SmartShareSuggestionPolicy.swift`); the address the invitation card's code holds (`InvitationPage.swift`); which pictures in Apple Photos were saved from a friends' chapter (`FriendSavedPicture.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/SharingLab` | The mailbox the sharing lab and the app talk through |
| `macos/MomentsCore/Sources/MomentsCore/Stacks` | Which photos form a burst |
| `macos/MomentsCore/Sources/MomentsCore/Sync` | The sync model: record schema, records, merge rules, the coordinator, the pending queue, engine state, what is shared, joining the partner's photos, what each person's own zone holds and how it is spelled in CloudKit, whose photos a folder import makes and how long it waits for their library on a new Mac (`OwnLibrary`, `OwnLibraryWait`), the order of leaving or ending a share, which notifications can be answered in place (`NotificationReply`) and the small files that keep those words until they are in the library (`NotificationReplyInbox`), an in-memory server for tests; a chapter shared with friends (not in either app yet): its records' names, who may write (`FriendWriting`), what is genuine in it (`FriendChapterReading`) and reading it whole or not at all (`FriendChapterReader`, whose iCloud side is `Sharing/FriendChapterCloud.swift`) |
| `macos/MomentsCore/Sources/MomentsCore/Translation` | Translation pure logic: target-language resolution, language-detection guards, mixed-language splitting, glossary and emoji protection, cache keys, translation engine protocol, strict cloud AI prompt (`AITranslationPrompt`), and output integrity guard (`AITranslationGuard`) |
| `macos/MomentsCore/Sources/MomentsCore/Voice` | Voice memories pure logic: duration and byte caps (`VoiceMemoryRules`), 48-bin waveform normalization (`WaveformBins`), own-vs-cache backup and pinned LRU eviction policy (`VoiceCachePolicy`), and local-only transcript working state (`VoiceTranscriptState`) |
| `macos/MomentsCore/Sources/MomentsCore/Weather` | Historical weather pure logic: 0.1-degree (~10 km) coarse coordinate truncation (`CoarseGeoCoordinate`), calendar-day cache keys and minimal outbound request (`WeatherQueryKey`, `WeatherRequest`), and normalized weather condition/day snapshot (`WeatherConditionKind`, `DayWeatherSnapshot`) |
| `macos/MomentsCore/Sources/MomentsCore/Widgets` | App Group channel layout, versioned widget snapshot model, strict lock-screen privacy redaction (`LockScreenRedactedWidgetSnapshot`), deep links, and read-only snapshot loader shared by both apps and widget extensions |
<!-- end directories -->

## Top-level folders

<!-- directories: . -->
| Directory | What lives here |
|---|---|
| `.claude` | Rules for one area each, loaded with the files they cover (`.claude/rules/`), and the read-only reviewer and screenshot checker (`.claude/agents/`) |
| `.github` | CI workflows and their shared setup actions (see CI in `AGENTS.md`) |
| `demo` | The app's synthetic sample data |
| `docs` | This map, design rules, the sharing lab and release notes (`docs/release-notes/`); `docs/archive/` keeps finished plans and records (history, never a reason to change code) |
| `macos` | The app, its package, tests, configuration and project spec (`macos/project.yml`) |
| `scripts` | Repository checks, CI helpers, release and measuring tools |
| `tests` | Tests of the scripts |
<!-- end directories -->

## Adding user-visible text

- Existing keys stay in `macos/Sources/Moments/Resources/Localizable.xcstrings` and are never moved; reuse them when the words already fit.
- New keys go into their per-feature String Catalog under `macos/Sources/Moments/Resources/` (`MainWindow.xcstrings`, `Recent.xcstrings`, `Review.xcstrings`, `Settings.xcstrings`, `Translation.xcstrings`, `Voice.xcstrings`; bundled into both Mac and iPhone targets) so parallel branches do not collide on `Localizable.xcstrings`.
- Add new keys with `scripts/add_translations.py --table <Name> TSV [PLURALS_JSON]` (omitting `--table` keeps the legacy `CATALOG TSV [PLURALS_JSON]` form); `scripts/check_design.py` and `scripts/check_localization.py` check every catalog for missing de or zh-Hans translations, glossary terms and Chinese punctuation.
- Each catalog is kept sorted by key (case-insensitive); the script inserts each new string at its sorted place.
- At Swift call sites, pass the feature table name as a string literal (`String(localized: "…", table: "Translation")`, `Text("…", tableName: "Translation")`) so Xcode's string extraction writes new keys into that catalog rather than `Localizable.xcstrings`; `macos/Sources/Moments/Design/L10nTable.swift` holds the canonical table list for dynamic lookups and tests.
- Never append strings to the end of a catalog by hand: every other PR that adds text then conflicts at the file's tail.

## What each flow sends off the device

These are the owner's decisions, flow by flow; `.claude/rules/outgoing.md` holds the short form and `AGENTS.md` (Privacy) the rules that hold for all of them.
Change one only with the owner's answer, and keep the privacy policy true to it (`docs/privacy.md` and `macos/Sources/Moments/Settings/PrivacyPolicy.swift`).

- **What the app sends to an AI or any other third party** is the owner's decision, one flow at a time (the people's own iCloud and the partner are not third parties here).
  Requests to an AI service go through `DirectSession`: a redirect to another address is a failed connection and nothing is sent there.
  Originals, videos, file names, paths, EXIF and exact coordinates never go out.
  Face data (people's names, who is in which photo, face positions, embeddings, face crops) never goes to an AI or any third party, except for the two kinds of chapter films below (translation refinement only marks names that already appear in the text being translated to keep them unchanged, and never sends the people list or face data).
  Memory organizing sends only the user's own words, the photo's date and its place name to the AI the user set up.
  Judging a chapter's kind (owner, 2026-12-05 review, item 21) sends that AI only a text description of the chapter: its dates and weekend days, how many photos and how many were taken in working hours, its place name, how far it is from home or work and from the home town, whether it is abroad, how many of the photos looked at show work or leisure and what they show most, the chapter's typed name, the kinds to choose from (with the ones the person named), and the person's earlier decisions on the chapters most like it with their names, summed up the same way.
  A chapter's name may go whichever of the two typed it, shared or not (owner, 2026-12-24); one that holds the name of one of the person's own places stays out.
  With it go the words written on the chapter, its days and its photos (owner, 2026-12-24): from a chapter shared for certain, the memories and replies of both people; from any other, only the person's own, marked 「不发到日常」 or not.
  They go as written, so a place's name typed in them goes too; at most 8 texts, 200 characters each and 1,200 in all (`ChapterWords`). Never letters, voice memories, words on a deleted photo, or words to be opened together before both have written.
  When only the words changed, a chapter is asked again at most once a day, and at most 10 chapters a day; the Mac keeps a digest of what was sent, not the words.
  Never photos, coordinates or, outside the words, the names of the person's own places; `ChapterJudgeTests.testThePromptSendsOnlyTheListedFacts`, `ChapterWordsTests` and `ChapterJudgeWordsTests` pin this, and Settings › AI says what each of these sends.
- **Translation with My AI (owner, 2026-12-19):** automatic translation defaults to Apple’s on-device `Translation` framework. When the person chooses My AI, `TranslationCoordinator` may send individual partner memories, replies and chapter names to their configured AI service through `CloudAITranslationEngine`, with Apple offline translation as the fallback. Background batches never use My AI.
  Automatic requests send only the original text, source and target languages and terms matched in the text to keep unchanged. Explicit single-item refinement may also include how the people address each other, nearby replies on the same photo and a coarse place name, or the chapter's name when no town is known (`AITranslationPrompt`).
  Never photos, videos, EXIF, exact GPS coordinates, file names or paths, the full people list, face embeddings or crops, or Keychain contents; `TranslationPromptTests.testThePromptSendsOnlyTheListedFacts` pins these facts, `AITranslationGuard` blocks malformed outputs from overwriting the local cache, and Settings › AI on both apps states what leaves the device.
- **Historical weather (owner, 2026-12-15):** on demand when viewing a photo's details (Mac info panel or iPhone writing page), the app may send only a coarse coordinate rounded to 0.1 degrees (about 10 km) and the photo's local calendar day (`WeatherRequest`) to Apple's `WeatherKit` service to look up that day's historical weather.
  Never exact GPS coordinates, sub-day capture times, EXIF metadata, file names, paths, place names, people names, or photo content; `MomentsCoreTests/WeatherRequestTests`, `MomentsTests/WeatherServiceTests` and `MomentsPhoneTests/PhoneWeatherTests` pin the 10 km truncation, zero exact GPS or EXIF in the request, permanent local caching (`WeatherCache`, so cache hits never refetch), and zero network calls when disabled.
  Weather is on by default (`WeatherSettings.enabledKey`, `moments.weather.enabled`, per device and never synced) and can be turned off at any time in Settings (Mac Settings › General › Weather and iPhone Settings › Weather), which explains that a rough location (about 10 km) is sent to Apple and immediately stops all new WeatherKit requests and hides weather while keeping cached entries only on that device.
- **Journaling Suggestions on iPhone (owner, 2026-12-15, item 24):** in the iPhone "Write about this day…" sheet (`PhoneJournalingSuggestions.swift`), an optional entry opens Apple's out-of-process `JournalingSuggestionsPicker` (`com.apple.developer.journal.allow` in `macos/Config/MomentsPhone.entitlements` and `macos/Config/MomentsPhoneDev.entitlements`).
  It requests no extra system permission and sends nothing off the device: only the text hints (starting line, place, date) from the single suggestion the user explicitly chooses enter the editable draft, never auto-saved, and the entry stays hidden whenever the framework or entitlement is unavailable (`MomentsCoreTests/JournalingSuggestionDraftTests`, `MomentsPhoneTests/PhoneJournalingSuggestionsTests`, `MomentsPhoneUITests/RecentUITests`).
- **Slideshow background music (owner, 2026-12-16):** no audio files are bundled in the app or committed to the repository; the first time light background music is played, `SlideshowAudioPlayer` (`macos/Sources/Moments/Timeline/SlideshowAudioPlayer.swift`, shared with the iPhone app) fetches only the selected fixed CC0 track asset from a fixed GitHub Release URL of this repository (`SlideshowMusicCatalog` in `macos/MomentsCore/Sources/MomentsCore/Chapters/ChapterSlideshowPlan.swift`) using an ephemeral, cookie-free request, verifies its pinned SHA-256 checksum, and caches it in the system Caches folder.
  This outgoing request fetches only fixed public audio files and sends no user data, cookies, credentials, photos, memories, or device identifiers; unit and UI test processes never perform live downloads, and if a download or verification fails, playback falls back to silence with no error UI (`MomentsTests/SlideshowAudioPlayerTests`).
  Songs the person imports for their slideshows (owner, 2026-12-25) are copied into the library folder on that device (`SlideshowSongStore` in `macos/Sources/Moments/Timeline/SlideshowSongStore.swift`) and stay there: never synced, never shared with the partner, never sent to anyone, and not part of the daily backup (`MomentsTests/SlideshowSongStoreTests`).
- **Voice memories (owner, 2026-12-18):** recorded voice-memory audio stays strictly on the person's devices and in their own iCloud: `.shared` carries audio only for photos in chapters the person chose to share with their partner, `.own` carries audio only for the person's own photos, and voice audio never enters `.circle` zones.
  Transcription runs strictly on the device (`VoiceTranscriber` in `macos/Sources/Moments/Voice/VoiceTranscriber.swift` using Apple's on-device `SpeechAnalyzer`, downloading language assets only when the person asks).
  Audio never leaves the device to any cloud AI, the chapter-film relay, or diagnostics bundles; if the person explicitly refines a partner's transcript text with their own AI, only that text follows the existing five-fact text-only allowlist above.
  Both apps declare `NSMicrophoneUsageDescription` (with `com.apple.security.device.audio-input` in `macos/Config/Moments.entitlements` for the notarized Mac build), `VoiceMemoriesFlag` (`macos/MomentsCore/Sources/MomentsCore/Sync/VoiceMemoriesFlag.swift`) stays off by default until rollout (before it goes on, the 1.5-second autosave of a transcript in `VoiceMemoryStrip` must name its record in `UnfinishedWords`, or the partner reads half a correction), and tests synthesize short fixtures in temporary directories rather than committing audio files (`MomentsTests/VoiceAudioStoreTests`, `MomentsTests/VoiceTranscriberTests`).
- **Update checks (owner, 2026-12-12):** the Mac app updates itself with Sparkle 2 (`macos/Sources/Moments/Settings/AppUpdates.swift`): it reads `appcast.xml` of the latest published GitHub Release and downloads the DMG from there, sending only what any download sends (its version in the user agent), never Sparkle's system profile.
  Only a release build checks (signed with Developer ID, build number above 1); a build from Xcode, CI or a test never does.
  Automatic checks are on until the person turns them off (Settings › About); "Check for Updates…" in the app menu and beside the version in Settings › About checks at once.
  Nothing installs without their click, unless they tick "Automatically download and install updates in the future" in Sparkle's update window (off until ticked).
  The iPhone app has no in-app updates; it updates through TestFlight.
  The EdDSA private key that signs updates lives only in the owner's login keychain (where Sparkle's `generate_keys` put it) and the repository secret `SPARKLE_ED_PRIVATE_KEY`; never in a file, a log or this repository.
- **Chapter films (owner, 2026-12-05; multi-model authorized 2026-12-10, item 70 option 2):** to make one chapter's animated film, the app may send that chapter's package through the owner's own relay to the AI model the owner configured and selected on the relay (for example Claude or Gemini 4 Neon): both people's memories, comments and place notes; the chapter's days, places and route as the app already grouped them (coordinates rounded to about 1 km, private places such as home and work left out); who is in each photo; a thumbnail of at most 512 px on the long edge for every photo; and clear copies of at most 2048 px on the long edge for up to about 60 photos most likely to appear, plus any single photo the run asks for while drawing.
  Never originals, videos, file names, paths, other EXIF, face embeddings or face crops.
  The relay deletes a package once its film is collected, and nothing from a package, a character design or a finished film is committed to any repository.
- **Drawn chapter films (owner, 2026-12-23):** to have one chapter drawn as a film, when the person asks for it, the app may send the AI the person set up (Settings › AI), without a relay, what `DrawnFilmPacket` holds: at most 12 small photos (at most 512 px on the long edge, re-encoded from the small pictures the app shows and cleaned of everything but the picture); the words both people wrote on the chapter, its days and its photos, with their replies; the dates; the names of the towns; the chapter's name, only when one of the two typed it; and who is in each of those photos.
  A small picture that is not on the device is fetched when the person opens the film's page, draws or plays the film, only from their own iCloud, as the photo's own cell does it (`ThumbnailCache.filmImage`): iCloud Photos at the size needed, or the preview in their own zone; what does not come in time is left out.
  Two things go beside that packet. The sentence the person types to change a finished film, only once they submit it, together with the film's code (coordinator for the owner, 2026-12-24).
  And, once a new film is drawn, small stills of the drawn film itself, so that the AI can put right what looks wrong (the same decision): up to 8 sheets of 6 stills (256 × 144 px each), made in a page that is given no photo, so there is an empty print wherever one belongs; words the film draws can be seen in them.
  `DrawnFilmDrawing.showsStills` turns the stills off; `DrawnFilmStageTests.testTheStillsForTheAIHoldNoPhoto` pins that no photo is in them.
  Every later request also gives the AI back the film's code as it wrote it.
  Never originals, videos, screenshots, file names, paths, ids, times of day, EXIF, coordinates, face positions, embeddings or face crops; a town within 25 km of one of the person's own places (home, work) is not named, nor any town while those places cannot be read, and a chapter name the app made is not sent, because it holds the town or the spot.
  Also left out: words to be opened together until both people have written, letters (time capsules), voice memories, notes not organized yet, photos in Recently Deleted, and everything the partner wrote or took when the chapter is not shared, or the app cannot tell.
  A chapter's name may go whichever of the two typed it, also when the chapter is no longer shared (owner, 2026-12-24); the app still leaves out one this person was not the last to edit in a chapter that is not shared.
  `DrawnFilmPacketTests` pins this item by item and `DrawnFilmGatheringTests` from the store.
  Only while AI is on and the custom model is chosen; once AI is turned off or another service or key is connected in the middle of a film, nothing more is sent for it until the person goes on.
  Another model chosen at the same service in the middle of a film counts from the next press on.
  One press may cost at most the upper number the page shows, thinking included; for a service without a known price it is 4 requests, busy answers included (`DrawnFilmAllowance`); one refused at once for a setting the service does not know (HTTP 400, before any answer) and sent again without it counts as one. After that the film stops and waits for the person.
  No other model may step in for a declined answer, because it would be paid for on top.
  A film that stopped because the app left the screen goes on by itself only with the very same service, key and model.
- **Chapter covers (owner, 2026-12-06):** a chapter's cover is first picked on the device (Vision scores, no upload).
  Only when AI is on with a cloud model (Settings › AI) may the app then send that chapter, **once**, to the model the person set up, to choose the cover among the on-device shortlist: thumbnails of at most 512 px on the long edge of at most 12 shortlisted photos, re-encoded from images already on the device (no EXIF, nothing downloaded for this), numbered only; and the words written on that chapter (both people's memories on its photos, its days and the chapter itself), also when the chapter is not shared.
  Nothing else: no names, no who is in which photo, no places, dates, coordinates, file names, originals or videos.
  A cover the person chose by hand is never sent.
  With AI off, the on-device model chosen or no network, the on-device first choice stands.
  In code, an image goes into a request to a language model only from the files `scripts/check_privacy.py` lists in `IMAGE_SENDERS`.
- **Photos fetched from iCloud:** original photos are downloaded only when the owner opens a large view or plays a video.
  One exception (owner, 2026-12-05): while packing a chapter film, a clear copy that is not on the Mac may be fetched from iCloud once at 2048 px, never the original.
  A second exception (owner, 2026-12-19, via cola: the annual album PDF bug): while saving a memory book PDF the person started, each placed photo may be fetched from iCloud Photos at its frame's size at 300 dpi (at most 4096 px, `MemoryBookPrintSize`), only through PhotoKit, with progress and a stop button; nothing is uploaded.
  A third exception (owner, 2026-12-29; when a chapter is started on the Mac, `FriendStartCopies`, and when photos are added on either device, `FriendAddCopies`): a photo the person picks by hand for a chapter shared with friends may be fetched from iCloud Photos, only for making its clean copy (at most 2048 px, `ChapterPictureCopies`), with progress and cancel; what was fetched is removed again after success, failure and cancel.
  The copy is the photo as edited and holds nothing but the picture; its capture time is a value beside it, and its place and file name are not handed on.
  Face scanning, burst detection and every other background job use only images already on the device.
- **Face data stays with its person (owner, 2026-12-03).** Face data (people's names and relations, who is in which photo, confirmed and rejected matches, face positions, embeddings, face crops, which photos were scanned) syncs only between one person's own devices, through that person's own zone in their own iCloud private database, stored as encrypted fields or assets.
  It never goes into the shared zone or to the partner (except the chosen picture and name below), never to an AI (the two chapter-film exceptions above are the only ones; translation refinement only flags names already present in the text to keep unchanged, never the people list or face data), never into this repository and never to any third party.
  The partner's face data stays on the partner's side in the same way.
  Until people sync is built, no face record type is listed in `SyncSchema.swift`, so none leaves the device.
  When it is built, each face record type lists only `.own` in `SyncRecordType.spaces` (`macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneScope.swift`), and the shared zone's send path refuses every type whose `spaces` leave out `.shared`.
  That refusal is not built yet: the package that builds the own zone in the app (M2) adds it, before any face type exists.
- **Chosen picture and name (owner, 2026-12-25; not built yet):** the one exception to the rule above. A person may choose one small picture of themselves (at most 256 px, no metadata) and their own name for the people they share with; the app shows both before sending them, and joining works without the picture.
  Only a person they share with directly, in either direction, receives them. Someone else who sees the same chapter never does, in the interface or in the synced data.
  They are shown beside what the person wrote, and the receiving device may compare them with its own people to suggest who joined; the picture never becomes a face record there, and a match never sends anything by itself.
  When sharing between the two ends, each side deletes the picture it received, from iCloud and from its devices, an offline device when it next syncs; the name stays only with words that stay.
- **Exact places in shared chapters (owner, 2026-12-25):** the photos of a shared chapter carry their exact coordinates to each person the owner shares that chapter with.
  Daily moments sent to a small group still carry none, and the limits for AI services and other third parties are unchanged.
- **One's own zone holds one's own library, never the other person's (owner, 2026-12-03).** Each person's own zone (in their own iCloud private database, used only by their own devices) is filled by `OwnZoneScope.swift`: whatever rests on a photo goes where the photo goes.
  The other person's photos and everything on them, one's own words on them included, never enter it, so when the other person takes a photo out of the share it leaves every device, and a new device never gets it back.
  What the owner of the share wrote on that photo stays in the library of each of the owner's devices that had it, without the photo and unseen, and in the shared zone, and is on the photo again when it returns (`SyncCoordinator.leaveInTheZone`).
  The partner's words on the owner's photos stay in the same way, on the partner's devices and in the shared zone, so the partner's other devices follow a deletion there of words that lost their photo as one made by hand (`SyncCoordinator.lostTheirPhoto`).
  If the photo is deleted for good, they stay unseen until the zone goes.
  When the share itself ends, by leaving or from the owner's side, the partner's devices remove what it brought, the partner's own words on it included.
  Each device first saves those own words in a text file (`WordsKeptOnLeaving`): on the Mac in the library's `Backups` folder, on the iPhone in the app's Documents folder, which Files shows and nothing else may use.
  Own recordings on photos that go lie beside it as sound files that it names; one whose sound can't be had stays in the library.
  Own words whose photo or chapter had already left are in the file too. They stay in the library, as what they belong to may still come, so a later file can hold them again.
  In Daily's "Just us", the posts, replies and likes of the person whose share it was leave the partner's devices too (`DailyOfAnEndedShare`, `share-hosts.json`); own posts stay, and own replies under posts that go, sent or still being written, are in the file.
  A share that had ended before the app did this, and what a restored library brings back, is cleared at the next account check, once it is written down that somebody was in a share (`ShareHistory`).
  If the file can't be written, nothing is removed: the sync settings remember it (`receivedStays`), and it is tried again when the app comes to the front and before this device takes up or starts another share.
  Until then the device syncs nothing, as the other person's chapters would count as its person's own.
  The file never syncs and is never read back; after joining again the zone's own copies return.
  A small group that is left, dissolved or ended by its owner goes the same way: this person's own words in it are in the file before its posts leave the device.
  It can be left or dissolved only once all of it has been read; until then the action fails.
- **Small groups on a person's other devices:** which groups there are is kept on each device (`circles-index.json`), not in the own zone.
  At launch the app lists the names of the zones in the person's own iCloud and takes up the groups this device does not know (`CircleSharingManager.takeUpCircles`); it reads each zone in full before it sends anything to it.
  Two readings are built but wait for the owner's word: what the other person wrote on one's own photo stays out of one's own zone too, and travels only through the shared zone (design note 3.2); and a trip of the other person's that holds one's own photo stays out, while the photo goes in (3.5).
  The own-zone design note (2026-12-06, in the project files) goes through it record type by record type.
  Own-zone record types (`Own` in front of the name, `OwnZoneWire.swift`) encrypt every field.

## Raising the sync format

- A new synced field or record type does not raise the format, so older versions go on syncing: they skip it, and CloudKit is expected to keep a field when an older version saves the record without it.
  Until the sharing lab has confirmed that on the real service, don't rely on a new field surviving such a save: where one could lose or spoil words or photos, raise the format, so that the older version stops.
- **Until others than the owner and their partner use the app, old and new versions need not work side by side,** and nothing is built, tested or reviewed for it (the owner's decision, 2026-12-26; it ends when the owner says that others have begun).
  A raise may then move the zone at once: raise `SyncFormat.oldestWritable` together with `SyncFormat.current`, always when the code that writes the format below does not ship. An older device then stops and asks to be updated. The photos and words the two already have still survive every update.
- A change in what a synced field means, or in who may write it, raises the sync format (`SyncFormat.current` in `MomentsCore/Sync/SyncFormat.swift`) and adds a fixed sample of the format below beside the existing ones (`SyncFormatSampleTests`); the current code must read every sample unchanged, and write unchanged every sample of a format it can still write (`SyncFormat.oldestWritable` and up).
  Once others use the app, it also ships with code that can still write the format below while a device in use reads only that one.
- Each device lists itself in every zone it syncs. While a build can still write the format below (`SyncFormat.oldestWritable`), it moves the zone to the newer one only once every device that synced in the last 30 days reads that; otherwise it moves the zone at once (`SyncFormatGate`). A device that meets a format it cannot read stops syncing and asks to be updated.
  Builds from before the device list (0.10 and earlier) never list themselves, so no device can see them: before a release with `SyncFormat.current` above 1 (format 2 is the first), ask the owner whether every Mac and iPhone of both people runs 0.11 or later.
- Format 2: what `sourceNoteID` says (`SourceNotes`, below).

## What the iPhone may write

- **The iPhone only pushes (stages 1 and 2 of the iPhone plan).** Every zone the iPhone app syncs must follow `PhoneWriteRule` through `PhoneSyncWriter` (both in `macos/MomentsCore/Sources/MomentsCore/Sync/PhoneWriteRule.swift`), the same objects its tests use.
  Chapters shared with friends (not in the app yet) have a rule of their own, `FriendPhoneRule` in the package's `Friends/` folder, which `FriendChapterCloudSink` asks for every record: the phone may let people in or put them out, add photos and words, change its person's words, take out what was chosen, and leave. It never sets up or stops a chapter or changes its heading.
  The phone sends only its person's own words and choices (memories, comments, notes, favorites, personal place names), new ones into the shared zone only when the zone holds what they rest on, and deletes only what its person deleted by hand (a memory takes its earlier versions with it).
  Its person's own photo counts as shared only while it is in a shared chapter on the phone too: a move to a private chapter can arrive through the own zone, or the chapter can leave the share, before a Mac takes the photo out of the shared zone, and words written meanwhile (edits included) stay out until the photo is shared again.
  A text made from words on a photo (a day or chapter line, a place description, and their earlier versions) enters the shared zone, on the phone and on the Mac, only while the photo of its source note is shared, and waits while that note or photo is not known here (`SharingScopeResolver.waitsForItsSource`).
  What the zone already has of such a text stays, and later edits wait. A text without a source follows its chapter or place.
  Words typed about a day are for whoever may see the chapter they were typed in: `sourceNoteID` names it as `kept:trip:` and its ID (`SourceNotes.chapters`), and they enter the shared zone only while that chapter is shared, whatever other shared photo is of the same day, and leave it when that chapter does.
  The invited person's words are the exception: when the owner stops sharing a chapter they were typed in, the owner keeps them while another shared photo is of that day, and later edits stay with the writer.
  Merging, splitting and deleting a chapter by hand (`TripEdits`) take the name along (`SourceNotes.moved`, Undo: `restored`), and regrouping never replaces a chapter with such words.
  **Names only add up:** a name never leaves its text; after a merge, split or delete its entry says where the words are now and counts the change. When two copies of a text meet, in whatever order and through whichever zone, the higher count wins and equal ones keep both places (`SourceNotes`).
  `SyncCoordinator` puts records into the library only through its `store` functions, which add the names the text has here. A zone's first copy of such a text replaces the words here silently only when it begins with them and is no older; otherwise the later text stays and the other becomes an earlier version.
  An earlier version of such a text keeps its own names in its `reason` (`SyncMerger.conflictReason`), as its text may be deleted and come back from a poorer copy. It waits for its own chapters and its text's, and while its text is not here. One that does not say its names (up to 1.2.3) stays with the writer, and a text that takes back its words then does too.
  So a line can wait for good for a chapter that is gone, never go out too early; its writer always has it.
  **The person's devices hear of an ended share first:** the list of shared chapters (`OwnerSharingScopeLedger`) travels through the own zone, and a device that has not read it would pass on what it reads there.
  While the own zone does not have this device's list with an ended chapter, no save of a type that may go into the shared zone leaves for the own zone; while the iPhone has a new list and does not follow it yet (`PhoneSyncWriter.removalsAreCurrent`), or has not read the own zone to its end in this pass, it saves nothing into the shared zone. Deletions and the person's own-zone-only records go on.
  The coordinator remembers whether its list is ahead of the own zone; whoever writes the list into the library calls `OwnerSharingScopeLedger.noteWrite()` right after the save, or a send may miss it.
  Words typed on an iPhone before the list can have reached it still count as shared.
  "Write about this day" goes on only with words typed in the same place (`CollectionMemory.isTyped`), else it starts a new text.
  A page shows every own text of the day; changed on another chapter's page, a text names that chapter too and later words wait for both (`SourceNotes.rewritten`).
  Typed in no chapter (the iPhone's Recent page) they are `kept:unknown` and stay with the writer; without a source they wait. `NoteApplier.nameChapters` names the chapters of those from versions up to 1.2.2, on the Mac once the own zone was read to its end: all chapters with a photo of the day, or none that is known. What the partner has of these already stays.
  `sourceNoteID` therefore outlives the AI mark (`SourceNotes`): an edit, or an Undo that can't take the words back, turns it into `kept:` and the note IDs, and each note writes a place description of its own. `NoteApplier.relinkSources` names the source of texts from versions up to 1.2.1.
  Adding photos, chapters, places and tags to a zone, taking them out, and creating or deleting a zone stay with the Macs.
  The phone never works out what is shared and never reads a difference between its library and a zone as a deletion, so a record missing on the phone stays in the zone.
  A zone's first copy of a record does not replace a later edit on the phone, and the shared zone's first copy of this person's photo does not move it out of a trip that is not shared here: their own zone says where it is.
  Stage 3 widens what it may add and change, never that last line.
  The iPhone app syncs through `PhoneSyncWriter` in push-only mode (`CloudSyncEngine` never calls `reconcile` or `saveZone`, hands local saves and hand deletions to `PhoneSyncWriter.saved`, runs `catchUp` after fetches and at launch, registers the device and stamps `fmt` via `SyncDeviceRegistry`, and `SyncCoordinator` enforces the phone guard).

## High-risk files

A change to one of these runs the whole UI suite (`.claude/rules/mac.md`).

- A file says it is high-risk in a comment line of its own, `// high-risk: <what it keeps>` (`#` in scripts, `<!-- … -->` in plists), so the list moves with the files: stored data and its migrations (`Models.swift`, the frozen schemas, `AppIdentityMigration.swift`), the library's decisions and the files kept beside the store, sharing and the sync format (`Sharing/`, `MomentsCore` `Sync/`), backups, and the app's identity and signing (`Signing.xcconfig`, `Moments-Info.plist`, entitlements, `scripts/release_mac.sh`); `python3 scripts/check_high_risk.py list` shows them all.
  Any file declaring a SwiftData `@Model`, a version bump and the two CloudKit schema files (`macos/Config/CloudKitSchema.ckdb` and `CloudKitSchema.deployed.ckdb`, which cannot hold a comment and are listed in the script) count without a line.
  The Mac session (and `ui-tests.yml` when it runs) asks `scripts/check_high_risk.py changes` (a file that loses its line in the PR still counts, and the whole suite runs when the script fails).
  Add or remove a `high-risk:` line only in a PR; `tests/test_check_high_risk.py` keeps everything the old hand-written list covered high-risk.
  `guard.yml` fails when an app file writes encoded data to a file or opens a SwiftData store without saying which it is (a cache rebuilt when lost, or a test's own files, says `// not-high-risk: <why>`), when a new file joins a folder whose Swift files are all high-risk without saying, and when a high-risk file would not start `ui-tests.yml` (`.github/ci-paths/ui-tests.txt`).

## The page probe

- The page probe measures, on synthetic libraries of 5,000, 20,000 and 50,000 items: first import, post-import work, the large map, Chapters, Library, viewer open/close, chapter open/close, repeat navigation, one person's photos, a Library search (pasted and typed), and the refresh after a memory is written.
  Each report gives ready time, longest main-thread stall, count of stalls over 100 ms, main-thread busy time, memory and a stack sample.
- The large map is measured only on the owner's Mac.
- Usual suspects, to check and not to assume: loading every photo at once, database queries or image decoding on the main thread, grids without on-demand loading, whole-page recomputation on every change, background work after import saturating the main thread.

## How CI and releases work

The rules are in `AGENTS.md` (CI, Pull requests and merging), `.claude/rules/ci.md` and `.claude/rules/releases.md`; this is how the parts behave.

### Checks on GitHub

- A new push cancels the older run of the same PR, so each PR head is checked once.
- GitHub's merge queue waits only on the three required checks.
  The old `macci` self-hosted runner is gone; do not wait for or set up a self-hosted Mac runner.
- `macos.yml`, `ui-tests.yml`, `ios.yml` and `main-batch.yml` have been disabled in Actions since 12-09: only the owner asks for a manual run, and the workflow is enabled for it first.
  Their pull-request jobs (`pick`/`plan`, `passed`, `scripts/already_passed.py`) are still in the files but never start.
  Manual runs are never cancelled.
- A quick UI probe in the virtual machine runs one test with `xcodebuild`'s `-only-testing:` (for example `MomentsUITests/MomentsUITests/testDoubleClickRenamesATripInPlace`).
- The log API returns only about the last 5,000 lines: look for the `FAILURES-BEGIN`/`FAILURES-END` block, and rerun a single test with `only_testing`.
  Artifact zips may fail to download.
- GitHub's `macos-latest` compiles `AppIcon.icon` with Xcode 26, while `macos-15` leaves the icon out (`.github/actions/newest-xcode`).
- **If `main-batch.yml` is turned back on**, `main` is checked in batches, not after every merge, on the files listed in `.github/ci-paths/`.
  Nobody is mailed when a batch fails (the bot starts it), so the `batch-checks` status on `main` is where a red batch shows.
  A red batch blocks further merges until it is located; when it died before any test ran or the failure is not reproducible, re-run its failed run once (as for a PR), and the next hourly check turns it green if the re-run passes.
  Otherwise locate it: run the failing check on the merges in between, halving the range each time (on the owner's Mac), then fix it in its own small PR.
- **What CI runs is pinned and read-only.**
  Every action from outside the repository is pinned to a commit, with its version beside it (`actions/checkout@<commit> # v4`); `.github/dependabot.yml` proposes newer ones once a month (Actions only): minor and patch versions in one PR, a new major version in its own, since it can need a newer runner on the owner's Mac.
  A workflow's token only reads the repository unless the workflow or one of its jobs asks for more in its own `permissions`: `main-batch.yml` starts the batch's runs and sets its status, the legacy runner-pick jobs (`pick` in `macos.yml` and `ios.yml`, `plan` in `ui-tests.yml`) still carry `actions: write` for `scripts/mac_pick.py`, and `release-mac.yml`'s `release` job creates or updates the GitHub Release and its assets.
  Checkouts keep no credentials (`persist-credentials: false`), since nothing in CI pushes; CI's later git reads work without a token only because the repository is public: the page probe's fetch of `measure_ref`, and the files the sparse checkout of `macos.yml`'s `pick` leaves out, which git fetches when `scripts/already_passed.py` diffs them (should that fail, the script runs the Mac checks).
  `.github/actions/setup-xcodegen` uses XcodeGen's release zip only when its SHA-256 matches the one pinned beside the version (a new version needs both).
  The zip is kept in a folder named after both, which is never changed once it exists, as jobs on the owner's Mac share it; each job copies the zip into its own temporary folder and checks the copy before unzipping it there, so a cache hit is checked too.
- Cache every download or build that CI repeats (tools, packages, build products, test fixtures), keyed by runner OS plus the hash of the lock file or tool version, with restore keys.
  Never cache signing or release outputs.
  A new cache is accepted after two runs where the second hits the cache, with both times in the PR.

### Signing

- Routine CI builds without signing.
  Entitlements and the hardened runtime are off in committed builds, because unsigned/ad-hoc test builds are killed by macOS if they claim iCloud; the cloud release workflow, `scripts/release_mac.sh` and `Local.xcconfig` turn them on.
- `release-ios-testflight.yml` defaults to an unsigned manual build.
  Tags and explicit `upload_testflight` runs sign and upload, while `verify_signing` alone signs and verifies without installing the ASC key or assigning testers.
  Signing requires `APPLE_TEAM_ID`, `IOS_DISTRIBUTION_CERTIFICATE`, `IOS_DISTRIBUTION_CERTIFICATE_PASSWORD`, `IOS_PROFILE_MOMENTS`, `IOS_PROFILE_MOMENTS_SHARE` and `IOS_PROFILE_MOMENTS_WIDGET`.
  Only upload and optional internal group assignment use `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8`.
  Default builds are the test app (`.dev`, "Moments 测试版", no iCloud).
- Names: every build is a test build unless the release path sets `MOMENTS_APP_NAME=Moments` (Mac) or `MOMENTS_PHONE_DISPLAY_NAME=Moments` (iPhone).
  A build phase of both apps runs `scripts/build_name.py stamp`: the Mac app is shown as "Moments 测试版 <version> (<commit count>)" while its file stays `Moments.app`, and both apps show the commit count in Settings through `ShownBuildNumber`.
  `CFBundleVersion` stays 1 in a test build, because `AppUpdates.startsUpdater` reads it to keep the updater off; identifiers, containers and library folders do not depend on the name.
  `scripts/build_name.py check-release` stops a release that carries the test name.
- Code reads the iCloud container from the Info.plist key `MomentsCloudKitContainerIdentifier`.
- The CloudKit schema the code needs is `macos/Config/CloudKitSchema.ckdb`, generated from `SyncSchema.swift` by `scripts/cloudkit_schema.py`; what the container's Production environment holds is `macos/Config/CloudKitSchema.deployed.ckdb`.
  Production only grows: a type or field can be added, never removed or retyped, and `linux.yml` fails when the needed schema drops or retypes anything deployed.
  A change to `SyncSchema.swift` regenerates the file and is imported into Development (CloudKit Console › Import Schema); it is deployed to Production with the owner's go-ahead, and `--mark-deployed` then updates the deployed file, before any build that writes it ships (`scripts/preflight.py` fails until then).
- `scripts/iphone_selfcheck.sh` installs the test app on the owner's iPhone and runs its self-check page (`MomentsPhone/Debug`): the Mac and the phone look up each other's photos by iCloud Photos identifier and time a new photo.
  Its files stay on the owner's Mac; only the numbers it prints may be noted elsewhere.

### Releases

- `release-mac.yml`: plain manual dispatch builds only the unsigned test app without secrets, explicit re-releases require the existing tag at HEAD, and release validation checks tag/version alignment across `Moments`, `MomentsPhone` and `MomentsMacWidgets` (including optional `workflow_dispatch` `release_tag`), required signing secrets (`APPLE_PROVISIONING_PROFILE` and `APPLE_MAC_WIDGET_PROVISIONING_PROFILE`) and, for a release, the release notes on Linux first; selects the newest non-beta Xcode 27.x, builds arm64 Release with Developer ID signing + Production CloudKit & App Group provisioning profiles (stamping embedded `.appex` extensions inside-out), verifies signature/entitlements (including `com.apple.security.device.audio-input`)/`NSMicrophoneUsageDescription`/icon/embedded `.appex` bundles/`check_app_archs.sh`/`check_date_symbols.sh`, packages and signs `Moments_macOS_arm64_<version>.dmg`, notarizes and staples the DMG, signs it for Sparkle with the `SPARKLE_ED_PRIVATE_KEY` secret and writes `appcast.xml` (`scripts/sparkle_appcast.py`: tag equals the app's version, signature checked against the app's `SUPublicEDKey`; a release without the secret or the notes fails), writes `Moments_macOS_arm64_<version>.dmg.sha256` and `BUILD-INFO.txt`, uploads them as a workflow artifact, and creates (draft) or updates the GitHub Release (attaching only `.dmg`, `.dmg.sha256` and `appcast.xml`, cleaning legacy `.zip`/`BUILD-INFO.txt` assets, and embedding `BUILD-INFO.txt` inside `docs/release-notes/<version>.md` notes).
- One-time invitation links need `com.apple.developer.icloud-extended-share-access`. When an app's entitlements file asks for it, both release workflows stop unless the profile allows it (`scripts/release_entitlements.py`, before the build) and the signed app carries it (before anything is published).
  Before a tag, check both stored profiles: the iPhone's in the `verify_signing` run, the Mac's with `release-mac.yml` and `verify_profile`, about a minute on Linux. A tag starts both releases, and the iPhone's does not wait for the Mac's.
- The invitation can go out as a picture whose code holds the one-time link (`InvitationCard`), drawn as one of six fixed cards the person chooses from (`InvitationCardStyle`). It names nobody, stays in memory only, and goes out only if its code reads back as exactly that link; otherwise the plain link is sent.
  Once `InvitationPage.address` names a web page, the code holds that page with only the link's token after `#`, which a browser never sends to the page's host, and the card's words change with it. It stays nil until the page is online and its button, the iCloud link itself, is tested on both devices.
- `release-mac.yml` with `verify_signing` rehearses a release by hand on any branch: the steps of a real one up to the stapled DMG, in a job whose token only reads. It makes no Release and no `appcast.xml`, and keeps no artifact, since anyone can download those of a public repository.
  With `notarize` on (the default) it sends the DMG to Apple, which needs the owner's go-ahead like any notarization; with it off it only signs. It does not try the Sparkle key.
- Both release workflows check with `scripts/release_symbols.py` that the archive holds the debug symbols of exactly this build, and keep them as an artifact of their own (`…-symbols-<attempt>`), before anything is published.
  The iPhone's also go to Apple inside the IPA (`uploadSymbols`).
- `release-ios-testflight.yml`: validates `MomentsPhone` and embedded iOS extensions (`MomentsPhoneWidgets`, `MomentsShareExtension`) version alignment and required secret presence on Linux first; selects the newest non-beta Xcode 27.x, defaults to an unsigned manual test build, signs `MomentsPhone` and its extensions for verification or upload using a saved Apple Distribution identity and three App Store profiles with production App Group `group.com.momentsphotomemory.Moments`, verifies signature/entitlements/icon/`NSMicrophoneUsageDescription`/`PrivacyInfo.xcprivacy`/`MomentsAppGroupIdentifier`/explicit activation rules on both the main app and every `PlugIns/*.appex`, uses ASC credentials to validate and upload the IPA via `altool` only for tags or explicit uploads, and optionally assigns only to an explicitly named internal group (`isInternalGroup === true`) via `scripts/asc_testflight.mjs`.
- `scripts/release_mac.sh` (`--dry-run` prints the plan) makes no Sparkle signature and no `appcast.xml`, so its DMG is for installing by hand only.
  `scripts/release_ios.sh` prints its plan with `--dry-run`; its `--upload` requires the owner's go-ahead.
- `SPARKLE_ED_PRIVATE_KEY` comes from the owner's login keychain (PR #581); without it the Mac release fails in `validate`, while the iPhone's TestFlight workflow for the same tag runs anyway.
- `python3 scripts/preflight.py` checks the commit to release (`--local-only` before pushing).
  It runs every repository Python check locally (auto-provisioning a cached `qa/preflight/.venv` with PyYAML when the system Python lacks it), runs the local Mac build and headless unit tests through `mac-ci-turn` (`MomentsCore` tests and Date operator check, XcodeGen, Debug build + `MomentsTests` + Date symbol check, Release build + `arm64` arch check + Date symbol check, `MomentsUITests` compile-only `build-for-testing`, and localization export + `scripts/check_localization.py`), and reads (read-only) the three active GitHub checks for that exact commit (`MomentsCore tests`, `Repository checks`, `Docs and design guard`).
  It never starts disabled GitHub Mac workflows (`macos.yml`, `ui-tests.yml`, `ios.yml`, `main-batch.yml`); real-window UI tests and visual tours run separately inside the headless Tart VM on the owner's Mac when needed.
  It writes `report.md` and `result.json` into `qa/preflight/<date>-<commit>` (gitignored; pass `--out` to choose another folder).
  `scripts/release_mac.sh` goes by the run's `result.json`: it stops unless the newest run under `qa/preflight/` (or the folder `--preflight` names) checked this very commit, ran every part and passed.
  `--force` releases anyway with a warning, which `BUILD-INFO.txt` records.
  Uncommitted changes always stop it.
  When a visual tour runs, a shot the tour could not reach shows as a red card and fails the tour: fix the tour or the app, never drop the stop.
  The visual overview has two images for the Mac and four for the iPhone, and both apps' approved lists are compared.
- `release-mac.yml` loads `docs/release-notes/<version>.md` automatically (with `BUILD-INFO.txt` appended in a collapsible block) as the GitHub Release body and attaches only `Moments_macOS_arm64_<version>.dmg`, `Moments_macOS_arm64_<version>.dmg.sha256` and `appcast.xml` when a `v*` tag is pushed or an explicit manual release selects a matching tag at the checked-out commit through `release_tag` or `create_release`.
