import Foundation

/// The ID of a photo imported from a folder.
///
/// Two people can import the same file, so the file's checksum alone names no
/// one's photo: both would hold one record, and what one wrote on theirs would
/// belong to the other's too. The ID is made from the checksum and the person,
/// so each person has a photo of their own, and one person's Macs that import
/// the same file agree on it. Photos imported before this keep their IDs: the
/// checksum, saved on the photo, finds them again.
public enum FolderPhotoID {
    /// `person`: ``OwnLibrary/person(root:)``. Without one the ID is random.
    /// Never change how it is made: another Mac of the same person that still
    /// has to import the file would hold the photo twice.
    public static func make(checksum: String, person: String?) -> String {
        guard let person, !person.isEmpty else { return UUID().uuidString.lowercased() }
        return FilmHash.sha256Hex(Data("moments-folder-photo\n\(person)\n\(checksum)".utf8))
    }
}
