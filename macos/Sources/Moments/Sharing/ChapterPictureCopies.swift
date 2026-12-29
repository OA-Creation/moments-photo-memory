// high-risk: privacy: makes the only copies of a person's photos that go into a chapter shared with friends
import Foundation
import ImageIO
import MomentsCore

/// When a photo was taken, handed over beside its copy: friends' chapters are
/// in the order the photos were taken.
struct ChapterPictureTime: Equatable, Sendable {
    /// The moment, or the camera's clock read as UTC when ``isClockOnly``.
    let date: Date
    /// Minutes from UTC where it was taken, if known.
    let offsetMinutes: Int?
    /// The camera wrote a clock time and no zone, so the moment is not known.
    let isClockOnly: Bool

    init(date: Date, offsetMinutes: Int? = nil, isClockOnly: Bool = false) {
        self.date = date
        self.offsetMinutes = offsetMinutes
        self.isClockOnly = isClockOnly
    }
}

/// Clean copies of the photos a person picked for a chapter with friends: at
/// most 2,048 pixels, redrawn, with nothing in the file but the picture. The
/// time a photo was taken is a value beside the copy; the place, the file name
/// and any ID of the photo are not handed on at all.
///
/// Nothing uses it yet. It loads nothing itself: `load` brings one picked
/// photo as Apple Photos shows it, so with its edits, never what was cropped
/// away. That may download it from iCloud, because the person picked it.
enum ChapterPictureCopies {
    struct Copy: Equatable, Sendable {
        let jpeg: Data
        let pixelWidth: Int
        let pixelHeight: Int
        /// Nil when nothing says when it was taken.
        let takenAt: ChapterPictureTime?
    }

    struct Loaded: Sendable {
        enum Content: Sendable {
            case data(Data)
            /// A file made only for this, in the system's temporary folder. It
            /// is removed as soon as it was read, whatever came of it.
            case temporaryFile(URL)
        }

        let content: Content
        /// The time as the library knows it (it may have been corrected); nil
        /// takes the one in the file.
        var takenAt: ChapterPictureTime?
    }

    struct Progress: Equatable, Sendable {
        let done: Int
        let total: Int
    }

    struct Prepared: Equatable, Sendable {
        /// In the order picked.
        var copies: [Copy] = []
        /// The places in the picked list of those that could not be loaded or
        /// read, so the page can say which are missing.
        var failed: [Int] = []

        /// What the copies really take, not an estimate.
        var byteCount: Int { copies.reduce(0) { $0 + $1.jpeg.count } }

        /// ``byteCount`` in MB as Apple counts them (1,000,000 bytes), rounded
        /// up to a tenth so a page never promises less than it takes.
        var megabytes: Double { (Double(byteCount) / 100_000).rounded(.up) / 10 }
    }

    /// Makes the copies one after the other. A photo that fails is listed and
    /// the others go on; cancelling throws and hands back nothing.
    static func prepare<Pick: Sendable>(
        _ picks: [Pick],
        progress: @Sendable (Progress) -> Void = { _ in },
        load: @Sendable (Pick) async throws -> Loaded
    ) async throws -> Prepared {
        var prepared = Prepared()
        for (index, pick) in picks.enumerated() {
            try Task.checkCancellation()
            progress(Progress(done: index, total: picks.count))
            var made: Copy?
            do {
                let loaded: Loaded = try await load(pick)
                made = copy(of: loaded)
            } catch {
                // Cancelled below; anything else is this one photo's failure.
            }
            try Task.checkCancellation()
            if let made { prepared.copies.append(made) } else { prepared.failed.append(index) }
        }
        progress(Progress(done: picks.count, total: picks.count))
        return prepared
    }

    static func copy(of loaded: Loaded, temporaryFolder: URL = FileManager.default.temporaryDirectory) -> Copy? {
        switch loaded.content {
        case .data(let data):
            return copy(of: data, takenAt: loaded.takenAt)
        case .temporaryFile(let url):
            defer { remove(url, onlyIn: temporaryFolder) }
            guard let data = try? Data(contentsOf: url) else { return nil }
            return copy(of: data, takenAt: loaded.takenAt)
        }
    }

    private static func copy(of data: Data, takenAt: ChapterPictureTime?) -> Copy? {
        autoreleasepool {
            guard let rendered = SharedPreview.render(imageData: data) else { return nil }
            return Copy(
                jpeg: rendered.data,
                pixelWidth: rendered.asset.pixelWidth,
                pixelHeight: rendered.asset.pixelHeight,
                takenAt: takenAt ?? timeInFile(data)
            )
        }
    }

    /// Only what the camera wrote counts, never the date of the file.
    private static func timeInFile(_ data: Data) -> ChapterPictureTime? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), // design-allow: image-decode 只读文件头里的拍摄时间，不解码画面
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let parsed = MediaMetadataReader.captureDate(from: exif) else { return nil }
        return ChapterPictureTime(
            date: parsed.date,
            offsetMinutes: parsed.offsetMinutes,
            isClockOnly: parsed.wallClockDate != nil
        )
    }

    /// Never removes a file outside the temporary folder, whoever hands it over.
    private static func remove(_ url: URL, onlyIn folder: URL) {
        let inside = folder.resolvingSymlinksInPath().path
        let file = url.resolvingSymlinksInPath().path
        guard file.hasPrefix(inside.hasSuffix("/") ? inside : inside + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
