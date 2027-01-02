import CoreTransferable
import Foundation
import MomentsCore
import UniformTypeIdentifiers

/// Plain-text Markdown archive for the iOS share sheet ("Save Memories as Text…").
/// Renders lazily inside the `Transferable` callback so opening Settings does
/// zero work on large libraries.
struct PhoneMemoryArchiveDocument: Transferable, Sendable {
    let renderMarkdown: @Sendable () async -> String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: UTType(filenameExtension: "md") ?? .plainText) { (document: PhoneMemoryArchiveDocument) in
            let text: String = await document.renderMarkdown()
            return Data(text.utf8)
        }
        .suggestedFileName("\(String(localized: "Our memories")).md")
    }
}

/// Builds a `MemoryArchive.Input` and renders Markdown for iPhone's one-tap
/// "Save Memories as Text…" action using only the read-only environment models
/// (`ChapterShelf`, `PhoneActions`, `PhonePeople`) and `MomentsCore`'s
/// `MemoryArchive`.
enum PhoneMemoryArchiveBuilder {
    @MainActor
    static func resolveAuthorNames(
        myName: String,
        partnerName: String,
        people: PhonePeople?
    ) -> (myName: String, partnerName: String) {
        let trimmedMe: String = myName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPartner: String = partnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMe: String = trimmedMe.isEmpty
            ? (people?.people.first(where: { $0.relation == .kind(.me) })?.name ?? "")
            : trimmedMe
        let resolvedPartner: String = trimmedPartner.isEmpty
            ? (people?.people.first(where: { $0.relation == .kind(.partner) })?.name ?? "")
            : trimmedPartner
        return (resolvedMe, resolvedPartner)
    }

    @MainActor
    static func buildInput(
        shelf: ChapterShelf,
        actions: PhoneActions?,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> MemoryArchive.Input {
        let commentsByMemoryID: [String: [PhoneComment]] = actions?.commentsByMemoryID() ?? [:]
        let allDayMemories: [ChapterReadCollectionMemory] = (actions?.collectionMemories(forChapter: "", dayKeys: []) ?? [])
            .filter { $0.scope == .day }

        var chapters: [MemoryArchive.Chapter] = []
        var photos: [MemoryArchive.Photo] = []
        var seenPhotoIDs: Set<String> = []

        for card in shelf.cards {
            guard let trip = shelf.chapter(id: card.id) else { continue }
            var dayKeys: Set<String> = Set(trip.days.compactMap(\.memoryKey))
            let chapterMemories: [MemoryBookNote] = (actions?.collectionMemories(forChapter: trip.id, dayKeys: []) ?? [])
                .filter { $0.scope == .trip }
                .map { MemoryBookNote(text: $0.text, isOwn: $0.isOwn) }

            for item in trip.orderedItems {
                if let key = item.dayKey { dayKeys.insert(key) }
                guard seenPhotoIDs.insert(item.id).inserted else { continue }
                let memoryEntries: [MemoryBookMemory] = item.unmaskedMemories(
                    surface: .detail,
                    enabled: ritualsEnabled
                ).compactMap { (snippet: TimelineMemorySnippet) -> MemoryBookMemory? in
                    guard !snippet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    let threads: [PhoneCommentThread] = PhoneCommentThread.threads(commentsByMemoryID[snippet.memoryID] ?? [])
                    let bookComments: [MemoryBookComment] = threads.flatMap { (thread: PhoneCommentThread) -> [MemoryBookComment] in
                        let root = MemoryBookComment(text: thread.root.text, isOwn: thread.root.isOwn, depth: 0)
                        let replies: [MemoryBookComment] = thread.replies.map { (reply: PhoneComment) in
                            MemoryBookComment(text: reply.text, isOwn: reply.isOwn, depth: 1)
                        }
                        return [root] + replies
                    }
                    return MemoryBookMemory(text: snippet.text, isOwn: snippet.isOwn, comments: bookComments)
                }
                guard !memoryEntries.isEmpty else { continue }
                photos.append(
                    MemoryArchive.Photo(
                        chapterID: trip.id,
                        dayKey: item.dayKey,
                        photo: MemoryBookPhoto(
                            id: item.id,
                            date: item.date,
                            placeName: item.placeHint,
                            memories: memoryEntries
                        )
                    )
                )
            }

            chapters.append(
                MemoryArchive.Chapter(
                    id: trip.id,
                    title: trip.name,
                    startDate: trip.startDate,
                    endDate: trip.endDate,
                    memories: chapterMemories,
                    dayKeys: dayKeys
                )
            )
        }

        var dayBuckets: [String: [MemoryBookNote]] = [:]
        for entry in allDayMemories {
            dayBuckets[entry.scopeKey, default: []].append(
                MemoryBookNote(text: entry.text, isOwn: entry.isOwn)
            )
        }
        let dayMemories: [MemoryArchive.DayMemories] = dayBuckets.keys.sorted().map { (dayKey: String) in
            MemoryArchive.DayMemories(
                dayKey: dayKey,
                date: parseDayKey(dayKey),
                memories: dayBuckets[dayKey] ?? []
            )
        }

        var input = MemoryArchive.Input(
            chapters: chapters,
            photos: photos.sorted { MemoryArchive.photoComesFirst($0.photo, $1.photo) },
            dayMemories: dayMemories,
            placeNotes: []
        )
        actions?.addOwnWordsWithoutPhoto(to: &input)
        return input
    }

    static func markdown(
        input: MemoryArchive.Input,
        myName: String,
        partnerName: String,
        now: Date = .now,
        timeZone: TimeZone = .autoupdatingCurrent,
        calendar: Calendar = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let includesPartner: Bool = !partnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasPartnerWriting(in: input)
        let mine: String = AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)
        let theirs: String = AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
        let memoriesOf: String = includesPartner
            ? String(localized: "Memories of \(mine) and \(theirs)")
            : mine
        let bookStrings = MemoryBookStrings(
            author: { (isOwn: Bool) in isOwn ? mine : theirs },
            memoriesOf: memoriesOf,
            beforeWeBegin: String(localized: "Before we begin"),
            dayHeading: { (number: Int, date: Date?) in
                guard let date else { return String(localized: "Day \(number)") }
                let day: String = date.formatted(.dateTime.weekday(.wide).month(.wide).day())
                return String(localized: "Day \(number) · \(day)")
            },
            dayDate: { (date: Date) in
                date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
            },
            undatedDay: String(localized: "Without a date"),
            dateRange: { (start: Date?, end: Date?) in
                guard let start = start ?? end else { return "" }
                return ChapterDateRange.text(from: start, to: end ?? start, locale: locale, calendar: calendar)
            },
            photoCaption: { (date: Date?, placeName: String?) in
                let timeText: String? = date.map { (value: Date) in
                    var style = Date.FormatStyle(date: .omitted, time: .shortened)
                    style.timeZone = timeZone
                    return value.formatted(style)
                }
                let parts: [String] = [timeText, placeName].compactMap { $0 }.filter { !$0.isEmpty }
                return parts.isEmpty ? String(localized: "Photo") : parts.joined(separator: " · ")
            },
            comment: { (author: String) in String(localized: "Reply · \(author)") },
            picturesFolder: String(localized: "Pictures")
        )
        let today: String = now.formatted(date: .long, time: .omitted)
        let subtitle: String = includesPartner
            ? String(localized: "\(mine) and \(theirs) · exported on \(today)")
            : "\(mine) · \(today)"
        let archiveStrings = MemoryArchive.Strings(
            book: bookStrings,
            title: String(localized: "Our memories"),
            subtitle: subtitle,
            notInAChapter: String(localized: "Memories not in a chapter"),
            placeNotes: String(localized: "Place descriptions")
        )
        return MemoryArchive.markdown(
            input,
            order: .byChapter,
            options: MemoryBookOptions(),
            strings: archiveStrings
        )
    }

    @MainActor
    static func renderMarkdown(
        shelf: ChapterShelf,
        actions: PhoneActions?,
        people: PhonePeople?,
        myName: String,
        partnerName: String,
        now: Date = .now,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> String {
        let names = resolveAuthorNames(myName: myName, partnerName: partnerName, people: people)
        let input: MemoryArchive.Input = buildInput(shelf: shelf, actions: actions, ritualsEnabled: ritualsEnabled)
        return markdown(input: input, myName: names.myName, partnerName: names.partnerName, now: now)
    }

    private static func hasPartnerWriting(in input: MemoryArchive.Input) -> Bool {
        if input.chapters.contains(where: { $0.memories.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }) {
            return true
        }
        if input.dayMemories.contains(where: { $0.memories.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }) {
            return true
        }
        if input.placeNotes.contains(where: { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return input.photos.contains { (entry: MemoryArchive.Photo) in
            entry.photo.memories.contains { (memory: MemoryBookMemory) in
                (!memory.isOwn && !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    || memory.comments.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
        }
    }

    static func parseDayKey(_ dayKey: String, calendar: Calendar = .current) -> Date? {
        let parts: [Substring] = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
    }
}
