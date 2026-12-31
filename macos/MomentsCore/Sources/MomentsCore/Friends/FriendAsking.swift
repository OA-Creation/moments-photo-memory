// high-risk: sharing: asks to join a chapter shared with friends, with nothing but its link
import Foundation

/// The link of a share, as somebody pasted it. It lets its holder ask, so it
/// is never logged or stored; printing it shows nothing.
public struct FriendChapterLink: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    private let token: String

    /// Nil unless the text holds exactly one iCloud share link. Nothing is
    /// fetched to find that out, and no other address is accepted.
    public init?(pasted text: String) {
        let tokens = Set(text.split(whereSeparator: \.isWhitespace).compactMap { part in
            URL(string: String(part)).flatMap(InvitationPage.token)
        })
        guard tokens.count == 1, let token = tokens.first,
              let url = URL(string: "https://www.icloud.com/share/\(token)") else { return nil }
        self.token = token
        self.url = url
    }

    /// The same for the same link. The link can't be found out from it.
    var fingerprint: String { FilmHash.sha256Hex(Data("friend-request|\(token)".utf8)) }

    public var description: String { "a chapter link" }
    public var debugDescription: String { description }
}

/// What a link is to the person who opens it. Before the starter's yes iCloud
/// tells nothing: no name, no owner, not even which app's share it is of. A
/// page may only say that whoever controls the link will be asked.
public enum FriendLinkMeaning: Equatable, Sendable {
    case canAsk
    /// The starter's yes is there, or the person left before and may come
    /// back; they still have to accept.
    case invited(FriendChapterZone)
    case isIn(FriendChapterZone)
    /// The person started this chapter themselves.
    case own(FriendChapterZone)
    /// A chapter from a newer app.
    case newerVersion
    /// A link to something else, such as the partner's space.
    case somethingElse

    public enum Standing: Sendable { case none, pending, accepted }

    /// - Parameters:
    ///   - zoneName, ownerName: as iCloud tells them, often empty. They must
    ///     not go into a CloudKit ID before this has checked them.
    ///   - account: the verified account.
    public init(zoneName: String, ownerName: String, standing: Standing, isOtherApp: Bool, account: String) {
        guard !isOtherApp else { self = .somethingElse; return }
        guard !zoneName.isEmpty, !ownerName.isEmpty else {
            // Someone who is in would be told the names.
            self = standing == .none ? .canAsk : .somethingElse
            return
        }
        let isOwn = ownerName == account || ownerName == FriendWriting.currentUser
        switch FriendChapterZone.classify(zoneName) {
        case nil: self = .somethingElse
        case .unsupportedVersion: self = .newerVersion
        case .current:
            guard let zone = FriendChapterZone(
                zoneName: zoneName, zoneOwnerName: isOwn ? account : ownerName, database: isOwn ? .privateDatabase : .sharedDatabase
            ) else { self = .somethingElse; return }
            if isOwn { self = .own(zone); return }
            self = switch standing {
            case .none: .canAsk
            case .pending: .invited(zone)
            case .accepted: .isIn(zone)
            }
        }
    }
}

/// iCloud, or a test server, for somebody who has a link.
@MainActor
public protocol FriendLinkCloud {
    /// What iCloud says about a link; `accept` needs it.
    associatedtype Invitation

    var canAsk: Bool { get }
    func account() async throws -> String

    /// Throws `FriendSendTrouble`: `gone` if the link leads nowhere, was
    /// stopped or takes no requests. iCloud says the same for all three.
    func look(at link: FriendChapterLink, account: String) async throws -> (meaning: FriendLinkMeaning, invitation: Invitation)

    /// Only for a link that means `invited`. Throws `FriendSendTrouble`; then
    /// it may have worked.
    func accept(_ invitation: Invitation) async throws

    /// Throws `FriendSendTrouble`; then the request may have arrived.
    func ask(with link: FriendChapterLink) async throws
}

/// That this person asked with some link. Nothing about whose it is. Moments
/// never hears of a no, so it isn't "waiting": it only says when it was sent.
public struct FriendRequestNote: Equatable, Sendable, Codable, Identifiable {
    /// Found again when the same link is pasted.
    public let id: String
    public var askedAt: Date
    /// iCloud took it. If false, it may have arrived or not.
    public var isConfirmed: Bool

    public init(id: String, askedAt: Date, isConfirmed: Bool) {
        self.id = id
        self.askedAt = askedAt
        self.isConfirmed = isConfirmed
    }
}

/// The reminders of one account, on this device only and out of backups.
@MainActor
public final class FriendRequestNotes {
    private struct Stored: Codable {
        var version: Int
        var note: FriendRequestNote
    }

    public private(set) var isOpen = true
    private let folder: URL
    private let disk: MyWritingDisk

    public static func root(besideLibrary library: URL) -> URL {
        library.deletingLastPathComponent()
            .appendingPathComponent(library.lastPathComponent + " Friend Requests", isDirectory: true)
    }

    public init(root: URL, accountID: String, disk: MyWritingDisk = .live) {
        folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        self.disk = disk
    }

    /// When the account changes.
    public func close() { isOpen = false }

    /// The latest first. A file that can't be understood is left out: it is
    /// only a reminder.
    public func all() throws -> [FriendRequestNote] {
        try attempt {
            try disk.list(folder).filter { $0.pathExtension == "json" }.compactMap { file in
                do {
                    let data = try disk.read(file)
                    let stored = try? JSONDecoder().decode(Stored.self, from: data)
                    return stored?.version == 1 ? stored?.note : nil
                } catch where MyWriting.trouble(error) != .locked { return nil }
            }.sorted { $0.askedAt > $1.askedAt }
        }
    }

    public func note(for link: FriendChapterLink) throws -> FriendRequestNote? {
        try all().first { $0.id == link.fingerprint }
    }

    /// Only the reminder: the request itself can't be taken back.
    public func forget(_ id: String) throws {
        try attempt {
            guard try disk.readIfThere(file(id)) != nil else { return }
            try disk.remove(file(id))
        }
    }

    /// When the chapter behind this link is there.
    public func forget(_ link: FriendChapterLink) throws { try forget(link.fingerprint) }

    func save(_ note: FriendRequestNote) throws {
        try attempt {
            try FriendJournal.keepOutOfBackups(folder)
            try disk.write(JSONEncoder().encode(Stored(version: 1, note: note)), file(note.id))
        }
    }

    private func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".json", isDirectory: false) }

    private func attempt<Value>(_ body: () throws -> Value) throws -> Value {
        guard isOpen else { throw FriendJournal.Trouble.closed }
        do { return try body() } catch { throw FriendJournal.Trouble.disk(error as? MyWriting.Trouble ?? MyWriting.trouble(error)) }
    }
}

/// Why nothing was asked. Nothing was sent.
public enum FriendNotAsked: Error, Equatable, Sendable {
    case needsNewerSystem
    case wrongAccount
    /// It isn't a link to ask with, now.
    case meaning(FriendLinkMeaning)
    /// The link leads nowhere, was stopped or takes no requests.
    case leadsNowhere
}

public enum FriendAskOutcome: Equatable, Sendable {
    /// iCloud took the request. It takes one for a stopped chapter too, and
    /// nobody hears of a no: say when it was sent, not that it waits.
    case submitted(FriendRequestNote)
    /// It may have arrived. Asking again by hand does no harm.
    case notConfirmed(FriendRequestNote, why: FriendSendTrouble)
    /// The account changed meanwhile. Say nothing.
    case outdated
}

/// Asks to join a chapter by its link, once for each tap.
@MainActor
public final class FriendAsking<Cloud: FriendLinkCloud> {
    public let account: String
    private let notes: FriendRequestNotes
    private let cloud: Cloud
    private let now: () -> Date

    /// - Parameter account: the verified account that `notes` was opened for.
    public init(account: String, notes: FriendRequestNotes, cloud: Cloud, now: @escaping () -> Date = Date.init) {
        self.account = account
        self.notes = notes
        self.cloud = cloud
        self.now = now
    }

    /// What the link is to this person now. Sends nothing to anybody. Throws
    /// `FriendSendTrouble` or `FriendNotAsked`.
    public func look(at link: FriendChapterLink) async throws -> FriendLinkMeaning {
        guard cloud.canAsk else { throw FriendNotAsked.needsNewerSystem }
        try await checkAccount()
        let meaning: FriendLinkMeaning
        do { meaning = try await cloud.look(at: link, account: account).meaning } catch FriendSendTrouble.gone {
            throw FriendNotAsked.leadsNowhere
        }
        try await checkAccount()
        // In, or let in: the reminder has done its work.
        switch meaning {
        case .isIn, .own: if let note = try? notes.note(for: link) { try? notes.forget(note.id) }
        default: break
        }
        return meaning
    }

    /// After the page said that the starter will see the person's name and
    /// e-mail address or phone number. When it throws, nothing was sent.
    public func ask(with link: FriendChapterLink) async throws -> FriendAskOutcome {
        let meaning = try await look(at: link)
        guard meaning == .canAsk else { throw FriendNotAsked.meaning(meaning) }
        try Task.checkCancellation()
        var note = FriendRequestNote(id: link.fingerprint, askedAt: now(), isConfirmed: false)
        try notes.save(note)
        do { try await cloud.ask(with: link) } catch {
            guard notes.isOpen else { return .outdated }
            return .notConfirmed(note, why: FriendSendTrouble(error) ?? .stopped)
        }
        guard notes.isOpen else { return .outdated }
        note.isConfirmed = true
        // If that can't be written, the reminder says less than is known.
        try? notes.save(note)
        return .submitted(note)
    }

    private func checkAccount() async throws {
        guard notes.isOpen, try await cloud.account() == account, notes.isOpen else { throw FriendNotAsked.wrongAccount }
    }
}
