import Foundation
import MomentsCore

/// The changes made by hand to memory books, kept on this device.
enum AnnualAlbumChoices {
    static func read(year: Int, store: LibraryDecisions = .shared) -> AnnualAlbumEdits { read("annualAlbum.\(year)", store: store) }

    static func save(_ edits: AnnualAlbumEdits, year: Int, store: LibraryDecisions = .shared) { save(edits, "annualAlbum.\(year)", store: store) }

    /// The page changes of a chapter's book.
    static func read(chapter: String, store: LibraryDecisions = .shared) -> AnnualAlbumEdits { read("chapterAlbum.\(chapter)", store: store) }

    static func save(_ edits: AnnualAlbumEdits, chapter: String, store: LibraryDecisions = .shared) { save(edits, "chapterAlbum.\(chapter)", store: store) }

    private static func read(_ key: String, store: LibraryDecisions) -> AnnualAlbumEdits {
        guard let data = store.data(forKey: key),
              let edits = try? JSONDecoder().decode(AnnualAlbumEdits.self, from: data) else { return .init() }
        return edits
    }

    private static func save(_ edits: AnnualAlbumEdits, _ key: String, store: LibraryDecisions) {
        if edits == AnnualAlbumEdits() { store.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(edits) { store.set(data, forKey: key) }
    }
}
