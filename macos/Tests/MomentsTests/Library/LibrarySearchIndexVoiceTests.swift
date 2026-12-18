import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable unit tests for V14-6b voice transcript indexing in `LibrarySearchIndex`:
/// flag gating, edit re-indexing + translation cache invalidation, and blind-box masking.
@MainActor
final class LibrarySearchIndexVoiceTests: XCTestCase {
    private var container: ModelContainer?
    private var tempRoot: URL!
    private var previousVoiceOverride: Any?
    private var previousRitualsOverride: Any?

    override func setUp() async throws {
        previousVoiceOverride = UserDefaults.standard.object(forKey: VoiceMemoriesFlag.defaultsKey)
        previousRitualsOverride = UserDefaults.standard.object(forKey: CoupleRitualsFlag.defaultsKey)
        LibrarySearchIndex.reset()
        TranslationSearchFeeder.shared.resetForTests()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Moments-VoiceSearchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        TranslationSearchFeeder.shared.resetForTests()
        await LibrarySearchIndex.resetAndWaitForReadsForTests()
        if let previousVoiceOverride {
            UserDefaults.standard.set(previousVoiceOverride, forKey: VoiceMemoriesFlag.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VoiceMemoriesFlag.defaultsKey)
        }
        if let previousRitualsOverride {
            UserDefaults.standard.set(previousRitualsOverride, forKey: CoupleRitualsFlag.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: CoupleRitualsFlag.defaultsKey)
        }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        container = nil
    }

    private struct Fixture { let store: LibraryStore; let context: ModelContext }

    private func makeFixture() throws -> Fixture {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let day1 = Date(timeIntervalSince1970: 1_781_517_600)
        let p1 = MediaItem(id: "voice-p1", captureDate: day1, localDayKey: "2026-06-15")
        let p2 = MediaItem(id: "voice-p2", captureDate: day1.addingTimeInterval(60), localDayKey: "2026-06-15")
        let p3 = MediaItem(id: "voice-p3", captureDate: day1.addingTimeInterval(120), localDayKey: "2026-06-15")
        context.insert(p1); context.insert(p2); context.insert(p3)
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        return Fixture(store: store, context: context)
    }

    private func makeVoice(
        id: String,
        mediaID: String,
        authorAccountID: String = MomentsAccount.localID,
        transcript: String?
    ) -> VoiceMemory {
        VoiceMemory(
            id: id,
            mediaID: mediaID,
            authorAccountID: authorAccountID,
            durationSeconds: 12.0,
            byteCount: 48_000,
            audioSHA256: String(repeating: "a", count: 64),
            transcript: transcript,
            transcriptStatusRaw: transcript == nil ? VoiceTranscriptState.ambient.rawValue : VoiceTranscriptState.ready.rawValue
        )
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func found(_ query: String, in fixture: Fixture) -> [String] {
        let calendar = utcCalendar()
        let matches = LibrarySearchIndex.matchingIDs(
            query: query, store: fixture.store, people: [], personIndex: [:], context: fixture.context, calendar: calendar
        )
        return LibraryFilterEngine.filteredItems(fixture.store.items, by: LibraryFilterCriteria(searchText: query), calendar: calendar, searchMatches: matches)
            .map(\.id).sorted()
    }

    private func matchResult(_ query: String, in fixture: Fixture) -> LibrarySearchIndex.SearchMatchResult? {
        LibrarySearchIndex.matchingResult(
            query: query, store: fixture.store, people: [], personIndex: [:], context: fixture.context, calendar: utcCalendar()
        )
    }

    func testVoiceTranscriptSearchGatedOnFlagAndUnchangedWhenFlagOff() throws {
        let fixture = try makeFixture()
        let typed = Memory(id: "m-typed", text: "Morning coffee on the terrace.", author: .me, mediaItem: fixture.store.liveItem(id: "voice-p1"))
        fixture.context.insert(typed)
        try fixture.context.save()

        VoiceMemoriesFlag.setEnabled(false)
        let baselineResult = matchResult("coffee", in: fixture)
        XCTAssertEqual(baselineResult?.ids, ["voice-p1"])

        // Add own, partner, ambient (nil), and whitespace voice rows.
        fixture.context.insert(makeVoice(id: "v-own", mediaID: "voice-p1", transcript: "Seagulls circled the lighthouse."))
        fixture.context.insert(makeVoice(id: "v-partner", mediaID: "voice-p2", authorAccountID: "partner-1", transcript: "Abendwind am alten Steg."))
        fixture.context.insert(makeVoice(id: "v-ambient", mediaID: "voice-p3", transcript: nil))
        fixture.context.insert(makeVoice(id: "v-blank", mediaID: "voice-p3", transcript: "   \n  "))
        try fixture.context.save()

        // Flag off: zero voice transcript hits and baseline scores are byte-identical.
        LibrarySearchIndex.reset()
        XCTAssertEqual(matchResult("coffee", in: fixture), baselineResult)
        XCTAssertEqual(found("lighthouse", in: fixture), [])
        XCTAssertEqual(found("Abendwind", in: fixture), [])

        // Flip flag on without resetting: both own and unmasked partner transcripts are immediately searchable.
        VoiceMemoriesFlag.setEnabled(true)
        XCTAssertEqual(found("lighthouse", in: fixture), ["voice-p1"])
        XCTAssertEqual(found("Abendwind", in: fixture), ["voice-p2"])
        XCTAssertEqual(found("coffee", in: fixture), ["voice-p1"])

        // Flip flag back off without resetting: voice hits disappear immediately.
        VoiceMemoriesFlag.setEnabled(false)
        XCTAssertEqual(found("lighthouse", in: fixture), [])
        XCTAssertEqual(found("Abendwind", in: fixture), [])
    }

    func testEditingVoiceTranscriptReindexesAndInvalidatesOldCachedTranslation() throws {
        VoiceMemoriesFlag.setEnabled(true)
        let fixture = try makeFixture()
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("cache", isDirectory: true))
        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)

        let original = "  Frische Brezeln am Bodensee.  "
        let edited = "Goldener Sonnenuntergang am Hafen."
        let voice = makeVoice(id: "v-edit", mediaID: "voice-p2", authorAccountID: "partner-1", transcript: nil)
        let otherVoice = makeVoice(id: "v-other", mediaID: "voice-p1", transcript: "Unrelated steady transcript.")
        fixture.context.insert(voice)
        fixture.context.insert(otherVoice)
        try fixture.context.save()

        // Pending (nil) transcript indexes nothing yet.
        XCTAssertEqual(found("Brezeln", in: fixture), [])
        LibrarySearchIndex.finishReading()

        // Populate transcript with leading/trailing whitespace + store translation under raw text.
        voice.transcript = original
        try fixture.context.save()
        cache.store(
            result: TranslationResult(
                id: "tr-1", translatedText: "博登湖边的新鲜扭结面包。",
                sourceLanguage: .german, targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity, providerDisplayName: "Apple"
            ),
            sourceText: original
        )

        XCTAssertEqual(found("Brezeln", in: fixture), ["voice-p2"])
        XCTAssertEqual(found("扭结面包", in: fixture), ["voice-p2"])

        // Edit transcript -> incremental single-row re-index (no full-table re-read),
        // drops old words AND old cached translation.
        let rowsBeforeEdit = LibrarySearchIndex.writtenRowsRead
        voice.transcript = edited
        try fixture.context.save()

        XCTAssertEqual(found("Brezeln", in: fixture), [])
        XCTAssertEqual(LibrarySearchIndex.writtenRowsRead - rowsBeforeEdit, 1, "Single transcript edit must incrementally re-read only 1 written row")
        XCTAssertEqual(found("扭结面包", in: fixture), [], "Old cached translation must no longer match after transcript edit")
        XCTAssertEqual(found("Sonnenuntergang", in: fixture), ["voice-p2"])
        XCTAssertNil(cache.bestEntry(sourceText: edited, targetLanguage: .chineseSimplified), "Edited transcript must miss old translation cache key")

        // Storing a new translation for the edited transcript immediately indexes it.
        cache.store(
            result: TranslationResult(
                id: "tr-2", translatedText: "港口的金色日落。",
                sourceLanguage: .german, targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity, providerDisplayName: "Apple"
            ),
            sourceText: edited
        )
        XCTAssertEqual(found("金色日落", in: fixture), ["voice-p2"])
        XCTAssertEqual(found("扭结面包", in: fixture), [])

        // Clearing transcript removes both original and translated hits.
        voice.transcript = nil
        try fixture.context.save()
        XCTAssertEqual(found("Sonnenuntergang", in: fixture), [])
        XCTAssertEqual(found("金色日落", in: fixture), [])
    }

    func testSealedPartnerVoiceTranscriptIsMaskedInSearchUntilViewerWritesOrPartnerUnseals() async throws {
        VoiceMemoriesFlag.setEnabled(true)
        CoupleRitualsFlag.setEnabled(true)
        let fixture = try makeFixture()
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("sealed-cache", isDirectory: true))
        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        let photo = try XCTUnwrap(fixture.store.liveItem(id: "voice-p1"))

        let sealedPartnerMemory = Memory(
            id: "m-sealed", text: "SealedPartnerWrittenSpoiler",
            author: .partner, authorAccountID: "partner-1",
            mediaItem: photo, sealedUntilBothWritten: true
        )
        let partnerVoice = makeVoice(id: "v-sealed-partner", mediaID: photo.id, authorAccountID: "partner-1", transcript: "SecretPartnerVoiceProposal")
        let ownVoice = makeVoice(id: "v-own-same", mediaID: photo.id, authorAccountID: MomentsAccount.localID, transcript: "MyOwnVisibleVoiceNote")
        fixture.context.insert(sealedPartnerMemory)
        fixture.context.insert(partnerVoice)
        fixture.context.insert(ownVoice)
        try fixture.context.save()

        cache.store(
            result: TranslationResult(
                id: "tr-sealed-voice", translatedText: "未拆盲盒语音秘密译文",
                sourceLanguage: .english, targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity, providerDisplayName: "Apple"
            ),
            sourceText: "SecretPartnerVoiceProposal"
        )

        // Off-main warmUp path must also mask sealed partner voice transcript and its cached translation.
        await LibrarySearchIndex.warmUpNowForTests(store: fixture.store, people: [], context: fixture.context, calendar: utcCalendar())
        XCTAssertEqual(found("SecretPartnerVoiceProposal", in: fixture), [])
        XCTAssertEqual(found("未拆盲盒语音秘密译文", in: fixture), [])
        XCTAssertEqual(found("MyOwnVisibleVoiceNote", in: fixture), ["voice-p1"])
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(found("SecretPartnerVoiceProposal", in: fixture), [])
        XCTAssertEqual(found("未拆盲盒语音秘密译文", in: fixture), [])
        XCTAssertEqual(found("MyOwnVisibleVoiceNote", in: fixture), ["voice-p1"])

        // Viewer saves own written memory -> partner voice transcript and cached translation unlock immediately.
        let ownMemory = Memory(id: "m-own-unlock", text: "MyOwnUnlockingText", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        fixture.context.insert(ownMemory)
        try fixture.context.save()
        XCTAssertEqual(found("SecretPartnerVoiceProposal", in: fixture), ["voice-p1"])
        XCTAssertEqual(found("未拆盲盒语音秘密译文", in: fixture), ["voice-p1"])

        // Deleting viewer's own memory immediately re-masks the partner voice transcript and its translation.
        fixture.context.delete(ownMemory)
        try fixture.context.save()
        XCTAssertEqual(found("SecretPartnerVoiceProposal", in: fixture), [])
        XCTAssertEqual(found("未拆盲盒语音秘密译文", in: fixture), [])

        // Partner unsealing their memory makes their voice transcript and translation searchable again.
        sealedPartnerMemory.sealedUntilBothWritten = false
        try fixture.context.save()
        XCTAssertEqual(found("SecretPartnerVoiceProposal", in: fixture), ["voice-p1"])
        XCTAssertEqual(found("未拆盲盒语音秘密译文", in: fixture), ["voice-p1"])
    }
}
