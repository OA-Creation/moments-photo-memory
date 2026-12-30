// high-risk: sharing: what the iPhone may send to and delete from a chapter shared with friends
import Foundation

/// What the iPhone app may send to a chapter shared with friends. The rest of
/// the phone's sync follows `PhoneWriteRule`; these chapters don't pass there.
///
/// It may ask and go in, let people in or put them out, add photos and words,
/// change its person's words, take out what was chosen, leave, and finish
/// what one of these left behind. It never sets up a chapter, stops one or
/// changes its heading: that is the Mac's, and the code for it isn't in the
/// iPhone app.
///
/// `FriendChapterCloudSink` asks this for every record it makes on the phone,
/// so something new is refused until it is named here.
public enum FriendPhoneRule {
    /// - Parameter isStarter: whether `account` started the chapter.
    public static func maySave(_ save: FriendSave, account: String, zoneName: String, isStarter: Bool) -> Bool {
        if save.type == "Trip", save.name == FriendRecordName.writer(account: account, zoneName: zoneName)
            || isStarter && FriendRecordName.split(save.name, kind: "writer")?.version == 1 {
            guard Set(save.fields.keys) == ["name"], let text = save.fields["name"]?.stringValue,
                  case .known = FriendWriting.read(text) else { return false }
            return true
        }
        // A photo is added once and never changed.
        if save.type == "PreviewAsset" { return FriendPhotoID(name: save.name) != nil && save.systemFields == nil }
        return save.type == "Memory" && FriendRecordName.split(save.name, kind: "entry")?.version == 1
    }

    /// Deleting the share is a guest's way out, in a request of its own. From
    /// the starter it would end the chapter for everybody.
    public static func mayDelete(_ names: [String], isStarter: Bool) -> Bool {
        if names == [FriendRecordName.share] { return !isStarter }
        return names.allSatisfy { FriendRecordName.split($0, kind: "photo") != nil || FriendRecordName.split($0, kind: "entry") != nil }
    }
}
