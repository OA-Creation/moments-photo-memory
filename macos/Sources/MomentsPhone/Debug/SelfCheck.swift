#if DEBUG
import Foundation

/// The test app's self-check (iPhone plan, D1): does this phone find the
/// same photo the Mac finds for an iCloud Photos identifier, does the Mac
/// find this phone's newest photos, and how long does a new photo take to
/// get an identifier.
///
/// The Mac puts its sample into the app's `Documents/SelfCheck` folder and
/// later takes the phone's report from there (`scripts/iphone_selfcheck.sh`,
/// through `devicectl`). Identifiers and dates never leave the owner's two
/// devices. Only in the test app (Debug builds).
enum SelfCheck {
    static let folderName = "SelfCheck"
    /// What the Mac sends: some of its photos, spread over the library.
    static let sampleFile = "mac-sample.json"
    /// The sample once the check has run, so the app opens normally again.
    static let usedSampleFile = "mac-sample.used.json"
    /// What the phone writes back.
    static let reportFile = "phone-report.json"
    static let sampleKind = "moments-selfcheck-sample-1"
    static let reportKind = "moments-selfcheck-report-1"
    /// How many of its newest photos the phone hands the Mac.
    static let latestCount = 20
    /// Stored dates may differ by rounding; another photo differs by far more.
    static let dateTolerance: TimeInterval = 2

    /// One photo as either device sees it.
    struct PhotoFacts: Codable, Equatable, Sendable {
        var cloudIdentifier: String
        var creationDate: Date?
        var pixelWidth: Int
        var pixelHeight: Int
    }

    struct Sample: Codable, Equatable, Sendable {
        var kind: String
        var photos: [PhotoFacts]
    }

    enum Outcome: String, Codable, Equatable, Sendable {
        /// Found, same time and size.
        case matched
        /// Found, but taken at another time: another photo.
        case differentDate
        /// Found at the same time, but another size (an edit not synced yet).
        case differentSize
        /// No photo here has that identifier.
        case notFound
    }

    struct Comparison: Codable, Equatable, Sendable {
        var cloudIdentifier: String
        var outcome: Outcome
    }

    struct Tally: Codable, Equatable, Sendable {
        var total = 0
        var matched = 0
        var differentDate = 0
        var differentSize = 0
        var notFound = 0

        init(_ outcomes: [Outcome]) {
            total = outcomes.count
            for outcome in outcomes {
                switch outcome {
                case .matched: matched += 1
                case .differentDate: differentDate += 1
                case .differentSize: differentSize += 1
                case .notFound: notFound += 1
                }
            }
        }

        /// The plan's pass mark: every photo found, the same photo.
        var passed: Bool { total > 0 && matched == total }
    }

    /// A photo taken during the check, and when it got its identifier.
    struct NewPhoto: Codable, Equatable, Sendable {
        var creationDate: Date
        var cloudIdentifier: String?
        /// From taking the photo to the first look-up that gave an
        /// identifier. An upper bound: the app looks every few seconds, and
        /// not at all while it is in the background.
        var secondsToCloudIdentifier: Double?
        /// Set when the app stopped waiting without an identifier.
        var gaveUpAfterSeconds: Double?
    }

    struct Report: Codable, Equatable, Sendable {
        var kind = SelfCheck.reportKind
        var written: Date
        /// "full", "limited" or "denied": limited access hides most photos.
        var access: String
        var macSample: Tally?
        var macSampleDetails: [Comparison] = []
        /// This phone's newest photos, for the Mac to look up.
        var latest: [PhotoFacts] = []
        /// Newest photos the phone could not get an identifier for.
        var latestWithoutIdentifier = 0
        var newPhoto: NewPhoto?
        var finished = false
    }

    static func compare(expected: PhotoFacts, found: PhotoFacts?) -> Outcome {
        guard let found else { return .notFound }
        if let wanted = expected.creationDate, let actual = found.creationDate,
           abs(wanted.timeIntervalSince(actual)) > dateTolerance {
            return .differentDate
        }
        if expected.pixelWidth != found.pixelWidth || expected.pixelHeight != found.pixelHeight {
            return .differentSize
        }
        return .matched
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// Reads the Mac's sample; nil for anything that is not one.
    static func parseSample(_ data: Data) -> Sample? {
        guard let sample = try? decoder().decode(Sample.self, from: data),
              sample.kind == sampleKind, !sample.photos.isEmpty
        else { return nil }
        return sample
    }

    static var folder: URL {
        URL.documentsDirectory.appending(path: folderName, directoryHint: .isDirectory)
    }

    /// Whether the Mac has put a sample in: then the app opens on the check.
    static var isRequested: Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: sampleFile).path(percentEncoded: false))
    }

    /// Makes the folder, so the Mac can copy its sample into it.
    static func prepareFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
}
#endif
