import XCTest
@testable import MomentsCore

/// Everything that may stand in a request to a chapter with friends. The test
/// iCloud checks every request of every friend test with it, and one of the
/// app's tests does, so a new record, field or kind of name is noticed wherever
/// it comes from. Before one is added here: what does it tell the friends, and
/// did the person say yes?
enum FriendRequestCheck {
    /// The whole form of each name: nothing of the library fits in.
    private static let names: [(type: String, name: String, fields: Set<String>)] = [
        ("Trip", "chapter1", ["name"]),
        ("Trip", "writer1_[0-9a-f]{64}", ["name"]),
        ("Memory", "entry1_[0-9a-f]{32}", ["text", "mediaID"]),
        ("PreviewAsset", photo, ["preview"]),
    ]
    /// The clock time at the place, or when an undated one was added.
    private static let photo = "photo1_[0-9a-f]{32}_[0-9a-f]{32}_[0-9]+_([0-9]{8}T[0-9]{6}|none(-[0-9]{8}T[0-9]{6}Z)?)"

    static func trouble(_ save: FriendSave) -> String? {
        switch save.type {
        case "deleted": return save.fields.isEmpty ? nil : "a deletion with fields"
        // The test server's own share. iCloud's: `FriendDoorCloudKit`, `FriendChapterCloudHost`.
        case "cloudkit.share": return Set(save.fields.keys).isSubset(of: ["members", "askers", "takesRequests"]) ? nil : "\(save.fields.keys)"
        default: break
        }
        guard let known = names.first(where: { $0.type == save.type && fits(save.name, $0.name) }) else { return "\(save.type) \(save.name)" }
        let more = Set(save.fields.keys).subtracting(known.fields)
        guard more.isEmpty else { return "\(save.type) with \(more.sorted())" }
        if let place = save.fields["mediaID"], !fits(place.stringValue ?? "", photo) { return "words under \(place)" }
        // How somebody writes here: no words, and nobody's name.
        if save.name.hasPrefix("writer"), FriendWriting.read(save.fields["name"]?.stringValue ?? "") == .damaged { return "a writer \(save.fields)" }
        return nil
    }

    static func check(_ saves: [FriendSave], file: StaticString = #filePath, line: UInt = #line) {
        for save in saves {
            if let trouble = trouble(save) { XCTFail("A request to friends holds something new: \(trouble)", file: file, line: line) }
        }
    }

    private static func fits(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "^(\(pattern))$", options: .regularExpression) != nil
    }
}
