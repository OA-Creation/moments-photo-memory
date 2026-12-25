---
paths:
  - "macos/Sources/MomentsPhone/**"
  - "macos/Sources/MomentsShareExtension/**"
  - "macos/Sources/MomentsWidgets/**"
  - "macos/MomentsCore/**"
  - "macos/Tests/MomentsPhoneTests/**"
  - "macos/Tests/MomentsPhoneUITests/**"
  - "macos/Sources/Moments/**/*.swift"
  - "macos/ios-shared-sources.txt"
  - "macos/project.yml"
  - "docs/design/approved/iphone-*.md"
  - ".github/workflows/ios.yml"
---

# iPhone

- Before merging a PR that changes `macos/MomentsCore/`, a file listed in `macos/ios-shared-sources.txt`, or a source in `macos/Sources/MomentsPhone/`, run `mac-ci-turn --build scripts/check_ios_shared.sh --build`.
  `scripts/check_ios_shared.sh --needed` prints whether the diff from the local `origin/main` needs it (fetch first).
- One code base, two sets of pages: new code goes into the package if it can be pure logic, into a shared file if it needs the store or the system, and into a page only if it is layout.
  iPhone pages never read or write the store, iCloud or Photos, hold business rules, define colour values or show text the String Catalog lacks; when the shared layer lacks something, it is extended for both apps.
- **The iPhone only pushes (stages 1 and 2 of the iPhone plan).** Every zone it syncs must follow `PhoneWriteRule` through `PhoneSyncWriter`: it sends only its person's own words and choices, and deletes only what its person deleted by hand; a guest's phone also takes back the guest's own photos made private.
  It never works out what is shared and never reads a difference between its library and a zone as a deletion, so a record missing on the phone stays in the zone.
  The rest of the rule: "What the iPhone may write" in `docs/architecture.md`.
- iPhone code is clean from its first line: it never goes on `scripts/design_baseline.json`, and the iPhone's own components live in its `Design/` folder.
- iPhone UI tests go in macos/Tests/MomentsPhoneUITests/, on `PhoneUITestCase` (an in-memory library in a synthetic state, `-MomentsPhoneScenario`, and a page link, `-MomentsPhoneOpen`); tour stops go in `<Page>TourUITests.swift` on `PhoneTourCase`, with a group number of its own.
  Keep each to a launch or two.

## Who changes what

- **iPhone work is split by folder.** A page thread changes only its page's folder in the iPhone app, its own test and tour files, and its `docs/design/approved/iphone-<page>.md`.
  Everything else has one owner thread at a time, asked through the coordinator: the iPhone app's `App/` folder and the iPhone part of `macos/project.yml`; its `Design/` folder, the colour pairs in `Paper.swift` and the iPhone section of `docs/design/ui.md`; the package's `Sync/`, the app's `Sharing/`, `SyncSchema.swift` and the CloudKit schema; the iPhone test targets, their tour framework and the iPhone workflow; `PhotoReplica.swift` and `ReplicaRecords.swift`.
