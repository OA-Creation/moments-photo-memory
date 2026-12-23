// high-risk: sharing: words written on a notification, kept until they are in the library
import Foundation

/// The small files that hold what was written on a notification until it is
/// in the library. The words are on disk before the library is opened, so
/// they outlive the app being stopped at any point after that.
///
/// One file per reply, each replaced whole, so a damaged file never takes
/// another reply with it; one that cannot be read is left where it is.
/// Use it from one actor at a time (the apps use the main actor).
public struct NotificationReplyInbox: Sendable {
    public static let folderName = "NotificationReplies"
    /// How long a filed reply is remembered, without its words, to catch the
    /// same answer handed over twice.
    static let rememberFiled: TimeInterval = 10 * 60
    /// After this many refused saves the person is told: once more after the
    /// first, at a later launch or return.
    static let saveAttempts = 2
    /// Refusals closer together than this are one: opening the app goes
    /// through the replies several times within seconds.
    static let refusalSpacing: TimeInterval = 60

    /// What became of one reply handed to the library.
    public enum Outcome: Sendable {
        /// It is there, now or from an earlier try with the same id.
        case filed
        /// What it answered was deleted or is no longer shared.
        case targetGone
        /// The library could not save it.
        case notSaved
        /// Too early to say: the library is still filling, or not open.
        case notYet
    }

    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// Writes the words down. Returns nil for blank text, and the reply
    /// already here when the same words answered the same notification.
    /// `notification` names one delivered notification (its request and when
    /// it was delivered). Throws when the disk refuses: the words are then
    /// only in the caller's hands.
    @discardableResult
    public func keep(
        _ text: String,
        for target: NotificationReplyTarget,
        notification: String,
        library: String?,
        id: String = UUID().uuidString,
        now: Date = Date()
    ) throws -> NotificationReply? {
        guard let reply = Self.reply(text, for: target, notification: notification, library: library, id: id, now: now) else { return nil }
        if let same = all().first(where: {
            $0.notification == notification && $0.digest == reply.digest && $0.target == target
                && ($0.library == library || $0.library == nil || library == nil)
        }) {
            return same
        }
        try write(reply)
        return reply
    }

    /// The words as a reply that is not on disk, for a disk that refused
    /// `keep`; nil for blank text.
    public static func reply(
        _ text: String,
        for target: NotificationReplyTarget,
        notification: String,
        library: String?,
        id: String = UUID().uuidString,
        now: Date = Date()
    ) -> NotificationReply? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        return NotificationReply(
            id: id, target: target, text: words, writtenAt: now, library: library, state: .waiting,
            notification: notification, digest: digest(words), failedSaves: 0
        )
    }

    /// Gives a reply up, and keeps its words until the person decides.
    /// False when the disk refuses: only the returned reply has the words.
    public func giveUp(_ reply: NotificationReply, _ reason: NotificationReply.Reason) -> (reply: NotificationReply, isOnDisk: Bool) {
        var reply = reply
        reply.state = .undeliverable(reason)
        do { try write(reply) } catch { return (reply, false) }
        return (reply, true)
    }

    /// Puts a reply that is not on disk there. True when a file has it; one
    /// already there is further along and stays as it is.
    public func restore(_ reply: NotificationReply) -> Bool {
        if holds(id: reply.id) { return true }
        do { try write(reply) } catch { return false }
        return true
    }

    public func holds(id: String) -> Bool {
        FileManager.default.fileExists(atPath: url(id).path)
    }

    /// What this library's person wrote that will not be sent, oldest first.
    /// Another account's words are never among them.
    public func unsent(library: String?) -> [NotificationReply] {
        all().filter {
            $0.isUndeliverable && $0.library == library
        }
    }

    /// Every reply that can be read, in the order they were written.
    public func all() -> [NotificationReply] {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "NotificationReplyInbox")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file) else { return nil }
                return try? JSONDecoder().decode(NotificationReply.self, from: data)
            }
            .sorted { ($0.writtenAt, $0.id) < ($1.writtenAt, $1.id) }
    }

    /// Hands every waiting reply of this library to `file`, oldest first,
    /// and returns those whose state changed. Safe to call at every launch
    /// and after every reply: `file` must find a row that already has the
    /// reply's id and answer `.filed`.
    @discardableResult
    public func replay(
        library: String?,
        now: Date = Date(),
        file: (NotificationReply) -> Outcome
    ) -> [NotificationReply] {
        var changed: [NotificationReply] = []
        for var reply in all() {
            switch reply.state {
            case .filed(let date):
                if abs(now.timeIntervalSince(date)) > Self.rememberFiled { discard(id: reply.id) }
                continue
            case .undeliverable, .waiting:
                // A library without a mark yet becomes the signed-in
                // person's, and so do the words written while it had none.
                if let owner = reply.library, owner != library { continue }
                if reply.library == nil, let library {
                    // On disk before the words are handed over: tried here
                    // and kept waiting, they must not reach the next account.
                    reply.library = library
                    do { try write(reply) } catch { continue }
                }
            }
            guard reply.state == .waiting else { continue }
            switch file(reply) {
            case .filed:
                reply.state = .filed(at: now)
                reply.text = ""
                // When the disk refuses even this, the file goes: left
                // waiting, it would bring back a reply deleted since.
                do { try write(reply) } catch { discard(id: reply.id) }
                changed.append(reply)
            case .targetGone:
                reply.state = .undeliverable(.targetGone)
                try? write(reply)
                changed.append(reply)
            case .notSaved:
                if let last = reply.refusedAt, abs(now.timeIntervalSince(last)) < Self.refusalSpacing { continue }
                reply.failedSaves += 1
                reply.refusedAt = now
                let isLast = reply.failedSaves >= Self.saveAttempts
                if isLast { reply.state = .undeliverable(.notSaved) }
                do {
                    try write(reply)
                    if isLast { changed.append(reply) }
                } catch {
                    // A disk too full to count on: the person is told now,
                    // and the file, still waiting, is tried again.
                    reply.state = .undeliverable(.notSaved)
                    changed.append(reply)
                }
            case .notYet:
                continue
            }
        }
        return changed
    }

    /// The same for replies the disk refused. There is no file to wait in, so
    /// one that does not go in now is given up. Returns this library's, as
    /// they are now, also on disk if it has room again.
    public func replay(
        inHand: [NotificationReply],
        library: String?,
        now: Date = Date(),
        file: (NotificationReply) -> Outcome
    ) -> [NotificationReply] {
        inHand.compactMap { reply in
            guard reply.library == nil || reply.library == library else { return nil }
            var reply = reply
            reply.library = library
            guard reply.state == .waiting else { return reply }
            switch file(reply) {
            case .filed:
                reply.state = .filed(at: now)
                reply.text = ""
                return reply
            case .targetGone: return giveUp(reply, .targetGone).reply
            case .notSaved, .notYet: return giveUp(reply, .notSaved).reply
            }
        }
    }

    /// Removes one reply for good: the person let it go, or it is done with.
    public func discard(id: String) {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "NotificationReplyInbox")
        try? FileManager.default.removeItem(at: url(id))
    }

    private func url(_ id: String) -> URL {
        folder.appendingPathComponent(id + ".json", isDirectory: false)
    }

    private func write(_ reply: NotificationReply) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "NotificationReplyInbox")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        // Readable once the phone was unlocked after a restart, as the library is.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(reply).write(to: url(reply.id), options: options)
    }

    /// FNV-1a: the same on every launch.
    private static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
