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
    /// After this many refused saves the person is told.
    static let saveAttempts = 3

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
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        let digest = Self.digest(words)
        if let same = all().first(where: {
            $0.notification == notification && $0.digest == digest && $0.target == target
                && ($0.library == library || $0.library == nil || library == nil)
        }) {
            return same
        }
        let reply = NotificationReply(
            id: id, target: target, text: words, writtenAt: now, library: library, state: .waiting,
            notification: notification, digest: digest, failedSaves: 0
        )
        try write(reply)
        return reply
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
            case .undeliverable:
                continue
            case .waiting:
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
                reply.failedSaves += 1
                if reply.failedSaves >= Self.saveAttempts {
                    reply.state = .undeliverable(.notSaved)
                    changed.append(reply)
                }
                try? write(reply)
            case .notYet:
                continue
            }
        }
        return changed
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
