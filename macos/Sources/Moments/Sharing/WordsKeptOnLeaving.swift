// high-risk: sharing: saves a person's own words in a text file before the photos of an ended share leave this device
import Foundation
import MomentsCore
import SwiftData

/// This person's own words that go with the other person's photos when the
/// share ends: `SharingController.removeReceivedRecords` hands over each
/// record just before it deletes it, and saves the file before it saves the
/// library. Own words whose photo or chapter left earlier are in the file too
/// and stay in the library. `CircleSharingManager.purgeLocalCircleData` does
/// the same for a small group. The file has the format of "Save Memories as
/// Text", stays on this device, is never read again, and holds nothing the
/// other person wrote. Own recordings lie beside it as sound files, which it names.
struct WordsKeptOnLeaving {
    private struct Line {
        var date: Date
        var id: String
        var text: String
        var isVoice = false
        var replies: [Line] = []

        static func comesFirst(_ lhs: Line, _ rhs: Line) -> Bool { (lhs.date, lhs.id) < (rhs.date, rhs.id) }
    }

    private var chapters: [String: MemoryArchive.Chapter] = [:]
    private var photos: [String: MemoryArchive.Photo] = [:]
    private var photoOfMemory: [String: String] = [:]
    private var photosWithOwnMemory = Set<String>()
    private var photoLines: [String: [Line]] = [:]
    private var chapterLines: [String: [Line]] = [:]
    private var dayLines: [String: [Line]] = [:]
    private var placeNotes: [MemoryBookPlaceNote] = []
    /// Own recordings, by the name of their file.
    private var recordings: [String: URL] = [:]

    /// `trips` still has the trips that go; `names` are the names this person
    /// gave shared chapters for themselves.
    init(photos items: [MediaItem], trips: [Trip], names: PrivateChapterNameLedger) {
        for trip in trips {
            let title: String = ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .partner(names))
            chapters[trip.id] = MemoryArchive.Chapter(id: trip.id, title: title, startDate: trip.startDate, endDate: trip.endDate)
        }
        for item in items {
            let chapterID: String? = item.trip?.id ?? item.tripID
            let dayKey: String? = PhotoNoteDay.key(for: item)
            if let chapterID, let dayKey { chapters[chapterID]?.dayKeys.insert(dayKey) }
            let photo = MemoryBookPhoto(id: item.id, date: item.effectiveCaptureDate, placeName: item.namedPlace)
            photos[item.id] = MemoryArchive.Photo(chapterID: chapterID, dayKey: dayKey, photo: photo)
        }
    }

    /// Every memory of the photos that go, the other person's too: replies
    /// under those need to know their photo.
    mutating func add(_ memory: Memory) {
        guard let mediaID = memory.mediaItem?.id ?? memory.mediaID, photoOfMemory[memory.id] == nil else { return }
        photoOfMemory[memory.id] = mediaID
        guard memory.isOwn, !Self.isBlank(memory.text) else { return }
        photosWithOwnMemory.insert(mediaID)
        add(Line(date: memory.createdAt, id: memory.id, text: memory.text), toPhoto: mediaID)
    }

    /// Called after all memories.
    mutating func add(_ comment: Comment) {
        guard AuthorNames.isLocal(comment.authorAccountID), !Self.isBlank(comment.text) else { return }
        let line = Line(date: comment.createdAt, id: comment.id, text: comment.text)
        let mediaID: String = photoOfMemory[comment.memoryID] ?? comment.memoryID
        if let index = photoLines[mediaID]?.firstIndex(where: { $0.id == comment.memoryID }) {
            photoLines[mediaID]?[index].replies.append(line)
        } else {
            // Under the other person's memory, which stays out of the file.
            add(line, toPhoto: mediaID)
        }
    }

    /// Called after all memories: a note whose words are in one is not repeated.
    /// An organized note without a memory is what is left of a deleted one.
    mutating func add(_ note: PhotoNote) {
        let text: String = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AuthorNames.isLocal(note.authorAccountID),
              photoLines[note.mediaID]?.contains(where: { $0.text.contains(text) }) != true else { return }
        let isOrganized: Bool = note.status == .done || note.status == .ready
        guard !isOrganized || photosWithOwnMemory.contains(note.mediaID) else { return }
        add(Line(date: note.createdAt, id: note.id, text: note.text), toPhoto: note.mediaID)
    }

    mutating func add(_ memory: CollectionMemory) {
        guard AuthorNames.isLocal(memory.authorAccountID), !Self.isBlank(memory.text) else { return }
        let line = Line(date: memory.createdAt, id: memory.id, text: memory.text)
        switch memory.scope {
        case .trip: chapterLines[memory.scopeKey, default: []].append(line)
        case .day: dayLines[memory.scopeKey, default: []].append(line)
        case .photo: add(line, toPhoto: memory.scopeKey)
        }
    }

    mutating func add(_ note: PlaceNote) {
        guard AuthorNames.isLocal(note.authorAccountID) else { return }
        placeNotes.append(MemoryBookPlaceNote(placeName: note.placeName, text: note.text, isOwn: true))
    }

    mutating func add(_ capsule: TimeCapsule) {
        guard AuthorNames.isLocal(capsule.authorAccountID), let mediaID = capsule.mediaID else { return }
        let text: String = [capsule.title ?? "", capsule.text].filter { !Self.isBlank($0) }.joined(separator: "\n")
        add(Line(date: capsule.createdAt, id: capsule.id, text: text), toPhoto: mediaID)
    }

    /// `sound`: the recording on this device. False when its sound can't be saved.
    @discardableResult
    mutating func add(_ voice: VoiceMemory, sound: URL?) -> Bool {
        guard AuthorNames.isLocal(voice.authorAccountID) else { return false }
        add(Line(date: voice.createdAt, id: voice.id, text: voice.transcript ?? "", isVoice: true), toPhoto: voice.mediaID)
        guard let sound, let bytes = try? Data(contentsOf: sound), !bytes.isEmpty else { return false }
        // By its bytes: the same recording always gets the same name, so a
        // second file about it names the first copy, and another gets another.
        let day: String = photos[voice.mediaID]?.dayKey ?? PhotoNoteDay.key(for: voice.createdAt)
        let name = "\(String(localized: "Our memories")) \(day) \(VoiceMemoryRules.sha256Hex(of: bytes).prefix(12)).m4a"
        recordings[name] = sound
        add(Line(date: voice.createdAt, id: voice.id + ".sound", text: name), toPhoto: voice.mediaID)
        return true
    }

    /// A post in a small group that goes, with its replies and the reply still
    /// being written. Only this person's own words are taken; the group is
    /// named where the file names chapters.
    mutating func add(_ moment: DailyMoment, replies: [DailyReply], draft: String?, circleID: String, circleName: String) {
        var lines: [Line] = []
        if AuthorNames.isLocal(moment.authorAccountID), moment.deletedAt == nil {
            lines.append(Line(date: moment.createdAt, id: moment.id, text: moment.remarkText))
        }
        for reply in replies where AuthorNames.isLocal(reply.authorAccountID) {
            lines.append(Line(date: reply.createdAt, id: reply.id, text: reply.text))
        }
        if let draft { lines.append(Line(date: .now, id: "draft-\(moment.id)", text: draft)) }
        lines.removeAll { Self.isBlank($0.text) }
        guard !lines.isEmpty else { return }
        let date: Date = moment.captureDate ?? moment.createdAt
        let dayKey: String = PhotoNoteDay.key(for: date)
        var chapter = chapters[circleID] ?? MemoryArchive.Chapter(id: circleID, title: circleName)
        chapter.dayKeys.insert(dayKey)
        chapters[circleID] = chapter
        let photo = MemoryBookPhoto(id: moment.id, date: date, placeName: moment.placeName)
        photos[moment.id] = MemoryArchive.Photo(chapterID: circleID, dayKey: dayKey, photo: photo)
        for line in lines { add(line, toPhoto: moment.id) }
    }

    private mutating func add(_ line: Line, toPhoto mediaID: String) {
        guard !Self.isBlank(line.text) else { return }
        photoLines[mediaID, default: []].append(line)
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var archive: MemoryArchive.Input {
        func notes(_ lines: [Line]) -> [MemoryBookNote] {
            lines.sorted(by: Line.comesFirst).map { MemoryBookNote(text: $0.text, isOwn: true) }
        }
        var written: [String: MemoryArchive.Chapter] = chapters
        for (id, lines) in chapterLines {
            let nameless = MemoryArchive.Chapter(id: id, title: String(localized: "Memories not in a chapter"))
            written[id, default: nameless].memories = notes(lines)
        }
        let writtenPhotos: [MemoryArchive.Photo] = photoLines.map { (id: String, lines: [Line]) -> MemoryArchive.Photo in
            var photo: MemoryArchive.Photo = photos[id]
                ?? MemoryArchive.Photo(chapterID: nil, dayKey: nil, photo: MemoryBookPhoto(id: id))
            photo.photo.memories = lines.sorted(by: Line.comesFirst).map { (line: Line) -> MemoryBookMemory in
                let replies: [MemoryBookComment] = line.replies.sorted(by: Line.comesFirst)
                    .map { MemoryBookComment(text: $0.text, isOwn: true) }
                return MemoryBookMemory(text: line.text, isOwn: true, comments: replies, isVoiceTranscript: line.isVoice)
            }
            return photo
        }
        let days: [MemoryArchive.DayMemories] = dayLines.map { (key: String, lines: [Line]) -> MemoryArchive.DayMemories in
            MemoryArchive.DayMemories(dayKey: key, date: MemoryBookCollector.date(fromKey: key), memories: notes(lines))
        }
        return MemoryArchive.Input(chapters: Array(written.values), photos: writtenPhotos, dayMemories: days, placeNotes: placeNotes)
    }

    /// Writes the file and answers where it is; nil when no own words go, so
    /// that no empty file appears. A file already there is never replaced.
    func save(in folder: URL, now: Date = .now) throws -> URL? {
        let archive: MemoryArchive.Input = self.archive
        guard !MemoryArchive.counts(archive).isEmpty else { return nil }
        let name: String = AuthorNames.label(isOwn: true)
        let title = String(localized: "Our memories")
        let strings = MemoryArchive.Strings(
            book: MemoryBookExporter.strings(myName: name, partnerName: "", hasPartnerWriting: false),
            title: title,
            subtitle: "\(name) · \(now.formatted(date: .long, time: .omitted))",
            notInAChapter: String(localized: "Memories not in a chapter"),
            placeNotes: String(localized: "Place descriptions")
        )
        let text: String = MemoryArchive.markdown(archive, order: .byChapter, strings: strings)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, sound) in recordings {
            let copy: URL = folder.appending(path: name, directoryHint: .notDirectory)
            if files.contentsEqual(atPath: copy.path(percentEncoded: false), andPath: sound.path(percentEncoded: false)) { continue }
            // In one step, so that a stop on the way leaves no half a recording.
            try Data(contentsOf: sound).write(to: copy, options: .atomic)
        }
        let base = "\(title) \(PhotoNoteDay.key(for: now))"
        var file: URL = folder.appending(path: "\(base).md", directoryHint: .notDirectory)
        var number = 2
        while files.fileExists(atPath: file.path(percentEncoded: false)) {
            file = folder.appending(path: "\(base) \(number).md", directoryHint: .notDirectory)
            number += 1
        }
        try MemoryBookExporter.exportArchive(text, to: file)
        return file
    }

    /// Where the person finds it: on the Mac among the backups of this
    /// library, on the iPhone in the app's folder in Files. A library kept
    /// only in memory (tests, demo states) writes to the temporary folder.
    static func folder(for container: ModelContainer) -> URL {
        let library: ModelConfiguration? = container.configurations.first
        guard let library, !library.isStoredInMemoryOnly else {
            return URL.temporaryDirectory.appending(path: "Words kept on leaving", directoryHint: .isDirectory)
        }
        #if os(iOS)
        return URL.documentsDirectory
        #else
        return LibraryLocation(storeURL: library.url, correctionLogURL: library.url).backupsFolder
        #endif
    }
}
