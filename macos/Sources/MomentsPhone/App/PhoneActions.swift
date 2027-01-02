import AVFoundation
import CryptoKit
import Foundation
import MomentsCore
import Observation
@preconcurrency import Photos
import SwiftData
import UIKit

/// One reply under a memory, as plain values for iPhone pages (which never
/// read SwiftData models directly).
struct PhoneComment: Identifiable, Equatable, Sendable {
    let id: String
    let memoryID: String
    let parentCommentID: String?
    let text: String
    let isOwn: Bool
    let createdAt: Date
    let updatedAt: Date

    init(
        id: String,
        memoryID: String,
        parentCommentID: String?,
        text: String,
        isOwn: Bool,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.memoryID = memoryID
        self.parentCommentID = parentCommentID
        self.text = text
        self.isOwn = isOwn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(_ comment: Comment) {
        id = comment.id
        memoryID = comment.memoryID
        parentCommentID = comment.parentCommentID
        text = comment.text
        isOwn = AuthorNames.isLocal(comment.authorAccountID)
        createdAt = comment.createdAt
        updatedAt = comment.updatedAt
    }
}

/// One comment and every reply under it, oldest first. Mirrors the Mac's
/// `CommentThreads` rule so replies stay one step in even when an
/// intermediate comment is missing.
struct PhoneCommentThread: Identifiable, Equatable, Sendable {
    let root: PhoneComment
    let replies: [PhoneComment]
    var id: String { root.id }

    static func threads(_ comments: [PhoneComment]) -> [PhoneCommentThread] {
        let byID: [String: PhoneComment] = Dictionary(
            comments.map { (comment: PhoneComment) -> (String, PhoneComment) in (comment.id, comment) },
            uniquingKeysWith: { (first: PhoneComment, _: PhoneComment) -> PhoneComment in first }
        )
        func rootID(of comment: PhoneComment) -> String {
            var current: PhoneComment = comment
            var seen: Set<String> = [comment.id]
            while let parentID = current.parentCommentID, let parent = byID[parentID], seen.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }
        let ordered: [PhoneComment] = comments.sorted { (lhs: PhoneComment, rhs: PhoneComment) -> Bool in
            (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
        }
        var repliesByRoot: [String: [PhoneComment]] = [:]
        var roots: [PhoneComment] = []
        for comment in ordered {
            let root: String = rootID(of: comment)
            if root == comment.id {
                roots.append(comment)
            } else {
                repliesByRoot[root, default: []].append(comment)
            }
        }
        return roots.map { (root: PhoneComment) -> PhoneCommentThread in
            PhoneCommentThread(root: root, replies: repliesByRoot[root.id] ?? [])
        }
    }
}

/// Plain-value media metadata for iPhone viewers and grids so page views never
/// read SwiftData `MediaItem` directly.
struct PhoneMediaPlaybackInfo: Equatable, Sendable {
    let photoID: String
    let kind: MediaKind
    let duration: Double?
    let isOwnPhoto: Bool
    let photosLocalIdentifier: String?
    let photosCloudIdentifier: String?

    var isVideo: Bool { kind == .video }
    var isLivePhoto: Bool { kind == .live }
}

/// Key for the writing page's playback-resolving task. It follows the photo and
/// the fields that change the media itself, never the shelf revision: an iCloud
/// sync refresh bumps the revision without touching the media, and re-running
/// the task would reset a video or Live Photo that is playing.
enum PhoneMediaPlaybackTaskKey {
    static func make(photoID: String, info: PhoneMediaPlaybackInfo?) -> String {
        guard let info else { return "\(photoID)|none" }
        let duration: String = info.duration.map { String($0) } ?? ""
        return [
            photoID, "\(info.kind)", duration, info.isOwnPhoto ? "own" : "partner",
            info.photosLocalIdentifier ?? "", info.photosCloudIdentifier ?? "",
        ].joined(separator: "|")
    }
}

/// Compact badge metadata (kind + duration) for grid tiles.
struct PhoneMediaBadge: Equatable, Sendable {
    let kind: MediaKind
    let duration: Double?

    var isVideo: Bool { kind == .video }
    var isLivePhoto: Bool { kind == .live }
}

/// Formats video duration as `0:14`, `1:23`, or `1:02:03` for grid badges and
/// playback overlays without touching the String Catalog.
enum PhoneMediaDurationFormat {
    static func text(for duration: Double?) -> String? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        let totalSeconds: Int = max(1, Int(duration.rounded()))
        let hours: Int = totalSeconds / 3_600
        let minutes: Int = (totalSeconds % 3_600) / 60
        let seconds: Int = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Standardized keys for syncing pre-import iPhone `Recent` photo drafts and
/// cross-device partner activity read state via SwiftData `LocalDecision` and
/// `moments-own` `CollectionMemory`.
enum RecentSyncKeys {
    static let draftKeyPrefix = "moments.recent.draft."
    static let readActivityIDsKey = "moments.recent.readActivityIDs"

    static func draftKey(forCloudID cloudID: String) -> String {
        "\(draftKeyPrefix)\(cloudID)"
    }

    static func cloudID(fromDraftKey key: String) -> String? {
        guard key.hasPrefix(draftKeyPrefix) else { return nil }
        let suffix = String(key.dropFirst(draftKeyPrefix.count))
        return suffix.isEmpty ? nil : suffix
    }
}

/// Why words under a local `Recent` photo are being saved.
enum RecentDraftStage: Equatable, Sendable {
    /// A pause in typing. The box is still open, so nothing is finished.
    case pause
    /// The person left the box.
    case finished
    /// The app went to the background: saved as when the box is left, but a
    /// daily-only send can still take it back, and the AI has not read it.
    case background
    /// The words went to Daily only: the photo gets back what it had before.
    case takenBack
}

/// Outcome of persisting a memory written on a local `Recent` photo.
enum RecentDraftSaveOutcome: Equatable, Sendable {
    /// A matching `MediaItem` already existed, so the words were written
    /// directly as a real `Memory` on that photo.
    case attachedToMediaItem(mediaID: String)
    /// Saved to SwiftData `LocalDecision` (`moments.recent.draft.<cloudID>`)
    /// and mirrored to an own-zone `CollectionMemory` for immediate sync.
    case savedSyncedDraft(cloudID: String)
    /// Saved locally without a PhotoKit cloud identifier.
    case savedLocalOnly
    /// Empty text cleared any prior pending draft.
    case cleared
    /// The photo is in the library and nothing was finished: its memory holds
    /// an open draft, or what it had before the box was opened.
    case heldInLibrary
}

/// Lookup table linking local/cloud Apple Photos identifiers to synced
/// `MediaItem` IDs, kinds, and durations.
struct PhoneRecentMediaIndex: Equatable, Sendable {
    let mediaIDByLocalID: [String: String]
    let mediaIDByCloudID: [String: String]
    let badgesByMediaID: [String: PhoneMediaBadge]
}

/// Injectable iOS microphone permission check/request so real launches check
/// `AVAudioApplication` on first record tap while unit/UI tests stay deterministic.
enum PhoneMicrophonePermission: Equatable, Sendable { case granted, denied, undetermined }

struct PhoneMicrophonePermissionClient: Sendable {
    let status: @Sendable () -> PhoneMicrophonePermission
    let request: @Sendable () async -> Bool

    static let live = PhoneMicrophonePermissionClient(
        status: {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .denied
            }
        },
        request: { await AVAudioApplication.requestRecordPermission() }
    )

    static let alwaysGranted = PhoneMicrophonePermissionClient(status: { .granted }, request: { true })
}

/// The actions iPhone pages take on photos and memories — writing a memory
/// (with debounced draft saving, switching away without loss, and finishing
/// through the shared `PhotoNoteService`), adding comments, and toggling
/// favorites — plus the read-only state pages show alongside `ChapterShelf`.
///
/// Every write persists in SwiftData (`context.saveOrReport()`) and reports
/// its saved or hand-deleted `SyncRecordKey`s through `onLocalSave` so the
/// iPhone's push-only sync (`PhoneSyncWriter.saved(_:deleted:)`) queues only
/// this person's own words and choices.
@MainActor
@Observable
final class PhoneActions {
    /// Debounce pause before a typed memory draft saves to SwiftData (1.2 s,
    /// Apple Notes feel — drafts save locally without firing AI until leaving).
    static let defaultAutosaveDelay: Duration = .milliseconds(WritingAutosavePolicy.draftPauseMilliseconds)
    /// `UserDefaults` key storing unsent comment/reply drafts across app
    /// background termination.
    static let commentDraftsDefaultsKey = "moments.phone.commentDrafts.v1"
    /// `UserDefaults` key of ``unreadByAI``.
    static let unreadByAIDefaultsKey = "moments.phone.unreadByAI.v1"

    /// In-progress memory text by photo ID, kept above tab and stack switches
    /// so leaving a photo never drops what was typed.
    private(set) var memoryDrafts: [String: String] = [:]
    /// Incremented each time a draft saves locally for a photo, for the
    /// "Draft saved" indicator.
    private(set) var draftSavedCount: [String: Int] = [:]
    /// Incremented each time `finishWriting` commits changed words for a
    /// photo, for the sent paper plane and light tap.
    private(set) var memoryFinishedCount: [String: Int] = [:]
    /// In-progress comment text, keyed by memory and optional parent comment.
    private(set) var commentDrafts: [String: String] = [:]
    /// Bumped on local favorite toggles; paired with `store.favoriteRevision`
    /// so views update on synced favorites too.
    private(set) var favoritesRevision = 0
    /// Combined local + synced favorite revision for views that must refresh on partner favorites.
    var syncedFavoritesRevision: Int {
        var h = Hasher(); h.combine(favoritesRevision); h.combine(store.favoriteRevision); return h.finalize()
    }
    /// Bumped on local comment writes; paired with `store.writtenTextRevision`
    /// so views update on synced comments too.
    private(set) var commentsRevision = 0
    /// Combined local + synced comment/text revision for views that must refresh on partner replies.
    var syncedCommentsRevision: Int {
        var h = Hasher(); h.combine(commentsRevision); h.combine(store.writtenTextRevision); return h.finalize()
    }
    /// Bumped when AI writes are undone so place descriptions and overrides
    /// re-read immediately.
    private(set) var aiRevision = 0
    /// Bumped when synced `Recent` drafts, day memories, or partner read state
    /// change locally so `RecentPage` refreshes immediately.
    private(set) var recentSyncRevision = 0
    private(set) var capsuleRevision = 0
    @ObservationIgnored private let capsules: TimeCapsuleStore
    @ObservationIgnored lazy var rituals = PhoneCoupleRitualsStore.makeStore(capsules: capsules)
    private(set) var stampsRevision = 0
    private(set) var pendingSealedPhotoIDs: Set<String> = []
    private(set) var voiceRevision = 0
    private(set) var voiceActivePlaybackTime: TimeInterval?
    private(set) var voiceAvailabilityByID: [String: VoiceStripAudioAvailability] = [:]
    private(set) var voiceModelDownloadByID: [String: (locale: String, progress: Double?)] = [:]
    private(set) var voiceTranscriptionFailedIDs: Set<String> = []
    private(set) var voiceRecordingPhotoID: String?
    private(set) var voiceInterruptionNotice: String?
    private(set) var voiceErrorNotice: String?
    var isVoiceMemoriesEnabled: Bool { voiceMemoriesEnabled() }
    var voiceRecorderState: VoiceRecorderState { voiceRecorder.state }
    var voiceLivePeaks: [Float] { voiceRecorder.livePeaks }
    var voicePlaybackState: VoicePlaybackState { voicePlayer.state }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let notes: PhotoNoteService
    @ObservationIgnored private let autosaveDelay: Duration
    @ObservationIgnored private let commentDraftsDefaults: UserDefaults?
    /// Daily-only words the disk did not let us take back out yet. The next
    /// save of this context does, and dropping the box lets sync go on.
    @ObservationIgnored private var boxesToTakeBack: [WritingBox] = []
    /// The open box of each `Recent` photo that was not in the library when it
    /// paused, by local identifier, and the draft it saved last: until it is
    /// left, that neither leaves this phone nor becomes the photo's memory.
    @ObservationIgnored private var recentDraftBoxes: [String: (box: WritingBox, cloudID: String, text: String)] = [:]
    /// Changes the disk refused. They are in the context, so the next save
    /// writes them, and sync must hear of them then: a deletion nobody reports
    /// never leaves the phone.
    @ObservationIgnored private var refusedChanges: (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) = ([], [])
    @ObservationIgnored private let onLocalSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void
    /// The person kept or cleared words given back by `giveBackUnsentWords`,
    /// so the unsent daily drafts holding them can go.
    @ObservationIgnored var onUnsentWordsSettled: (Set<String>) -> Void = { _ in }
    @ObservationIgnored private let voiceAudioStore: VoiceAudioStore
    @ObservationIgnored private let voiceRecorder: VoiceRecorder
    @ObservationIgnored private let voicePlayer: VoicePlayer
    @ObservationIgnored private let voiceTranscriber: VoiceTranscriber
    @ObservationIgnored private let voiceMemoriesEnabled: @Sendable () -> Bool
    @ObservationIgnored private let voiceMicPermission: PhoneMicrophonePermissionClient
    @ObservationIgnored private var isRequestingVoiceMicPermission = false
    @ObservationIgnored private var voicePlaybackTimer: Task<Void, Never>?
    @ObservationIgnored private var voicePlaybackAnchor: (date: Date, time: TimeInterval, rate: Float, duration: TimeInterval)?
    @ObservationIgnored private var voicePlaybackRate: VoicePlaybackRate = .normal
    @ObservationIgnored private var voicePlaybackRequestToken: UInt64 = 0
    @ObservationIgnored private var pinnedVoicePlaybackID: String?
    @ObservationIgnored private(set) var lastVoiceCommitTask: Task<VoiceStripItem?, Never>?
    @ObservationIgnored private(set) var lastVoicePlaybackTask: Task<Void, Never>?
    @ObservationIgnored private(set) var lastVoiceDeleteTask: Task<Void, Never>?
    @ObservationIgnored private var writingSessions: [String: WritingSession] = [:]
    /// Boxes the app's way to the background closed, by photo, until the
    /// person leaves them (``SetAsideBox``).
    @ObservationIgnored private var setAsideBoxes: [String: SetAsideBox] = [:]
    /// Where the words of those boxes are that the AI has not read, for the
    /// next launch in case iOS ends the app: lengths and a digest
    /// (`SetAsideBox.mark`), never the words. An entry without its box is from
    /// an earlier launch.
    @ObservationIgnored private var unreadByAI: [String: String] = [:] {
        didSet {
            if unreadByAI != oldValue { commentDraftsDefaults?.set(unreadByAI, forKey: Self.unreadByAIDefaultsKey) }
        }
    }
    @ObservationIgnored private var contextSaveGeneration = 0
    @ObservationIgnored private var mediaSaveGeneration = 0
    /// Moves with each save that may change the memories, comments or voice
    /// memories Recent lists. Other saves (a favorite, a read mark, a draft)
    /// leave it, so they do not read the whole library again.
    @ObservationIgnored private var activitySaveGeneration = 0
    @ObservationIgnored private var nonMediaLocalSaveDepth = 0
    /// Tracks re-entrant `saveNonMediaLocally()` depth while saving favorites so
    /// our own `ModelContext.didSave` notification does not double-flush while
    /// unrelated saves on `self.context` still flush previously failed favorites.
    @ObservationIgnored private var favoriteSaveDepth = 0
    /// Favorite sync keys whose initial `saveNonMediaLocally()` failed and were
    /// left pending in `context` for `SaveProblems.retryFailed()` to persist.
    @ObservationIgnored private var pendingRetryFavoriteKeys: Set<SyncRecordKey> = []
    @ObservationIgnored private nonisolated(unsafe) var contextSaveObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var willTerminateObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var didEnterBackgroundObserver: NSObjectProtocol?

    // Revision-keyed in-memory read caches preventing synchronous SwiftData
    // fetch storms during 120Hz scrolling, dragging, and tab switches (Item 106 M2).
    private struct CommentsCacheKey: Equatable {
        let commentsRevision: Int
        let writtenTextRevision: Int
        let saveGeneration: Int
    }
    private struct CollectionMemoriesCacheKey: Equatable {
        let writtenTextRevision: Int
        let chapterSourcesRevision: Int
        let recentSyncRevision: Int
        let saveGeneration: Int
    }
    private struct MemoryDatesCacheKey: Equatable {
        let writtenTextRevision: Int
        let chapterSourcesRevision: Int
        let saveGeneration: Int
    }
    private struct FavoritesCacheKey: Equatable {
        let favoritesRevision: Int
        let storeFavoriteRevision: Int
        let saveGeneration: Int
        let accountID: String
    }
    private struct ReadActivityCacheKey: Equatable {
        let writtenTextRevision: Int
        let recentSyncRevision: Int
        let saveGeneration: Int
    }
    private struct StampsCacheKey: Equatable { let stampsRevision, writtenTextRevision, saveGeneration: Int }
    private struct VoiceCacheKey: Equatable { let voiceRevision, writtenTextRevision, saveGeneration: Int }
    struct PhoneVoiceRecord: Equatable, Sendable {
        let id, mediaID, authorAccountID, audioSHA256: String; let isOwn: Bool; let durationSeconds: Double
        let waveformBins: Data; let transcript, transcriptLocale: String?; let transcriptStatus: VoiceTranscriptState; let createdAt, updatedAt: Date
    }
    private struct WritingSupplementaryCacheKey: Equatable {
        let photoPlaceRevision: Int
        let writtenTextRevision: Int
        let aiRevision: Int
        let saveGeneration: Int
    }
    private struct CachedWritingSupplementaryEntry {
        let placeFixNoteID: String?
        let data: WritingSupplementaryData
    }

    @ObservationIgnored private var cachedCommentsKey: CommentsCacheKey?
    @ObservationIgnored private var cachedCommentsByMemoryID: [String: [PhoneComment]] = [:]
    @ObservationIgnored private var cachedCommentThreadsByMemoryID: [String: [PhoneCommentThread]] = [:]
    @ObservationIgnored private var cachedCollectionMemoriesKey: CollectionMemoriesCacheKey?
    @ObservationIgnored private var cachedAllCollectionMemories: [ChapterReadCollectionMemory] = []
    @ObservationIgnored private var cachedTripUpdatedByKey: CollectionMemoriesCacheKey?
    @ObservationIgnored private var cachedTripUpdatedByID: [String: String] = [:]
    @ObservationIgnored private var cachedMemoryDatesKey: MemoryDatesCacheKey?
    @ObservationIgnored private var cachedMemoryDates: [String: Date] = [:]
    @ObservationIgnored private var cachedFavoritesKey: FavoritesCacheKey?
    @ObservationIgnored private var cachedFavoritePhotoIDs: Set<String> = []
    @ObservationIgnored private var cachedPartnerFavoritesKey: FavoritesCacheKey?
    @ObservationIgnored private var cachedPartnerFavoritePhotoIDs: Set<String> = []
    @ObservationIgnored private var cachedRecentMediaIndexKey: RecentMediaIndexVersion?
    @ObservationIgnored private var cachedRecentMediaIndexValue: PhoneRecentMediaIndex?
    @ObservationIgnored private var cachedRecentDayMemoriesKey: CollectionMemoriesCacheKey?
    @ObservationIgnored private var cachedRecentDayMemories: [String: String] = [:]
    @ObservationIgnored private var cachedReadActivityKey: ReadActivityCacheKey?
    @ObservationIgnored private var cachedReadActivityIDs: Set<String> = []
    @ObservationIgnored private var cachedRecentDraftsKey: ReadActivityCacheKey?
    @ObservationIgnored private var cachedRecentDraftsByCloudID: [String: String] = [:]
    @ObservationIgnored private var cachedStampsKey: StampsCacheKey?
    @ObservationIgnored private var cachedStampsByMemoryID: [String: [MemoryStampEntry]] = [:]
    @ObservationIgnored private var cachedVoiceKey: VoiceCacheKey?
    @ObservationIgnored private var cachedVoiceRecordsByPhotoID: [String: [PhoneVoiceRecord]] = [:]
    @ObservationIgnored private var cachedSupplementaryKey: WritingSupplementaryCacheKey?
    @ObservationIgnored private var cachedSupplementaryByPhotoID: [String: CachedWritingSupplementaryEntry] = [:]

    // Diagnostics counters for unit tests verifying revision-cache hits and invalidations.
    @ObservationIgnored private(set) var commentsFetchCount = 0
    @ObservationIgnored private(set) var collectionMemoriesFetchCount = 0
    @ObservationIgnored private(set) var memoryDatesFetchCount = 0
    @ObservationIgnored private(set) var favoritesFetchCount = 0
    @ObservationIgnored private(set) var mediaIndexFetchCount = 0
    @ObservationIgnored private(set) var writingSupplementaryFetchCount = 0
    /// Injectable PhotoKit cloud->local identifier resolver for tests.
    @ObservationIgnored var resolveCloudToLocalPhotoID: (@Sendable ([String]) async -> [String: String])?
    /// Injectable PhotoKit local-presence checker for tests.
    @ObservationIgnored var checkLocalPhotoPresence: (@Sendable (String) async -> Bool)?

    /// What a sitting's autosaves changed in the library, so it can be undone.
    private struct Autosaves {
        /// What they last wrote in each memory, and what the memory said
        /// before; nil for a memory the sitting made itself.
        var written: [String: (text: String, before: LibraryMemorySnapshot?)] = [:]
        /// The earlier versions they kept.
        var revisionIDs: [String] = []

        /// Words that are not this sitting's own last autosave came from
        /// elsewhere, so they are what undoing puts back.
        mutating func noteWritten(_ text: String, in memoryID: String, over stored: LibraryMemorySnapshot?) {
            if let mine = written[memoryID], mine.text == stored?.text {
                written[memoryID]?.text = text
            } else {
                written[memoryID] = (text, stored)
            }
        }
    }

    /// `text` with a Recent draft from elsewhere below it, unless it has it.
    private static func joining(_ draft: String, to text: String) -> String {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return draft }
        return trimmed.contains(draft) ? text : "\(trimmed)\n\n\(draft)"
    }

    /// A Recent draft from elsewhere joined `memory`, which said `old`. If
    /// those were words of an open box, the box knows both that and the version
    /// kept of them: undoing its autosaves takes its own words out of the
    /// memory and out of the versions, and leaves the draft.
    private func noteJoined(_ draft: String, to memory: Memory, over old: String, keeping versionID: String?, photoID: String) {
        let setAside: [Autosaves] = setAsideBoxes[photoID]?.stretches ?? []
        var stretches: [Autosaves] = setAside
        if let session = writingSessions[photoID] { stretches += session.letGo + [session.unsent] }
        var current: String = old
        var keeper: Int?
        for index in stretches.indices.reversed() where !stretches[index].written.isEmpty {
            guard let mine = stretches[index].written[memory.id], mine.text == current else { break }
            let before = LibraryMemorySnapshot(
                id: memory.id,
                text: Self.joining(draft, to: mine.before?.text ?? ""),
                updatedAt: mine.before?.updatedAt ?? memory.updatedAt,
                revision: (mine.before?.revision ?? 0) + 1,
                author: memory.author,
                authorAccountID: memory.authorAccountID
            )
            stretches[index].written[memory.id] = (Self.joining(draft, to: mine.text), before)
            keeper = keeper ?? index
            guard let earlier = mine.before?.text else { break }
            current = earlier
        }
        guard let keeper else { return }
        if let versionID {
            stretches[keeper].revisionIDs.append(versionID)
            UnfinishedWords.shared.willKeep(SyncRecordKey(.memoryRevision, versionID), of: SyncRecordKey(.memory, memory.id))
        }
        setAsideBoxes[photoID]?.stretches = Array(stretches.prefix(setAside.count))
        // Words saved before the background count as finished: the box opened
        // after it has seen them.
        guard keeper >= setAside.count, var session = writingSessions[photoID] else { return }
        session.unsent = stretches.removeLast()
        session.letGo = Array(stretches.dropFirst(setAside.count))
        // The person has not seen the draft: a box left empty, or as it was
        // found, must not take it along.
        session.wroteOverUnseenWords = true
        session.wasJoinedByDraft = true
        // The box had the draft's words already, and now only the box has
        // them: writing over them keeps one more version.
        if memory.text == old { session.keptPreviousText = false }
        writingSessions[photoID] = session
    }

    /// A box that the app's way to the background closed. Its words are saved
    /// and may go to the other devices, and no draft is left that could hide
    /// newer ones. But only the person ends it: until then a daily-only send
    /// takes the words back, and the AI does not read them.
    @MainActor
    private struct SetAsideBox {
        /// What the box changed in the library, oldest first.
        var stretches: [Autosaves]
        /// What the memory said before the box, and after it, both trimmed.
        var start: String
        var words: String
        var recentLocalID: String?

        /// The words the AI has not read, if the memory still has them.
        func unread(in text: String) -> String? {
            let isWaiting: Bool = !words.isEmpty && words != start
            guard isWaiting, text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(words) else { return nil }
            return PhotoNoteService.addedWords(from: start, to: words)
        }

        /// How many letters the AI knows, how many there are, and their digest.
        var mark: String? {
            guard !words.isEmpty, words != start else { return nil }
            let known: Int = !start.isEmpty && words.hasPrefix(start) ? start.count : 0
            return "\(known)|\(words.count)|\(Self.digest(words))"
        }

        static func unread(marked mark: String, in text: String) -> String? {
            let parts: [Substring] = mark.split(separator: "|")
            let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard parts.count == 3, let known = Int(parts[0]), let count = Int(parts[1]),
                  known >= 0, count > known, trimmed.count >= count else { return nil }
            let words = String(trimmed.prefix(count))
            guard digest(words) == parts[2] else { return nil }
            return String(words.dropFirst(known)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func digest(_ words: String) -> String {
            SHA256.hash(data: Data(words.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct WritingSession {
        /// The memory's snapshot before this sitting started; never overwritten
        /// by intermediate autosaves so daily quick-send can roll back cleanly.
        var initialBaseline: LibraryMemorySnapshot?
        var baseline: LibraryMemorySnapshot?
        /// What the autosaves changed since the words last counted as finished:
        /// no other device has it yet.
        var unsent = Autosaves()
        /// The same for each earlier stretch of this sitting, oldest first:
        /// other devices may have those words.
        var letGo: [Autosaves] = []
        /// An autosave wrote over words from elsewhere that the draft hid.
        var wroteOverUnseenWords = false
        /// A Recent draft from elsewhere joined words this sitting had saved.
        var wasJoinedByDraft = false
        /// The memory's words when this sitting began, so `PhotoNoteService`
        /// receives only the newly added words when the person finishes.
        var textAtStart: String
        var wasEdited: Bool
        /// Whether this sitting has already recorded the pre-edit text in
        /// `MemoryRevision`, so mid-typing pauses never create extra versions.
        var keptPreviousText: Bool
        /// Whether this sitting actually flushed an intermediate draft to
        /// SwiftData during a typing pause; used on an unchanged leave so a
        /// concurrent remote sync update is never overwritten by `textAtStart`.
        var didPersistIntermediateDraft = false
        /// Suppresses intermediate autosaves/background commits while answering a sealed blind box.
        var deferAutosave = false
        /// Unsent daily drafts whose words were given back to this sitting.
        var unsentDraftIDs: Set<String> = []
        var saveTask: Task<Void, Never>?
        /// The `Recent` photo this is written under, when it is: how to find
        /// the sitting once the library photo is gone.
        var recentLocalID: String?
        /// Keeps this sitting's autosaves on this device until it ends.
        let box: WritingBox

        /// The words so far counted as finished, and typing goes on.
        mutating func beginNextStretch() {
            guard !unsent.written.isEmpty else { return }
            letGo.append(unsent)
            unsent = Autosaves()
        }
    }

    init(
        store: LibraryStore,
        context: ModelContext,
        notes: PhotoNoteService,
        autosaveDelay: Duration = PhoneActions.defaultAutosaveDelay,
        commentDraftsDefaults: UserDefaults? = nil,
        voiceAudioStore: VoiceAudioStore? = nil,
        voiceRecorder: VoiceRecorder? = nil,
        voicePlayer: VoicePlayer? = nil,
        voiceTranscriber: VoiceTranscriber? = nil,
        voiceMemoriesEnabled: (@Sendable () -> Bool)? = nil,
        voiceMicPermission: PhoneMicrophonePermissionClient = .live,
        onLocalSave: @escaping (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = { _, _ in }
    ) {
        self.store = store
        self.context = context
        self.notes = notes
        self.autosaveDelay = autosaveDelay
        self.commentDraftsDefaults = commentDraftsDefaults
        let resolvedVoiceEnabled: @Sendable () -> Bool = voiceMemoriesEnabled ?? { VoiceMemoriesFlag.isEnabled }
        self.voiceMemoriesEnabled = resolvedVoiceEnabled
        self.voiceMicPermission = voiceMicPermission
        self.voiceAudioStore = voiceAudioStore ?? VoiceAudioStore.shared
        self.voiceRecorder = voiceRecorder ?? VoiceRecorder(isEnabled: resolvedVoiceEnabled)
        self.voicePlayer = voicePlayer ?? VoicePlayer(isEnabled: resolvedVoiceEnabled)
        self.voiceTranscriber = voiceTranscriber ?? VoiceTranscriber(isEnabled: resolvedVoiceEnabled)
        self.onLocalSave = onLocalSave
        capsules = TimeCapsuleStore(container: context.container, onLocalSave: onLocalSave)
        if CoupleRitualsFlag.isEnabled {
            capsules.migrateLegacyLetters(decisions: .shared)
        }
        if let persisted = commentDraftsDefaults?.dictionary(forKey: Self.commentDraftsDefaultsKey) as? [String: String] {
            self.commentDrafts = persisted.filter { !$0.value.isEmpty }
        }
        self.unreadByAI = commentDraftsDefaults?.dictionary(forKey: Self.unreadByAIDefaultsKey) as? [String: String] ?? [:]
        self.voiceRecorder.onAutoFinalized = { [weak self] finished in self?.handleAutoFinalizedVoiceRecording(finished) }
        self.voiceRecorder.onAutoDiscarded = { [weak self] _ in self?.voiceRecordingPhotoID = nil }
        self.voicePlayer.onActiveVoiceChanged = { [weak self] activeID in self?.handleActiveVoicePlaybackChanged(activeID) }
        let targetContainerID = ObjectIdentifier(context.container)
        let targetContextID = ObjectIdentifier(context)
        let mediaEntityName = String(describing: MediaItem.self)
        let capsuleEntityName = String(describing: TimeCapsule.self)
        let stampEntityName = String(describing: MemoryStamp.self)
        let voiceEntityName = String(describing: VoiceMemory.self)
        let activityEntityNames: Set<String> = [String(describing: Memory.self), String(describing: Comment.self), voiceEntityName]
        contextSaveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let savedContext = notification.object as? ModelContext
            if let savedContext,
               ObjectIdentifier(savedContext.container) != targetContainerID {
                return
            }
            let isOwnContext: Bool = savedContext.map { ObjectIdentifier($0) == targetContextID } ?? false
            let changes = LibraryStore.changes(in: notification.userInfo)
            let touchesMedia: Bool = !changes.isKnown || changes.touchedEntities.contains(mediaEntityName)
            let touchesCapsules = !changes.isKnown || changes.touchedEntities.contains(capsuleEntityName)
            let touchesStamps: Bool = !changes.isKnown || changes.touchedEntities.contains(stampEntityName)
            let touchesVoice: Bool = !changes.isKnown || changes.touchedEntities.contains(voiceEntityName)
            let touchesActivity: Bool = !changes.isKnown || !changes.touchedEntities.isDisjoint(with: activityEntityNames)
            let hasInsertedOrDeletedMedia: Bool = !changes.isKnown
                || changes.inserted.contains(where: { $0.entityName == mediaEntityName })
                || changes.deleted.contains(where: { $0.entityName == mediaEntityName })
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if isOwnContext { self.reportRefusedChanges() }
                    self.contextSaveGeneration &+= 1
                    if touchesActivity { self.activitySaveGeneration &+= 1 }
                    if touchesCapsules { self.capsuleRevision &+= 1 }
                    if touchesStamps && self.nonMediaLocalSaveDepth == 0 { self.stampsRevision &+= 1 }
                    if touchesVoice && self.nonMediaLocalSaveDepth == 0 { self.voiceRevision &+= 1 }
                    if self.nonMediaLocalSaveDepth > 0 {
                        if hasInsertedOrDeletedMedia {
                            self.mediaSaveGeneration &+= 1
                        }
                    } else if touchesMedia {
                        self.mediaSaveGeneration &+= 1
                    }
                    if isOwnContext && self.favoriteSaveDepth == 0 {
                        self.flushPendingRetryFavoritesIfNeeded()
                    }
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.contextSaveGeneration &+= 1
                    if touchesActivity { self.activitySaveGeneration &+= 1 }
                    if touchesCapsules { self.capsuleRevision &+= 1 }
                    if touchesStamps { self.stampsRevision &+= 1 }
                    if touchesVoice { self.voiceRevision &+= 1 }
                    if touchesMedia {
                        self.mediaSaveGeneration &+= 1
                    }
                    if isOwnContext && self.favoriteSaveDepth == 0 {
                        self.flushPendingRetryFavoritesIfNeeded()
                    }
                }
            }
        }
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.flushAllDrafts() }
            } else {
                Task { @MainActor [weak self] in self?.flushAllDrafts() }
            }
        }
        didEnterBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.flushAllDrafts(); self?.handleVoiceSceneBackground() }
            } else {
                Task { @MainActor [weak self] in self?.flushAllDrafts(); self?.handleVoiceSceneBackground() }
            }
        }
    }

    deinit {
        if let contextSaveObserver {
            NotificationCenter.default.removeObserver(contextSaveObserver)
        }
        if let willTerminateObserver {
            NotificationCenter.default.removeObserver(willTerminateObserver)
        }
        if let didEnterBackgroundObserver {
            NotificationCenter.default.removeObserver(didEnterBackgroundObserver)
        }
    }

    // MARK: Writing memories

    /// This person's current memory text on `photoID`: the active draft if
    /// one is open, else the saved own memory, else empty.
    func memoryText(for photoID: String) -> String {
        if let draft = memoryDrafts[photoID] { return draft }
        return savedOwnMemoryText(for: photoID) ?? ""
    }

    /// Persisted own memory text for `photoID` (never reads unsaved in-progress
    /// drafts so typing before saving never unseals a partner's blind box).
    func savedOwnMemoryText(for photoID: String) -> String? {
        _ = store.chapterSourcesRevision
        _ = store.writtenTextRevision
        let text: String = liveItem(id: photoID)?.ownMemory?.text ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// True while a writing sitting is open for `photoID`.
    func isWriting(photoID: String) -> Bool {
        writingSessions[photoID] != nil
    }

    /// True until the person leaves a box that the background closed.
    func isSetAside(photoID: String) -> Bool {
        setAsideBoxes[photoID] != nil
    }

    /// The AI reads the words of this box once the person leaves it.
    func hasWordsWaitingForAI(for photoID: String) -> Bool {
        setAsideBoxes[photoID]?.mark != nil
    }

    func isNewMemorySitting(for photoID: String) -> Bool {
        _ = stampsRevision; _ = store.writtenTextRevision
        if let session = writingSessions[photoID] { return session.initialBaseline == nil }
        return savedOwnMemoryText(for: photoID) == nil
    }

    func isOwnMemorySealed(for photoID: String) -> Bool {
        _ = stampsRevision; _ = store.writtenTextRevision
        return liveItem(id: photoID)?.ownMemory?.isSealedUntilBothWritten ?? pendingSealedPhotoIDs.contains(photoID)
    }

    func setOwnMemorySealed(_ sealed: Bool, for photoID: String) {
        if let own = liveItem(id: photoID)?.ownMemory {
            let next: Bool? = sealed ? true : nil
            guard own.sealedUntilBothWritten != next else { pendingSealedPhotoIDs.remove(photoID); return }
            own.sealedUntilBothWritten = next; own.updatedAt = .edited(after: own.updatedAt); own.updatedBy = MomentsAccount.localID; own.revision += 1
            pendingSealedPhotoIDs.remove(photoID)
            if saveNonMediaLocally() {
                if let session = writingSessions[photoID], session.baseline == nil || session.baseline?.id == own.id {
                    writingSessions[photoID]?.baseline = LibraryMemorySnapshot(memory: own)
                }
                onLocalSave([SyncRecordKey(.memory, own.id)], []); stampsRevision &+= 1
            }
        } else if sealed { pendingSealedPhotoIDs.insert(photoID) } else { pendingSealedPhotoIDs.remove(photoID) }
    }

    /// True while a sitting has meaningful text changes not yet committed for `photoID`.
    func hasUncommittedEdits(for photoID: String) -> Bool {
        guard let session = writingSessions[photoID], session.wasEdited else { return false }
        let text: String = memoryDrafts[photoID] ?? session.textAtStart
        return WritingLeaveOutcome.resolve(from: session.textAtStart, to: text).shouldSave
    }

    /// Whether AI is currently reading newly written words for `photoID`.
    func isOrganizingMemory(for photoID: String) -> Bool {
        guard let item = liveItem(id: photoID) else { return false }
        return notes.isOrganizing(item)
    }

    /// Why AI could not organize words on `photoID`, when its memory is the
    /// one that shows the notice.
    func organizeReminder(for photoID: String) -> AIFailure? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.reminder(for: item)
    }

    /// Most recent organize failure on `photoID` (including offline queued
    /// notes) for the compact iPhone status mark + "Retry" action.
    func aiFailure(for photoID: String) -> AIFailure? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.lastFailure(for: item)
    }

    /// Count of completed AI organize passes on `photoID` during this session.
    func aiOrganizedCount(for photoID: String) -> Int {
        guard let item = liveItem(id: photoID) else { return 0 }
        return notes.organizedCount(for: item)
    }

    /// Timestamp of the latest completed AI organize pass on `photoID`.
    func aiLastOrganizedAt(for photoID: String) -> Date? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.lastOrganizedAt(for: item)
    }

    /// Returns `false` when `CoupleRitualsFlag` is on and the author's saved
    /// memory is sealed waiting for the partner (`BlindBoxState.waitingForPartner`),
    /// preventing AI organize from sending sealed prose or emitting unsealed
    /// synced `PhotoNote`, `CollectionMemory`, or `PlaceNote` rows.
    static func shouldOrganizeAddedWords(
        storedMemory: Memory?,
        hasPartnerWrittenMemory: Bool,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        guard ritualsEnabled, let storedMemory, storedMemory.isSealedUntilBothWritten else { return true }
        let state = BlindBoxRules.evaluate(BlindBoxInput(
            ownText: storedMemory.text,
            partnerText: hasPartnerWrittenMemory ? "partner" : nil,
            ownSealed: true,
            partnerSealed: false
        ))
        return state != .waitingForPartner
    }

    /// Retries a failed or offline-queued AI organize pass for `photoID`
    /// immediately in the background without blocking the UI.
    @discardableResult
    func retryOrganizing(
        for photoID: String,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        // Without a kept note, a retry sends the whole memory.
        guard !hasWordsWaitingForAI(for: photoID), let item = liveItem(id: photoID) else { return false }
        guard Self.shouldOrganizeAddedWords(
            storedMemory: item.ownMemory,
            hasPartnerWrittenMemory: item.hasPartnerWrittenMemory,
            ritualsEnabled: ritualsEnabled
        ) else {
            return false
        }
        return notes.retry(for: item, context: context)
    }

    /// The AI place fix still showing on `photoID`, if any.
    func placeFix(for photoID: String) -> PhotoNoteService.PlaceFix? {
        guard let item = liveItem(id: photoID) else { return nil }
        return notes.placeFix(for: item)
    }

    /// Takes back what one AI note pass added, leaving the person's own words
    /// untouched.
    func undoAI(noteID: String) {
        notes.undo(noteID: noteID, context: context)
        aiRevision &+= 1
    }

    /// Original place name before a local override (such as an AI place fix)
    /// changed it, matching the Mac's `PhotoNoteViews.correctedFrom`.
    func placeCorrectionOrigin(for photoID: String) -> String? {
        _ = store.photoPlaceRevision
        _ = aiRevision
        guard let item = liveItem(id: photoID),
              let override = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !override.isEmpty,
              let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)),
              original != override else { return nil }
        return original
    }

    /// Place description written for `placeName` (`PlaceNote`), joined across
    /// matching rows with the newest local AI note for Undo.
    func placeDescription(forPlace placeName: String?) -> WritingPlaceDescription? {
        _ = store.writtenTextRevision
        _ = aiRevision
        guard let name = placeName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        let key: String = PlaceNote.key(for: name)
        let descriptor = FetchDescriptor<PlaceNote>(
            predicate: #Predicate<PlaceNote> { $0.placeKey == key },
            sortBy: [SortDescriptor(\PlaceNote.updatedAt), SortDescriptor(\PlaceNote.id)]
        )
        let matching: [PlaceNote] = ((try? context.fetch(descriptor)) ?? []).filter { (note: PlaceNote) -> Bool in
            !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !matching.isEmpty else { return nil }
        let joined: String = matching.map(\.text).joined(separator: "\n")
        let undoNoteID: String? = matching
            .filter { (note: PlaceNote) -> Bool in AuthorNames.isLocal(note.authorAccountID) }
            .compactMap(\.aiNoteID)
            .last
        return WritingPlaceDescription(text: joined, undoNoteID: undoNoteID)
    }

    /// Read-only earlier version history for one memory (`MemoryRevision`),
    /// sorted newest first via `WritingEarlierVersionLayout`.
    /// Returns `nil` for a sealed partner blind-box memory until both write.
    func memoryVersionHistory(
        for memoryID: String,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> WritingMemoryVersionHistory? {
        _ = store.writtenTextRevision
        var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { $0.id == memoryID })
        descriptor.fetchLimit = 1
        guard let memory = try? context.fetch(descriptor).first else { return nil }
        let siblings: [Memory] = memory.mediaItem?.writtenMemories ?? [memory]
        if BlindBoxVisibility.shouldMask(
            memory,
            among: siblings,
            surface: .detail,
            enabled: ritualsEnabled
        ) {
            return nil
        }
        let revisions: [WritingEarlierVersion] = memory.revisions.map { (revision: MemoryRevision) -> WritingEarlierVersion in
            WritingEarlierVersion(
                id: revision.id,
                text: revision.text,
                editedAt: revision.editedAt,
                reason: revision.reason ?? ""
            )
        }
        return WritingEarlierVersionLayout.history(
            memoryID: memory.id,
            isOwn: memory.isOwn,
            authorName: AuthorNames.label(isOwn: memory.isOwn),
            currentText: memory.text,
            currentUpdatedAt: memory.updatedAt,
            revisions: revisions
        )
    }

    private var currentSupplementaryCacheKey: WritingSupplementaryCacheKey {
        WritingSupplementaryCacheKey(
            photoPlaceRevision: store.photoPlaceRevision,
            writtenTextRevision: store.writtenTextRevision,
            aiRevision: aiRevision,
            saveGeneration: contextSaveGeneration
        )
    }

    /// O(1) RAM-only read of previously cached supplementary data for `photoID`.
    /// Never runs a SwiftData fetch, making it safe inside 120Hz `View.body`.
    func cachedWritingSupplementary(for photoID: String) -> WritingSupplementaryData? {
        let key = currentSupplementaryCacheKey
        guard cachedSupplementaryKey == key,
              let entry = cachedSupplementaryByPhotoID[photoID] else {
            return nil
        }
        let currentFixNoteID: String? = placeFix(for: photoID)?.noteID
        guard entry.placeFixNoteID == currentFixNoteID else { return nil }
        return entry.data
    }

    /// Read-only supplementary data for `WritingPage` (exact pre-override
    /// place origin, `PlaceNote` description, and per-memory earlier versions).
    /// Backed by a revision-keyed in-memory cache so repeated lookups hit RAM.
    func writingSupplementary(
        for photoID: String,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> WritingSupplementaryData {
        let usesDefaultFlag: Bool = ritualsEnabled == CoupleRitualsFlag.isEnabled
        let key = currentSupplementaryCacheKey
        if usesDefaultFlag {
            if cachedSupplementaryKey != key {
                cachedSupplementaryKey = key
                cachedSupplementaryByPhotoID.removeAll(keepingCapacity: true)
            }
            let currentFix: PhotoNoteService.PlaceFix? = placeFix(for: photoID)
            if let entry = cachedSupplementaryByPhotoID[photoID],
               entry.placeFixNoteID == currentFix?.noteID {
                return entry.data
            }
        }
        let currentFix: PhotoNoteService.PlaceFix? = placeFix(for: photoID)
        writingSupplementaryFetchCount &+= 1
        let item: MediaItem? = liveItem(id: photoID)
        let origin: String? = placeCorrectionOrigin(for: photoID)
        let activePlace: String? = currentFix?.writtenName ?? item?.namedPlace
        let description: WritingPlaceDescription? = placeDescription(forPlace: activePlace)
        var versions: [String: WritingMemoryVersionHistory] = [:]
        for memory in item?.memories ?? [] {
            if let history = memoryVersionHistory(for: memory.id, ritualsEnabled: ritualsEnabled) {
                versions[memory.id] = history
            }
        }
        let data = WritingSupplementaryData(
            correctedFrom: origin,
            placeDescription: description,
            versionsByMemoryID: versions
        )
        if usesDefaultFlag {
            cachedSupplementaryByPhotoID[photoID] = CachedWritingSupplementaryEntry(
                placeFixNoteID: currentFix?.noteID,
                data: data
            )
        }
        return data
    }

    /// Starts (or resumes) a writing sitting for `photoID`. Calling this
    /// again after switching away and returning keeps the in-progress draft
    /// and original `textAtStart` intact. Does not populate `memoryDrafts`
    /// until the person actually edits so viewing an unwritten photo never
    /// shadows a memory synced later from Mac.
    func beginWriting(for photoID: String) {
        if writingSessions[photoID] != nil { return }
        let stored: Memory? = liveItem(id: photoID)?.ownMemory
        let existingDraft: String? = memoryDrafts[photoID]
        let initial: String = existingDraft ?? stored?.text ?? ""
        let initialSnapshot: LibraryMemorySnapshot? = stored.map(LibraryMemorySnapshot.init(memory:))
        writingSessions[photoID] = WritingSession(
            initialBaseline: initialSnapshot,
            baseline: initialSnapshot,
            textAtStart: initial,
            wasEdited: existingDraft != nil,
            keptPreviousText: false,
            saveTask: nil,
            box: WritingBox()
        )
    }

    /// Cancels an open writing sitting after a daily-only quick send so the
    /// caption is never committed as a chapter `Memory` (honoring "Not added to
    /// chapters"), rolling back any intermediate 1.2 s autosave to the pre-sitting
    /// baseline without bumping `memoryFinishedCount` or invoking AI organizing.
    func discardWritingForDailyQuickSend(for photoID: String) {
        pendingSealedPhotoIDs.remove(photoID)
        let setAside: SetAsideBox? = removeSetAsideBox(of: photoID)
        let session: WritingSession? = writingSessions.removeValue(forKey: photoID)
        memoryDrafts.removeValue(forKey: photoID)
        guard session != nil || setAside != nil else { return }
        session?.saveTask?.cancel()
        let ownStretches: [Autosaves] = session.map { $0.letGo + [$0.unsent] } ?? []
        _ = takeBack((setAside?.stretches ?? []) + ownStretches, from: photoID)
        letGo(session?.box ?? WritingBox())
    }

    /// Ends every sitting of a box whose `remark` went to Daily only. Words
    /// that are not exactly it go to `keep` first: nobody sent them, so they may
    /// neither stay in the memory nor be lost.
    func takeBackAfterDailySend(
        of remark: String, photoIDs: Set<String>, keep: (_ words: String, _ photoID: String) -> Void
    ) {
        let sent: String = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        for photoID in photoIDs.sorted() {
            if let session = writingSessions[photoID], session.wasEdited, let words = memoryDrafts[photoID],
               words != session.textAtStart, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               words.trimmingCharacters(in: .whitespacesAndNewlines) != sent {
                keep(words, photoID)
            } else if let setAside = setAsideBoxes[photoID], setAside.mark != nil, setAside.words != sent {
                // The box shows what the background saved, or was emptied.
                let shown: String = (memoryDrafts[photoID] ?? savedOwnMemoryText(for: photoID) ?? setAside.words)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !shown.isEmpty, shown != sent, isHoldingWords(ofBoxOn: photoID) { keep(setAside.words, photoID) }
            }
            discardWritingForDailyQuickSend(for: photoID)
        }
    }

    /// Whether taking this box back takes words out: a memory that was changed
    /// elsewhere keeps what it says.
    private func isHoldingWords(ofBoxOn photoID: String) -> Bool {
        guard let item = liveItem(id: photoID) else { return true }
        var stretches: [Autosaves] = setAsideBoxes[photoID]?.stretches ?? []
        if let session = writingSessions[photoID] { stretches += session.letGo + [session.unsent] }
        return item.memories.contains { (memory: Memory) -> Bool in
            stretches.contains { $0.written[memory.id]?.text == memory.text }
        }
    }

    private func removeSetAsideBox(of photoID: String) -> SetAsideBox? {
        unreadByAI.removeValue(forKey: photoID)
        return setAsideBoxes.removeValue(forKey: photoID)
    }

    /// The background closed this box: what the earlier trips there set aside
    /// goes on in it.
    private func setAside(_ closed: WritingSession, of photoID: String) {
        let earlier: SetAsideBox? = setAsideBoxes[photoID]
        let own: [Autosaves] = (closed.letGo + [closed.unsent]).filter { !$0.written.isEmpty || !$0.revisionIDs.isEmpty }
        let box = SetAsideBox(
            stretches: (earlier?.stretches ?? []) + own,
            start: wordsKnownToAI(in: closed, of: photoID).trimmingCharacters(in: .whitespacesAndNewlines),
            words: (savedOwnMemoryText(for: photoID) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            recentLocalID: closed.recentLocalID ?? earlier?.recentLocalID
        )
        guard !box.stretches.isEmpty || box.mark != nil else { return }
        setAsideBoxes[photoID] = box
        unreadByAI[photoID] = box.mark
    }

    /// What the AI has read of the words this sitting began with: not those
    /// the same box saved before the app went to the background.
    private func wordsKnownToAI(in session: WritingSession, of photoID: String) -> String {
        guard let setAside = setAsideBoxes[photoID], setAside.unread(in: session.textAtStart) != nil else {
            return session.textAtStart
        }
        return setAside.start
    }

    /// The person left a box that the background had closed: the AI reads its
    /// words now, unless the memory was changed elsewhere and lost them.
    private func leaveSetAsideBox(of photoID: String) {
        guard let setAside = removeSetAsideBox(of: photoID), let item = liveItem(id: photoID),
              let unread = setAside.unread(in: item.ownMemory?.text ?? "") else { return }
        organizeIfUnsealed(unread, for: item)
    }

    private func organizeIfUnsealed(_ words: String, for item: MediaItem) {
        guard !words.isEmpty, Self.shouldOrganizeAddedWords(
            storedMemory: item.ownMemory, hasPartnerWrittenMemory: item.hasPartnerWrittenMemory
        ) else { return }
        notes.organize(words, for: item, context: context)
    }

    /// iOS ended the app while a box was set aside. Nobody can go on with that
    /// box, so its words are finished: the AI reads them, if they are still
    /// there. Called when the person opens the app.
    func readWordsOfLastLaunch() {
        for (photoID, mark) in unreadByAI where setAsideBoxes[photoID] == nil {
            unreadByAI.removeValue(forKey: photoID)
            guard let item = liveItem(id: photoID),
                  let unread = SetAsideBox.unread(marked: mark, in: item.ownMemory?.text ?? "") else { continue }
            organizeIfUnsealed(unread, for: item)
        }
    }

    /// The person left this box. Words may go only once the library has what
    /// it should: when the disk refused that, they wait for the next save.
    private func letGo(_ box: WritingBox) {
        if hasRefusedChanges, !saveNonMediaLocally() {
            // Named again: the words may have counted as finished before.
            box.willSave(refusedChanges.saved.union(refusedChanges.deleted))
            box.holdUntilDropped()
            boxesToTakeBack.append(box)
        } else {
            box.left()
        }
    }

    private var hasRefusedChanges: Bool { !refusedChanges.saved.isEmpty || !refusedChanges.deleted.isEmpty }

    /// Saves the context and tells sync, now or once a save succeeds.
    private func saveAndReport(_ saved: Set<SyncRecordKey>, _ deleted: Set<SyncRecordKey>) -> Bool {
        guard saveNonMediaLocally() else {
            refusedChanges.saved = refusedChanges.saved.union(saved).subtracting(deleted)
            refusedChanges.deleted = refusedChanges.deleted.union(deleted).subtracting(saved)
            return false
        }
        if !saved.isEmpty || !deleted.isEmpty { onLocalSave(saved, deleted) }
        return true
    }

    /// A save of this context succeeded, with all that was refused before.
    private func reportRefusedChanges() {
        if hasRefusedChanges {
            let changes = refusedChanges
            refusedChanges = ([], [])
            onLocalSave(changes.saved, changes.deleted)
        }
        boxesToTakeBack.removeAll()
    }

    /// Leaves the photo's memories as if these autosaves had never been, the
    /// newest stretch first. Words that came from elsewhere since stay. The
    /// photo may have left the share meanwhile: this person's own words stay
    /// without it, and would be back on it, for its owner to read, when it is
    /// shared again.
    private func takeBack(_ stretches: [Autosaves], from photoID: String) -> Bool {
        let item: MediaItem? = liveItem(id: photoID)
        var memories: [Memory] = item?.memories ?? []
        // Found by their own ids too, whatever the photo says about them.
        let others: Set<String> = Set(stretches.flatMap(\.written.keys)).subtracting(memories.map(\.id))
        memories += memoriesWithoutPhoto(others)
        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        for autosaves in stretches.reversed() where !autosaves.written.isEmpty {
            let revisionIDs = Set(autosaves.revisionIDs)
            for memory in memories where AuthorNames.isLocal(memory.authorAccountID) {
                let mine = autosaves.written[memory.id]
                let holdsMyWords: Bool = mine?.text == memory.text
                if let mine, holdsMyWords, mine.before == nil {
                    deletedKeys.insert(SyncRecordKey(.memory, memory.id))
                    for revision in memory.revisions {
                        deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                    }
                    memories.removeAll { $0.id == memory.id }
                    item?.memories.removeAll { $0.id == memory.id }
                    context.delete(memory)
                    continue
                }
                let added: [MemoryRevision] = memory.revisions.filter { revisionIDs.contains($0.id) }
                memory.revisions.removeAll { revisionIDs.contains($0.id) }
                for revision in added {
                    deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                    context.delete(revision)
                }
                if let before = mine?.before, holdsMyWords {
                    memory.text = before.text
                    // Taking a remark back is a change too: with the old time, the
                    // Mac would take it for an older copy and keep the remark.
                    memory.updatedAt = .edited(after: memory.updatedAt)
                    memory.revision = before.revision
                    savedKeys.insert(SyncRecordKey(.memory, memory.id))
                }
            }
        }
        savedKeys.subtract(deletedKeys)
        guard !savedKeys.isEmpty || !deletedKeys.isEmpty else { return true }
        return saveAndReport(savedKeys, deletedKeys)
    }

    private func memoriesWithoutPhoto(_ ids: Set<String>) -> [Memory] {
        ids.sorted().compactMap { (id: String) -> Memory? in
            var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { $0.id == id })
            descriptor.fetchLimit = 1
            return try? context.fetch(descriptor).first
        }
    }

    /// A pause with an empty box. Clearing it is often the start of a
    /// daily-only remark, and a deletion cannot wait in sync. So a memory that
    /// other devices may have is deleted only when the box is left, and says
    /// until then what it said there; words only this phone has go now.
    private func pauseWithEmptyBox(for photoID: String) -> Bool {
        guard var session = writingSessions[photoID] else { return true }
        // Newer words from elsewhere that the draft hid: the baseline stays
        // the old one, so leaving the box does not delete them unseen.
        let isSeen: Bool = liveItem(id: photoID)?.ownMemory.map { (memory: Memory) -> Bool in
            WritingBox.isUnchanged(memory, since: session.baseline)
        } ?? true
        let isSaved: Bool = takeBack([session.unsent], from: photoID)
        // The change is in the context either way.
        session.unsent = Autosaves()
        session.didPersistIntermediateDraft = !session.letGo.isEmpty
        session.keptPreviousText = false
        if isSeen { session.baseline = liveItem(id: photoID)?.ownMemory.map(LibraryMemorySnapshot.init(memory:)) }
        writingSessions[photoID] = session
        return isSaved
    }

    /// Puts the words of daily sends that never went out back into the open
    /// writing box. They count as untouched: leaving without editing saves
    /// nothing, because words meant for a friend circle must not slip into a
    /// chapter the partner reads. They come back the next time. Words the box
    /// holds already are noted too, so sending or keeping them settles them.
    func giveBackUnsentWords(_ unsent: [(id: String, text: String)], for photoID: String) {
        guard let session = writingSessions[photoID], !session.wasEdited, session.unsentDraftIDs.isEmpty,
              memoryDrafts[photoID] == nil else { return }
        writingSessions[photoID]?.unsentDraftIDs = Set(unsent.map(\.id))
        if let draft = UnsentDailyWords.draft(saved: session.textAtStart, unsent: unsent.map(\.text)) {
            memoryDrafts[photoID] = draft
        }
    }

    /// The person tapped the checkmark on words given back: saves them on
    /// leaving although nothing was typed.
    func keepUnsentWords(for photoID: String) {
        guard !unsentDraftIDs(for: photoID).isEmpty else { return }
        writingSessions[photoID]?.wasEdited = true
    }

    func unsentDraftIDs(for photoID: String) -> Set<String> { writingSessions[photoID]?.unsentDraftIDs ?? [] }

    /// Updates the in-progress draft and schedules a debounced save unless `deferAutosave` is true.
    func updateDraft(_ text: String, for photoID: String, deferAutosave: Bool = false) {
        if writingSessions[photoID] == nil {
            beginWriting(for: photoID)
        }
        writingSessions[photoID]?.deferAutosave = deferAutosave
        if memoryDrafts[photoID] == nil, let session = writingSessions[photoID] {
            // Without a draft the box shows what the library holds, perhaps
            // newer words from elsewhere: the sitting begins with those.
            let stored: LibraryMemorySnapshot? = liveItem(id: photoID)?.ownMemory.map(LibraryMemorySnapshot.init(memory:))
            if stored?.text != session.baseline?.text {
                writingSessions[photoID]?.initialBaseline = stored
                writingSessions[photoID]?.baseline = stored
                writingSessions[photoID]?.textAtStart = stored?.text ?? ""
            }
        }
        let current: String = memoryDrafts[photoID] ?? writingSessions[photoID]?.textAtStart ?? ""
        guard current != text else { return }
        if writingSessions[photoID]?.box.typed(stored: liveItem(id: photoID)?.ownMemory?.text) == true {
            writingSessions[photoID]?.beginNextStretch()
        }
        memoryDrafts[photoID] = text
        writingSessions[photoID]?.wasEdited = true
        if deferAutosave { writingSessions[photoID]?.saveTask?.cancel(); writingSessions[photoID]?.saveTask = nil } else { scheduleDraftSave(for: photoID) }
    }

    /// Flushes the current draft for `photoID` to SwiftData right away
    /// without ending the sitting or running AI organizing yet. Used on
    /// autosave pauses and when the user switches away from the screen so
    /// nothing is lost. Skips writing and status bumps when trimmed text
    /// matches what is already stored. The words stay on this device until the
    /// sitting ends.
    @discardableResult
    func saveDraft(for photoID: String) -> Bool {
        writingSessions[photoID]?.saveTask?.cancel()
        writingSessions[photoID]?.saveTask = nil
        guard let session = writingSessions[photoID], session.wasEdited, !session.deferAutosave else { return true }
        let draftText: String = memoryDrafts[photoID] ?? session.textAtStart
        let storedText: String = liveItem(id: photoID)?.ownMemory?.text ?? ""
        guard WritingLeaveOutcome.resolve(from: storedText, to: draftText).shouldSave else {
            return true
        }
        if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return pauseWithEmptyBox(for: photoID) }
        let result: DraftPersistResult = persistDraft(for: photoID, clearDraftOnSuccess: false)
        // Also after a save the disk refused: the words are in the context, and
        // the next save would write them.
        if result != .noChange { writingSessions[photoID]?.didPersistIntermediateDraft = true }
        if result == .saved {
            if !session.unsentDraftIDs.isEmpty { onUnsentWordsSettled(session.unsentDraftIDs) }
            draftSavedCount[photoID, default: 0] += 1
        }
        return result != .failed
    }

    /// Synchronously flushes every edited sitting to SwiftData so drafts inside
    /// the 1.2 s debounce window survive app suspension or termination. Unedited
    /// and whitespace-only sittings are skipped with zero writes. Away from the
    /// app the words count as finished; typing on holds them back again.
    func flushAllDrafts() {
        for photoID in Array(writingSessions.keys) {
            guard saveDraft(for: photoID), !hasRefusedChanges else { continue }
            writingSessions[photoID]?.box.left()
        }
    }

    /// Called whenever the person leaves the photo editor (tapping blank space,
    /// pulling down or navigating back, switching to another photo, closing the
    /// expanded editor): drops an unedited sitting
    /// cleanly so no empty draft hides memories synced later, preserves words
    /// in RAM if the photo was remotely soft-deleted, or commits the memory
    /// locally and triggers AI organizing in the background when text changed.
    @discardableResult
    func leaveWriting(for photoID: String) -> Bool {
        if let session = writingSessions[photoID], !session.wasEdited {
            session.saveTask?.cancel()
            writingSessions.removeValue(forKey: photoID)
            memoryDrafts.removeValue(forKey: photoID)
            pendingSealedPhotoIDs.remove(photoID)
            leaveSetAsideBox(of: photoID)
            return true
        }
        if liveItem(id: photoID) == nil {
            _ = removeSetAsideBox(of: photoID)
            if let session = writingSessions.removeValue(forKey: photoID) {
                session.saveTask?.cancel()
            }
            if let draft = memoryDrafts[photoID],
               draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                memoryDrafts.removeValue(forKey: photoID)
            }
            return false
        }
        return finishWriting(for: photoID)
    }

    /// Closes the box when the app enters the background: saves locally, lets
    /// the words go to the other devices and sets the box aside, unread by the
    /// AI, until the person leaves it (``SetAsideBox``). Words the AI is reading
    /// already get a short UIKit background execution window, so iOS gives the
    /// network call time to finish cleanly.
    @discardableResult
    func commitForBackground(for photoID: String) -> Bool {
        if writingSessions[photoID]?.deferAutosave == true { return true }
        // Untouched words given back stay in the box while the page is open.
        if let session = writingSessions[photoID], !session.wasEdited, !session.unsentDraftIDs.isEmpty { return true }
        // An empty box stays open too: the person may come back to type a
        // daily-only remark, and until then the memory must not be deleted.
        if let session = writingSessions[photoID], session.wasEdited, liveItem(id: photoID)?.ownMemory != nil,
           (memoryDrafts[photoID] ?? session.textAtStart).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Nor does the AI read words the person has cleared.
            unreadByAI.removeValue(forKey: photoID)
            return saveDraft(for: photoID)
        }
        // The photo left: the box still knows what to take back, and the draft.
        if writingSessions[photoID]?.wasEdited == true, liveItem(id: photoID) == nil { return false }
        let saved: Bool = closeBox(for: photoID, inBackground: true)
        guard isOrganizingMemory(for: photoID) else { return saved }
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "MomentsAIOrganize") {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        guard taskID != .invalid else { return saved }
        Task { @MainActor [weak self] in
            let deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline, self?.isOrganizingMemory(for: photoID) == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        return saved
    }

    /// Commits writing on `photoID`: cancels any pending pause timer, saves the
    /// memory locally (succeeds offline too), ends the sitting, and hands newly
    /// added words to the shared `PhotoNoteService` in the background only when
    /// the trimmed text actually changed. Leaving without changes closes quietly
    /// with zero side effects (no save, no finish counter bump, no AI request).
    @discardableResult
    func finishWriting(
        for photoID: String,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Bool {
        closeBox(for: photoID, ritualsEnabled: ritualsEnabled, inBackground: false)
    }

    /// `inBackground`: the box is set aside, and the AI reads nothing yet.
    private func closeBox(
        for photoID: String,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled,
        inBackground: Bool
    ) -> Bool {
        writingSessions[photoID]?.saveTask?.cancel()
        writingSessions[photoID]?.saveTask = nil
        guard let session = writingSessions[photoID] else {
            pendingSealedPhotoIDs.remove(photoID)
            if !inBackground { leaveSetAsideBox(of: photoID) }
            return true
        }
        if inBackground, !session.wasEdited {
            writingSessions.removeValue(forKey: photoID)
            memoryDrafts.removeValue(forKey: photoID)
            pendingSealedPhotoIDs.remove(photoID)
            return true
        }
        defer {
            if writingSessions[photoID] == nil { letGo(session.box) }
            if writingSessions[photoID] == nil, session.wasEdited, !session.unsentDraftIDs.isEmpty {
                onUnsentWordsSettled(session.unsentDraftIDs)
            }
        }
        let before: String = session.textAtStart
        let text: String = memoryDrafts[photoID] ?? before
        if session.wroteOverUnseenWords, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || session.wasJoinedByDraft && !WritingLeaveOutcome.resolve(from: before, to: text).shouldSave {
            // The person never saw those words, so an emptied box gives them
            // back instead of deleting them.
            guard takeBack(session.letGo + [session.unsent], from: photoID) else { return false }
            memoryDrafts.removeValue(forKey: photoID)
            writingSessions.removeValue(forKey: photoID)
            pendingSealedPhotoIDs.remove(photoID)
            if !inBackground { leaveSetAsideBox(of: photoID) }
            return true
        }
        let outcome: WritingLeaveOutcome = WritingLeaveOutcome.resolve(from: before, to: text)
        switch outcome.commitAction {
        case .unchanged:
            let storedText: String = liveItem(id: photoID)?.ownMemory?.text ?? ""
            if session.didPersistIntermediateDraft,
               storedText == (session.baseline?.text ?? ""),
               storedText != before {
                memoryDrafts[photoID] = before
                guard persistDraft(for: photoID, clearDraftOnSuccess: true) != .failed else {
                    return false
                }
            } else {
                memoryDrafts.removeValue(forKey: photoID)
            }
            endSitting(session, of: photoID, inBackground: inBackground)
            pendingSealedPhotoIDs.remove(photoID)
            if !inBackground { leaveSetAsideBox(of: photoID) }
            return true
        case .cleared:
            guard persistDraft(for: photoID, clearDraftOnSuccess: true) != .failed else {
                return false
            }
            endSitting(session, of: photoID, inBackground: inBackground)
            if !inBackground { _ = removeSetAsideBox(of: photoID) }
            guard savedOwnMemoryText(for: photoID) == nil else { return true }
            memoryFinishedCount[photoID, default: 0] += 1
            if let item = liveItem(id: photoID) {
                notes.organize("", for: item, context: context)
            }
            return true
        case .sendToAI:
            guard persistDraft(for: photoID, clearDraftOnSuccess: true, ritualsEnabled: ritualsEnabled) != .failed else {
                return false
            }
            // The words of this box from before the background are new too.
            let addedWords: String = PhotoNoteService.addedWords(from: wordsKnownToAI(in: session, of: photoID), to: text)
            endSitting(session, of: photoID, inBackground: inBackground)
            memoryFinishedCount[photoID, default: 0] += 1
            guard !inBackground else { return true }
            _ = removeSetAsideBox(of: photoID)
            if let item = liveItem(id: photoID),
               Self.shouldOrganizeAddedWords(
                   storedMemory: item.ownMemory,
                   hasPartnerWrittenMemory: item.hasPartnerWrittenMemory,
                   ritualsEnabled: ritualsEnabled
               ) {
                notes.organize(addedWords, for: item, context: context)
            }
            return true
        }
    }

    /// `opened` is the sitting before its last save, which it may have noted.
    private func endSitting(_ opened: WritingSession, of photoID: String, inBackground: Bool) {
        let closed: WritingSession = writingSessions.removeValue(forKey: photoID) ?? opened
        if inBackground { setAside(closed, of: photoID) }
    }

    /// Updates the draft to `text` and immediately finishes writing.
    @discardableResult
    func finishWriting(_ text: String, for photoID: String) -> Bool {
        if writingSessions[photoID] == nil {
            beginWriting(for: photoID)
        }
        if memoryDrafts[photoID] != text {
            memoryDrafts[photoID] = text
            writingSessions[photoID]?.wasEdited = true
        }
        return finishWriting(for: photoID)
    }

    private func scheduleDraftSave(for photoID: String) {
        writingSessions[photoID]?.saveTask?.cancel()
        let delay: Duration = autosaveDelay
        writingSessions[photoID]?.saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.saveDraft(for: photoID)
        }
    }

    private enum DraftPersistResult {
        case failed
        case noChange
        case saved
    }

    /// Persists the current draft for `photoID` using the shared
    /// `LibraryMemoryPersistence` rules (conflict history, single edit
    /// revision per sitting, delete on empty) and `context.saveOrReport()`.
    @discardableResult
    private func persistDraft(for photoID: String, clearDraftOnSuccess: Bool, ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled) -> DraftPersistResult {
        guard let item = liveItem(id: photoID), var session = writingSessions[photoID] else {
            return .failed
        }
        let newText: String = memoryDrafts[photoID] ?? session.textAtStart
        let memory: Memory? = item.ownMemory
        let stored: LibraryMemorySnapshot? = memory.map(LibraryMemorySnapshot.init(memory:))
        if let stored, !stored.isAuthoredByCurrentUser {
            if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
            return .noChange
        }
        let decision: LibraryMemoryPersistenceDecision = LibraryMemoryPersistence.decision(
            draft: newText,
            wasEdited: session.wasEdited,
            baseline: session.baseline,
            stored: stored
        )

        var savedMemory: Memory?
        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        defer {
            session.keptPreviousText = LibraryMemoryPersistence.previousTextKept(after: decision, alreadyKept: session.keptPreviousText)
            if writingSessions[photoID] != nil {
                writingSessions[photoID] = session
            }
        }
        if let stored, decision != .noChange, stored.text != session.baseline?.text,
           !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            session.wroteOverUnseenWords = true
        }
        switch decision {
        case .noChange:
            if context.hasChanges, !context.saveOrReport() { return .failed }
            if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
            return .noChange
        case .conflict:
            guard session.wasEdited else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return .noChange
            }
            let trimmed: String = newText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let memory {
                guard stored?.isAuthoredByCurrentUser == true else {
                    if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                    return .noChange
                }
                if trimmed.isEmpty {
                    // Newer words from elsewhere stay: the person never saw them.
                    guard WritingBox.isUnchanged(memory, since: session.baseline) else {
                        if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                        return .noChange
                    }
                    deletedKeys.insert(SyncRecordKey(.memory, memory.id))
                    for revision in memory.revisions {
                        deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                    }
                    context.delete(memory)
                } else {
                    let revision = MemoryRevision(
                        text: memory.text,
                        editedBy: memory.updatedBy ?? MomentsAccount.localID,
                        baseRevision: memory.revision,
                        reason: "conflict",
                        memory: memory
                    )
                    context.insert(revision)
                    session.unsent.noteWritten(newText, in: memory.id, over: stored)
                    session.unsent.revisionIDs.append(revision.id)
                    memory.text = newText
                    memory.updatedAt = .edited(after: memory.updatedAt)
                    memory.updatedBy = MomentsAccount.localID
                    memory.revision += 1
                    savedMemory = memory
                    savedKeys.insert(SyncRecordKey(.memory, memory.id))
                    savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                }
            } else if !trimmed.isEmpty {
                // Remote sync deleted the baseline memory while the user was
                // editing: rescue the user's words as a fresh memory so they
                // persist locally and upload instead of silently evaporating.
                let pendingSeal: Bool? = ritualsEnabled && pendingSealedPhotoIDs.contains(photoID) ? true : nil
                let created = Memory(
                    text: newText,
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item,
                    sealedUntilBothWritten: pendingSeal
                )
                context.insert(created)
                session.unsent.noteWritten(newText, in: created.id, over: nil)
                savedMemory = created
                savedKeys.insert(SyncRecordKey(.memory, created.id))
            }
        case .delete:
            pendingSealedPhotoIDs.remove(photoID)
            guard let memory else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return .noChange
            }
            deletedKeys.insert(SyncRecordKey(.memory, memory.id))
            for revision in memory.revisions {
                deletedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
            }
            context.delete(memory)
        case .update:
            guard let memory else {
                if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
                return .noChange
            }
            if session.baseline != nil,
               LibraryMemoryPersistence.keepsPreviousText(previous: memory.text, new: newText, alreadyKept: session.keptPreviousText) {
                let revision = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    editedAt: memory.updatedAt,
                    baseRevision: memory.revision,
                    reason: "edit",
                    memory: memory
                )
                context.insert(revision)
                session.unsent.revisionIDs.append(revision.id)
                savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                session.keptPreviousText = true
            }
            if session.baseline == nil, memory.text != newText {
                let revision = MemoryRevision(
                    text: memory.text,
                    editedBy: memory.updatedBy ?? MomentsAccount.localID,
                    baseRevision: memory.revision,
                    reason: "late-arriving-memory",
                    memory: memory
                )
                context.insert(revision)
                session.unsent.revisionIDs.append(revision.id)
                savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
            }
            session.unsent.noteWritten(newText, in: memory.id, over: stored)
            memory.text = newText
            memory.updatedAt = .edited(after: memory.updatedAt)
            memory.updatedBy = MomentsAccount.localID
            memory.revision += 1
            savedMemory = memory
            savedKeys.insert(SyncRecordKey(.memory, memory.id))
        case .insert:
            let pendingSeal: Bool? = ritualsEnabled && pendingSealedPhotoIDs.contains(photoID) ? true : nil
            let newMemory = Memory(
                text: newText,
                author: .me,
                authorAccountID: MomentsAccount.localID,
                updatedBy: MomentsAccount.localID,
                mediaItem: item,
                sealedUntilBothWritten: pendingSeal
            )
            context.insert(newMemory)
            session.unsent.noteWritten(newText, in: newMemory.id, over: nil)
            savedMemory = newMemory
            savedKeys.insert(SyncRecordKey(.memory, newMemory.id))
        }

        // The change is in the context either way, so it is the new baseline;
        // on save failure the draft stays in `memoryDrafts` so nothing is lost.
        session.baseline = savedMemory.map(LibraryMemorySnapshot.init(memory:))
        if !clearDraftOnSuccess { session.box.willSave(savedKeys) }
        guard saveAndReport(savedKeys, deletedKeys) else { return .failed }
        if savedMemory != nil { pendingSealedPhotoIDs.remove(photoID) }
        if clearDraftOnSuccess { memoryDrafts.removeValue(forKey: photoID) }
        return .saved
    }

    // MARK: Comments

    static func commentDraftKey(memoryID: String, parentCommentID: String? = nil) -> String {
        "\(memoryID)|\(parentCommentID ?? "")"
    }

    func commentDraft(for memoryID: String, parentCommentID: String? = nil) -> String {
        commentDrafts[Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID)] ?? ""
    }

    func setCommentDraft(_ text: String, for memoryID: String, parentCommentID: String? = nil) {
        let key: String = Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID)
        if text.isEmpty {
            commentDrafts.removeValue(forKey: key)
        } else {
            commentDrafts[key] = text
        }
        persistCommentDrafts()
    }

    /// Every non-empty comment text grouped by memory ID in one revision-cached
    /// snapshot, avoiding O(N) per-memory queries during Moments projection.
    func commentTextsByMemoryID() -> [String: [String]] {
        let groupedComments: [String: [PhoneComment]] = commentsByMemoryID()
        var grouped: [String: [String]] = [:]
        grouped.reserveCapacity(groupedComments.count)
        for (memoryID, comments) in groupedComments {
            let texts: [String] = comments.compactMap { (comment: PhoneComment) -> String? in
                let trimmed: String = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if !texts.isEmpty {
                grouped[memoryID] = texts
            }
        }
        return grouped
    }

    /// Every comment grouped by memory ID (oldest first) in one revision-cached
    /// SwiftData fetch, for views like Recent and ChapterRead.
    func commentsByMemoryID() -> [String: [PhoneComment]] {
        let key = CommentsCacheKey(
            commentsRevision: commentsRevision,
            writtenTextRevision: store.writtenTextRevision,
            saveGeneration: activitySaveGeneration
        )
        if cachedCommentsKey == key {
            return cachedCommentsByMemoryID
        }
        commentsFetchCount &+= 1
        let descriptor = FetchDescriptor<Comment>(
            sortBy: [SortDescriptor(\Comment.createdAt), SortDescriptor(\Comment.id)]
        )
        let rows: [Comment] = (try? context.fetch(descriptor)) ?? []
        var grouped: [String: [PhoneComment]] = [:]
        for row in rows {
            grouped[row.memoryID, default: []].append(PhoneComment(row))
        }
        cachedCommentsKey = key
        cachedCommentsByMemoryID = grouped
        cachedCommentThreadsByMemoryID.removeAll(keepingCapacity: true)
        return grouped
    }

    /// Maps each stored memory ID to its `updatedAt` timestamp in one revision-
    /// cached batch fetch so Recent sorts partner memories without scroll churn.
    func memoryUpdatedDates() -> [String: Date] {
        let key = MemoryDatesCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            saveGeneration: activitySaveGeneration
        )
        if cachedMemoryDatesKey == key {
            return cachedMemoryDates
        }
        memoryDatesFetchCount &+= 1
        var descriptor = FetchDescriptor<Memory>()
        descriptor.propertiesToFetch = [\.id, \.updatedAt]
        let rows: [Memory] = (try? context.fetch(descriptor)) ?? []
        var dates: [String: Date] = [:]
        dates.reserveCapacity(rows.count)
        for row in rows {
            dates[row.id] = row.updatedAt
        }
        cachedMemoryDatesKey = key
        cachedMemoryDates = dates
        return dates
    }

    /// Whole-chapter and day-level memories (`CollectionMemory`) for `chapterID`
    /// and its day keys, ordered oldest-first for `ChapterReadPage`.
    /// Backed by a revision-keyed in-memory snapshot so 120Hz scrolling runs
    /// zero SwiftData queries.
    func collectionMemories(
        forChapter chapterID: String,
        dayKeys: Set<String> = []
    ) -> [ChapterReadCollectionMemory] {
        let key = CollectionMemoriesCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
        if cachedCollectionMemoriesKey != key {
            collectionMemoriesFetchCount &+= 1
            let descriptor = FetchDescriptor<CollectionMemory>(
                sortBy: [SortDescriptor(\CollectionMemory.createdAt), SortDescriptor(\CollectionMemory.id)]
            )
            let rows: [CollectionMemory] = (try? context.fetch(descriptor)) ?? []
            cachedAllCollectionMemories = rows.compactMap { (row: CollectionMemory) -> ChapterReadCollectionMemory? in
                let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                switch row.scope {
                case .trip:
                    return ChapterReadCollectionMemory(
                        id: row.id,
                        scope: .trip,
                        scopeKey: row.scopeKey,
                        text: trimmed,
                        isOwn: AuthorNames.isLocal(row.authorAccountID),
                        sourceNoteID: row.sourceNoteID
                    )
                case .day:
                    return ChapterReadCollectionMemory(
                        id: row.id,
                        scope: .day,
                        scopeKey: row.scopeKey,
                        text: trimmed,
                        isOwn: AuthorNames.isLocal(row.authorAccountID),
                        sourceNoteID: row.sourceNoteID
                    )
                default:
                    return nil
                }
            }
            cachedCollectionMemoriesKey = key
        }
        return cachedAllCollectionMemories.filter { (memory: ChapterReadCollectionMemory) -> Bool in
            switch memory.scope {
            case .trip:
                return memory.scopeKey == chapterID
            case .day:
                return dayKeys.isEmpty || dayKeys.contains(memory.scopeKey)
            default:
                return false
            }
        }
    }

    /// Pure rule deciding whether a chapter's title was authored by the partner
    /// (and should therefore translate when automatic translation is on).
    /// An explicit non-empty `updatedBy` wins; otherwise a shared chapter
    /// received from the partner (`isShared && !isShareOwner`) counts as
    /// partner-named while own chapters stay untouched.
    static func isPartnerNamedChapter(
        updatedBy: String?,
        isShared: Bool,
        isShareOwner: Bool
    ) -> Bool {
        if let raw = updatedBy?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return !AuthorNames.isLocal(raw)
        }
        return isShared && !isShareOwner
    }

    /// Revision-cached partner-title check for `ChapterReadPage` and
    /// `RecentPage` so 120Hz scrolling runs zero SwiftData queries.
    func isChapterNamedByPartner(
        _ chapterID: String,
        isShared: Bool,
        isShareOwner: Bool
    ) -> Bool {
        let key = CollectionMemoriesCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
        if cachedTripUpdatedByKey != key {
            let rows: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
            var map: [String: String] = [:]
            map.reserveCapacity(rows.count)
            for trip in rows {
                if let updatedBy = trip.updatedBy, !updatedBy.isEmpty {
                    map[trip.id] = updatedBy
                }
            }
            cachedTripUpdatedByID = map
            cachedTripUpdatedByKey = key
        }
        return Self.isPartnerNamedChapter(
            updatedBy: cachedTripUpdatedByID[chapterID],
            isShared: isShared,
            isShareOwner: isShareOwner
        )
    }

    /// Every comment under `memoryID`, oldest first (O(1) lookup from the
    /// revision-cached snapshot).
    func comments(for memoryID: String) -> [PhoneComment] {
        commentsByMemoryID()[memoryID] ?? []
    }

    /// Comments under `memoryID`, grouped into one-level threads and cached per
    /// revision so scrolling `ChapterReadPage` never re-queries or re-sorts.
    func commentThreads(for memoryID: String) -> [PhoneCommentThread] {
        let grouped: [String: [PhoneComment]] = commentsByMemoryID()
        if let cached = cachedCommentThreadsByMemoryID[memoryID] {
            return cached
        }
        let threads: [PhoneCommentThread] = PhoneCommentThread.threads(grouped[memoryID] ?? [])
        cachedCommentThreadsByMemoryID[memoryID] = threads
        return threads
    }

    /// How many comments are written under `memoryID` (O(1) cached lookup).
    func commentCount(for memoryID: String) -> Int {
        commentsByMemoryID()[memoryID]?.count ?? 0
    }

    /// Adds a local comment under `memoryID` (optionally replying to
    /// `parentCommentID`). Returns the saved comment, or nil when the text is
    /// blank, the memory does not exist, or saving failed. A line written on
    /// a notification brings the `id` it was given before the app opened and
    /// leaves the draft under that comment alone.
    @discardableResult
    func addComment(
        _ text: String,
        to memoryID: String,
        replyingTo parentCommentID: String? = nil,
        id: String = UUID().uuidString,
        clearsDraft: Bool = true,
        now: Date = .now
    ) -> PhoneComment? {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, memoryExists(id: memoryID) else { return nil }
        let comment = Comment(
            id: id,
            memoryID: memoryID,
            parentCommentID: parentCommentID,
            text: trimmed,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now
        )
        context.insert(comment)
        guard saveNonMediaLocally() else {
            context.delete(comment)
            return nil
        }
        onLocalSave([SyncRecordKey(.comment, comment.id)], [])
        if clearsDraft {
            commentDrafts.removeValue(forKey: Self.commentDraftKey(memoryID: memoryID, parentCommentID: parentCommentID))
            persistCommentDrafts()
        }
        commentsRevision &+= 1
        return PhoneComment(comment)
    }

    /// Deletes one of this person's own comments locally. Never deletes the
    /// partner's comment.
    @discardableResult
    func deleteComment(id commentID: String) -> Bool {
        var descriptor = FetchDescriptor<Comment>(predicate: #Predicate<Comment> { $0.id == commentID })
        descriptor.fetchLimit = 1
        guard let comment = try? context.fetch(descriptor).first,
              AuthorNames.isLocal(comment.authorAccountID) else { return false }
        context.delete(comment)
        guard saveNonMediaLocally() else { return false }
        onLocalSave([], [SyncRecordKey(.comment, commentID)])
        commentsRevision &+= 1
        return true
    }

    // MARK: Memory Stamps (#20, CoupleRituals)

    func stampsByMemoryID() -> [String: [MemoryStampEntry]] {
        let key = StampsCacheKey(stampsRevision: stampsRevision, writtenTextRevision: store.writtenTextRevision, saveGeneration: contextSaveGeneration)
        if cachedStampsKey == key { return cachedStampsByMemoryID }
        let rows: [MemoryStamp] = (try? context.fetch(FetchDescriptor<MemoryStamp>(sortBy: [SortDescriptor(\MemoryStamp.changedAt)]))) ?? []
        var grouped: [String: [MemoryStampEntry]] = [:]
        for row in rows {
            guard let kind = row.stampKind else { continue }
            grouped[row.memoryID, default: []].append(MemoryStampEntry(author: AuthorNames.isLocal(row.accountID) ? .me : .partner, kind: kind, stampedAt: row.changedAt))
        }
        cachedStampsByMemoryID = grouped.mapValues { MemoryStampRules.normalize($0, policy: .default) }
        cachedStampsKey = key
        return cachedStampsByMemoryID
    }

    func myStamp(for memoryID: String) -> MemoryStampKind? { stampsByMemoryID()[memoryID]?.first(where: { $0.author == .me })?.kind }
    func partnerStamp(for memoryID: String) -> MemoryStampKind? { stampsByMemoryID()[memoryID]?.first(where: { $0.author == .partner })?.kind }

    @discardableResult
    func toggleMyStamp(_ kind: MemoryStampKind, on memoryID: String, now: Date = .now) -> MemoryStampKind? {
        guard !memoryID.isEmpty else { return nil }
        let nextKind = MemoryStampRules.toggle(kind, by: .me, in: stampsByMemoryID()[memoryID] ?? [], at: now, policy: .default).first(where: { $0.author == .me })?.kind
        let recordID: String
        if let existing = try? MemoryStamp.lookup(memoryID: memoryID, accountID: MomentsAccount.localID, in: context) {
            existing.stampKind = nextKind; existing.changedAt = .edited(after: existing.changedAt, now: now); recordID = existing.id
        } else if let nextKind {
            let row = MemoryStamp(memoryID: memoryID, accountID: MomentsAccount.localID, stampKindRaw: nextKind.rawValue, changedAt: now)
            context.insert(row); recordID = row.id
        } else {
            return nil
        }
        guard saveNonMediaLocally() else { return nil }
        onLocalSave([SyncRecordKey(.memoryStamp, recordID)], [])
        stampsRevision &+= 1
        return nextKind
    }

    // MARK: Favorites

    /// Whether this person marked `photoID` as a favorite (O(1) cached lookup).
    func isFavorite(photoID: String) -> Bool {
        favoritePhotoIDs().contains(photoID)
    }

    /// All photo IDs currently marked as favorite by this person in one
    /// revision-cached batch fetch.
    func favoritePhotoIDs() -> Set<String> {
        let accountID: String = MomentsAccount.localID
        let key = FavoritesCacheKey(
            favoritesRevision: favoritesRevision,
            storeFavoriteRevision: store.favoriteRevision,
            saveGeneration: contextSaveGeneration,
            accountID: accountID
        )
        if cachedFavoritesKey == key {
            return cachedFavoritePhotoIDs
        }
        favoritesFetchCount &+= 1
        let descriptor = FetchDescriptor<Favorite>(
            predicate: #Predicate<Favorite> { $0.accountID == accountID && $0.isFavorite }
        )
        let rows: [Favorite] = (try? context.fetch(descriptor)) ?? []
        var ids = Set<String>()
        ids.reserveCapacity(rows.count)
        for row in rows {
            if let mediaID = row.mediaID ?? row.mediaItem?.id {
                ids.insert(mediaID)
            }
        }
        cachedFavoritesKey = key
        cachedFavoritePhotoIDs = ids
        return ids
    }

    /// All photo IDs currently marked as favorite by the partner in one
    /// revision-cached batch fetch (used by Recap's "Both Favorited" collection).
    func partnerFavoritePhotoIDs(localAccountID: String = MomentsAccount.localID) -> Set<String> {
        let key = FavoritesCacheKey(
            favoritesRevision: favoritesRevision,
            storeFavoriteRevision: store.favoriteRevision,
            saveGeneration: contextSaveGeneration,
            accountID: localAccountID
        )
        if cachedPartnerFavoritesKey == key {
            return cachedPartnerFavoritePhotoIDs
        }
        let descriptor = FetchDescriptor<Favorite>(predicate: #Predicate<Favorite> { $0.isFavorite })
        let rows: [Favorite] = (try? context.fetch(descriptor)) ?? []
        var ids = Set<String>()
        for row in rows where row.accountID != localAccountID && !(localAccountID == MomentsAccount.localID && AuthorNames.isLocal(row.accountID)) {
            if let mediaID = row.mediaID ?? row.mediaItem?.id { ids.insert(mediaID) }
        }
        cachedPartnerFavoritesKey = key
        cachedPartnerFavoritePhotoIDs = ids
        return ids
    }

    /// Sets `photoID`'s favorite state locally. Returns false when the photo
    /// is missing or saving failed.
    @discardableResult
    func setFavorite(_ value: Bool, for photoID: String) -> Bool {
        guard let item = liveItem(id: photoID) else { return false }
        if item.isFavorite == value { return true }
        item.setFavorite(value, accountID: MomentsAccount.localID, context: context)
        let favoriteID: String = Favorite.recordID(mediaID: item.id, accountID: MomentsAccount.localID)
        let key = SyncRecordKey(.favorite, favoriteID)
        guard saveFavoritesLocally() else {
            pendingRetryFavoriteKeys.insert(key)
            return false
        }
        var keys = pendingRetryFavoriteKeys
        pendingRetryFavoriteKeys.removeAll()
        keys.insert(key)
        onLocalSave(keys, [])
        favoritesRevision &+= 1
        return true
    }

    /// Toggles `photoID`'s favorite state locally and returns the new state,
    /// or nil when the photo is missing or saving failed.
    @discardableResult
    func toggleFavorite(for photoID: String) -> Bool? {
        guard let item = liveItem(id: photoID) else { return nil }
        let next: Bool = !item.isFavorite
        guard setFavorite(next, for: photoID) else { return nil }
        return next
    }

    /// Whether a photo shown as one tile with its folded copies
    /// (`ChapterShelf.foldedPhotoIDs(for:)`) counts as a favorite: any copy is.
    func isFavorite(foldedIDs: [String]) -> Bool {
        let favorites: Set<String> = favoritePhotoIDs()
        return foldedIDs.contains { favorites.contains($0) }
    }

    /// Toggles a photo shown as one tile with its folded copies, as the photo
    /// page's heart does: when any copy is a favorite, every favorite copy is
    /// cleared; otherwise `photoID` itself becomes a favorite. Returns false
    /// when nothing could be saved.
    @discardableResult
    func toggleFavorite(for photoID: String, foldedIDs: [String]) -> Bool {
        let favorites: Set<String> = favoritePhotoIDs()
        let favorited: [String] = foldedIDs.filter { favorites.contains($0) }
        guard !favorited.isEmpty else {
            return setFavorite(true, for: photoID)
        }
        var didSave = false
        for id in favorited where setFavorite(false, for: id) {
            didSave = true
        }
        return didSave
    }

    /// Sets the favorite state for a batch of photos in one SwiftData save and
    /// one push-only sync notification. Clearing (`value == false`) clears
    /// every folded counterpart copy as well, matching `toggleFavorite(for:foldedIDs:)`.
    /// Returns `false` when no live item matched any requested ID or saving failed.
    @discardableResult
    func setFavorites(
        _ value: Bool,
        for photoIDs: [String],
        foldedIDsByPhoto: [String: [String]] = [:]
    ) -> Bool {
        guard !photoIDs.isEmpty else { return true }
        let accountID: String = MomentsAccount.localID
        var savedKeys = Set<SyncRecordKey>()
        var seen = Set<String>()
        var matchedAnyLiveItem = false

        for photoID in photoIDs {
            let folded: [String] = {
                if let list = foldedIDsByPhoto[photoID], !list.isEmpty {
                    return list
                }
                return [photoID]
            }()
            if value {
                // Skip writing a duplicate Favorite on the primary photo when
                // a folded counterpart copy is already favorited.
                var alreadyFavoritedViaCopy = false
                for copyID in folded {
                    guard let copy = liveItem(id: copyID) else { continue }
                    matchedAnyLiveItem = true
                    if copy.isFavorite {
                        alreadyFavoritedViaCopy = true
                        break
                    }
                }
                if alreadyFavoritedViaCopy { continue }
                guard seen.insert(photoID).inserted, let item = liveItem(id: photoID) else { continue }
                matchedAnyLiveItem = true
                if item.isFavorite != true {
                    item.setFavorite(true, accountID: accountID, context: context)
                    let favoriteID: String = Favorite.recordID(mediaID: item.id, accountID: accountID)
                    savedKeys.insert(SyncRecordKey(.favorite, favoriteID))
                }
            } else {
                for targetID in folded where seen.insert(targetID).inserted {
                    guard let item = liveItem(id: targetID) else { continue }
                    matchedAnyLiveItem = true
                    guard item.isFavorite != false else { continue }
                    item.setFavorite(false, accountID: accountID, context: context)
                    let favoriteID: String = Favorite.recordID(mediaID: item.id, accountID: accountID)
                    savedKeys.insert(SyncRecordKey(.favorite, favoriteID))
                }
            }
        }
        guard matchedAnyLiveItem else { return false }
        guard !savedKeys.isEmpty else { return true }
        guard saveFavoritesLocally() else {
            pendingRetryFavoriteKeys.formUnion(savedKeys)
            return false
        }
        var keys = pendingRetryFavoriteKeys
        pendingRetryFavoriteKeys.removeAll()
        keys.formUnion(savedKeys)
        onLocalSave(keys, [])
        favoritesRevision &+= 1
        return true
    }

    private func saveFavoritesLocally() -> Bool {
        favoriteSaveDepth += 1
        defer { favoriteSaveDepth -= 1 }
        return saveNonMediaLocally()
    }

    private func flushPendingRetryFavoritesIfNeeded() {
        // Only flush once `self.context` has no remaining unsaved changes, so a
        // background context save or stale async `didSave` never drains keys
        // whose `Favorite` rows are still unpersisted in `self.context`.
        guard !pendingRetryFavoriteKeys.isEmpty, !context.hasChanges else { return }
        let keys = pendingRetryFavoriteKeys
        pendingRetryFavoriteKeys.removeAll()
        onLocalSave(keys, [])
        favoritesRevision &+= 1
    }

    // MARK: Media playback & grid badges (A-12)

    /// Exact version token for the unified media index (`recentMediaIndex()`
    /// and `mediaBadgesByPhotoID()`). Ignores unrelated memory, comment,
    /// favorite, and draft saves while refreshing immediately on imported,
    /// edited, or deleted `MediaItem` rows.
    var mediaIndexVersion: RecentMediaIndexVersion {
        RecentMediaIndexVersion(
            serial: store.serial,
            photoPlaceRevision: store.photoPlaceRevision,
            liveItemsGeneration: store.liveItemsGeneration,
            mediaSaveGeneration: mediaSaveGeneration
        )
    }

    /// Exact version token for memory dates and comments read by `RecentPage`.
    var recentActivityVersion: RecentActionsActivityVersion {
        RecentActionsActivityVersion(
            commentsRevision: commentsRevision,
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            saveGeneration: activitySaveGeneration
        )
    }

    /// Exact version token for synced partner-activity read IDs read by `RecentPage`.
    var recentReadStateVersion: RecentActionsReadStateVersion {
        RecentActionsReadStateVersion(
            writtenTextRevision: store.writtenTextRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
    }

    /// Exact version token for synced day memories and pre-import photo drafts
    /// read by `RecentPage`.
    var recentDayDraftVersion: RecentActionsDayDraftVersion {
        RecentActionsDayDraftVersion(
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
    }

    /// Returns cached kind & duration badges for every live `MediaItem`,
    /// backed by the single unified `recentMediaIndex()` fetch.
    func mediaBadgesByPhotoID() -> [String: PhoneMediaBadge] {
        recentMediaIndex().badgesByMediaID
    }

    func mediaDuration(for photoID: String) -> Double? {
        mediaBadgesByPhotoID()[photoID]?.duration
    }

    func isLivePhoto(for photoID: String) -> Bool {
        mediaBadgesByPhotoID()[photoID]?.isLivePhoto ?? false
    }

    /// Plain-value playback metadata for `photoID` (`WritingPage` video and
    /// Live Photo resolution).
    func mediaPlaybackInfo(for photoID: String) -> PhoneMediaPlaybackInfo? {
        _ = store.chapterSourcesRevision
        guard let item = liveItem(id: photoID) else { return nil }
        return PhoneMediaPlaybackInfo(
            photoID: item.id,
            kind: item.kind,
            duration: item.duration,
            isOwnPhoto: SyncModelCoding.isOwnPhoto(item),
            photosLocalIdentifier: item.photosLocalIdentifier,
            photosCloudIdentifier: item.photosCloudIdentifier
        )
    }

    /// The chapter the photo says it is in, also when this phone does not have
    /// that chapter.
    func storedChapterID(ofPhoto photoID: String) -> String? {
        _ = store.chapterSourcesRevision
        return liveItem(id: photoID)?.tripID
    }

    /// Resolves a local Apple Photos `localIdentifier` on this iPhone for
    /// zero-bandwidth native video / Live Photo playback. Never prompts for
    /// Photos permission; returns nil when unavailable (for example, a partner's
    /// shared video that carries only a synced still preview frame).
    func resolveLocalPhotosAssetIdentifier(for info: PhoneMediaPlaybackInfo) async -> String? {
        guard info.isVideo || info.isLivePhoto else { return nil }

        let hasInjectedResolver: Bool = checkLocalPhotoPresence != nil || resolveCloudToLocalPhotoID != nil
        if !hasInjectedResolver {
            let status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { return nil }
        }
        let presenceChecker: @Sendable (String) async -> Bool = checkLocalPhotoPresence ?? { localID in
            await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject != nil
            }.value
        }
        let cloudMapper: @Sendable ([String]) async -> [String: String] = resolveCloudToLocalPhotoID ?? { cloudIDs in
            await Task.detached(priority: .userInitiated) {
                let identifiers = cloudIDs.map(PHCloudIdentifier.init(stringValue:))
                let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: identifiers)
                var resolved: [String: String] = [:]
                for (cloud, result) in mappings {
                    if case .success(let localID) = result {
                        resolved[cloud.stringValue] = localID
                    }
                }
                return resolved
            }.value
        }

        if let localID = info.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localID.isEmpty,
           await presenceChecker(localID) {
            return localID
        }

        guard info.isOwnPhoto,
              let cloudID = info.photosCloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cloudID.isEmpty else {
            return nil
        }

        let mapped: [String: String] = await cloudMapper([cloudID])
        if let resolvedLocal = mapped[cloudID], !resolvedLocal.isEmpty {
            return resolvedLocal
        }
        return nil
    }

    // MARK: Recent pre-import synced drafts, day memories & read state (A-11)

    /// Builds a unified revision-cached lookup linking Apple Photos local and
    /// cloud identifiers to live synced `MediaItem` IDs and media badges
    /// (shared with `mediaBadgesByPhotoID()`).
    func recentMediaIndex() -> PhoneRecentMediaIndex {
        let key: RecentMediaIndexVersion = mediaIndexVersion
        if cachedRecentMediaIndexKey == key, let cached = cachedRecentMediaIndexValue {
            return cached
        }
        mediaIndexFetchCount &+= 1
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.deletedAt == nil }
        )
        descriptor.propertiesToFetch = [\.id, \.kindRaw, \.duration, \.photosLocalIdentifier, \.photosCloudIdentifier]
        let rows: [MediaItem] = (try? context.fetch(descriptor)) ?? []
        var byLocal: [String: String] = [:]
        var byCloud: [String: String] = [:]
        var badges: [String: PhoneMediaBadge] = [:]
        badges.reserveCapacity(rows.count)
        for row in rows {
            badges[row.id] = PhoneMediaBadge(kind: row.kind, duration: row.duration)
            if let local = row.photosLocalIdentifier, !local.isEmpty, byLocal[local] == nil {
                byLocal[local] = row.id
            }
            if let cloud = row.photosCloudIdentifier, !cloud.isEmpty, byCloud[cloud] == nil {
                byCloud[cloud] = row.id
            }
        }
        let built = PhoneRecentMediaIndex(
            mediaIDByLocalID: byLocal,
            mediaIDByCloudID: byCloud,
            badgesByMediaID: badges
        )
        cachedRecentMediaIndexKey = key
        cachedRecentMediaIndexValue = built
        return built
    }

    /// Reads own day-level memories persisted as real synced `CollectionMemory`
    /// records (`scope == .day`), keyed by `yyyy-MM-dd` day key (revision-cached).
    func recentDayMemories() -> [String: String] {
        let key = CollectionMemoriesCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
        if cachedRecentDayMemoriesKey == key {
            return cachedRecentDayMemories
        }
        let dayScope: String = NoteMemoryScope.day.rawValue
        let descriptor = FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == dayScope },
            sortBy: [SortDescriptor(\CollectionMemory.updatedAt), SortDescriptor(\CollectionMemory.id)]
        )
        let rows: [CollectionMemory] = (try? context.fetch(descriptor)) ?? []
        var map: [String: String] = [:]
        for row in rows where AuthorNames.isLocal(row.authorAccountID) {
            let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            map[row.scopeKey] = trimmed
        }
        cachedRecentDayMemoriesKey = key
        cachedRecentDayMemories = map
        return map
    }

    /// This person's texts of a day, the one the page shows
    /// (``recentDayMemories()``) first.
    private func ownDayMemories(for dayKey: String) -> [CollectionMemory] {
        let dayScope: String = NoteMemoryScope.day.rawValue
        let descriptor = FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == dayScope && $0.scopeKey == dayKey },
            sortBy: [SortDescriptor(\CollectionMemory.updatedAt, order: .reverse), SortDescriptor(\CollectionMemory.id, order: .reverse)]
        )
        return ((try? context.fetch(descriptor)) ?? []).filter { (row: CollectionMemory) -> Bool in
            AuthorNames.isLocal(row.authorAccountID) && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// ``recentDayMemories()`` once nothing waits for a save that failed.
    func savedRecentDayMemories() -> [String: String] {
        context.hasChanges ? [:] : recentDayMemories()
    }

    /// What an editor of this day's words opens on: words typed in no
    /// chapter. Others belong to their chapter or photo, whoever sees it.
    func editedDayMemory(for dayKey: String) -> EditedCollectionMemory {
        let typed: CollectionMemory? = typedDayMemory(for: dayKey)
        return EditedCollectionMemory(id: typed?.id, sourceNoteID: typed?.sourceNoteID)
    }

    func typedDayMemory(for dayKey: String) -> CollectionMemory? {
        ownDayMemories(for: dayKey).first { (row: CollectionMemory) -> Bool in CollectionMemory.isTyped(row.sourceNoteID, inChapter: nil) }
    }

    /// Creates, updates, or deletes the user's day-level memory in SwiftData as
    /// `CollectionMemory(scope: .day, scopeKey: dayKey)` so words never stay
    /// only on this phone. Only the text the editor was opened on changes:
    /// another of the day may be shared when this one is not. New words here
    /// are in no chapter, so they stay with the writer.
    @discardableResult
    func saveRecentDayMemory(_ text: String, for dayKey: String, edited: EditedCollectionMemory? = nil) -> Bool {
        let trimmedKey: String = dayKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return false }
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let edited: EditedCollectionMemory = edited ?? editedDayMemory(for: trimmedKey)
        let existing: CollectionMemory? = edited.find(in: ownDayMemories(for: trimmedKey))

        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()

        if trimmed.isEmpty {
            guard let existing else { return true }
            deletedKeys.insert(SyncRecordKey(.collectionMemory, existing.id))
            context.delete(existing)
        } else if let existing {
            if existing.text != trimmed {
                existing.rewrite(trimmed, inChapter: nil)
                existing.sourceNoteID = existing.sourceNoteID ?? CollectionMemory.typedSource(inChapter: nil)
                savedKeys.insert(SyncRecordKey(.collectionMemory, existing.id))
            }
        } else {
            let created = CollectionMemory(
                id: edited.newID,
                scope: .day,
                scopeKey: trimmedKey,
                text: trimmed,
                authorAccountID: MomentsAccount.localID,
                sourceNoteID: edited.source(inChapter: nil)
            )
            context.insert(created)
            savedKeys.insert(SyncRecordKey(.collectionMemory, created.id))
        }

        // Unchanged words may still wait for a save that failed before.
        guard !savedKeys.isEmpty || !deletedKeys.isEmpty else { return !context.hasChanges || saveNonMediaLocally() }
        guard saveNonMediaLocally() else { return false }
        onLocalSave(savedKeys, deletedKeys)
        recentSyncRevision &+= 1
        return true
    }

    /// Reads a pending pre-import `Recent` photo draft keyed by `cloudID` from
    /// SwiftData `LocalDecision` (`moments.recent.draft.<cloudID>`) or its
    /// mirrored own-zone `CollectionMemory`, served from a revision-cached map.
    func recentLocalPhotoDraft(forCloudIdentifier cloudID: String?) -> String {
        guard let cleaned = cloudID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty else {
            return ""
        }
        return recentLocalPhotoDraftsByCloudID()[cleaned] ?? ""
    }

    private func recentLocalPhotoDraftsByCloudID() -> [String: String] {
        let key = ReadActivityCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
        if cachedRecentDraftsKey == key {
            return cachedRecentDraftsByCloudID
        }
        var map: [String: String] = [:]
        let photoScope: String = NoteMemoryScope.photo.rawValue
        let mirroredRows: [CollectionMemory] = (try? context.fetch(FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == photoScope }
        ))) ?? []
        for row in mirroredRows where AuthorNames.isLocal(row.authorAccountID) {
            guard let cloudID = RecentSyncKeys.cloudID(fromDraftKey: row.scopeKey) else { continue }
            let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                map[cloudID] = trimmed
            }
        }
        let decisionRows: [LocalDecision] = (try? context.fetch(FetchDescriptor<LocalDecision>())) ?? []
        for row in decisionRows {
            guard let cloudID = RecentSyncKeys.cloudID(fromDraftKey: row.key),
                  let text = LibraryDecisions.decode(row.value) as? String else {
                continue
            }
            let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                map[cloudID] = trimmed
            }
        }
        cachedRecentDraftsKey = key
        cachedRecentDraftsByCloudID = map
        return map
    }

    /// Persists a memory written on a local `Recent` photo:
    /// 1. If a synced/imported `MediaItem` already matches `localIdentifier` or
    ///    `cloudIdentifier`, writes directly into a real `Memory` on that item.
    /// 2. Otherwise, persists under `LocalDecision` key
    ///    `moments.recent.draft.<cloudID>` AND mirrors to a private `moments-own`
    ///    `CollectionMemory(scope: .photo, scopeKey: ...)` so words sync across
    ///    the user's own devices immediately without leaking to `moments-shared`.
    ///
    /// `openedWith` is what the box held when it was opened. Leaving it empty
    /// deletes the item's memory only if those were the words the person saw.
    ///
    /// Until the box is left, a paused draft stays on this phone and is not
    /// merged into a photo that arrives meanwhile (``UnfinishedWords``).
    @discardableResult
    func saveRecentLocalPhotoDraft(
        _ text: String,
        localIdentifier: String,
        cloudIdentifier: String?,
        stage: RecentDraftStage = .finished,
        openedWith: String = ""
    ) -> RecentDraftSaveOutcome {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCloud: String? = cloudIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        // The box knows it still when the system photo is gone.
        let validCloud: String? = (cleanedCloud?.isEmpty == false) ? cleanedCloud : recentDraftBoxes[localIdentifier]?.cloudID

        let libraryItem: MediaItem? = findLiveMediaItem(localIdentifier: localIdentifier, cloudIdentifier: validCloud)
        if stage == .takenBack {
            // The remark goes, also when the photo left meanwhile; a version
            // that came from elsewhere stays.
            let sittingID: String? = writingSessions.first { $0.value.recentLocalID == localIdentifier }?.key
                ?? setAsideBoxes.first { $0.value.recentLocalID == localIdentifier }?.key
            let savedIDs: Set<String> = sittingID.map(savedMemoryIDs(inSittingOf:)) ?? []
            for mediaID in Set([libraryItem?.id, sittingID].compactMap { $0 }) {
                discardWritingForDailyQuickSend(for: mediaID)
            }
            let own: [Memory] = libraryItem.map { [$0.ownMemory].compactMap { $0 } } ?? memoriesWithoutPhoto(savedIDs)
            let isInMemory: Bool = trimmed.isEmpty || own.contains { Self.memory($0, hasHad: trimmed) }
            // A pause wrote over words that were waiting for this photo: those
            // wait again, and join it if it is here now.
            let hidWaitingWords: Bool = recentDraftBoxes[localIdentifier] != nil
            let knowsPhoto: Bool = libraryItem != nil || sittingID != nil
            if knowsPhoto, isInMemory || !hidWaitingWords {
                if let validCloud {
                    clearPendingRecentDraft(forCloudID: validCloud)
                }
                // Words from before that never joined the photo wait on this iPhone.
                return isInMemory ? .heldInLibrary : .savedLocalOnly
            }
        } else if let matchingItem = libraryItem {
            if stage == .pause {
                return pauseRecentWriting(trimmed, for: matchingItem.id, localIdentifier: localIdentifier, cloudID: validCloud)
            }
            if !trimmed.isEmpty {
                if stage == .background {
                    updateDraft(trimmed, for: matchingItem.id)
                    writingSessions[matchingItem.id]?.recentLocalID = localIdentifier
                }
                let isSaved: Bool = stage == .background
                    ? commitForBackground(for: matchingItem.id) : finishWriting(trimmed, for: matchingItem.id)
                guard isSaved else {
                    // The words are in the context: the draft goes with the save that writes them.
                    if let paused = recentDraftBoxes[localIdentifier] { clearPendingRecentDraft(forCloudID: paused.cloudID) }
                    return .savedLocalOnly
                }
                if let validCloud {
                    clearPendingRecentDraft(forCloudID: validCloud)
                }
                return .attachedToMediaItem(mediaID: matchingItem.id)
            } else {
                guard emptyRecentWriting(for: matchingItem, openedWith: openedWith) else {
                    if let paused = recentDraftBoxes[localIdentifier] { clearPendingRecentDraft(forCloudID: paused.cloudID) }
                    return .savedLocalOnly
                }
                if let validCloud {
                    clearPendingRecentDraft(forCloudID: validCloud)
                }
                return .cleared
            }
        }

        guard let validCloud else {
            return trimmed.isEmpty ? .cleared : .savedLocalOnly
        }

        let key: String = RecentSyncKeys.draftKey(forCloudID: validCloud)
        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        if stage == .pause {
            let box: WritingBox = recentDraftBoxes[localIdentifier]?.box ?? WritingBox()
            recentDraftBoxes[localIdentifier] = (box, validCloud, trimmed)
            box.willSave([CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: key)])
            // No idle limit: once merged, a daily-only remark could not be told
            // from words meant for the photo. A phone left alone locks, which
            // counts as leaving.
            box.holdUntilDropped()
        }
        defer { if stage != .pause { leaveRecentDraft(forCloudID: validCloud) } }

        if trimmed.isEmpty {
            deleteLocalDecision(forKey: key)
            deleteMirroredPhotoDraft(forKey: key, deletedKeys: &deletedKeys)
            guard saveAndReport([], deletedKeys) else { return .cleared }
            recentSyncRevision &+= 1
            return .cleared
        }

        upsertLocalDecision(string: trimmed, forKey: key)
        upsertMirroredPhotoDraft(text: trimmed, forKey: key, savedKeys: &savedKeys, deletedKeys: &deletedKeys)
        if stage == .pause { recentDraftBoxes[localIdentifier]?.box.willSave(savedKeys) }
        guard saveAndReport(savedKeys, deletedKeys) else { return .savedLocalOnly }
        recentSyncRevision &+= 1
        if libraryItem != nil {
            leaveRecentDraft(forCloudID: validCloud)
            reconcilePendingRecentDrafts(localToCloudID: [localIdentifier: validCloud])
            return .heldInLibrary
        }
        return .savedSyncedDraft(cloudID: validCloud)
    }

    /// The box of a photo not in the library was left: its draft may go.
    private func leaveRecentDraft(forCloudID cloudID: String) {
        guard let localID = recentDraftBoxes.first(where: { $0.value.cloudID == cloudID })?.key,
              let paused = recentDraftBoxes.removeValue(forKey: localID) else { return }
        letGo(paused.box)
    }

    /// The memories the open sitting has saved in.
    private func savedMemoryIDs(inSittingOf photoID: String) -> Set<String> {
        let session: WritingSession? = writingSessions[photoID]
        let own: [Autosaves] = session.map { $0.letGo + [$0.unsent] } ?? []
        return Set(((setAsideBoxes[photoID]?.stretches ?? []) + own).flatMap(\.written.keys))
    }

    /// The person left the box of a `Recent` photo that the background had
    /// closed, and typed nothing more in it.
    func leaveRecentWriting(localIdentifier: String) {
        let left: [String] = setAsideBoxes.filter { $0.value.recentLocalID == localIdentifier }.map(\.key)
        for photoID in left where writingSessions[photoID] == nil { leaveSetAsideBox(of: photoID) }
    }

    /// The library photo's own writing sitting takes the pause: the words are
    /// saved, but neither finished nor read by the AI until the box is left.
    private func pauseRecentWriting(
        _ trimmed: String, for mediaID: String, localIdentifier: String, cloudID: String?
    ) -> RecentDraftSaveOutcome {
        // Words the person has erased are not for the next launch either.
        if trimmed.isEmpty { unreadByAI.removeValue(forKey: mediaID) }
        if trimmed.isEmpty, let paused = recentDraftBoxes[localIdentifier] {
            // Erased words must not wait there; the box stays open.
            let key: String = RecentSyncKeys.draftKey(forCloudID: paused.cloudID)
            if fetchLocalDecisionString(forKey: key) == paused.text {
                var deletedKeys = Set<SyncRecordKey>()
                deleteLocalDecision(forKey: key)
                deleteMirroredPhotoDraft(forKey: key, deletedKeys: &deletedKeys)
                if saveAndReport([], deletedKeys) { recentSyncRevision &+= 1 }
            }
            recentDraftBoxes[localIdentifier]?.text = ""
        }
        guard !trimmed.isEmpty || writingSessions[mediaID] != nil else { return .cleared }
        updateDraft(trimmed, for: mediaID)
        writingSessions[mediaID]?.recentLocalID = localIdentifier
        guard saveDraft(for: mediaID) else { return .savedLocalOnly }
        // A draft this box saved before the photo came waits for the box too:
        // taking a remark back puts the words from before it there.
        if !trimmed.isEmpty, let cloudID, recentDraftBoxes[localIdentifier] == nil {
            clearPendingRecentDraft(forCloudID: cloudID)
        }
        return .heldInLibrary
    }

    /// The box was left empty. A memory it did not show stays as it was.
    private func emptyRecentWriting(for item: MediaItem, openedWith: String) -> Bool {
        let before: String?
        if let session = writingSessions[item.id] {
            before = session.initialBaseline?.text
        } else {
            before = item.ownMemory?.text
        }
        let shown: String = openedWith.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shown.isEmpty, before?.trimmingCharacters(in: .whitespacesAndNewlines) == shown {
            return finishWriting("", for: item.id)
        }
        discardWritingForDailyQuickSend(for: item.id)
        return true
    }

    /// What the box of a Recent photo opens with: this person's memory on the
    /// library photo behind it, unless `kept`, the words kept on this iPhone,
    /// never reached that memory.
    func recentWords(localIdentifier: String, cloudIdentifier: String?, kept: String) -> String {
        guard let own = findLiveMediaItem(localIdentifier: localIdentifier, cloudIdentifier: cloudIdentifier)?.ownMemory else {
            return kept
        }
        let words: String = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty || Self.memory(own, hasHad: words) ? own.text : kept
    }

    /// Whether `words` joined `memory` at some time: they are, or end, its text
    /// or one of its earlier versions.
    private static func memory(_ memory: Memory, hasHad words: String) -> Bool {
        ([memory.text] + memory.revisions.map(\.text)).contains { (version: String) -> Bool in
            let text: String = version.trimmingCharacters(in: .whitespacesAndNewlines)
            return text == words || text.hasSuffix("\n\n\(words)")
        }
    }

    func isInLibrary(localIdentifier: String) -> Bool {
        findLiveMediaItem(localIdentifier: localIdentifier, cloudIdentifier: nil) != nil
    }

    /// Graduates any pending pre-import `Recent` drafts (`LocalDecision` or
    /// mirrored own-zone `CollectionMemory`) onto matching `MediaItem`s once
    /// those photos arrive via import or sync. Returns the graduated media IDs.
    @discardableResult
    func reconcilePendingRecentDrafts(localToCloudID: [String: String] = [:]) -> [String] {
        var pendingByCloudID: [String: String] = [:]

        let decisionRows: [LocalDecision] = (try? context.fetch(FetchDescriptor<LocalDecision>())) ?? []
        for row in decisionRows {
            guard let cloudID = RecentSyncKeys.cloudID(fromDraftKey: row.key),
                  let text = LibraryDecisions.decode(row.value) as? String else {
                continue
            }
            let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                pendingByCloudID[cloudID] = trimmed
            }
        }

        let photoScope: String = NoteMemoryScope.photo.rawValue
        let mirroredRows: [CollectionMemory] = (try? context.fetch(FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == photoScope }
        ))) ?? []
        for row in mirroredRows where AuthorNames.isLocal(row.authorAccountID) {
            guard let cloudID = RecentSyncKeys.cloudID(fromDraftKey: row.scopeKey) else { continue }
            let trimmed: String = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, pendingByCloudID[cloudID] == nil {
                pendingByCloudID[cloudID] = trimmed
            }
        }

        guard !pendingByCloudID.isEmpty else { return [] }

        var localIDsByCloudID: [String: [String]] = [:]
        for (localID, cloudID) in localToCloudID where !localID.isEmpty && !cloudID.isEmpty {
            localIDsByCloudID[cloudID, default: []].append(localID)
        }

        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        var graduatedMediaIDs: [String] = []

        for (cloudID, draftText) in pendingByCloudID.sorted(by: { $0.key < $1.key }) {
            var matched: MediaItem? = findLiveMediaItem(localIdentifier: nil, cloudIdentifier: cloudID)
            if matched == nil, let localIDs = localIDsByCloudID[cloudID] {
                for localID in localIDs {
                    if let found = findLiveMediaItem(localIdentifier: localID, cloudIdentifier: nil) {
                        matched = found
                        break
                    }
                }
            }
            guard let item = matched else { continue }
            // Its box is still open: leaving that settles the draft.
            let decisionKey: String = RecentSyncKeys.draftKey(forCloudID: cloudID)
            guard !UnfinishedWords.shared.holds(CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: decisionKey)) else { continue }

            if let existing = item.ownMemory {
                let existingTrimmed: String = existing.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if existingTrimmed.isEmpty {
                    noteJoined(draftText, to: existing, over: existing.text, keeping: nil, photoID: item.id)
                    existing.text = draftText
                    existing.updatedAt = .edited(after: existing.updatedAt)
                    existing.updatedBy = MomentsAccount.localID
                    existing.revision += 1
                    savedKeys.insert(SyncRecordKey(.memory, existing.id))
                } else if existingTrimmed != draftText && !existingTrimmed.contains(draftText) {
                    let revision = MemoryRevision(
                        text: existing.text,
                        editedBy: existing.updatedBy ?? MomentsAccount.localID,
                        editedAt: existing.updatedAt,
                        baseRevision: existing.revision,
                        reason: "recent-draft-merge",
                        memory: existing
                    )
                    context.insert(revision)
                    let old: String = existing.text
                    existing.text = Self.joining(draftText, to: old)
                    noteJoined(draftText, to: existing, over: old, keeping: revision.id, photoID: item.id)
                    existing.updatedAt = .edited(after: existing.updatedAt)
                    existing.updatedBy = MomentsAccount.localID
                    existing.revision += 1
                    savedKeys.insert(SyncRecordKey(.memoryRevision, revision.id))
                    savedKeys.insert(SyncRecordKey(.memory, existing.id))
                } else {
                    // In there already, perhaps only by the open box's words.
                    noteJoined(draftText, to: existing, over: existing.text, keeping: nil, photoID: item.id)
                }
            } else {
                let created = Memory(
                    text: draftText,
                    author: .me,
                    authorAccountID: MomentsAccount.localID,
                    updatedBy: MomentsAccount.localID,
                    mediaItem: item
                )
                context.insert(created)
                savedKeys.insert(SyncRecordKey(.memory, created.id))
            }

            let key: String = RecentSyncKeys.draftKey(forCloudID: cloudID)
            deleteLocalDecision(forKey: key)
            deleteMirroredPhotoDraft(forKey: key, deletedKeys: &deletedKeys)
            graduatedMediaIDs.append(item.id)
        }

        guard !graduatedMediaIDs.isEmpty else { return [] }
        guard saveNonMediaLocally() else { return [] }
        if !savedKeys.isEmpty || !deletedKeys.isEmpty {
            onLocalSave(savedKeys, deletedKeys)
        }
        recentSyncRevision &+= 1
        return graduatedMediaIDs
    }

    /// Partner activity IDs marked as read in SwiftData `LocalDecision`
    /// (`moments.recent.readActivityIDs`), shared across devices (revision-cached).
    func syncedReadActivityIDs() -> Set<String> {
        let key = ReadActivityCacheKey(
            writtenTextRevision: store.writtenTextRevision,
            recentSyncRevision: recentSyncRevision,
            saveGeneration: contextSaveGeneration
        )
        if cachedReadActivityKey == key {
            return cachedReadActivityIDs
        }
        let decisionKey: String = RecentSyncKeys.readActivityIDsKey
        var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate<LocalDecision> { $0.key == decisionKey })
        descriptor.fetchLimit = 1
        let decodedSet: Set<String>
        if let row = try? context.fetch(descriptor).first,
           let decoded = LibraryDecisions.decode(row.value) as? [String] {
            decodedSet = Set(decoded.filter { !$0.isEmpty })
        } else {
            decodedSet = []
        }
        cachedReadActivityKey = key
        cachedReadActivityIDs = decodedSet
        return decodedSet
    }

    /// Merges `ids` into SwiftData `LocalDecision` (`moments.recent.readActivityIDs`)
    /// so reading a partner update on Mac or iPhone clears the unread dot on
    /// both devices.
    @discardableResult
    func markRecentActivitiesRead(_ ids: some Sequence<String>) -> Bool {
        let incoming: Set<String> = Set(ids.filter { !$0.isEmpty })
        guard !incoming.isEmpty else { return true }
        let existing: Set<String> = syncedReadActivityIDs()
        let merged: Set<String> = existing.union(incoming)
        guard merged != existing else { return true }

        let sorted: [String] = merged.sorted()
        guard let encoded: Data = LibraryDecisions.encode(sorted) else { return false }
        let key: String = RecentSyncKeys.readActivityIDsKey
        var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate<LocalDecision> { $0.key == key })
        descriptor.fetchLimit = 1
        if let row = try? context.fetch(descriptor).first {
            row.value = encoded
            row.updatedAt = .edited(after: row.updatedAt)
        } else {
            context.insert(LocalDecision(key: key, value: encoded, updatedAt: .now))
        }
        guard saveNonMediaLocally() else { return false }
        LibraryDecisions.shared.set(sorted, forKey: key)
        recentSyncRevision &+= 1
        return true
    }

    // MARK: Voice memories (V14-7)

    func voiceRecordsByPhotoID() -> [String: [PhoneVoiceRecord]] {
        guard isVoiceMemoriesEnabled else { return [:] }
        _ = voiceRevision; _ = store.writtenTextRevision
        let key = VoiceCacheKey(voiceRevision: voiceRevision, writtenTextRevision: store.writtenTextRevision, saveGeneration: activitySaveGeneration)
        if cachedVoiceKey == key { return cachedVoiceRecordsByPhotoID }
        let rows = (try? context.fetch(FetchDescriptor<VoiceMemory>(sortBy: [SortDescriptor(\VoiceMemory.createdAt), SortDescriptor(\VoiceMemory.id)]))) ?? []
        var grouped: [String: [PhoneVoiceRecord]] = [:]
        for r in rows {
            grouped[r.mediaID, default: []].append(PhoneVoiceRecord(
                id: r.id, mediaID: r.mediaID, authorAccountID: r.authorAccountID, audioSHA256: r.audioSHA256,
                isOwn: AuthorNames.isLocal(r.authorAccountID), durationSeconds: r.durationSeconds, waveformBins: r.waveformBins,
                transcript: r.transcript, transcriptLocale: r.transcriptLocale, transcriptStatus: r.transcriptStatus, createdAt: r.createdAt, updatedAt: r.updatedAt
            ))
        }
        cachedVoiceKey = key; cachedVoiceRecordsByPhotoID = grouped; return grouped
    }

    func voiceMemories(for photoID: String, myName: String = AuthorNames.label(isOwn: true), partnerName: String = AuthorNames.label(isOwn: false)) -> [VoiceStripItem] {
        (voiceRecordsByPhotoID()[photoID] ?? []).map {
            VoiceStripItem(
                id: $0.id, mediaID: $0.mediaID, isOwn: $0.isOwn,
                authorDisplayName: AuthorNames.label(isOwn: $0.isOwn, myName: myName, partnerName: partnerName),
                durationSeconds: $0.durationSeconds, waveformBins: $0.waveformBins,
                transcript: $0.transcript, transcriptLocale: $0.transcriptLocale, transcriptStatus: $0.transcriptStatus
            )
        }
    }

    func ownVoiceCount(for photoID: String) -> Int { (voiceRecordsByPhotoID()[photoID] ?? []).filter(\.isOwn).count }
    func canRecordVoice(for photoID: String) -> Bool { isVoiceMemoriesEnabled && VoiceMemoryRules.canRecordMore(existingCountForAuthor: ownVoiceCount(for: photoID)) }
    var currentVoiceMicPermission: PhoneMicrophonePermission { voiceMicPermission.status() }
    func dismissVoiceNotices() { voiceInterruptionNotice = nil; voiceErrorNotice = nil }
    func finishVoiceRecordingIfActive() { if voiceRecordingPhotoID != nil { _ = finishVoiceRecording() } }
    func cancelVoiceRecording() { voiceRecordingPhotoID = nil; voiceErrorNotice = nil; voiceRecorder.cancelRecording() }
    func handleVoiceSceneBackground() { _ = voiceRecorder.handleSceneEnteredBackground() }
    func stopVoicePlayback() { voicePlaybackRequestToken &+= 1; voicePlayer.stop(); stopVoicePlaybackTimer(); voiceActivePlaybackTime = nil }

    private static var micDeniedCopy: String {
        String(localized: "Couldn’t start recording. Check microphone access in Settings.", table: "Voice")
    }

    @discardableResult
    func startVoiceRecording(for photoID: String) -> Bool {
        guard canRecordVoice(for: photoID) else { return false }
        voiceErrorNotice = nil; voiceInterruptionNotice = nil
        switch voiceMicPermission.status() {
        case .granted:
            return beginAuthorizedVoiceRecording(for: photoID)
        case .denied:
            voiceRecordingPhotoID = nil; voiceErrorNotice = Self.micDeniedCopy; return false
        case .undetermined:
            return false
        }
    }

    @discardableResult
    func requestVoiceRecording(for photoID: String) async -> Bool {
        guard canRecordVoice(for: photoID) else { return false }
        voiceErrorNotice = nil; voiceInterruptionNotice = nil
        switch voiceMicPermission.status() {
        case .granted:
            return beginAuthorizedVoiceRecording(for: photoID)
        case .denied:
            voiceRecordingPhotoID = nil; voiceErrorNotice = Self.micDeniedCopy; return false
        case .undetermined:
            guard !isRequestingVoiceMicPermission else { return false }
            isRequestingVoiceMicPermission = true
            let granted = await voiceMicPermission.request()
            isRequestingVoiceMicPermission = false
            guard granted, canRecordVoice(for: photoID) else {
                voiceRecordingPhotoID = nil; voiceErrorNotice = Self.micDeniedCopy; return false
            }
            return beginAuthorizedVoiceRecording(for: photoID)
        }
    }

    private func beginAuthorizedVoiceRecording(for photoID: String) -> Bool {
        do { try voiceRecorder.startRecording(); voiceRecordingPhotoID = photoID; return true } catch {
            voiceRecordingPhotoID = nil; voiceErrorNotice = Self.micDeniedCopy; return false
        }
    }

    @discardableResult
    func finishVoiceRecording() -> Bool {
        guard let photoID = voiceRecordingPhotoID else { return false }
        voiceRecordingPhotoID = nil
        do {
            let finished = try voiceRecorder.stopRecording()
            lastVoiceCommitTask = Task { @MainActor [weak self] in await self?.commitFinishedVoiceRecording(finished, for: photoID) }
            return true
        } catch VoiceRecorderError.tooShort {
            voiceErrorNotice = String(localized: "Recording was too short to keep.", table: "Voice"); return false
        } catch {
            voiceErrorNotice = Self.micDeniedCopy; return false
        }
    }

    func toggleVoicePlayback(for item: VoiceStripItem) {
        guard isVoiceMemoriesEnabled else { return }
        switch voicePlayer.state {
        case .playing(let id, _, _, _) where id == item.id:
            voicePlaybackRequestToken &+= 1; voicePlayer.pause(); stopVoicePlaybackTimer(); return
        case .paused(let id, let t, let d, let r) where id == item.id:
            voicePlaybackRequestToken &+= 1
            if voicePlayer.resume() { startVoicePlaybackTimer(startTime: t, duration: d, rate: r) }
            return
        default: break
        }
        voicePlaybackRequestToken &+= 1
        let token = voicePlaybackRequestToken
        let expectedSHA = voiceRecordsByPhotoID()[item.mediaID]?.first(where: { $0.id == item.id })?.audioSHA256
        lastVoicePlaybackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let found = await self.voiceAudioStore.existingAudio(for: item.id) {
                await self.voiceAudioStore.touchAccessDate(for: item.id)
                guard self.voicePlaybackRequestToken == token else { return }
                self.startLocalVoicePlayback(item: item, url: found.url); return
            }
            guard let expectedSHA else {
                if self.voicePlaybackRequestToken == token { self.voiceAvailabilityByID[item.id] = .offlineUnavailable }
                return
            }
            guard self.voicePlaybackRequestToken == token else { return }
            self.voiceAvailabilityByID[item.id] = .fetching
            let fetched = await self.voiceAudioStore.fetchAudioOnDemand(voiceID: item.id, expectedSHA256: expectedSHA, isOwn: item.isOwn)
            guard self.voicePlaybackRequestToken == token else { return }
            if let fetched {
                self.voiceAvailabilityByID.removeValue(forKey: item.id); self.startLocalVoicePlayback(item: item, url: fetched)
            } else {
                self.voiceAvailabilityByID[item.id] = .offlineUnavailable
            }
        }
    }

    func seekVoicePlayback(for item: VoiceStripItem, progress: Double) {
        guard isVoiceMemoriesEnabled, voicePlayer.state.activeVoiceID == item.id else { return }
        let target = min(item.durationSeconds, max(0, progress * item.durationSeconds))
        voicePlayer.seek(to: target); voiceActivePlaybackTime = target
        if case .playing(_, _, let dur, let rate) = voicePlayer.state { startVoicePlaybackTimer(startTime: target, duration: dur, rate: rate) }
    }

    func cycleVoicePlaybackSpeed() {
        guard isVoiceMemoriesEnabled else { return }
        voicePlaybackRate = voicePlaybackRate.next; voicePlayer.setRate(voicePlaybackRate)
        if case .playing(_, let t, let d, let r) = voicePlayer.state { startVoicePlaybackTimer(startTime: voiceActivePlaybackTime ?? t, duration: d, rate: r) }
    }

    func saveVoiceTranscript(_ text: String?, for voiceID: String) {
        guard isVoiceMemoriesEnabled, let row = fetchVoiceMemory(id: voiceID), AuthorNames.isLocal(row.authorAccountID) else { return }
        let u = VoiceTranscriptState.applyUserEdit(text: text, currentLocale: row.transcriptLocale)
        row.transcript = u.transcript; row.transcriptLocale = u.locale; row.transcriptStatusRaw = u.state.rawValue; row.updatedAt = .edited(after: row.updatedAt)
        voiceTranscriptionFailedIDs.remove(voiceID); voiceModelDownloadByID.removeValue(forKey: voiceID)
        if saveNonMediaLocally() { onLocalSave([SyncRecordKey(.voiceMemory, row.id)], []); voiceRevision &+= 1 }
    }

    func retranscribeVoice(voiceID: String, locale: Locale = .autoupdatingCurrent) {
        guard isVoiceMemoriesEnabled, let row = fetchVoiceMemory(id: voiceID), AuthorNames.isLocal(row.authorAccountID) else { return }
        row.transcriptStatusRaw = VoiceTranscriptState.pending.rawValue
        if saveNonMediaLocally() { voiceRevision &+= 1 }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let found = await self.voiceAudioStore.existingAudio(for: voiceID) else {
                self.voiceAvailabilityByID[voiceID] = .offlineUnavailable; return
            }
            self.startVoiceTranscription(voiceID: voiceID, fileURL: found.url, locale: locale, forceOverwrite: true)
        }
    }

    func downloadVoiceTranscriptionModel(voiceID: String, localeIdentifier: String) {
        guard isVoiceMemoriesEnabled else { return }
        voiceModelDownloadByID[voiceID] = (locale: localeIdentifier, progress: 0)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let installed = try await self.voiceTranscriber.downloadModel(for: Locale(identifier: localeIdentifier)) { [weak self] p in
                    Task { @MainActor in self?.voiceModelDownloadByID[voiceID] = (locale: localeIdentifier, progress: p) }
                }
                self.voiceModelDownloadByID.removeValue(forKey: voiceID)
                if installed { self.retranscribeVoice(voiceID: voiceID, locale: Locale(identifier: localeIdentifier)) }
            } catch { self.voiceModelDownloadByID.removeValue(forKey: voiceID); self.voiceTranscriptionFailedIDs.insert(voiceID) }
        }
    }

    @discardableResult
    func deleteVoiceMemory(id voiceID: String) -> Bool {
        guard isVoiceMemoriesEnabled, let row = fetchVoiceMemory(id: voiceID), AuthorNames.isLocal(row.authorAccountID) else { return false }
        if voicePlayer.state.activeVoiceID == voiceID { stopVoicePlayback() }
        context.delete(row); guard saveNonMediaLocally() else { return false }
        let store = voiceAudioStore
        lastVoiceDeleteTask = Task { await store.removeAudio(voiceID: voiceID, bucket: nil) }
        voiceAvailabilityByID.removeValue(forKey: voiceID); voiceModelDownloadByID.removeValue(forKey: voiceID); voiceTranscriptionFailedIDs.remove(voiceID)
        onLocalSave([], [SyncRecordKey(.voiceMemory, voiceID)]); voiceRevision &+= 1; return true
    }

    private func commitFinishedVoiceRecording(_ finished: FinishedVoiceRecording, for photoID: String) async -> VoiceStripItem? {
        let voiceID = UUID().uuidString, stagingURL = finished.fileURL, store = voiceAudioStore
        let stored: StoredVoiceAudio
        do {
            stored = try await store.storeAudio(
                from: stagingURL, voiceID: voiceID, bucket: .own,
                durationSeconds: finished.durationSeconds, expectedSHA256: finished.sha256
            )
            await Self.removeStagingFileOffMain(stagingURL)
        } catch {
            await Self.removeStagingFileOffMain(stagingURL)
            voiceErrorNotice = Self.micDeniedCopy; return nil
        }
        let voice = VoiceMemory(
            id: voiceID, mediaID: photoID, authorAccountID: MomentsAccount.localID, durationSeconds: finished.durationSeconds,
            byteCount: stored.byteCount, audioSHA256: stored.sha256, waveformBins: finished.waveformBins, transcriptStatusRaw: VoiceTranscriptState.pending.rawValue
        )
        context.insert(voice)
        guard saveNonMediaLocally() else {
            Task { await store.removeAudio(voiceID: voiceID, bucket: .own) }; return nil
        }
        onLocalSave([SyncRecordKey(.voiceMemory, voiceID)], []); voiceRevision &+= 1
        startVoiceTranscription(voiceID: voiceID, fileURL: stored.fileURL, locale: .autoupdatingCurrent, forceOverwrite: false)
        return VoiceStripItem(voice: voice, isOwn: true, authorDisplayName: AuthorNames.label(isOwn: true))
    }

    private static func removeStagingFileOffMain(_ url: URL) async {
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }.value
    }

    private func handleAutoFinalizedVoiceRecording(_ finished: FinishedVoiceRecording) {
        guard let photoID = voiceRecordingPhotoID else {
            let url = finished.fileURL; Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }; return
        }
        voiceRecordingPhotoID = nil
        lastVoiceCommitTask = Task { @MainActor [weak self] in
            guard let self, let saved = await self.commitFinishedVoiceRecording(finished, for: photoID) else { return nil }
            let dur = VoiceMemoryRules.formatDuration(finished.durationSeconds)
            self.voiceInterruptionNotice = switch finished.autoFinalizedReason {
            case .reachedMaxDuration: String(localized: "Voice memory saved at the 3-minute limit.", table: "Voice")
            case .audioInterruption: String(localized: "Recording saved after interruption (\(dur)). Nothing was lost.", table: "Voice")
            case .enteredBackground, nil: String(localized: "Recording saved automatically (\(dur)). Nothing was lost.", table: "Voice")
            }
            return saved
        }
    }

    private func startVoiceTranscription(voiceID: String, fileURL: URL, locale: Locale, forceOverwrite: Bool) {
        voiceTranscriptionFailedIDs.remove(voiceID); voiceModelDownloadByID.removeValue(forKey: voiceID)
        let cur = fetchVoiceMemory(id: voiceID), st = cur?.transcriptStatus ?? .pending, tx = cur?.transcript, loc = cur?.transcriptLocale
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.voiceAudioStore.pin(voiceID: voiceID)
            defer { Task { await self.voiceAudioStore.unpin(voiceID: voiceID) } }
            let outcome = await self.voiceTranscriber.transcribe(fileURL: fileURL, locale: locale, currentState: st, currentTranscript: tx, currentLocale: loc, forceOverwrite: forceOverwrite)
            guard let row = self.fetchVoiceMemory(id: voiceID) else { return }
            switch outcome {
            case .disabled: break
            case .completed(let u):
                let changed = row.transcript != u.transcript || row.transcriptLocale != u.locale
                row.transcript = u.transcript; row.transcriptLocale = u.locale; row.transcriptStatusRaw = u.state.rawValue
                if changed { row.updatedAt = .touched(after: row.updatedAt) }
                if self.saveNonMediaLocally() { if changed { self.onLocalSave([SyncRecordKey(.voiceMemory, row.id)], []) }; self.voiceRevision &+= 1 }
            case .modelDownloadRequired(let localeID, let u):
                row.transcriptStatusRaw = u.state.rawValue; self.voiceModelDownloadByID[voiceID] = (locale: localeID, progress: nil)
                if self.saveNonMediaLocally() { self.voiceRevision &+= 1 }
            case .failed(let u):
                row.transcriptStatusRaw = u.state.rawValue; self.voiceTranscriptionFailedIDs.insert(voiceID); if self.saveNonMediaLocally() { self.voiceRevision &+= 1 }
            case .unavailable(let u):
                row.transcriptStatusRaw = u.state.rawValue; if self.saveNonMediaLocally() { self.voiceRevision &+= 1 }
            }
        }
    }

    private func startLocalVoicePlayback(item: VoiceStripItem, url: URL) {
        do {
            try voicePlayer.play(voiceID: item.id, fileURL: url)
            if case .playing(_, let t, let d, let r) = voicePlayer.state { startVoicePlaybackTimer(startTime: t, duration: max(d, item.durationSeconds), rate: r) }
        } catch { voiceAvailabilityByID[item.id] = .offlineUnavailable }
    }

    private func handleActiveVoicePlaybackChanged(_ activeID: String?) {
        if let prev = pinnedVoicePlaybackID, prev != activeID { let s = voiceAudioStore; Task { await s.unpin(voiceID: prev) } }
        pinnedVoicePlaybackID = activeID
        if let activeID { let s = voiceAudioStore; Task { await s.pin(voiceID: activeID) } } else { stopVoicePlaybackTimer(); voiceActivePlaybackTime = nil }
    }

    private func startVoicePlaybackTimer(startTime: TimeInterval, duration: TimeInterval, rate: VoicePlaybackRate) {
        stopVoicePlaybackTimer(); voicePlaybackAnchor = (Date(), startTime, rate.rawValue, duration); voiceActivePlaybackTime = startTime
        voicePlaybackTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, let a = self.voicePlaybackAnchor, case .playing = self.voicePlayer.state else { break }
                self.voiceActivePlaybackTime = min(a.duration, a.time + Date().timeIntervalSince(a.date) * Double(a.rate))
            }
        }
    }

    private func stopVoicePlaybackTimer() { voicePlaybackTimer?.cancel(); voicePlaybackTimer = nil; voicePlaybackAnchor = nil }
    private func fetchVoiceMemory(id: String) -> VoiceMemory? {
        var d = FetchDescriptor<VoiceMemory>(predicate: #Predicate<VoiceMemory> { $0.id == id }); d.fetchLimit = 1; return try? context.fetch(d).first
    }

    // MARK: Lookups

    private func persistCommentDrafts() {
        guard let commentDraftsDefaults else { return }
        if commentDrafts.isEmpty {
            commentDraftsDefaults.removeObject(forKey: Self.commentDraftsDefaultsKey)
        } else {
            commentDraftsDefaults.set(commentDrafts, forKey: Self.commentDraftsDefaultsKey)
        }
    }

    private func liveItem(id: String) -> MediaItem? {
        // The list follows a deletion a moment later: until then it may still
        // hand out a photo that has just left, with no memories.
        if let item: MediaItem = store.liveItem(id: id), !item.isDeleted, item.modelContext != nil {
            return item.deletedAt == nil ? item : nil
        }
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == id && $0.deletedAt == nil })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private func memoryExists(id: String) -> Bool {
        var descriptor = FetchDescriptor<Memory>(predicate: #Predicate<Memory> { $0.id == id })
        descriptor.fetchLimit = 1
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }

    private func findLiveMediaItem(localIdentifier: String?, cloudIdentifier: String?) -> MediaItem? {
        if let local = localIdentifier, !local.isEmpty {
            var descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { $0.deletedAt == nil && $0.photosLocalIdentifier == local }
            )
            descriptor.fetchLimit = 1
            if let match = try? context.fetch(descriptor).first {
                return match
            }
        }
        if let cloud = cloudIdentifier, !cloud.isEmpty {
            var descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { $0.deletedAt == nil && $0.photosCloudIdentifier == cloud }
            )
            descriptor.fetchLimit = 1
            if let match = try? context.fetch(descriptor).first {
                return match
            }
        }
        return nil
    }

    private func fetchLocalDecisionString(forKey key: String) -> String? {
        var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate<LocalDecision> { $0.key == key })
        descriptor.fetchLimit = 1
        guard let row = try? context.fetch(descriptor).first,
              let text = LibraryDecisions.decode(row.value) as? String else {
            return nil
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func upsertLocalDecision(string value: String, forKey key: String) {
        guard let encoded: Data = LibraryDecisions.encode(value) else { return }
        var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate<LocalDecision> { $0.key == key })
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first {
            existing.value = encoded
            existing.updatedAt = .edited(after: existing.updatedAt)
        } else {
            context.insert(LocalDecision(key: key, value: encoded, updatedAt: .now))
        }
        LibraryDecisions.shared.set(value, forKey: key)
    }

    private func deleteLocalDecision(forKey key: String) {
        let descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate<LocalDecision> { $0.key == key })
        for row in (try? context.fetch(descriptor)) ?? [] {
            context.delete(row)
        }
        LibraryDecisions.shared.removeObject(forKey: key)
    }

    private func upsertMirroredPhotoDraft(
        text: String,
        forKey key: String,
        savedKeys: inout Set<SyncRecordKey>,
        deletedKeys: inout Set<SyncRecordKey>
    ) {
        let photoScope: String = NoteMemoryScope.photo.rawValue
        let descriptor = FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == photoScope && $0.scopeKey == key },
            sortBy: [SortDescriptor(\CollectionMemory.createdAt), SortDescriptor(\CollectionMemory.id)]
        )
        let existingOwn: [CollectionMemory] = ((try? context.fetch(descriptor)) ?? []).filter {
            AuthorNames.isLocal($0.authorAccountID)
        }
        if let primary = existingOwn.first {
            if primary.text != text {
                primary.text = text
                primary.updatedAt = .edited(after: primary.updatedAt)
                savedKeys.insert(SyncRecordKey(.collectionMemory, primary.id))
            }
            for extra in existingOwn.dropFirst() {
                deletedKeys.insert(SyncRecordKey(.collectionMemory, extra.id))
                context.delete(extra)
            }
        } else {
            let created = CollectionMemory(
                scope: .photo,
                scopeKey: key,
                text: text,
                authorAccountID: MomentsAccount.localID
            )
            context.insert(created)
            savedKeys.insert(SyncRecordKey(.collectionMemory, created.id))
        }
    }

    private func deleteMirroredPhotoDraft(forKey key: String, deletedKeys: inout Set<SyncRecordKey>) {
        let photoScope: String = NoteMemoryScope.photo.rawValue
        let descriptor = FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == photoScope && $0.scopeKey == key }
        )
        let existingOwn: [CollectionMemory] = ((try? context.fetch(descriptor)) ?? []).filter {
            AuthorNames.isLocal($0.authorAccountID)
        }
        for row in existingOwn {
            deletedKeys.insert(SyncRecordKey(.collectionMemory, row.id))
            context.delete(row)
        }
    }

    private func clearPendingRecentDraft(forCloudID cloudID: String) {
        let key: String = RecentSyncKeys.draftKey(forCloudID: cloudID)
        if let paused = recentDraftBoxes.first(where: { $0.value.cloudID == cloudID }),
           let waiting = fetchLocalDecisionString(forKey: key), !waiting.isEmpty, waiting != paused.value.text {
            // Written on another device while the box was open: it joins the photo.
            leaveRecentDraft(forCloudID: cloudID)
            reconcilePendingRecentDrafts(localToCloudID: [paused.key: cloudID])
            return
        }
        var deletedKeys = Set<SyncRecordKey>()
        deleteLocalDecision(forKey: key)
        deleteMirroredPhotoDraft(forKey: key, deletedKeys: &deletedKeys)
        if context.hasChanges, saveAndReport([], deletedKeys) {
            recentSyncRevision &+= 1
        }
        leaveRecentDraft(forCloudID: cloudID)
    }

    /// Persists a local write that only touches non-media records (memories,
    /// comments, favorites, day memories, drafts, read state) so SwiftData
    /// relationship dirtying on `MediaItem` does not trigger a full-table
    /// media-index refetch. Any piggybacked `MediaItem` insert or delete still
    /// invalidates the media index.
    private func saveNonMediaLocally() -> Bool {
        nonMediaLocalSaveDepth += 1
        defer { nonMediaLocalSaveDepth -= 1 }
        return context.saveOrReport()
    }
}
