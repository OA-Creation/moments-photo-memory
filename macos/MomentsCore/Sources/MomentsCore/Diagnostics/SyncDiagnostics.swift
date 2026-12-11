import Foundation

/// How sharing and syncing stand, for the diagnostics file: states, counts,
/// a time, error codes, and CloudKit's own words for the sync error the
/// Sharing page shows, with paths, addresses and identifiers taken out
/// (``DiagnosticSanitizer/message(_:limit:)``). No trip, person, account or
/// record identifier has a field here, so none can be sent.
public struct SyncDiagnostics: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        /// This build cannot reach iCloud (unsigned, tests).
        case unavailable
        case checking
        case signedOut = "signed out of iCloud"
        case notShared = "not shared"
        /// The invitation is out; the partner has not accepted yet.
        case invited
        case sharedOwner = "shared (owner side)"
        case sharedPartner = "shared (partner side)"
    }

    /// Own-zone (`moments-own`) sync snapshot for diagnostics: counts, state,
    /// and sanitized error codes/messages only.
    public struct OwnZone: Equatable, Sendable {
        public var isActive: Bool
        public var changesWaiting: Int
        public var isSyncing: Bool
        public var storageFull: Bool
        public var lastSync: Date?
        public var lastSyncError: String?
        public var lastSyncErrorMessage: String?

        public init(
            isActive: Bool,
            changesWaiting: Int = 0,
            isSyncing: Bool = false,
            storageFull: Bool = false,
            lastSync: Date? = nil,
            lastSyncError: String? = nil,
            lastSyncErrorMessage: String? = nil
        ) {
            self.isActive = isActive
            self.changesWaiting = changesWaiting
            self.isSyncing = isSyncing
            self.storageFull = storageFull
            self.lastSync = lastSync
            self.lastSyncError = lastSyncError.flatMap(SyncDiagnostics.safeChain)
            self.lastSyncErrorMessage = lastSyncErrorMessage.flatMap { (text: String) -> String? in
                DiagnosticSanitizer.message(text, limit: DiagnosticSanitizer.messagesLimit)
            }
        }
    }

    public var state: State
    public var sharedChapters: Int?
    public var partnerJoined: Bool
    public var changesWaiting: Int
    public var isSyncing: Bool
    public var lastSync: Date?
    /// From ``DiagnosticSanitizer/errorChain(of:)``.
    public var lastSyncError: String?
    /// From ``DiagnosticSanitizer/errorMessages(of:)``: what CloudKit said
    /// of that error. maple chose to send these words (2026-12-08).
    public var lastSyncErrorMessage: String?
    public var lastSharingError: String?
    public var ownSync: OwnZone?

    public init(
        state: State,
        sharedChapters: Int? = nil,
        partnerJoined: Bool = false,
        changesWaiting: Int = 0,
        isSyncing: Bool = false,
        lastSync: Date? = nil,
        lastSyncError: String? = nil,
        lastSyncErrorMessage: String? = nil,
        lastSharingError: String? = nil,
        ownSync: OwnZone? = nil
    ) {
        self.state = state
        self.sharedChapters = sharedChapters
        self.partnerJoined = partnerJoined
        self.changesWaiting = changesWaiting
        self.isSyncing = isSyncing
        self.lastSync = lastSync
        self.lastSyncError = lastSyncError.flatMap(Self.safeChain)
        // Taken through the sanitizer again, should words come from
        // anywhere else.
        self.lastSyncErrorMessage = lastSyncErrorMessage.flatMap { (text: String) -> String? in
            DiagnosticSanitizer.message(text, limit: DiagnosticSanitizer.messagesLimit)
        }
        self.lastSharingError = lastSharingError.flatMap(Self.safeChain)
        self.ownSync = ownSync
    }

    /// The lines under "sync:" in the report.
    func lines(_ iso: ISO8601DateFormatter) -> [String] {
        var lines = ["  state: \(state.rawValue)"]
        if let sharedChapters { lines.append("  shared chapters: \(max(0, sharedChapters))") }
        lines.append("  partner joined: \(partnerJoined ? "yes" : "no")")
        lines.append("  changes waiting: \(max(0, changesWaiting))")
        lines.append("  syncing now: \(isSyncing ? "yes" : "no")")
        lines.append("  last sync: \(lastSync.map { iso.string(from: $0) } ?? "never")")
        lines.append("  last sync error: \(lastSyncError ?? "none")")
        if let lastSyncErrorMessage { lines.append("  last sync error message: \(lastSyncErrorMessage)") }
        lines.append("  last sharing error: \(lastSharingError ?? "none")")
        if let ownSync {
            lines.append("  own zone active: \(ownSync.isActive ? "yes" : "no")")
            lines.append("  own changes waiting: \(max(0, ownSync.changesWaiting))")
            lines.append("  own syncing now: \(ownSync.isSyncing ? "yes" : "no")")
            if ownSync.storageFull { lines.append("  own storage full: yes") }
            lines.append("  own last sync: \(ownSync.lastSync.map { iso.string(from: $0) } ?? "never")")
            lines.append("  own last sync error: \(ownSync.lastSyncError ?? "none")")
            if let message = ownSync.lastSyncErrorMessage { lines.append("  own last sync error message: \(message)") }
        }
        return lines
    }

    /// Keeps a chain that came from ``DiagnosticSanitizer/errorChain(of:)``
    /// and drops anything else, so a message can't be passed in by mistake.
    static func safeChain(_ text: String) -> String? {
        let links = text.components(separatedBy: " > ").compactMap { link -> String? in
            let parts = link.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let domain = DiagnosticSanitizer.token(String(parts[0])), domain == parts[0],
                  let code = Int(parts[1]) else { return nil }
            return "\(domain)/\(code)"
        }
        return links.isEmpty ? nil : links.prefix(4).joined(separator: " > ")
    }
}

extension DiagnosticSanitizer {
    /// An error's code followed by the codes inside it, without any message:
    /// "CKErrorDomain/2 > CKErrorDomain/14" for a partial failure whose items
    /// hit a conflict. Looks at the underlying error and at CloudKit's
    /// per-item errors (`CKPartialErrors`), up to four codes.
    public static func errorChain(of error: any Error) -> String {
        var links: [String] = []
        var seen = Set<String>()
        func add(_ error: any Error) {
            let code = errorCode(of: error)
            let text = "\(code.domain)/\(code.code)"
            if seen.insert(text).inserted { links.append(text) }
        }
        add(error)
        let info = (error as NSError).userInfo
        if let partial = info["CKPartialErrors"] as? [AnyHashable: Any] {
            let inner = partial.values.compactMap { $0 as? any Error }
                .map { errorCode(of: $0) }
                .sorted { ($0.domain, $0.code) < ($1.domain, $1.code) }
            for code in inner where links.count < 4 {
                let text = "\(code.domain)/\(code.code)"
                if seen.insert(text).inserted { links.append(text) }
            }
        }
        if links.count < 4, let underlying = info[NSUnderlyingErrorKey] as? any Error {
            add(underlying)
        }
        return links.prefix(4).joined(separator: " > ")
    }

    /// The domains whose errors' own words go into diagnostics: CloudKit's
    /// and URL loading's, which say what the server or the network said.
    /// An error of this device's library can quote what the library holds.
    static let wordsDomains: Set<String> = ["CKErrorDomain", "CKInternalErrorDomain", "NSURLErrorDomain"]

    /// How long the words of one error may be, its items' and the error
    /// underneath included.
    public static let messagesLimit = 400

    /// How much of one error's words is read: they end up a few hundred
    /// characters at most, and the rules take longer on more.
    static let wordsReadLimit = 2000

    /// The first ``wordsReadLimit`` characters of an error's words, without
    /// the word cut in two at the end: half of one could get past the rules
    /// ("jane.doe@exam").
    static func readable(_ said: String) -> String {
        guard said.count > wordsReadLimit else { return said }
        let head = said.prefix(wordsReadLimit)
        guard let lastSpace = head.lastIndex(where: { (character: Character) -> Bool in character.isWhitespace }) else { return "" }
        return String(head[..<lastSpace])
    }

    /// What CloudKit (or URL loading) said of an error, for diagnostics:
    /// its message, its items' for a partial failure, and the error
    /// underneath, each once and through ``message(_:limit:)``, at most
    /// three. Nil for an error of any other kind, and for one that says no
    /// more than its code.
    public static func errorMessages(of error: any Error) -> String? {
        var messages: [String] = []
        func add(_ error: any Error) {
            let nsError = error as NSError
            guard messages.count < 3, wordsDomains.contains(nsError.domain) else { return }
            let said = nsError.localizedDescription
            // "The operation couldn't be completed. (CKErrorDomain error 4.)"
            // says the code again, in whatever language.
            if said.contains(nsError.domain), said.contains(String(nsError.code)) { return }
            guard let text = message(readable(said)), !messages.contains(text) else { return }
            messages.append(text)
        }
        add(error)
        let info = (error as NSError).userInfo
        if let partial = info["CKPartialErrors"] as? [AnyHashable: Any] {
            let items: [NSError] = partial.values.compactMap { (item: Any) -> NSError? in (item as? any Error).map { $0 as NSError } }
            let ordered: [NSError] = items.sorted { (lhs: NSError, rhs: NSError) -> Bool in
                if lhs.code != rhs.code { return lhs.code < rhs.code }
                return lhs.localizedDescription < rhs.localizedDescription
            }
            for item in ordered { add(item) }
        }
        if let underlying = info[NSUnderlyingErrorKey] as? any Error { add(underlying) }
        guard !messages.isEmpty else { return nil }
        return message(messages.joined(separator: " > "), limit: messagesLimit)
    }

    /// A message with what could tell who or where taken out: file paths
    /// (up to the end of the sentence: a folder's name can hold spaces and
    /// commas) and anything else with a slash in it, web addresses, email
    /// addresses and phone numbers, quoted text in any language's quotes,
    /// a record's values, record, zone and owner names, anything called a
    /// name, places, and identifiers (UUIDs, account record names, long runs
    /// of letters and digits). On one line, at most `limit` characters. Nil
    /// when nothing is left.
    public static func message(_ text: String, limit: Int = 200) -> String? {
        var kept = text
        // Again until nothing changes: what one rule took out can leave
        // something an earlier rule takes out ("<id>/Jane").
        for _ in 0..<4 {
            let before = kept
            for scrub in scrubs {
                let range = NSRange(kept.startIndex..<kept.endIndex, in: kept)
                kept = scrub.pattern.stringByReplacingMatches(in: kept, options: [], range: range, withTemplate: scrub.template)
            }
            if kept == before { break }
        }
        kept = kept.trimmingCharacters(in: .whitespaces)
        guard !kept.isEmpty, limit > 0 else { return nil }
        if kept.count > limit {
            kept = String(kept.prefix(limit - 1)) + "…"
        }
        return kept
    }

    struct Scrub: @unchecked Sendable {
        let pattern: NSRegularExpression
        let template: String
    }

    /// What ``message(_:limit:)`` takes out, in order: what a later rule
    /// would cut in two goes first. Taken through again, nothing changes: no
    /// rule matches what another put in, a name or a path does not start at
    /// a placeholder or a quote, and the rules run until nothing changes.
    static let scrubRules: [(pattern: String, template: String)] = [
        // Control characters, line breaks and tabs.
        (#"[\p{Cc}\p{Zl}\p{Zp}]+"#, " "),
        // A record's values ("values={ title = …; latitude = …; }"), past
        // a brace inside a quoted value or a nested "{…}", and to the end
        // when nothing closes them.
        (#"\bvalues\s*=\s*\{(?:"(?:[^"\\]|\\.)*"|\{[^{}]*\}|[^{}])*+(?:\}|[\s\S]*)"#, "values={<values>}"),
        // File addresses and paths where a Mac keeps files, spaces, commas,
        // brackets and all (a folder can be called "Rome, Italy" or
        // "Trip (2024)"), up to a quote or angle bracket or the end. What
        // came after the path goes too: there is no telling where it ends.
        (#"file://(?:[^<>"“”„‟«»‹›《》〈〉「」『』]*[^\s<>"“”„‟«»‹›《》〈〉「」『』])?"#, "<path>"),
        (#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s<>"“”„‟«»‹›《》〈〉「」『』‘’]+"#, "<address>"),
        (#"(?:~/|(?:/|\b)(?i:users|volumes|private|var|library|system|applications|tmp|opt|home|network|pictures|desktop|documents|downloads|movies|music)/)(?:[^<>"“”„‟«»‹›《》〈〉「」『』]*[^\s<>"“”„‟«»‹›《》〈〉「」『』])?"#, "<path>"),
        // Email addresses, in any script.
        (#"[\p{L}\p{M}\p{N}._%+\-'&!#$*?^~]+@[\p{L}\p{M}\p{N}.\-]+\.\p{L}{2,}"#, "<email>"),
        // Quoted text, in any language's quotes: a file's or a value's
        // name. CloudKit writes field and type names in plain single quotes,
        // which stay; an apostrophe inside ‘…’ does not end it, nor does an
        // escaped quote (\") inside "…"; a quote cut open at the end of what
        // was read goes to the end.
        (#""(?:[^"\\]|\\.)*+(?:"|\\?$)"#, "\"<text>\""),
        (#"([“”„‟«»‹›《》〈〉「」『』])[^“”„‟«»‹›《》〈〉「」『』]*+(?:([“”„‟«»‹›《》〈〉「」『』])|$)"#, "$1<text>$2"),
        (#"‘(?:[^’]|’(?=\p{L}))*+(?:’|$)"#, "‘<text>’"),
        // Any other word with a slash in it ("Trip/IMG_1.jpg", "and/or").
        (#"(?:[^\s"'“”„‟«»‹›《》〈〉「」『』‘’,;=<>()\[\]{}]+/[^\s"'“”„‟«»‹›《》〈〉「」『』‘’,;=<>()\[\]{}]*|/[^\s"'“”„‟«»‹›《》〈〉「」『』‘’,;=<>()\[\]{}]+)"#, "<path>"),
        // A file's name on its own ("Jane Doe.jpg" after a path cut short).
        (#"(?<![\p{L}\p{N}_.\-])[^\s"'“”„‟«»‹›《》〈〉「」『』‘’,;=<>()\[\]{}/]+\.(?i:jpe?g|png|heic|heif|gif|tiff?|webp|dng|raw|cr2|cr3|nef|arw|orf|rw2|mov|mp4|m4v|avi|aae|json|txt|pdf|zip)(?![\p{L}\p{N}])"#, "<file>"),
        // Names CloudKit prints of records, zones and owners, except its own
        // and the app's fixed ones, which say which zone it was.
        (#"\b(recordName|zoneName|ownerName|userRecordName|emailAddress|recordID)(\s*[=:]\s*)(?!(?:moments-shared|__defaultOwner__|_defaultZone|cloudkit\.zoneshare)(?![A-Za-z0-9_.\-]))(?:'[^']*'|[^\s"“”„‟«»‹›《》〈〉「」『』‘’,;<>()\[\]{}][^\s,;<>()\[\]{}]*)"#, "$1$2<name>"),
        // Anything called a name ("givenName", "Name", "ownerDisplayName"),
        // and phone numbers: up to a semicolon or angle bracket or the end,
        // spaces, commas and brackets and all ("Doe, Jane"); "(null)" stays.
        (#"\b([A-Za-z_]*(?i:name)|nameComponents|namePrefix|nameSuffix|phoneNumber|phone)(\s*[=:]\s*)(?!\(null\))(?!(?:moments-shared|__defaultOwner__|_defaultZone|cloudkit\.zoneshare)(?![A-Za-z0-9_.\-]))[^\s"“”„‟«»‹›《》〈〉「」『』‘’;<>\[\]{}](?:[^;<>\]}]*[^\s;<>\]}])?"#, "$1$2<name>"),
        // Places: coordinates, and a location's "<+41.90,+12.49>".
        (#"\b(latitude|longitude|altitude)(\s*[=:]\s*)[^\s,;<>()\[\]{}]+"#, "$1$2<number>"),
        (#"[+\-]\p{Nd}{1,3}\.\p{Nd}+\s*,\s*[+\-]\p{Nd}{1,3}\.\p{Nd}+"#, "<place>"),
        // UUIDs, then account record names ("_" and 32 hex digits).
        (#"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, "<id>"),
        (#"_[0-9A-Fa-f]{32}"#, "<id>"),
        // Long runs of letters and digits with a digit in them.
        (#"(?<![A-Za-z0-9_\-])(?=[A-Za-z_\-]*[0-9])[A-Za-z0-9_\-]{16,}"#, "<id>"),
        // Phone numbers and other long numbers, in any digits and with any
        // spaces or dashes ("+1 (408) 555-0100", "+33 6 12 34 56 78"), but
        // not a date, a size or a memory address.
        (#"(?<![\p{L}\p{N}])(?!\p{Nd}{4}-\p{Nd}{2}-\p{Nd}{2}(?!\p{Nd}))[+(（＋]?\p{Nd}(?:[\p{Zs}\p{Pd}()（）.．]{0,3}\p{Nd}){6,}(?!\p{Nd})(?!\s*(?:bytes?|octets?|[KMGT]i?B|B)\b)"#, "<number>"),
        (#"\s{2,}"#, " "),
    ]

    /// ``scrubRules``, compiled once (a test checks that none is left out).
    static let scrubs: [Scrub] = scrubRules.compactMap { (rule: (pattern: String, template: String)) -> Scrub? in
        guard let pattern = try? NSRegularExpression(pattern: rule.pattern) else { return nil }
        return Scrub(pattern: pattern, template: rule.template)
    }
}
