## Problem

An owner Mac could register a pending save after its photo moved outside the selection. A live lookup could then send newly private words. A restored queue could also send before the first selection pass. Both orders bypassed the trip resolver.

## Design

- Require an owner decision at registration and batch construction. Hold valid saves while undecided and keep deletes flowing. A fetch can establish a base but cannot select a trip. Partial restore decisions stay separate from the first complete exit comparison.
- Capture live scope links on key-only passes and use the existing snapshot ancestry checks, including reverse witnesses and revision parents. Track dependencies of a directly added photo in the exit diff. A fetched partner photo can anchor new words only through its unchanged path to a chosen trip.
- Invalidate the Mac decision on selection changes and synchronously on external SwiftData saves. Exclude engine contexts, keep notifications awaiting main-actor delivery closed, reject obsolete passes and recheck at CloudKit handoff. The normal fresh reconcile mirrors the pending names and schedules sending. Reuse the same snapshot preparation after a restore to keep the engine inside the repository file-size guard.
- No wire, schema or queue format changes.

## Verification

New synthetic tests in `OwnerScopeDecisionTests` cover both orders at registration, batch and server, a first inclusive decision on restart, a revision after its photo moves, invalidation with a concurrent delete, lost acknowledgement before first resolved exit, and a directly added photo with a two-level place chain under acknowledgement and echo. `SyncScaleStep2Tests.testOwnerScopeInvalidationStopsRegistrationAndEncodingUntilFreshPass` exercises both Mac engine paths with a temporary store.

Full local runs at `bc9b8b762712a1c18a79f281fef4948094a5a290` in one `mac-ci-turn --build` job, with no live services used for these probes

- `swift test --package-path macos/MomentsCore --scratch-path "$PWD/local-data/core.noindex" -j 5` passed. XCTest reported 2,436 tests with 2 skipped and zero failures. Swift Testing passed all 54 cases. The skipped cases are the offline scoreboard and sample writer.
- From `macos`, `xcodegen generate` then `xcodebuild -project Moments.xcodeproj -scheme Moments -configuration DebugUnitTests -destination 'platform=macOS' -derivedDataPath "$PWD/../local-data/mac.noindex" -jobs 5 CODE_SIGNING_ALLOWED=NO -only-testing:MomentsTests test` passed. The target reported 2,548 tests with 8 opt-in measurement tests skipped and zero failures.
- Privacy, high-risk markers, docs, design, tour, mockups and whitespace checks passed. This is high-risk sync code. Independent review, Tart UI verification and GitHub checks remain with the coordinator.

## Existing test changes

All original assertions remain. Test-specific setup changes follow.

- `CircleSyncSchemaAndWireTests.testMacSelectedTripsUpdateSharedKeysPreservesCoupleDailyAndJoinSharedSetQueuesNewDaily` checks a reply through its daily moment ID, as the live membership predicate does.
- The `FourDeviceSyncModelTests` ZoneLink fixture, `TwoOrganizingDevicesModelTests` OrganizingDevice fixture and both ends of `OwnZoneScaleTests.testTheWholeOwnZoneOnTheInMemoryServer` now identify their own zone explicitly. Their private database previously defaulted to the shared space.
- `OutboundSnapshotTests.testUnauthorizedPayloadDoesNotDiscardANewerDelete` explicitly selects the isolated memory under whole-library scope so the live lookup still triggers the competing delete.
- `PartnerPhotoOwnershipTests.testAMergeQueuedBeforeQuittingStillGoesOutAfterARelaunch` verifies the new hold after fetch, then resolves the existing selection before sending the merge.
- The `SyncEchoTests` device helper selects the fixture library for `testAnEchoOfThisDevicesOwnSaveReadsAndWritesNothing`, `testAnEditMadeBeforeTheEchoArrivesStillGoesOut` and `testAChangeFromTheOtherDeviceIsStillApplied` so each starts with a real upload.
- `SyncResilienceW1Tests.testSaveFailedBecauseRecordIsGonePreservesUnsyncedAuthoredTextAsLocalRevision` selects the whole fixture on both Macs, including the standalone place note. `testMemoryRevisionAnchoredToCommentIsIncludedInSharingScopeAndSyncs` selects the fetched chain on the laptop before its conflict.
- `SyncScaleStep1Tests` resolves the trips before measuring queue writes in `testPendingDirtyZeroIdleWritesAndZeroThrottleForMutations`, `testTenThousandSaveDrainThrottleReducesWritesByAtLeast85Percent` and `testCrashInsideThrottleWindowNeverLosesPendingOrReplaysDelete`, including the extra trip and reopened queue. `testFlagOffIsByteAndCallIdenticalToMain` and `testBaseEntryRecordChangeTagBidirectionalJSONAndCoordinatorPassthrough` select the trip whose save exercises tag handling. `testComparableDigestMatchesComparableAndHandlesOldBaseFilesAndInvalidation` selects the isolated photo under whole-library scope. `testPendingRecordNamesMatchesOutgoingBatchWithZeroLocalLookups` and `testPendingRecordNamesEdgeCasesZeroLocalLookups` supply an explicit whole-library decision before counting lookups. Selected-trip registration checks live ancestry.
- `SyncSnapshotAndOfflineEdgeTests.testOfflineBacklogPersistsAcrossRelaunchAndCatchesUpInOnePass` and `SyncSnapshotAndBatchLinkEdgeTests.testOfflineBacklogCatchUpUpdatesIncrementalSnapshotAndLinksBatchInOnePass` restore the selected trip after checking queue persistence.
- `TwoPersonSyncTests` resolves t1 on the second Mac in the shared conflict revision helper (`testSharedConflictRevisionReachesPartnerOnSamePass` and `testSharedConflictRevisionStaysPrivateWhenParentLeavesBeforeSend`), `testOfflineEditsOnTheOwnersTwoMacsKeepBothTexts`, `testAnOfflineEditDoesNotBringBackADeletedRecord` and `testOfflineChangesWaitAndSurviveARelaunch`. Each needs a real second-device send.
- `VoiceMemorySyncTests.testCoordinatorFlagGateMergeAndZeroArrivals` selects the standalone photo and voice under whole-library scope when enabled. `VoiceSyncCodingTests.testConflictMergeAfterEvictionNeverPutsAudioInChangedKeysAndKeepsServerAsset` and `testSendRefusedForMissingAudioDoesNotLoopDoesNotBlockSiblingsAndRecoversOnceFileArrives` resolve the voice-enabled trip on the shared side before the first upload.
- `DailySendQueueUndoTests.testAfterFiveSecondsEnqueuesScrubbedPreviewIntoExactZoneSlot` and `testMultiRecipientFanOutDispatchesDistinctMomentsToEachZoneSlot` give the Mac an initial empty trip selection before explicit couple posts.
- `OwnZoneEngineTests` uses whole-library scope for the standalone memory in `testManualSyncVerifiesOwnerExitBeforeEmptyPageRenewsCooldown` and `testManualSyncVerifiesOwnerExitAtFirstOpenGateAfterRecentRead`. The fixture intentionally has no parent photo.

- `SyncScaleStep2Tests.testBuildBatchSavesOwnersChoicesCorrectionWhenOutgoingIsEmpty` runs twice. Whole-library mode retains the original registration and zero-lookup assertions. Selected trips require a live lookup and no stale registration. Both verify the same persisted reversion and empty outgoing batch.

## Limits

A restart before the first resolved exit loses in-memory dispatch evidence. The selection check blocks later private text even after delayed fetch. Proving that a previous first write landed and safely removing that server copy requires durable dispatch evidence before transport. That separate persistence and recovery change remains a follow-up. No live CloudKit or personal library was used.

Mockups-not-affected: Sync authorization and synthetic tests only.

## Review round 1

- Fetch merge protection is now independent of outbound authorization. An unqueued local edit, including a changed restored copy, remains available to merge when the owner scope gate is closed. The incoming server text is retained as a local revision and neither row nor revision is eligible for the wire until a later inclusive resolution.
- Owner reconciliation now uses a non-resetting deadline so continuous saves cannot postpone a queued share indefinitely. Selection invalidation is narrowed for face/person rows, unrelated memory rows and unrelated memory revisions. Unknown changes and potentially structural changes still close the gate.
- Added `OwnerScopeDecisionTests.testFetchMergesUnqueuedEditWhenScopeGateRejectsUpload` for the stale-gate fetch path. The existing owner-scope tests continue to cover registration, batch and wire isolation.
- The temporary-store controller regression for a real save notification, reopen, and sustained real batch requests is still to be added and verified. Existing test changes from the original implementation remain justified as listed above.
- The full MomentsCore and MomentsTests run for this review round is pending. The prior round's suites passed at the earlier commit and do not verify these changes.
- The restart-before-first-resolved-exit durability limit remains unchanged. Durable proof that an initial write landed is separate from preventing subsequent private text from leaving the device.
