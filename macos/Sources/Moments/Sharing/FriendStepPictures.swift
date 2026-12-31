// high-risk: privacy: keeps the clean copies on the disk while they go to a chapter shared with friends
import Foundation
import MomentsCore

/// The files of the clean copies while a step is on its way: CloudKit sends
/// files, not data. They are gone again after success, failure and cancel; what
/// a killed app left goes when `shared` is first asked for, so an app that
/// uses this asks for it at every start. Not used by either app yet.
///
/// One in the whole app (`shared`), and every `FriendChapterCloudSink` asks it
/// for its files: two chapters may be sending the same picture.
@MainActor
final class FriendStepPictures {
    static let shared = FriendStepPictures(folder: folder(of: Bundle.main.bundleIdentifier))

    /// The Mac's temporary folder is the same for every app of this person, and
    /// a test build must not take the app's files away.
    nonisolated static func folder(of app: String?) -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "Friend Step \(app ?? "Moments")", directoryHint: .isDirectory)
    }

    private nonisolated let folder: URL
    /// How many steps need a file, by its name.
    private var uses: [String: Int] = [:]

    /// `folder` is this object's alone: whatever is in it goes.
    init(folder: URL) {
        self.folder = folder
        try? FileManager.default.removeItem(at: folder)
    }

    nonisolated func file(for picture: SyncAssetRef) -> URL {
        folder.appending(path: picture.sha256 + ".jpg", directoryHint: .notDirectory)
    }

    /// Writes the copies, hands them over for a `FriendStep` in the same order
    /// and removes them once `work` is over. Throws before `work` if one can't
    /// be written or the person called it off.
    func lend<Value>(
        _ copies: [(libraryID: String?, copy: ChapterPictureCopies.Copy)], now: Date = Date(),
        _ work: ([FriendStep.Photo]) async throws -> Value
    ) async throws -> Value {
        let photos: [FriendStep.Photo] = copies.map { (item) -> FriendStep.Photo in
            FriendStep.Photo(
                libraryID: item.libraryID, time: Self.time(item.copy.takenAt, addedAt: now),
                picture: SyncAssetRef(
                    sha256: SharedPreview.sha256(item.copy.jpeg), byteCount: item.copy.jpeg.count,
                    pixelWidth: item.copy.pixelWidth, pixelHeight: item.copy.pixelHeight
                )
            )
        }
        let names: Set<String> = Set(photos.map(\.picture.sha256))
        for name in names { uses[name, default: 0] += 1 }
        defer { giveBack(photos) }
        let files: [(Data, URL)] = zip(copies, photos).map { ($0.copy.jpeg, file(for: $1.picture)) }
        try await Self.write(files, in: folder)
        return try await work(photos)
    }

    private func giveBack(_ photos: [FriendStep.Photo]) {
        for picture in Dictionary(photos.map { ($0.picture.sha256, $0.picture) }, uniquingKeysWith: { first, _ in first }).values {
            let left: Int = (uses[picture.sha256] ?? 1) - 1
            uses[picture.sha256] = left > 0 ? left : nil
            if left <= 0 { try? FileManager.default.removeItem(at: file(for: picture)) }
        }
    }

    /// Off the main actor: it is up to 35 MB. Readable while the iPhone is
    /// locked, or a step could not go on then.
    private nonisolated static func write(_ files: [(Data, URL)], in folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (data, url) in files {
            try Task.checkCancellation()
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try data.write(to: url, options: options)
        }
    }

    /// The clock time where the photo was taken. Fixed here once: without a
    /// known zone it is this device's.
    nonisolated static func time(_ taken: ChapterPictureTime?, addedAt now: Date, here: TimeZone = .current) -> FriendPhotoTime {
        guard let taken else { return .undated(addedAt: now) }
        let zone: TimeZone? = taken.isClockOnly
            ? TimeZone(secondsFromGMT: 0) : taken.offsetMinutes.flatMap { TimeZone(secondsFromGMT: $0 * 60) }
        return FriendPhotoTime(captured: taken.date, in: zone ?? here, addedAt: now)
    }
}
