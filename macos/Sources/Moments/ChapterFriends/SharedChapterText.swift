import Foundation
import MomentsCore

/// The words both apps use for chapters shared with friends, for the owner's
/// pages and the friend's: names, dates, reasons, and what has not reached the
/// others yet.
enum SharedChapterText {
    /// For a person iCloud gives no name for.
    static var unnamed: String { String(localized: "Friend", table: "FriendChapter") }

    static func name(of person: FriendChapter.Person?) -> String {
        if person?.isMe == true { return String(localized: "Me") }
        let name = person?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? unnamed : name
    }

    /// Whoever wrote `words`; a person who left has no name here anymore.
    static func author(of words: FriendChapter.Words, in chapter: FriendChapter) -> FriendChapter.Person? {
        chapter.people.first { $0.id == words.authorID }
    }

    static func sentence(for error: ChapterFriendsError) -> String {
        switch error {
        case .offline: String(localized: "iCloud can’t be reached right now. Try again when you’re online.", table: "FriendChapter")
        case .notReady: String(localized: "iCloud isn’t ready. Check in the system settings that you’re signed in.", table: "FriendChapter")
        case .iCloudFull: String(localized: "Your iCloud storage is full, so this couldn’t be saved there.", table: "FriendChapter")
        case .ended: String(localized: "This chapter is no longer shared.", table: "FriendChapter")
        case .notAllowed: String(localized: "You can only change what you wrote yourself.", table: "FriendChapter")
        case .alreadyShared: String(localized: "This chapter is already shared.", table: "FriendChapter")
        case .changed: String(localized: "The words here have just changed, so nothing was sent yet. Have another look.", table: "FriendChapter")
        case .takenOut: String(localized: "Some of these photos were taken out on another device, so they weren’t added. You can add them again.", table: "FriendChapter")
        case .gone: String(localized: "What you wrote this for is no longer here. Copy it if you want to keep it.", table: "FriendChapter")
        case .invalidLink: String(localized: "This link was already used or withdrawn. Ask for a new one.", table: "FriendChapter")
        case .off, .failed: String(localized: "That didn’t work. Try again.", table: "FriendChapter")
        }
    }

    static func sentence(for error: any Error) -> String { sentence(for: error as? ChapterFriendsError ?? .failed) }

    /// Nil once the others have it.
    static func line(for delivery: FriendChapter.Delivery) -> String? {
        switch delivery {
        case .confirmed: nil
        case .notSentYet: String(localized: "Not sent to the others yet. Trying again by itself.", table: "FriendChapter")
        case .notRemovedYet: String(localized: "Not deleted yet. The others can still see it.", table: "FriendChapter")
        }
    }

    /// Nil while there is nothing to say.
    static func line(for state: FriendChapter.State, now: Date = .now) -> String? {
        switch state {
        case .upToDate: return nil
        case .loading: return String(localized: "Still loading. Some photos and words are missing.", table: "FriendChapter")
        case .offline(let since):
            let time = since.formatted(date: Calendar.current.isDate(since, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
            return String(localized: "Offline. This is how it was at \(time).", table: "FriendChapter")
        case .stopping: return String(localized: "Sharing is ending. The others can still see it for now.", table: "FriendChapter")
        }
    }

    // MARK: Dates and counts

    /// `day` is a midnight GMT from `FriendChapterReading`.
    static func title(of day: Date?) -> String {
        guard let day else { return String(localized: "No date", table: "FriendChapter") }
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day().weekday(.abbreviated)
        style.timeZone = .gmt
        return day.formatted(style)
    }

    static func time(of photo: FriendChapter.Photo) -> String? {
        guard let takenAt = photo.takenAt else { return nil }
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = FriendChapterReading.timeZone(of: photo)
        return takenAt.formatted(style)
    }

    /// "Nov 27 – Dec 1, 2026 · 5 days · 86 photos"
    static func summary(of reading: FriendChapterReading) -> String {
        var parts: [String] = []
        if let first = reading.firstDay, let last = reading.lastDay {
            var single = Date.FormatStyle(date: .abbreviated, time: .omitted)
            single.timeZone = .gmt
            var range = Date.IntervalFormatStyle(date: .abbreviated, time: .omitted)
            range.timeZone = .gmt
            // Noon: a range that ends at midnight is written without its last day.
            let noon: TimeInterval = 12 * 3_600
            parts.append(first < last ? range.format(first.addingTimeInterval(noon)..<last.addingTimeInterval(noon)) : first.formatted(single))
            if reading.dayCount > 1 {
                parts.append(String(localized: "friendChapter.days", defaultValue: "\(reading.dayCount) days", table: "FriendChapter"))
            }
        }
        parts.append(photos(reading.days.reduce(0) { $0 + $1.photoCount }))
        return parts.joined(separator: " · ")
    }

    static func photos(_ count: Int) -> String { String(localized: "count.photos", defaultValue: "\(count) photos") }

    /// Only those who opened their link.
    static func people(in chapter: FriendChapter) -> String {
        let count = chapter.people.count { $0.hasJoined }
        return String(localized: "friendChapter.people", defaultValue: "\(count) people", table: "FriendChapter")
    }

    /// "From Mia · 86 photos"
    static func card(of chapter: FriendChapter) -> String {
        let owner = name(of: chapter.people.first(where: \.isOwner))
        return String(localized: "From \(owner)", table: "FriendChapter") + " · " + photos(chapter.photos.count)
    }
}
