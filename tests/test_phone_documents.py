"""The iPhone app's Documents folder shows in the Files app
(UIFileSharingEnabled), so whatever is written there is in plain sight."""
import re
import unittest
from pathlib import Path

MACOS = Path(__file__).resolve().parent.parent / 'macos'
NAMES_DOCUMENTS = re.compile(r'\bdocument(?:s)?Directory\b|\bNSDocumentDirectory\b|["/]Documents\b')
# What may lie there: the words kept when a share ends, and the synthetic
# photo check of debug builds.
ALLOWED = {
    'Sources/Moments/Sharing/WordsKeptOnLeaving.swift',
    'Sources/MomentsPhone/Debug/SelfCheck.swift',
}


class PhoneDocumentsTests(unittest.TestCase):
    def test_only_named_files_reach_the_documents_folder(self):
        found = set()
        for folder in (MACOS / 'Sources', MACOS / 'MomentsCore' / 'Sources'):
            for path in folder.rglob('*.swift'):
                code = '\n'.join(line for line in path.read_text().splitlines() if not line.lstrip().startswith('//'))
                if NAMES_DOCUMENTS.search(code):
                    found.add(str(path.relative_to(MACOS)))
        self.assertEqual(found, ALLOWED)

    def test_the_check_of_photos_is_in_debug_builds_only(self):
        code = (MACOS / 'Sources/MomentsPhone/Debug/SelfCheck.swift').read_text()
        self.assertTrue(code.rstrip().endswith('#endif'))
        self.assertEqual(code.lstrip().splitlines()[0], '#if DEBUG')


if __name__ == '__main__':
    unittest.main()
