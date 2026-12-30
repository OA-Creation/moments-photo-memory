// high-risk: privacy: keeps a friend's picture, saved to Apple Photos, out of the person's own library
import Foundation

/// Whether a picture in Apple Photos (or a file from there) is one the person
/// saved from a chapter shared with friends. Such a picture never becomes a
/// photo of their own library.
///
/// The rule reads nothing itself: whoever has a picture passes in what it
/// knows. While something that could still tell is not known, the answer is
/// ``Answer/notKnownYet``: make no library item, and ask again once it is.
///
/// What no mark can tell: a copy the person changed or exported so that name
/// and cloud ID are both gone looks like any picture.
public enum FriendSavedPicture {
    public enum Answer: Equatable, Sendable {
        case yes
        case no
        case notKnownYet
    }

    /// What Apple Photos said about one thing. "It has none" is an answer: a
    /// picture without a file name or cloud ID is not held back for ever.
    public enum Known<Value: Equatable & Sendable>: Equatable, Sendable {
        case notAskedYet
        case hasNone
        case known(Value)
    }

    /// - Parameters:
    ///   - savedOnThisDevice: this device wrote the picture into Apple Photos.
    ///   - fileNames: the names of all its resources, not only the preferred one.
    ///   - cloudIdentifier: its synced ID in Apple Photos.
    ///   - markedCloudIdentifiers: the person's list of saved pictures; nil
    ///     when it could not be read.
    public static func answer(
        savedOnThisDevice: Bool,
        fileNames: Known<[String]>,
        cloudIdentifier: Known<String>,
        markedCloudIdentifiers: Set<String>?
    ) -> Answer {
        if savedOnThisDevice { return .yes }
        if case .known(let names) = fileNames, names.contains(where: isMarked(fileName:)) { return .yes }
        if case .known(let cloudID) = cloudIdentifier,
           markedCloudIdentifiers?.contains(trimmed(cloudID)) == true { return .yes }

        if fileNames == .notAskedYet { return .notKnownYet }
        switch cloudIdentifier {
        case .notAskedYet: return .notKnownYet
        case .hasNone: return .no
        case .known: return markedCloudIdentifiers == nil ? .notKnownYet : .no
        }
    }

    // MARK: The mark in the file name

    /// The name a saved picture gets in Apple Photos: a fixed beginning with a
    /// version and a random part, nothing about person or chapter.
    public static func newFileName() -> String {
        let random = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "MomentsSaved1-\(random).jpg"
    }

    /// Whether the whole name is one of ours, also with what Finder, Files and
    /// browsers add to a copy ("… 2.jpg", "… (1).jpg", "… copy.jpg"), with
    /// another picture extension, or from a later version of the mark.
    public static func isMarked(fileName: String) -> Bool {
        trimmed(fileName).range(of: namePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let namePattern: String = {
        let ours = "MomentsSaved[0-9]{1,3}-[0-9a-f]{32}"
        let copyWord = "(?:copy|kopie|的?副本|的?拷贝|的?拷貝)"
        let copy = "(?:[ _-]?\(copyWord)|[ _-][0-9]{1,3}|[ _-]?\\([0-9]{1,3}\\))"
        return "\\A\(ours)\(copy)*(?:\\.[0-9a-z]{2,5})?\\z"
    }()

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
