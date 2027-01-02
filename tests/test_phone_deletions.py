"""What the person deletes by hand on the iPhone goes through `deleteByHand`.

The iPhone never works a deletion out, so the save that deletes must also note
it (`macos/Sources/Moments/Sharing/PhoneDeletions.swift`). A plain
`context.delete` is allowed only where this file says why it is not by hand.
"""
import re
import sys
import unittest
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_sync_engine_calls import _code_only  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
MACOS = ROOT / "macos"
DELETE = re.compile(r"\b(?:\w*[cC]ontext|ctx)\??\s*\.delete\b(?!ByHand)")

MAC_ONLY = "nothing the person does on the iPhone reaches it"
SYNC = "applies what a zone says, or clears up after a share or group"
JOIN = "a tag link: " + MAC_ONLY

# Plain deletes per file the iPhone builds, and why none of them is the
# person deleting something on the iPhone. A new one: use `deleteByHand`, or
# raise the number and give the reason here.
PLAIN = {
    "MomentsPhone/App/PhoneSession.swift": (1, "fills the synthetic library"),
    "MomentsPhone/App/PhoneActions.swift": (2, "a comment that could not be saved; a draft whose words moved into the photo's"),
    "Moments/Models.swift": (5, JOIN),
    "Moments/SchemaV10Frozen.swift": (1, JOIN),
    "Moments/SchemaV7Frozen.swift": (1, JOIN),
    "Moments/Corrections/FaceCorrections.swift": (1, MAC_ONLY),
    "Moments/Corrections/PlaceCorrections.swift": (1, MAC_ONLY),
    "Moments/Decisions/LibraryDecisions.swift": (1, "a choice set back; drafts and person links have their own calls"),
    "Moments/Import/ImportSources.swift": (1, MAC_ONLY),
    "Moments/Import/SameTripImport.swift": (1, MAC_ONLY),
    "Moments/Import/TripRegrouping.swift": (3, MAC_ONLY),
    "Moments/Library/PhotoInfoEditing.swift": (1, MAC_ONLY),
    "Moments/Library/RecentlyDeleted.swift": (10, MAC_ONLY),
    "Moments/Memories/TimeCapsuleStore.swift": (1, "the old form of the letters, once they are rows of their own"),
    "Moments/Notes/PhotoNoteService.swift": (2, "a note that could not be saved, or that no model needs any more"),
    "Moments/People/PeopleStoreActions.swift": (2, MAC_ONLY),
    "Moments/People/PersonBindingStore.swift": (2, "a share or group ended; doubles of one row"),
    "Moments/Places/ManualLocationEditing.swift": (4, MAC_ONLY),
    "Moments/Stacks/PhotoStackModel.swift": (1, MAC_ONLY),
    "Moments/Timeline/TripEdits.swift": (9, MAC_ONLY),
    "Moments/Sharing/CircleSharingManager.swift": (4, SYNC),
    "Moments/Sharing/DailyOfAnEndedShare.swift": (3, SYNC),
    "Moments/Sharing/DailySendQueue.swift": (1, "a post that was never sent"),
    "Moments/Sharing/PartnerPhotosAutoSaver.swift": (1, "its own bookkeeping"),
    "Moments/Sharing/PhoneDeletions.swift": (1, "takes out the notes themselves"),
    "Moments/Sharing/SharingController.swift": (None, SYNC),
    "Moments/Sharing/SyncModelApplying.swift": (None, SYNC),
    "Moments/Sharing/SyncModelCoding.swift": (8, SYNC + "; drafts through a store that only the Mac calls"),
}
# Every place the person deletes from. Fewer calls: one was lost.
BY_HAND = {
    "MomentsPhone/App/PhoneActions.swift": 10,
    "Moments/Memories/TimeCapsuleStore.swift": 1,
    "Moments/Notes/NoteApplier.swift": 4,
    "Moments/Notes/PhotoNoteService.swift": 1,
    "Moments/People/PersonBindingStore.swift": 1,
    "Moments/Timeline/ChapterShelf.swift": 1,
}


def plain_deletes(text: str) -> int:
    return len(DELETE.findall(_code_only(text)))


def iphone_sources() -> dict[str, Path]:
    """The Swift files of the iPhone app, by their path in macos/Sources."""
    sources = MACOS / "Sources"
    files = sorted((sources / "MomentsPhone").rglob("*.swift"))
    for line in (MACOS / "ios-shared-sources.txt").read_text(encoding="utf-8").splitlines():
        name = line.split("#", 1)[0].strip()
        if name:
            files.append(sources / "Moments" / name)
    return {str(path.relative_to(sources)): path for path in files}


class PhoneDeletionTests(unittest.TestCase):
    def test_a_delete_by_hand_is_noted(self):
        texts = {name: path.read_text(encoding="utf-8") for name, path in iphone_sources().items()}
        found = Counter({name: plain_deletes(text) for name, text in texts.items()})
        wrong = {
            name: count for name, count in found.items()
            if count != PLAIN.get(name, (0, ""))[0] and not (name in PLAIN and PLAIN[name][0] is None)
        }
        self.assertEqual(wrong, {}, "use context.deleteByHand for what the person deletes, or say above why it is not by hand")
        self.assertEqual(sorted(set(PLAIN) - set(texts)), [], "the iPhone no longer builds these")
        calls = {name: _code_only(texts[name]).count(".deleteByHand(") for name in BY_HAND}
        self.assertEqual(calls, BY_HAND)

    def test_it_sees_a_plain_delete(self):
        self.assertEqual(plain_deletes("context.delete(comment)\n"), 1)
        self.assertEqual(plain_deletes("session.context.delete(row); ctx.delete(row)\n"), 2)
        self.assertEqual(plain_deletes("try? writeContext.delete(model: Memory.self)\n"), 1)
        self.assertEqual(plain_deletes("context\n    .delete(row)\n"), 1)
        self.assertEqual(plain_deletes("rows.forEach(context.delete)\n"), 1)

    def test_it_leaves_the_rest_alone(self):
        self.assertEqual(plain_deletes("context.deleteByHand(comment)\n// context.delete(comment)\nkeys.delete(a)\n"), 0)


if __name__ == "__main__":
    unittest.main()
