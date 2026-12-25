"""Who may ask for the pictures that one more person's zone brought.

Such a picture is only for the screen of the device it came to. Whatever sends,
saves or exports a picture, or gives it to an AI, must not find it, so a new
caller fails here until somebody has checked that it only draws."""

import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parent.parent / "macos" / "Sources"
IPHONE = "MomentsPhone/"
SELF = "Moments/Sharing/ZonePictures.swift"

# Finds the file, or a thumbnail source made from it.
ASKS = re.compile(r"forScreensOnly|urlForScreensOnly")
ASKERS = {
    "Moments/Library/PhotoViewer.swift",
    "Moments/Library/ThumbnailCache.swift",
    "Moments/Library/ViewerFilmstripBar.swift",
    "Moments/Postcards/PostcardSheet.swift",  # asks so as to leave it out
    "Moments/Timeline/ChapterFlight.swift",
}

# Finds what a screen has already drawn, also from such a picture. On the Mac
# only: the iPhone's cache does not look for one.
DRAWN = re.compile(
    r"\b(?:ThumbnailCache\.shared|cache)\.(?:cachedImage|bestCachedImage|prewarm)\("
    r"|\bPhotoViewerImageCache\.shared\.(?:load|image)\("
)
DRAWERS = {
    "Moments/Film/FilmSheets.swift",  # only whether there is one, for its own list
    "Moments/Library/LibraryPinch.swift",
    "Moments/Library/LibraryPinchCanvas.swift",
    "Moments/Library/PhotoViewer.swift",
    "Moments/Library/ThumbnailCache.swift",
    "Moments/Library/ViewerFilmstripBar.swift",
    "Moments/Library/ViewerFlight.swift",
    "Moments/Postcards/PostcardSheet.swift",
    "Moments/Timeline/ChapterFlight.swift",
    "Moments/Timeline/MacChapterSlideshowView.swift",
}

# The folder itself, by any name.
FOLDER = re.compile(r"\bzonesFolder\b|\bZonePictures\(")
KEEPERS = {
    "Moments/Sharing/CloudSyncEngine+GuestZones.swift",
    "Moments/Sharing/SharedPreview.swift",
}

# The pictures that are sent to one more person: written in one place.
MADE = re.compile(r"\bmadeFolder\b|\bMadePictures\(|\bmade\.write\(")
MAKERS = {
    "Moments/Sharing/CloudSyncEngine+GuestPictures.swift",
    "Moments/Sharing/CloudSyncEngine+GuestZones.swift",
    "Moments/Sharing/MadePictures.swift",
    "Moments/Sharing/SharedPreview.swift",
}


def users(pattern):
    found = set()
    for path in SOURCES.rglob("*.swift"):
        name = path.relative_to(SOURCES).as_posix()
        if name != SELF and pattern.search(path.read_text(encoding="utf-8")):
            found.add(name)
    return found


class ZonePictureCallersTests(unittest.TestCase):
    def test_only_screens_ask(self):
        self.assertEqual(users(ASKS), ASKERS)

    def test_only_screens_look_at_what_is_drawn(self):
        mac = {name for name in users(DRAWN) if not name.startswith(IPHONE)}
        self.assertEqual(mac, DRAWERS)

    def test_only_the_engine_knows_the_folder(self):
        self.assertEqual(users(FOLDER), KEEPERS)

    def test_one_place_writes_what_a_guest_gets(self):
        self.assertEqual(users(MADE), MAKERS)
        writers = {name for name in users(re.compile(r"\bmade\??\.write\("))}
        self.assertEqual(writers, {"Moments/Sharing/CloudSyncEngine+GuestPictures.swift"})


if __name__ == "__main__":
    unittest.main()
