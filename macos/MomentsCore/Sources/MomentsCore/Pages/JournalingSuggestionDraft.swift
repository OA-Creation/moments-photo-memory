import Foundation

/// Platform-neutral snapshot of the text hints a person chose inside Apple's
/// out-of-process `JournalingSuggestionsPicker` (Product #24).
///
/// Only the hints from the single suggestion the user explicitly selected are
/// copied into this value; no raw coordinates, photos, contacts, or system
/// history are retained.
public struct JournalingSuggestionInput: Equatable, Sendable {
    public let title: String
    public let reflectionPrompt: String?
    public let placeName: String?
    public let cityName: String?
    public let date: Date?
    public let mediaTitle: String?
    public let mediaArtist: String?
    public let workoutName: String?

    public init(
        title: String = "",
        reflectionPrompt: String? = nil,
        placeName: String? = nil,
        cityName: String? = nil,
        date: Date? = nil,
        mediaTitle: String? = nil,
        mediaArtist: String? = nil,
        workoutName: String? = nil
    ) {
        self.title = title
        self.reflectionPrompt = reflectionPrompt
        self.placeName = placeName
        self.cityName = cityName
        self.date = date
        self.mediaTitle = mediaTitle
        self.mediaArtist = mediaArtist
        self.workoutName = workoutName
    }
}

/// Editable prefill derived from a user-selected journaling suggestion.
/// Applied only to the in-memory editor draft; never auto-saved.
public struct JournalingSuggestionPrefill: Equatable, Sendable {
    public let startingLine: String?
    public let placeHint: String?
    public let dateHint: String?
    public let isDifferentDay: Bool
    public let draftText: String

    public init(
        startingLine: String?,
        placeHint: String?,
        dateHint: String?,
        isDifferentDay: Bool,
        draftText: String
    ) {
        self.startingLine = startingLine
        self.placeHint = placeHint
        self.dateHint = dateHint
        self.isDifferentDay = isDifferentDay
        self.draftText = draftText
    }

    public var isEmpty: Bool {
        draftText.isEmpty
    }

    /// Quiet metadata summary (place and/or date) shown softly beside the editor
    /// after a suggestion is applied.
    public var contextHintSummary: String? {
        let parts: [String] = [placeHint, dateHint].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Pure mapping from a picked journaling suggestion into a warm, editable
/// starting draft for "Write about this day…" (Product #24).
public enum JournalingSuggestionDraftBuilder {
    public static func prefill(
        from input: JournalingSuggestionInput,
        sheetDayDate: Date? = nil,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> JournalingSuggestionPrefill {
        let cleanTitle: String? = normalized(input.title)
        let cleanPrompt: String? = normalized(input.reflectionPrompt)
        let cleanPlace: String? = normalized(input.placeName)
        let cleanCity: String? = normalized(input.cityName)
        let cleanMedia: String? = formattedMedia(title: input.mediaTitle, artist: input.mediaArtist)
        let cleanWorkout: String? = normalized(input.workoutName)

        let startingLine: String? = cleanPrompt ?? cleanTitle ?? cleanMedia ?? cleanWorkout
        let placeHint: String? = combinedPlace(place: cleanPlace, city: cleanCity)

        let dateHint: String?
        let isDifferentDay: Bool
        if let date = input.date {
            dateHint = formattedDateHint(date, calendar: calendar, locale: locale)
            if let sheetDayDate {
                isDifferentDay = !calendar.isDate(date, inSameDayAs: sheetDayDate)
            } else {
                isDifferentDay = true
            }
        } else {
            dateHint = nil
            isDifferentDay = false
        }

        var parts: [String] = []
        if let startingLine {
            parts.append(startingLine)
        }

        if let placePart = unmentionedPlaceHint(place: cleanPlace, city: cleanCity, in: startingLine) {
            parts.append(placePart)
        }

        if let dateHint, isDifferentDay || parts.isEmpty {
            parts.append(dateHint)
        }

        return JournalingSuggestionPrefill(
            startingLine: startingLine,
            placeHint: placeHint,
            dateHint: dateHint,
            isDifferentDay: isDifferentDay,
            draftText: parts.joined(separator: " · ")
        )
    }

    /// Merges a suggestion prefill into the current editor text without ever
    /// discarding words the user already typed.
    public static func merge(prefill: JournalingSuggestionPrefill, into existingDraft: String) -> String {
        guard !prefill.isEmpty else { return existingDraft }
        let trimmedExisting: String = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExisting.isEmpty {
            return prefill.draftText
        }
        if existingDraft.contains(prefill.draftText) {
            return existingDraft
        }
        var kept: String = existingDraft
        while kept.last?.isNewline == true {
            kept.removeLast()
        }
        return "\(kept)\n\n\(prefill.draftText)"
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed: String = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func formattedMedia(title: String?, artist: String?) -> String? {
        let cleanTitle: String? = normalized(title)
        let cleanArtist: String? = normalized(artist)
        switch (cleanTitle, cleanArtist) {
        case let (t?, a?):
            if t.localizedCaseInsensitiveContains(a) {
                return t
            }
            return "\(t) — \(a)"
        case let (t?, nil):
            return t
        case let (nil, a?):
            return a
        case (nil, nil):
            return nil
        }
    }

    private static func combinedPlace(place: String?, city: String?) -> String? {
        switch (place, city) {
        case let (p?, c?):
            if p.localizedCaseInsensitiveContains(c) {
                return p
            }
            if c.localizedCaseInsensitiveContains(p) {
                return c
            }
            return "\(p), \(c)"
        case let (p?, nil):
            return p
        case let (nil, c?):
            return c
        case (nil, nil):
            return nil
        }
    }

    private static func unmentionedPlaceHint(place: String?, city: String?, in startingLine: String?) -> String? {
        guard let startingLine else {
            return combinedPlace(place: place, city: city)
        }
        let includePlace: String? = place.flatMap {
            startingLine.localizedCaseInsensitiveContains($0) ? nil : $0
        }
        let includeCity: String? = city.flatMap {
            startingLine.localizedCaseInsensitiveContains($0) ? nil : $0
        }
        return combinedPlace(place: includePlace, city: includeCity)
    }

    private static func formattedDateHint(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }
}

/// Pure availability decision for showing the optional Journaling Suggestions
/// entry in "Write about this day…" so unavailable environments never show a
/// dead button or crash.
public enum JournalingSuggestionsAvailabilityRule {
    public static func isAvailable(
        frameworkAvailable: Bool,
        isSimulator: Bool,
        osSupported: Bool,
        isPhoneIdiom: Bool,
        profileAllowsSuggestions: Bool?,
        hasSignedEntitlementContext: Bool
    ) -> Bool {
        guard frameworkAvailable, !isSimulator, osSupported, isPhoneIdiom else {
            return false
        }
        if let profileAllowsSuggestions {
            return profileAllowsSuggestions
        }
        return hasSignedEntitlementContext
    }
}
