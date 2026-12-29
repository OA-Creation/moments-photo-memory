import Foundation

/// Constants and container layout shared by Mac, iPhone, widget extensions and Share Extension.
public enum WidgetAppGroupChannel {
    public static let productionGroupID = "group.com.momentsphotomemory.Moments"
    public static let devGroupID = "group.com.momentsphotomemory.Moments.dev"
    public static let productionBundlePrefix = "com.momentsphotomemory.Moments"
    public static let devBundlePrefix = "com.momentsphotomemory.Moments.dev"
    public static let infoPlistKey = "MomentsAppGroupIdentifier"
    public static let widgetsFolderName = "Widgets", snapshotFileName = "snapshot.json"
    public static let lockScreenSnapshotFileName = "lockscreen-snapshot.json"
    public static let thumbnailsFolderName = "Thumbnails", shareInboxFolderName = "ShareInbox"
    /// Shared App Group `UserDefaults` keys (`PrivacyInfo.xcprivacy` reason `1C8F.1`).
    public static let lockScreenAlwaysHideKey = "moments.widgets.lockScreenAlwaysHideText"
    public static let snapshotUpdatedAtKey = "moments.widgets.snapshotUpdatedAt"
    public static let snapshotRevisionKey = "moments.widgets.snapshotRevision"

    /// Strictly parses an explicit `MomentsAppGroupIdentifier` Info.plist value
    /// without falling back to `bundleIdentifier` (used on iOS so unsigned/CI/.dev
    /// builds with an empty value degrade cleanly to a no-op).
    public static func configuredIdentifier(fromInfoPlist value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("group."), !raw.contains("$(") else { return nil }
        return raw
    }

    public static func identifier(forBundleIdentifier bundleIdentifier: String?, infoPlistOverride: String? = nil) -> String? {
        if let configured = configuredIdentifier(fromInfoPlist: infoPlistOverride) { return configured }
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        if id == devBundlePrefix || id.hasPrefix(devBundlePrefix + ".") { return devGroupID }
        if id == productionBundlePrefix || id.hasPrefix(productionBundlePrefix + ".") { return productionGroupID }
        return nil
    }

    public static func widgetsDirectoryURL(in c: URL) -> URL { c.appendingPathComponent(widgetsFolderName, isDirectory: true) }
    public static func snapshotURL(in c: URL) -> URL { widgetsDirectoryURL(in: c).appendingPathComponent(snapshotFileName, isDirectory: false) }
    public static func lockScreenSnapshotURL(in c: URL) -> URL { widgetsDirectoryURL(in: c).appendingPathComponent(lockScreenSnapshotFileName, isDirectory: false) }
    public static func thumbnailsDirectoryURL(in c: URL) -> URL { widgetsDirectoryURL(in: c).appendingPathComponent(thumbnailsFolderName, isDirectory: true) }
    public static func shareInboxDirectoryURL(in c: URL) -> URL { c.appendingPathComponent(shareInboxFolderName, isDirectory: true) }

    /// Accepts only flat relative filenames (no slashes, traversal, leading dots, or absolute paths).
    public static func sanitizedThumbnailFilename(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty, !t.hasPrefix("."), !t.contains("/"), !t.contains("\\"), !t.contains(".."), t.count <= 96 else {
            return nil
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return t.unicodeScalars.allSatisfy(allowed.contains) ? t : nil
    }
}

public enum WidgetKind {
    public static let onThisDay = "com.momentsphotomemory.Moments.widget.onThisDay"
    public static let partnerLatest = "com.momentsphotomemory.Moments.widget.partnerLatest"
    public static let allKinds: [String] = [onThisDay, partnerLatest]
}

public enum WidgetDeepLink {
    /// Moments' own name: Apple's Journal answers to `moments://` too, and
    /// the system does not say which app gets a scheme that two apps claim.
    public static let scheme = "com.momentsphotomemory.moments"
    /// Still understood: a widget drawn before the update carries it.
    static let oldScheme = "moments"
    public static let host = "open"

    public static func url(for link: PageLink) -> URL? {
        var c = URLComponents(); c.scheme = scheme; c.host = host; c.path = "/" + link.path; return c.url
    }

    public static func pageLink(from url: URL) -> PageLink? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let named = c.scheme?.lowercased(), named == scheme || named == oldScheme, c.host?.lowercased() == host,
              c.user == nil, c.password == nil, c.port == nil, c.query == nil, c.fragment == nil else { return nil }
        let rawPath = c.path.hasPrefix("/") ? String(c.path.dropFirst()) : c.path
        guard let link = PageLink(path: rawPath), isValidIdentifier(link) else { return nil }
        return link
    }

    private static func isValidIdentifier(_ link: PageLink) -> Bool {
        switch link {
        case .daily(let id):
            return id.map { PageLink.validatedDailyMomentID($0) != nil } ?? true
        case .chapter(let id), .photo(let id), .memory(let id):
            guard !id.isEmpty, id.count <= 256,
                  !id.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { return false }
            return !id.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
    }
}

/// Lock-screen privacy policy: hides private prose & partner names while locked
/// by default; optional Settings toggle keeps them hidden even after unlock.
public struct WidgetPrivacyPolicy: Codable, Equatable, Hashable, Sendable {
    public let hidePrivateTextOnLockScreen, alwaysHideTextOnLockScreen: Bool
    public static let `default` = WidgetPrivacyPolicy()
    public init(hidePrivateTextOnLockScreen: Bool = true, alwaysHideTextOnLockScreen: Bool = false) {
        self.hidePrivateTextOnLockScreen = hidePrivateTextOnLockScreen
        self.alwaysHideTextOnLockScreen = alwaysHideTextOnLockScreen
    }
    public func shouldRedactLockScreen(isSystemRedacted: Bool) -> Bool {
        alwaysHideTextOnLockScreen || (hidePrivateTextOnLockScreen && isSystemRedacted)
    }
}

public struct WidgetMemoryLine: Codable, Equatable, Hashable, Sendable {
    public let authorInitial, snippet: String
    public let isOwn, isBlindBoxMasked: Bool
    public init(authorInitial: String, snippet: String, isOwn: Bool, isBlindBoxMasked: Bool = false) {
        self.authorInitial = authorInitial; self.snippet = snippet
        self.isOwn = isOwn; self.isBlindBoxMasked = isBlindBoxMasked
    }
    private enum CodingKeys: String, CodingKey { case authorInitial, snippet, isOwn, isBlindBoxMasked }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authorInitial = try c.decode(String.self, forKey: .authorInitial)
        snippet = try c.decode(String.self, forKey: .snippet)
        isOwn = try c.decode(Bool.self, forKey: .isOwn)
        isBlindBoxMasked = try c.decodeIfPresent(Bool.self, forKey: .isBlindBoxMasked) ?? false
    }
}

public struct WidgetOnThisDayItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id, photoID, placeTitle, dateDisplay, deepLinkPath: String
    public let tripID, coarseCity, thumbnailFilename: String?
    public let year, yearsAgo: Int
    public let ownMemory, partnerMemory: WidgetMemoryLine?
    public let isFavorite: Bool

    public init(
        id: String, photoID: String, tripID: String? = nil, year: Int, yearsAgo: Int,
        placeTitle: String, coarseCity: String? = nil, dateDisplay: String,
        thumbnailFilename: String? = nil, ownMemory: WidgetMemoryLine? = nil,
        partnerMemory: WidgetMemoryLine? = nil, isFavorite: Bool = false, deepLinkPath: String? = nil
    ) {
        self.id = id; self.photoID = photoID; self.tripID = tripID; self.year = year; self.yearsAgo = yearsAgo
        self.placeTitle = placeTitle; self.coarseCity = coarseCity; self.dateDisplay = dateDisplay
        self.thumbnailFilename = thumbnailFilename; self.ownMemory = ownMemory; self.partnerMemory = partnerMemory
        self.isFavorite = isFavorite; self.deepLinkPath = deepLinkPath ?? PageLink.photo(photoID).path
    }
}

public struct WidgetPartnerMomentItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id, photoID, authorInitial, partnerDisplayName, deepLinkPath: String
    public let memoryID, tripID, memorySnippet, placeTitle, thumbnailFilename: String?
    public let writtenAt: Date
    public let isBlindBoxMasked: Bool

    public init(
        id: String, photoID: String, memoryID: String? = nil, tripID: String? = nil,
        authorInitial: String, partnerDisplayName: String, memorySnippet: String? = nil,
        placeTitle: String? = nil, writtenAt: Date, thumbnailFilename: String? = nil,
        isBlindBoxMasked: Bool = false, deepLinkPath: String? = nil
    ) {
        self.id = id; self.photoID = photoID; self.memoryID = memoryID; self.tripID = tripID
        self.authorInitial = authorInitial; self.partnerDisplayName = partnerDisplayName
        self.memorySnippet = memorySnippet; self.placeTitle = placeTitle; self.writtenAt = writtenAt
        self.thumbnailFilename = thumbnailFilename; self.isBlindBoxMasked = isBlindBoxMasked
        if let deepLinkPath { self.deepLinkPath = deepLinkPath }
        else if let memoryID, !memoryID.isEmpty { self.deepLinkPath = PageLink.memory(memoryID).path }
        else { self.deepLinkPath = PageLink.photo(photoID).path }
    }
}

/// Strictly redacted lock-screen "On This Day" summary (zero memory prose or personal names).
public struct LockScreenOnThisDaySummary: Codable, Equatable, Hashable, Sendable {
    public let photoID, deepLinkPath: String
    public let year, yearsAgo: Int
    public let coarseCity: String?
    public init(photoID: String, year: Int, yearsAgo: Int, coarseCity: String?, deepLinkPath: String) {
        self.photoID = photoID; self.year = year; self.yearsAgo = yearsAgo
        self.coarseCity = coarseCity; self.deepLinkPath = deepLinkPath
    }
}

/// Strictly redacted lock-screen partner indicator (zero memory text, partner name, initial or place).
public struct LockScreenPartnerSummary: Codable, Equatable, Hashable, Sendable {
    public let hasNewMemory: Bool
    public let writtenAt: Date
    public let deepLinkPath: String
    public init(hasNewMemory: Bool, writtenAt: Date, deepLinkPath: String) {
        self.hasNewMemory = hasNewMemory; self.writtenAt = writtenAt; self.deepLinkPath = deepLinkPath
    }
}

/// Lock-screen-safe snapshot persisted to `lockscreen-snapshot.json` (no private text fields by construction).
public struct LockScreenRedactedWidgetSnapshot: Codable, Equatable, Hashable, Sendable {
    public let schemaVersion: Int; public let generatedAt: Date; public let calendarDayKey: String
    public let onThisDay: LockScreenOnThisDaySummary?; public let latestFromPartner: LockScreenPartnerSummary?
    public init(schemaVersion: Int = WidgetSnapshot.currentSchemaVersion, generatedAt: Date, calendarDayKey: String,
                onThisDay: LockScreenOnThisDaySummary?, latestFromPartner: LockScreenPartnerSummary?) {
        self.schemaVersion = schemaVersion; self.generatedAt = generatedAt; self.calendarDayKey = calendarDayKey
        self.onThisDay = onThisDay; self.latestFromPartner = latestFromPartner
    }
}

public enum LockScreenWidgetDisplay: Equatable, Sendable {
    case redacted(LockScreenRedactedWidgetSnapshot)
    case unlocked(onThisDay: WidgetOnThisDayItem?, latestFromPartner: WidgetPartnerMomentItem?)
}

/// Versioned snapshot written by the main Mac/iPhone apps and read by WidgetKit timelines.
public struct WidgetSnapshot: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1, maxOnThisDayCount = 5
    public static let maxSnippetLength = 140, maxPlaceLength = 48, maxCityLength = 24, maxNameLength = 32
    public let schemaVersion: Int; public let generatedAt: Date; public let calendarDayKey: String
    public let privacyPolicy: WidgetPrivacyPolicy
    public let onThisDay: [WidgetOnThisDayItem]; public let latestFromPartner: WidgetPartnerMomentItem?
    public init(schemaVersion: Int = WidgetSnapshot.currentSchemaVersion, generatedAt: Date, calendarDayKey: String,
                privacyPolicy: WidgetPrivacyPolicy = .default, onThisDay: [WidgetOnThisDayItem] = [],
                latestFromPartner: WidgetPartnerMomentItem? = nil) {
        self.schemaVersion = schemaVersion; self.generatedAt = generatedAt; self.calendarDayKey = calendarDayKey
        self.privacyPolicy = privacyPolicy; self.onThisDay = onThisDay; self.latestFromPartner = latestFromPartner
    }

    public var referencedThumbnailFilenames: Set<String> {
        var names = Set(onThisDay.compactMap { WidgetAppGroupChannel.sanitizedThumbnailFilename($0.thumbnailFilename) })
        if let safe = WidgetAppGroupChannel.sanitizedThumbnailFilename(latestFromPartner?.thumbnailFilename) { names.insert(safe) }
        return names
    }

    public func sanitized() -> WidgetSnapshot {
        let cleanOnThisDay = onThisDay.filter { $0.yearsAgo > 0 && !$0.photoID.isEmpty }.prefix(Self.maxOnThisDayCount).map {
            WidgetOnThisDayItem(
                id: $0.id, photoID: $0.photoID, tripID: $0.tripID, year: $0.year, yearsAgo: $0.yearsAgo,
                placeTitle: Self.sanitizeText($0.placeTitle, limit: Self.maxPlaceLength) ?? "",
                coarseCity: Self.sanitizeText($0.coarseCity, limit: Self.maxCityLength),
                dateDisplay: Self.sanitizeText($0.dateDisplay, limit: Self.maxPlaceLength) ?? "",
                thumbnailFilename: WidgetAppGroupChannel.sanitizedThumbnailFilename($0.thumbnailFilename),
                ownMemory: Self.sanitizeLine($0.ownMemory), partnerMemory: Self.sanitizeLine($0.partnerMemory),
                isFavorite: $0.isFavorite, deepLinkPath: PageLink(path: $0.deepLinkPath)?.path ?? PageLink.photo($0.photoID).path
            )
        }
        let cleanPartner = latestFromPartner.flatMap { p -> WidgetPartnerMomentItem? in
            guard !p.photoID.isEmpty else { return nil }
            return WidgetPartnerMomentItem(
                id: p.id, photoID: p.photoID, memoryID: p.memoryID, tripID: p.tripID,
                authorInitial: Self.singleInitial(p.authorInitial.isEmpty ? p.partnerDisplayName : p.authorInitial),
                partnerDisplayName: Self.sanitizeText(p.partnerDisplayName, limit: Self.maxNameLength) ?? "",
                memorySnippet: p.isBlindBoxMasked ? nil : Self.sanitizeText(p.memorySnippet, limit: Self.maxSnippetLength),
                placeTitle: Self.sanitizeText(p.placeTitle, limit: Self.maxPlaceLength), writtenAt: p.writtenAt,
                thumbnailFilename: WidgetAppGroupChannel.sanitizedThumbnailFilename(p.thumbnailFilename),
                isBlindBoxMasked: p.isBlindBoxMasked,
                deepLinkPath: PageLink(path: p.deepLinkPath)?.path
                    ?? (p.memoryID.flatMap { $0.isEmpty ? nil : PageLink.memory($0).path } ?? PageLink.photo(p.photoID).path)
            )
        }
        return WidgetSnapshot(schemaVersion: Self.currentSchemaVersion, generatedAt: generatedAt, calendarDayKey: calendarDayKey,
                              privacyPolicy: privacyPolicy, onThisDay: Array(cleanOnThisDay), latestFromPartner: cleanPartner)
    }

    public func lockScreenRedacted() -> LockScreenRedactedWidgetSnapshot {
        let c = sanitized()
        return LockScreenRedactedWidgetSnapshot(
            schemaVersion: Self.currentSchemaVersion, generatedAt: c.generatedAt, calendarDayKey: c.calendarDayKey,
            onThisDay: c.onThisDay.first.map {
                LockScreenOnThisDaySummary(photoID: $0.photoID, year: $0.year, yearsAgo: $0.yearsAgo,
                                           coarseCity: $0.coarseCity, deepLinkPath: $0.deepLinkPath)
            },
            latestFromPartner: c.latestFromPartner.map {
                LockScreenPartnerSummary(hasNewMemory: true, writtenAt: $0.writtenAt, deepLinkPath: $0.deepLinkPath)
            }
        )
    }

    public func resolvedForLockScreen(isSystemRedacted: Bool) -> LockScreenWidgetDisplay {
        if privacyPolicy.shouldRedactLockScreen(isSystemRedacted: isSystemRedacted) { return .redacted(lockScreenRedacted()) }
        let c = sanitized()
        return .unlocked(onThisDay: c.onThisDay.first, latestFromPartner: c.latestFromPartner)
    }
    public func withPrivacyPolicy(_ policy: WidgetPrivacyPolicy) -> WidgetSnapshot {
        WidgetSnapshot(schemaVersion: schemaVersion, generatedAt: generatedAt, calendarDayKey: calendarDayKey,
                       privacyPolicy: policy, onThisDay: onThisDay, latestFromPartner: latestFromPartner)
    }

    public static func sanitizeText(_ raw: String?, limit: Int) -> String? {
        guard let raw, limit > 0 else { return nil }
        let collapsed = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > limit else { return collapsed }
        if limit == 1 { return "…" }
        return String(collapsed.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
    public static func singleInitial(_ raw: String) -> String { raw.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "" }
    private static func sanitizeLine(_ line: WidgetMemoryLine?) -> WidgetMemoryLine? {
        guard let line, !line.isBlindBoxMasked, let snippet = sanitizeText(line.snippet, limit: maxSnippetLength) else { return nil }
        return WidgetMemoryLine(authorInitial: singleInitial(line.authorInitial), snippet: snippet, isOwn: line.isOwn, isBlindBoxMasked: false)
    }
}

/// Pure-Foundation read-only loader shared by main apps and WidgetKit extensions.
public enum WidgetSnapshotStoreReader {
    public static func makeDecoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    public static func makeEncoder() -> JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
    public static func readSnapshot(in c: URL) -> WidgetSnapshot? {
        guard let d = try? Data(contentsOf: WidgetAppGroupChannel.snapshotURL(in: c)),
              let s = try? makeDecoder().decode(WidgetSnapshot.self, from: d), s.schemaVersion == WidgetSnapshot.currentSchemaVersion else { return nil }
        return s
    }
    public static func readLockScreenSnapshot(in c: URL) -> LockScreenRedactedWidgetSnapshot? {
        guard let d = try? Data(contentsOf: WidgetAppGroupChannel.lockScreenSnapshotURL(in: c)),
              let s = try? makeDecoder().decode(LockScreenRedactedWidgetSnapshot.self, from: d), s.schemaVersion == WidgetSnapshot.currentSchemaVersion else { return nil }
        return s
    }
    public static func thumbnailURL(filename: String?, in c: URL) -> URL? {
        guard let safe = WidgetAppGroupChannel.sanitizedThumbnailFilename(filename) else { return nil }
        let u = WidgetAppGroupChannel.thumbnailsDirectoryURL(in: c).appendingPathComponent(safe, isDirectory: false)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
    public static func alwaysHideTextOnLockScreen(in d: UserDefaults?) -> Bool { d?.bool(forKey: WidgetAppGroupChannel.lockScreenAlwaysHideKey) ?? false }
    public static func snapshotRevision(in d: UserDefaults?) -> Int { d?.integer(forKey: WidgetAppGroupChannel.snapshotRevisionKey) ?? 0 }
}
