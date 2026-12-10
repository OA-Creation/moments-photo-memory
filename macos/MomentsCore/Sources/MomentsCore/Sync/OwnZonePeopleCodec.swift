// high-risk: the own zone: encodes and decodes private people, group and known-place sync fields
import Foundation

/// Pure-Swift helpers for the own-zone private people, people-group and
/// known-place sync records. Shared by the Mac and iPhone apps and tested on
/// Linux.
public enum OwnZonePeopleCodec {
    /// Fixed record ID for the single `OwnKnownPlaceBook` record per account.
    public static let knownPlaceBookRecordID = "known-place-book"

    /// Encodes a set of opaque person IDs deterministically as sorted,
    /// trimmed, non-empty comma-separated IDs.
    public static func encodeMemberIDs(_ ids: Set<String>) -> String {
        let cleaned: [String] = ids
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(Set(cleaned)).sorted().joined(separator: ",")
    }

    /// Decodes comma-separated opaque person IDs into a set, ignoring empty
    /// or whitespace-only entries.
    public static func decodeMemberIDs(_ raw: String?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return [] }
        return Set(
            raw.split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    /// Deterministic opaque filename stem for a person's avatar JPEG on disk
    /// (never embeds the raw person ID).
    public static func avatarRecordAssetHint(personID: String) -> String {
        "avatar-" + SyncDigest.hex(personID) + "-" + SyncDigest.hex(String(personID.reversed()))
    }

    /// Encodes a ``KnownPlaceBook`` into canonical UTF-8 JSON bytes for
    /// `OwnKnownPlaceBook.payloadData`.
    public static func encodeKnownPlaceBook(_ book: KnownPlaceBook) -> Data {
        Data(book.encoded().utf8)
    }

    /// Decodes a ``KnownPlaceBook`` from `OwnKnownPlaceBook.payloadData`.
    public static func decodeKnownPlaceBook(_ data: Data?) -> KnownPlaceBook {
        guard let data, let text = String(data: data, encoding: .utf8) else { return KnownPlaceBook() }
        return KnownPlaceBook.decode(text)
    }
}
