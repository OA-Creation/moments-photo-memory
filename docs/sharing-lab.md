# Sharing lab

The sharing lab runs Moments' whole two-person sharing flow with nobody at
either side: two macOS users on the owner's Mac are set aside for it, each
signed in to the Apple Account that plays one side and left logged in in the
background, and a script drives a development-signed debug build of Moments
in both. It replaces "send her the build, ask her to try it, relay what went
wrong" for everything except one final check with the real accounts.

## What runs where

| Part | Where | What |
|---|---|---|
| `SharingLabMailbox` (`macos/MomentsCore/Sources/MomentsCore/SharingLab/`) | the app, tested on Linux | the folder the script and the app talk through: `inbox/<n>.json` commands, `outbox/<n>.json` answers (named after the command's file), `hello.json` once the app listens |
| `SharingLabRemote` (`macos/Sources/Moments/Sharing/SharingLab.swift`, debug builds only) | the app in each test user | carries the commands out through the real `SharingController`, store and sync engine |
| `scripts/sharing_lab_helper.sh` | each test user, as a login agent | on request, starts Moments from the lab's build with an empty library, starts it again with its library as it is (`reopen`: the restore and offline steps, and `--push-wait`), quits it, or saves its log when the app cannot |
| `scripts/sharing_lab.py` | the owner's own user | builds the app, has both helpers start it, runs the scenario, writes the report |
| `/Users/Shared/MomentsLab` | shared | owned by the user that runs the lab: the build and the helper (writable by that user only), and one folder per side (mailbox, helper requests, log) that only that user and the side's test user can open |

The app's lab commands:

- `ping`, `snapshot`, `shareTrip`, `unshareTrip`, `writeMemory`, `renameTrip`, `stopSharing` and `wipeCloud`.
- `seed`: synthetic trips with real JPEG files.
- `seedOwnZone`: synthetic own-zone-only records attached to a seeded photo (`photo`, `person`, `personName`, `group`, `groupName`, `knownPlace`, `knownPlaceName`): a `Person`, a confirmed `FaceObservation` with a synthetic gradient crop and rendered avatar in `PersonAvatarFiles`, a `PeopleGroup`, a partner relation, and a `KnownPlaceBook` entry near 0,0.
- `fetchOwnPreview`: asks `SharingController.ownPreviewTransport` to fetch one photo's preview (`photo`) on demand from `moments-own-previews` and cache it in `SharedPreviewFiles`.
- `setFavorite`: marks or clears a photo's favorite flag (`photo`, `favorite` `true`/`false`).
- `deletePhoto`: removes a photo locally (`photo`), used to verify the iPhone write-back guard never deletes Mac photos in `moments-own`.
- `invite`: adds the partner to the share by the email address or phone number of their Apple Account, as the sharing panel does.
- `inviteByLink`: the one-time link the Invite button hands to any app, for an account nobody named (`SharingController.invitationLink`).
- `plainLink`: the share's own link with nobody added, which is what a chat app got from the system panel up to 1.2.0.
- `accept`: opens the link in code; CloudKit supports this "in-process" acceptance.
- `sync`: what the Sharing page's Sync now button does, nothing more.
  It reads the zone straight from CloudKit, at most every 15 seconds, then runs the engine's pass, because without a push the engine's own fetch asks the server nothing.
  The partner's page has no such button; her app reads the zone the same way when it comes to the front, which `sync` stands for there.
- `pass`: the sync pass any edit or arrival starts, which does not try at once while a full iCloud holds sending back.
- `leave`: `sendFirst` true is "Sync first, then leave"; without it, Leave as when nothing waits, or "Leave anyway".
- `leavePrompt`: how many changes pressing Leave would ask about, those not sent yet (`unsent`).
  On the owner's Mac it is the same count.
- `unsent`: what each running sync engine still has to send, own zone included and with or without a share: per zone how many of each kind of record, and the codes of that engine's last failed pass (never a record's name or content).
- `pretendOffline`: `offline` true or false, as if that Mac had no connection, since both lab users share one network.
  While on, its sync stops with the queue kept, and each iCloud step of leaving or ending the share fails the way CloudKit fails offline.
  Starting the app again ends it, too.
- `refuseExit`: iCloud refuses the next try to leave or end the share, as when it is busy, while syncing goes on as usual.
- `pretendStorageFull`: `full` true or false.
  While on, nothing is saved to CloudKit and each save is refused the way CloudKit refuses it when iCloud storage is full, and the sync engine forgets it.
  Everything after that is the app's own handling, and the log says the lab did it.
- `retryStorage`: what the app does when a full iCloud's wait is over, without the wait.
- `pretendBusy`: `busy` true or false.
  While on, nothing is saved to or deleted from CloudKit: each change is refused the way CloudKit refuses it when iCloud is busy (`serviceUnavailable`), and the sync engine forgets it, as for a full iCloud.
  What the page says and when the change goes are the app's own: while the page says to wait, the app tries a pass by itself after 30 seconds, then longer each time, up to every 5 minutes.
- `pretendAccount`: `state` `signedOut` or `real`.
  `signedOut` makes every account check answer signed out and runs the sync engine's `.accountChange(.signOut)` path (including its account-change handler).
  `real` ends the switch and runs a full account check as on `CKAccountChanged`.
- `resetLocalShareSettings`: optional `removeReceived` (`true` or `false`, default `false`).
  Stops and forgets local sync state and sharing settings without touching iCloud, removes previously received shared records when `removeReceived` is `true`, and runs a fresh account check so the app infers its sharing role from iCloud as a second device would.
- `pretendNewerFormat`: `format` (default one above the current format, at least the current format) is what this Mac's sync engine now reads and writes, as a newer app would.
  It writes its device entry and records in that format to the development zone, so the other Mac, still on the current format, stops syncing and shows "Update Moments to keep syncing".
  Debug builds only; starting the app again ends it.
- `stampUnknownField`: writes a string field outside `SyncSchema` (`field`, default `labUnknownField`, and `value`) straight onto a synced trip's CloudKit record (`trip`) in the development environment, and answers its new server `changeTag`.
- `readUnknownField`: reads that unknown string field (`field`, default `labUnknownField`) straight from the synced trip's CloudKit record (`trip`), along with its `overrideName` and server `changeTag`.
- `backup`: a backup of the library like the daily one; answers its folder name.
- `restoreBackup`: `backup` is that folder's name.
  It asks for its restore as Restore… in Settings does, short of starting the app again: the restore runs when the helper's `reopen` starts it.
- `saveLog`: the app's own log of the last minutes, into the mailbox's `logs/app.log`.
- `setCoupleRituals`: `enabled` `true` or `false` (debug builds only) toggles `CoupleRitualsFlag` override on `SharingController` without touching `UserDefaults`.
- `seedCoupleRituals`: seeds synthetic `MemoryStamp`, `TimeCapsule` (standalone, shared-photo, and private-photo), `MilestoneDate`, and `WishlistPlace` rows for `--scenario couple-rituals`.
- `setVoiceMemories`: `enabled` `true` or `false` (debug builds only) toggles `VoiceMemoriesFlag` override on `SharingController` without touching `UserDefaults`.
- `seedVoiceMemory`, `editVoiceTranscript`, `evictVoiceCache` and `fetchVoiceAudio`: seed synthetic AAC-LC `.m4a` voice memories, edit transcripts, evict `VoiceMemories/Cache/` files, and trigger on-demand `CKFetchRecordsOperation(desiredKeys: ["audio"])` re-fetches for `--scenario voice-memories`.
- `setDailyCircles`: `enabled` `true` or `false` (debug builds only) toggles `DailyCirclesFlag` override on `SharingController` for the lab's two test accounts without touching `UserDefaults`.
- `writeComment`: adds a synthetic `Comment` (`memory`, `text`, optional `id`) to an existing `Memory`.
- `createCircle`, `inviteCircle`, `leaveCircle` and `dissolveCircle`: drive `CircleSharingManager` for a `moments-circle-*` zone behind `DailyCirclesFlag` without touching `moments-shared`.
- `sendDailyMoment`: enqueues a synthetic gradient photo on `DailySendQueue` (`id`, `target` `couple` or `circle:<id>`, optional `remark`, `place`, `undoAfterMs` to undo inside the 5-second window, or `commitNow` to dispatch immediately).
- `seedDailyReply` and `seedDailyReaction`: insert synthetic `DailyReply` (`moment`, `text`, optional `id`) and `DailyReaction` (`moment`, `liked`) rows.
- `promoteDailyMoment`: calls `DailyPromotionService.promote` (`moment`, `chapterName` or `trip`, `allowOthers`) to keep a daily photo in a local chapter.
- `chapterZones`, `chapterTamper`, `chapterLeftovers` and `chapterPlant` (`SharingLabChapterProbe`): the lab's own look at chapters shared with friends (`moments-chapter-*`), which uses none of the app's sharing code.
  `chapterZones` reads every such zone this account can open, record by record: type, record name, field names, the texts of `name`, `text` and `mediaID`, what to know its picture by, and how many others are in it, never an account or a coordinate.
  `chapterTamper` changes (`text`) or deletes (`delete` `true`) one record (`chapter`, `record`) in a chapter somebody else shared, as iCloud lets every member do.
  `chapterLeftovers` searches by content for `texts` and `pictures` (as `chapterZones` gave them) everywhere the app keeps things: its library folder with the backups, its caches, films, preferences, the widgets' folder and the temporary folder (without other programs' `com.apple.*` there).
  A picture is also found when it was scaled or encoded again, by the colours of the lab's gradients; one cropped to a small part is not.
  It counts apart raw bytes in a database file (a freed page may keep them, so they don't show whether a row is left), copies in CloudKit's own cache, where `chapterZones` itself downloads pictures too, and files it could not read.
  `chapterPlant` (`kind` `picture`, `text` or `remove`) leaves such a file on purpose, so that a scenario can see its own check go red.
- `setPersonBinding` and `inspectOwnZoneBinding`: write a `PersonRecipientBinding` (`person`, `target`, `autoSend`) to `LocalDecision` and inspect CloudKit wire storage in `moments-own` (`OwnPeopleGroup`, keyed `ok-*` name, zero plaintext fields, zero copies in `moments-shared` or `moments-circle-*`).
- `phoneCreatePrivateChapter`, `phoneAddMediaToTrip`, `phoneRenameTrip` and `phoneLocalDeleteMedia` (require `-MomentsPhonePushOnly`): create chapters with rendered `SharedPreviewFiles` previews and explicit `notePhoneSave` wiring, add photos to an existing chapter, rename a chapter (refusing partner renames of a shared chapter's real title per Q3), and locally delete a photo to verify the `PhoneWriteRule` delete guard.
  Snapshots report only redacted daily-circle metadata and never expose remark text, reply text, member names, or sealed time-capsule text.

Every answer carries the app's status, with:

- `sync.catchingUp`: after a restore, until the whole shared zone has been fetched again and what the other person took out since the backup has left this Mac.
- `sync.needsUpdate`: the zone holds a sync format this build cannot read; syncing has stopped, with the queue kept, until an updated app opens the library.
- `restore`: the backup's date, or why the restore failed, once a launch carried one out.
- `exitProblem`: why the last try to leave or stop sharing left that Mac in the share: `offline`, `refused` or `unsent:<count>`.
- `offline`: the `pretendOffline` switch.
- `sync.trouble`: what the Sharing page says went wrong (`offline`, `busy`, `signedOut`, `notSavedHere` or `other`), or nothing.
  `sync.errorCode` holds the error's domain and code for diagnostics, never CloudKit's own words.
- `account`: `phase`, `accountProblem` (`offline`, `busy`, `other`, `restricted`, or nothing) and `engineRunning`.

The scenario:

1. Both signed in on the development environment; leftovers removed from iCloud, then both apps started again from an empty library and confirmed empty (an app that started before the wipe may already have fetched an earlier run's trips; `scenario` does not start them again and stops if a library is not empty); synthetic trips on both sides, with every trip's photo count checked.
2. Invite, accept in code, and the owner sees the partner joined.
3. The shared trip arrives with its previews; her memory reaches him and his reaches her.
4. Rename; stamp an unknown field onto the shared trip in CloudKit, fetch it, rename the trip again through the normal sync engine without writing that field, wait for her to see the new name, and confirm CloudKit kept the unknown field unchanged; a second trip shared, then unshared, and after one more read of the zone his Mac still holds that trip, its photos and the memory she wrote in it (iCloud may hand his own removals back), and shared once more it shows her memory on her Mac again, then unshared again; unshared trips and her own trips never cross.
5. Owner's second device: clears local sharing settings and sync state (`resetLocalShareSettings`) without touching iCloud or re-inviting, infers the owner role and shared trips from iCloud, keeps the zone intact, and exchanges memories both ways.
6. Partner's second device: clears local sharing settings, sync state and previously received shared trips (`resetLocalShareSettings removeReceived=true`) without touching iCloud or re-accepting an invitation, infers the participant role from iCloud, downloads the shared trip with previews and earlier memories, and exchanges new memories both ways while her own trip stays local.
7. His iCloud is "full": the memory he writes waits on his Mac and his page says so.
   Space comes back, but until the app's next try its own passes send nothing and she does not get it.
   Then the wait is over, and it reaches her with nobody pressing Sync now.
8. The same with a memory she writes (the shared trip uses his storage).
9. iCloud is busy while she writes: her page says so, with nothing to press, and the memory waits on her Mac while he syncs; the line stays while iCloud still refuses.
   Once it is free, nobody does anything on her Mac (the lab only reads her page): her app tries again by itself, the memory reaches him, and her page stops saying anything is wrong.
   Her next try may be up to 5 minutes off, so this wait is that much longer than the others.
10. He restores a backup made a moment before, with the second trip shared again for it, and sharing goes on by itself (waiting for both `sync.catchingUp` and `ownSync.catchingUp` to clear).
    What reached her after the backup stays with her and comes back to him (a memory he wrote, the shared trip's new name).
    The second trip, unshared after the backup, stays unshared.
    With `moments-own` active, a private trip renamed online after the backup (`lab-private`) also comes back from his own zone (newer iCloud copy wins over the backup), while an offline unsent rename (`lab-trip-2` renamed under `pretendOffline`) is undone by the restore; without `moments-own`, the private trip's rename is undone directly.
    Each then writes once more and the other gets it.
11. He signs out of iCloud (`pretendAccount signedOut`) and signs back in (`pretendAccount real`): his page turns to "Sign in to iCloud first" with no engine running, then returns to sharing with no trouble and nobody pressing Sync now, and each writes a memory the other receives through the fresh engine.
12. With no connection she writes, then tries to leave.
    Leave first names the change not sent yet, and neither "Sync first, then leave" nor "Leave anyway" leaves while offline: each says she needs a connection, and the memory still waits.
    Her app starts again, which ends the pretended offline: she is still in the share, and the memory reaches him from what her Mac kept on disk.
    She writes into her memory on a photo already in the zone (from step 10), so an app that lost its sync state would fetch the zone's copy over that line instead.
    Then iCloud refuses "Leave anyway" once: she stays, and her syncing goes on by itself, so the memory she writes next reaches him with nobody pressing Sync now.
13. She writes once more and at once chooses "Sync first, then leave": that memory reaches him, she is out, and her words stay with him.
14. Offline, stopping sharing changes nothing and says he needs a connection.
    Refused by iCloud it changes nothing either, and his syncing goes on: the memory he writes next is sent with nobody pressing Sync now.
    Then he stops sharing.
15. Before the cleanup deletes the zones, everything still waiting on either Mac is sent by the apps' own passes, own zones included; what stays unsent fails the run with its kinds of record and error codes.

Most steps sync both sides while they wait and record how long the other side took.
The full-iCloud and busy-iCloud steps, and the tries iCloud refuses in steps 12 and 14, never press Sync now on the Mac that wrote, so that nothing but the app's own passes sends the memory.
Two steps always start an app again, with its library as it is: the restore (his), because a restore runs at the next launch, as after Restore… in Settings, and the offline step (hers), so that only what her Mac kept on disk can send what she wrote offline.
With `--push-wait` above 0, a change from the other Mac that has not come within that long makes the lab reopen the app that should show it, once (see below); its detail, the notes and the result line then say so.
It is off by default, and the owner seeing the partner join never reopens.
When CloudKit refuses inviting, accepting or wiping for a reason that passes by itself (the network or the service: CKError 3, 4, 6, 7 or 23), the lab sends it again after the wait the error asks for (at least 5 s, at most 5 minutes), up to three times in all, as a person would press again; the step's detail (or, for the wipe at the end, a note) and the notes say so.
For this the app answers a failed accept with CloudKit's own error, and a wipe that cannot stop or leave the share (its zone already gone) forgets the share on that Mac.
Twice on 12-06 the owner's invitation failed this way ("Network Failure", NSURLErrorDomain -1005, "Retry after 3.0 seconds") while looking up the partner's account, as the owner's sync engine started its first fetch.

## Safety

- The lab exists only in debug builds and only with `-MomentsSharingLab
  <folder>`. It starts only in a macOS user that the helper's installer
  marked as set aside for the lab (or in a virtual Mac), and never in a build
  signed for CloudKit's production environment; otherwise the app writes why
  into `hello.json` and the run stops there. A debug build shares the release
  build's library folder, so the owner's own user, where the real library
  lives, never runs it. The installer refuses to run in the user that runs
  the lab and in an administrator.
- Before it starts or resets anything, the helper checks again, every time,
  that its user carries the installer's mark, is not an administrator and
  is not the user that owns the shared folder, and that nobody else can
  change the shared folder or the helper. Otherwise it does nothing and its
  heartbeat says why, which `status` and the first line of a run show. The
  library before that start is moved aside (one copy), not deleted; the
  two-person scenario starts each app twice, so the copy is then the library
  from before its wipe, not the last run's.
- Every step that reaches iCloud is refused unless the build is signed for
  CloudKit's **development** environment, so the lab never touches the
  production data the real app uses.
- No real iCloud account is ever filled to test a full iCloud, and no real
  service is made busy: the app pretends, in debug builds and only through
  the lab's mailbox.
- Photos are synthetic gradients with coordinates near 0,0. Nothing from the
  owner's library goes into the test users. In each test user, the account's
  iCloud Photos, iCloud Drive, Passwords and Find My are turned off: only app
  data (CloudKit) is used.
- The two test users are dedicated standard users isolated from any other
  Moments process (the legacy `macci` self-hosted CI runner user has been
  removed).
- The partner account's sign-in name is only in the local config file
  (`~/Moments-Builds.noindex/sharing-lab/config.json`, in a folder only that
  user can open), never in the repository. Every file a run writes (report,
  transcript, app logs, the copy in `results_copy`) and what it prints show
  it as `<redacted>`; the commands and the raw logs are removed from the
  shared folder at the end. Each app saves its own log; if it cannot, the
  helper reads the log by the lab app's process id, so no other copy of
  Moments is read.
- Each run starts from an empty library in each test user and wipes the
  development zone and share at the end. Whatever goes wrong, a report is
  written and both apps are quit.

To keep test builds out of Spotlight, the lab stages `Moments.app` in
`build.noindex` inside the shared folder. On a fresh launch each helper
removes the old `~/Applications/Moments.app` in its test account and runs
the new copy from `~/MomentsLab.noindex/Moments.app`.

## One-time setup (on the owner's Mac)

1. In the owner's own user: `python3 scripts/sharing_lab.py init`, then fill
   in the config's `partner.account` (the email address or phone number the
   partner side's Apple Account signs in with, which the owner side invites)
   and `team`. Then `python3 scripts/sharing_lab.py setup`, which makes the
   shared folder and prints one install line per test user. Both can run
   before the test users exist.
2. Two standard (not administrator) macOS users for the lab. The script
   finds them by the short names in the config's `owner.user` and
   `partner.user` (the template suggests `momentsowner` and
   `momentspartner`); a user made under another name only needs its short
   name there (`dscl . -list /Users` lists them), then `setup` again.
3. **The account's owner, once in each test user** (the only step that needs
   a person): sign in to that side's Apple Account; in iCloud settings turn
   off Photos, iCloud Drive, Passwords and Find My; open Terminal and paste
   the install line (`bash /Users/Shared/MomentsLab/helper.sh install owner`
   or `... partner`); switch back to the owner's own user without logging
   out.

   The owner side's test user may sign in to the same Apple Account as the
   owner's own user. People report that one account works in two macOS
   users on one Mac, but Apple does not promise it, and Find My can be on in
   only one of them: that is one more reason to turn it off in the test
   user. If iCloud misbehaves in either user, sign the test user out first.
4. `python3 scripts/sharing_lab.py status` lets both users into their
   folders and says whether both are ready.

The build is signed for development with the owner's developer team;
`-allowProvisioningUpdates` registers this Mac if it is not yet. The first
build may ask for keychain access to the signing key: choose Always Allow
once. After the Mac restarts, both test users have to be logged in again
(log in, then switch back); until then a run stops at its first line saying
which user is not logged in.

## Each run

```sh
python3 scripts/sharing_lab.py run            # build, start both apps, run, quit
python3 scripts/sharing_lab.py run --no-build # reuse the last build
python3 scripts/sharing_lab.py scenario       # apps already listening
python3 scripts/sharing_lab.py stop           # quit Moments in both test users
python3 scripts/sharing_lab.py crashes --minutes 600  # Moments' crash reports from both test users
```

`run --scenario friend-gate` measures what iCloud does when several people write in one zone, in a made-up zone (`moments-chapter-gate-*`) and with none of the app's sharing code (`SharingLabGateProbe`: `gateChapter`, `gateInvite`, `gateJoin`, `gateLeave`, `gateMe`, `gateRead`, `gateSave`, `gateRace`).
Is a save with an old tag refused, also for the gate record alone; can a request still land once the gate changed; does a read begun after a gate save show everything that landed before.
The first note of its summary says which facts hold; `rounds.json` holds iCloud's answers round by round, with what counted of each read.
`run --scenario friend-delete` asks, with the same commands, whether anything sent with an old tag brings a deleted word or gate back: an edit, alone or beside a current gate, an edit at the same moment as the deletion, and a creation sent twice.
`run --scenario friend-link` (macOS 26) asks what a link does for somebody nobody invited when the share lets people ask to join (`SharingLabRequestProbe`: `askChapter`, `askOpen`, `askAccess`, `askRequest`, `askList`, `askAnswer`, `askStop`): what is told and can be read before the owner answers, after a no, after a yes and after the end.
The share is saved before it is told that people may ask: `--requests-order fetched` (the default) sets that on the copy read after the first save, `saved` on the copy the save returned, `unsaved` before it. All three need `InProcessShareAccessRequests` in the entitlements: without it CloudKit ends the app.
Somebody who is not in may be told another name for the chapter's zone, so the probes know their chapter by the link and the name the owner's app gave together; they refuse every zone named as the app names its own, and say "zone name was the real one: yes/no", never the name.
The owner's name is empty then, and an empty name in a `CKRecordZone.ID` ends the app, so a zone ID is only made of names that `isUsable` passed. `--outsider-accept no` leaves out the try to accept from outside; "uninvited" then stays unclear.
Accepting such an emptied link is an invalid argument (12) to CloudKit itself: that counts as nothing to accept, not as iCloud's refusal, and the outsider also tries to read the chapter by its real zone and owner name, which the script hands over.
When an app ends in such a command, the step names what it was about to do.
`--friend-joins ask` lets the friend of `friend-gate`, `friend-delete`, `friend-caption` and `friend-many` in by asking and being approved instead of by an invitation to an address.
It opens the link in code; `run --scenario friend-tap` hands it to macOS in the partner's session instead (the helper's `openlink`, `open <link>`) and says whether Moments gets it, for somebody invited and for somebody who may only ask, and which programs show a new window.
Before that the helper takes other copies of Moments off that test user's own list of apps, watches that none starts, and puts them back after the last link; if macOS would still choose another copy it opens nothing.
What a tap inside a chat app or on an iPhone does, only a person can show.
Three more (`scripts/sharing_lab_friend_cases.py`), with the same probes:
`friend-leave`: after an approved requester leaves in the app, what the link says before it is accepted again and what stands in the starter's list, the return, and uploads held across it (`gateLeaveWhile`);
`friend-approve`: approving and removing together with a change of the person's record in one request, with either half old and with both current (`askHold`, `askTouch`, `askMixed`), and a removed person with the old link;
`friend-caption`: a word posted under a photo while the photo is deleted;
`friend-settings`: somebody stays in until a person has looked for the share in System Settings and, where possible, left there; meanwhile `/Users/Shared/MomentsLab/Click me.webloc` holds the link, to be double-clicked in the partner's user;
`friend-stop`: posts, an approval and a joining under way while the owner deletes the chapter's zone (`stopWhile`), then every held upload, answer and link again; when the yes itself already lets the person in, there is no joining to try and the step says so;
`friend-many`: 1, 30 and 60 made-up pictures of 400 to 800 KB with a word each in one request (`manySave`), given up on the way, and beside another person's writing. It sends and loads about 80 MB each way.
Two more (`scripts/sharing_lab_friend_next.py`):
`friend-again`: whether the share and a person's record name the zone's owner alike (as the placeholder or as the account's ID) after a first yes, after leaving and coming back, and after a removal and a new yes, and what iCloud does with both in one request (`spellLook`, `spellSend`). The result's last sentence says "SAME SPELLING"; a difference is an answer, not a fault;
`friend-engine`: a `CKSyncEngine` of the probe's own that names its zones as the library's engines do (`engineFetch`): is the deletion of a named chapter reported, does a chapter come completely that was left out before, and what does a named chapter do that does not exist yet. It syncs only when told, the app's engines also do so by themselves.

`scripts/photos_probe.py` asks another question, without Moments or its iCloud container: does a picture saved to Apple Photos keep its file name, a mark inside the file and its cloud ID on a second device, before and after an edit in Photos.
Its program (`scripts/photos_probe.swift`) runs in two test users that share one test account with iCloud Photos on, never the lab's owner side, and stops at the first picture it did not make.

Results go to `~/Moments-Builds.noindex/sharing-lab/results/<run>/`:

- `summary.md` (one line per step, with seconds; the first line is getting both users and apps ready), `report.json`, and `transcript.json` (every command and answer, and each `reopen` of an app);
- each app's log;
- what macOS logged for each test user's Moments (`<role>-system.log`), read by the user that runs the lab, since a test user may not read the system log.
  That needs an administrator; otherwise the file says why.
  macOS shows one build under the first path it saw it at, so both test users' copies log under one path: each file holds the lines of that app's own process IDs, which the app gives in every answer.
  An app that never answered gets both apps' lines, and its file says so;
- the pushes for Moments that reached each test user (`pushes.log`, from each user's `usernoted`), counted in the summary's notes;
- where an app's main thread was if it stopped answering for 3 seconds (`<role>-stuck.log`, named in the summary's notes);
- Moments' crash, hang and spin reports of the run from each test user (`<role>-crash-<name>`; only that user's helper can read them, and the summary's notes name them).

When an app is no longer running, the step waiting on it fails within about 20 seconds and says so, instead of waiting out its time; `crashes` fetches the reports of an earlier run.
Nothing opens in the owner's own user, so a run never takes over the screen; it still builds and runs two copies of Moments, so it runs when the owner is not using the Mac.
`build`, `run` and `scenario` keep the Mac awake while they last (`caffeinate`), and the lab app keeps it awake and out of App Nap while it listens; a MacBook still has to be on power with its lid open.

The lab starts when the app launches, not when its window appears: in a
test user's background session macOS sometimes restores Moments with no
window at all (`<role>-system.log` then shows "has no restoredWindow").
The lab needs no window, but what only the window starts (Apple Photos
catch-up, import and photo-stack setup) then does not run; none of the
scenario's steps uses it. `<role>-stuck.log` holds at most the first three
stalls, and a slow launch in the background session can be one of them.
If a run still stops at the first line because an app never started
listening, read `<role>-system.log` and `<role>-stuck.log`; a prompt may also
be waiting in that test user: switch to it once and look.

Left to itself, `CKSyncEngine` brings in a change from the other Mac by push: it fetches when a push comes, and when it starts without saved sync state (an invitation sent, a link accepted).
In the 12-06 run, after the partner's memory reached iCloud, the owner's app asked the engine to fetch (`fetchChanges`, as the lab's `sync` and the Sync now button do) every few seconds for five minutes; each time the engine logged "no zone IDs needing to be fetched, not fetching changes" and asked iCloud nothing.
The engine registers for pushes by itself (each test user's `usernoted` logs "registered push … cloudkit: true" when the app starts syncing).
In the 12-06 runs, pushes to the test users came from 3 seconds to over 15 minutes after the change reached iCloud, and one (the owner unsharing a trip) did not come within 5 minutes at all.
So Sync now reads the zone itself, as `sync` does: in the fourth 12-06 run every change arrived within 25 s, with one push to each test user in the whole run.
`--push-wait` (seconds) makes a step reopen Moments on that Mac after that long, with its library as it is, and wait `--wait` again.
In the third 12-06 run that did not help: neither reopened app's engine fetched any changes at launch (the owner's got the partner's memory from a push 4 minutes later, the partner's got nothing), probably because a test user's app never comes to the front.
So it is off by default (`--push-wait 0`), and a step fails when the change has not come within `--wait`.
Showing the partner joined is never helped by a reopen: while the owner's Mac waits for the partner, it reads the share after every fetch it asks the engine for, even one that asks iCloud nothing.
In the second 12-06 run the owner's Mac showed the partner joined 88 seconds after the invitation was accepted, with no push to the owner until about 9 minutes later.
Before a reopen the lab keeps the app's stall log and asks for its own log (`<role>-stuck-before-reopen-<n>.log`, `<role>-app-before-reopen-<n>.log`, which came back empty on 12-06); `<role>-system.log` holds both processes' lines.
`<n>` counts every reopen of the run, the restore and offline steps' too, while the summary's count of reopens is only those for a missed push.
When a step waiting for the other Mac fails, read that Mac's `<role>-app.log` for its `direct-read-…` lines first (`applied`, `caught-up`, `wait`, `failed`, `zone-gone`, `token-expired`), then `pushes.log` and the summary's notes: no push only means iCloud did not tell that Mac by itself.

`setup` (and each run) copies in the repository's helper, and a running
helper restarts itself when it changes, so nobody pastes the install line
again. A helper installed before helpers did that (`status` calls it an
older version) is restarted by the next run: it is asked to start the build,
and the build, seeing `restart-helper` in its mailbox, restarts the helper's
login agent. Only if that fails does the run ask for the install line to be
pasted again in that user.

## What the lab does not prove

These stay on the owner's final check with the real accounts:

- the release build (Developer ID) and CloudKit's production environment;
- the system sharing panel and clicking the link in Messages or Mail (the lab
  adds the participant and accepts in code, the documented in-process path);
- how quickly a change arrives through push alone, or on a Mac that someone uses: the lab syncs as Sync now does (which reads the zone without waiting for a push), reads the pushes' delay in the test users' background sessions (`pushes.log`) but not a signed-in user's, and its apps never come to the front;
- a really full iCloud: CloudKit's own refusal (whether `CKSyncEngine` keeps
  a refused change among its own pending changes: the lab has it forget the
  change, the stricter case), a send where only some saves fit (a preview
  with its file refused while small records go), both Macs refused at once,
  the waits themselves (10, 30, then 60 minutes) and the try at launch;
- a real loss of connection: the lab pretends one (that Mac's syncing stops, and each iCloud step of leaving or ending the share fails as CloudKit fails offline), so CloudKit's own offline and timeout errors, the engine sending again by itself once the network is back, and an answer lost on the way back after iCloud did take the step are not run;
- a restore by her, or on a new Mac, and photos taken out of the share after
  the backup (only his restore on his own Mac runs in the lab, and the lab
  has no way to add, move or delete a photo; `RestoreFromBackupSyncTests`
  covers both people's restores in the sync layer: words, her photos deleted
  or moved out after his backup, his photo moved out and a trip unshared
  after hers, tags and chapter rows taken off and words deleted after either
  backup, changes made while catching up, and a restore that stops partway;
  a backup carries no sharing settings to a new Mac), and her Mac asking
  after her restore whether the share is still there (only which answers end
  sharing is tested);
- really signing out of or back into iCloud, switching to another Apple Account, and the system's `CKAccountChanged` notification: the lab pretends sign-out and sign-in (`pretendAccount`) and only proves that the controller drops the forgotten engine, builds a fresh one when the account returns, and syncs both ways on real CloudKit;
- the real accounts' regions and settings, and two separate Macs.

Regions: Apple does not document whether CloudKit sharing works between every
pair of iCloud regions (iCloud in China mainland is operated separately). If
the lab's two accounts are in two different regions and a step fails only
there, try two accounts in one region before reading it as a bug in Moments.

## The invitation link (`invite-link`)

`scripts/sharing_lab.py run --scenario invite-link` checks the link itself, with the partner's account never given to the owner's app:

1. The share's plain link, with nobody added, is refused on her Mac.
2. The owner invites her by address, as 1.2.0 did, then makes a one-time link: the invitation by address ends, so only one person can join.
   Making the link again gives the same one, so an earlier message keeps working.
3. The owner opens his own link first: he stays the owner, nothing changes, and the link is not used up.
4. She opens it and joins, he sees it, and the shared trip arrives.
5. She leaves: once his app has seen it, the link she had used is refused, before he presses Invite.
   Then he makes a new link: it is another one and works, and hers stays refused.
   Up to 2691b8ab iCloud let her back in with the used link: a place someone left reads as waiting again (`acceptanceStatus` pending), only its `userIdentity` still names an account.
6. He stops sharing: she is out, and the link is refused.
7. Sharing again gives a different link, which works.

The link needs the entitlement `com.apple.developer.icloud-extended-share-access` with `InProcessOneTimeLinks` in the build.
A third account opening a link already used is not run (the lab has two accounts), nor is opening it from a chat app.

## Same-account Mac + iPhone (`own-zone-mac-iphone`)

`scripts/sharing_lab.py run --scenario own-zone-mac-iphone` (and `scenario --scenario own-zone-mac-iphone --iphone-mailbox <folder>`) runs the same-account own-zone flow alongside an optional partner side:

1. Mac and iPhone signed in on the same Apple Account (development environment) with `ownZoneActive` true.
2. Leftovers wiped across `moments-shared`, `moments-own` and `moments-own-previews`.
3. Mac seeds an unshared private trip (`lab-own-private`), a shared trip (`lab-own-shared`), and own-zone-only records (`seedOwnZone`: person with synthetic face crop and avatar, people group, and known place near 0,0).
4. Mac pushes encrypted records (`encryptedValues` + keyed HMAC `ok-*` record names) to `moments-own` and previews to `moments-own-previews`; iPhone pulls the unshared private trip, photos, person + avatar + face count, group and known place.
5. iPhone verifies 0 previews were bulk-downloaded up front, then calls `fetchOwnPreview` for one photo and caches only that photo's preview.
6. iPhone writes a personal memory and toggles a favorite on a private photo; both arrive back on Mac via `moments-own`.
7. iPhone deletes a Mac photo locally (`deletePhoto`) and syncs; Mac keeps the photo and trip intact (`PhoneWriteRule.Zone.own` delete guard).
8. With a partner side attached, Mac invites the partner to `lab-own-shared`; the partner receives only `lab-own-shared` with zero people, faces, people groups, known places or unshared private trips in `moments-shared`.

`tests/test_sharing_lab.py` (`OwnZoneMacIPhoneScenarioTests`) tests all eight steps and fault-injects plaintext leaks, non-HMAC record names, bulk preview downloads, dropped write-backs, propagated deletions and `moments-shared` leaks on Linux.

## Daily circles (`daily-circle`)

`scripts/sharing_lab.py run --scenario daily-circle` (and `scenario --scenario daily-circle`) runs the two-account daily-circles verification behind `DailyCirclesFlag` on the two lab test accounts:

1. Both accounts signed in on the development environment with `DailyCirclesFlag` on by default; leftovers wiped across `moments-shared`, `moments-own`, `moments-own-previews` and `moments-circle-*`.
2. The lab enables `DailyCirclesFlag` on its two test accounts (after the clean reset) and seeds the owner library with trips, photos, a memory, a comment, a person with face observation, a people group, a known place and a `PersonRecipientBinding`.
3. The owner creates `lab-circle-1` and invites the second account, which accepts via `SharingController.accept(_:)` while staying `notShared` (no partner share created).
4. The owner enqueues a daily moment (`lab-undo-1`) and undoes it within the 5-second `DailySendQueue` window; both sides sync and verify 0 records persisted or received.
5. The owner sends `lab-daily-1` with a reply and reaction, and the friend replies and reacts back; snapshots verify zero private or sealed text is exposed and the friend circle member holds 0 `Trip`, `MediaItem`, `Memory`, `Comment`, `Person`, `FaceObservation`, `PeopleGroup`, `KnownPlace` and `PersonRecipientBinding` records.
6. The friend promotes `lab-daily-1` into a new local chapter (`Lab Promoted Chapter`); after syncing both sides, the chapter stays in the promoter's own library and never shares back to the circle owner.
7. The friend leaves `lab-circle-1`, cleaning all `DailyCircle`, `DailyMoment`, `DailyReply` and `DailyReaction` rows for that circle while keeping the promoted chapter intact.
8. Both accounts establish a partner share (`lab-trip-1`), then the owner creates `lab-circle-2` and invites the partner; accepting `lab-circle-2`, syncing partner memories and circle dailies concurrently, and leaving `lab-circle-2` all leave the partner share intact.
9. `inspectOwnZoneBinding` verifies `PersonRecipientBinding` exists only in encrypted `moments-own` (`OwnPeopleGroup`, keyed `ok-*` record name, 0 plaintext fields, 0 copies in `moments-shared` or `moments-circle-*`) with 0 leaked bindings, people or faces on the partner side.
10. Owned circles are dissolved, `DailyCirclesFlag` is turned back off and cloud zones are wiped.

`tests/test_sharing_lab.py` (`DailyCircleScenarioTests`) tests all eleven steps on Linux with pure-Python fake devices and fault-injects 5-second undo leaks, friend-circle library/people leaks, promoted chapter share-back, incomplete leave cleanup, partner-share overwrite, plaintext/non-keyed/cross-zone `PersonRecipientBinding` leaks and unredacted snapshot text.

## iPhone sharing (`phone-share`)

`scripts/sharing_lab.py run --scenario phone-share` (and `scenario --scenario phone-share [--owner-mac-mailbox <folder>]`) verifies iPhone push-only sharing (`-MomentsPhonePushOnly`) across Owner-iPhone, Owner-Mac (switched via `sharing_lab_helper.sh` profiles on the owner test user), and Partner-iPhone on CloudKit Development:

1. Owner-iPhone (`phonePushOnly=true`) creates `lab-phone-shared` (with photos, previews, and a memory) and `lab-phone-private` (with photos and previews), then shares only `lab-phone-shared`.
2. Partner-iPhone (`phonePushOnly=true`) accepts and receives `lab-phone-shared` with previews and the memory, and 0 copies of `lab-phone-private`.
3. Partner-iPhone attempting `phoneRenameTrip` on `lab-phone-shared` is refused (Q3: owner alone renames a shared chapter's real title; PS-6 adds private partner aliases in `moments-own`); Owner-iPhone renames `lab-phone-shared` and adds a 3rd photo with preview, which reaches Partner-iPhone.
4. Owner-Mac (`phonePushOnly=false`) syncs `moments-own` and `moments-shared`, fetches `lab-phone-private`'s own preview on demand from `moments-own-previews`, and runs `reconcile` without deleting `lab-phone-shared` from `moments-shared`.
5. Owner-iPhone unshares `lab-phone-shared`: Partner-iPhone loses it, both owner devices keep it locally, and Owner-Mac's `reconcile` adopts the updated `ownerSharingScope` and never re-pushes it.
6. Owner-iPhone deletes `lab-phone-private-p1` locally; Owner-Mac and `moments-own` keep the photo intact.
7. Owner-iPhone re-shares `lab-phone-shared`; Partner-iPhone writes a memory offline (`unsentChanges >= 1`), both offline `leave` modes are refused, then online `leave(sendFirst=true)` delivers the memory to Owner-iPhone and clears Partner-iPhone's received data.
8. Partner-iPhone rejoins, then Owner-iPhone calls `stopSharing`: `moments-shared` is destroyed, Partner-iPhone clears received data, and both owner devices keep local chapters and `moments-own` intact.

`tests/test_sharing_lab.py` (`PhoneShareScenarioTests`) tests all eleven steps with pure-Python fake devices, profile switching, and fault injection on Linux.
