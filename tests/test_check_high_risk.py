from __future__ import annotations

import importlib.util
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location('check_high_risk', ROOT / 'scripts' / 'check_high_risk.py')
risk = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(risk)

# The list ui-tests.yml kept by hand until the marks replaced it (12-06), as a
# floor: every file it covers stays high-risk, new files in its folders
# included, so a mark dropped by accident (even in a comment-only push to
# main) fails here. Not the list itself: the marks are.
OLD_LIST = re.compile(
    r'^(macos/Sources/Moments/(Models\.swift|Schema[^/]*\.swift|AppIdentityMigration\.swift|Sharing/|Backup/'
    r'|Places/KnownPlaceStore\.swift|Import/ImportResumeStore\.swift|Import/ScreenImageRecordStore\.swift)'
    r'|macos/MomentsCore/Sources/MomentsCore/(Sync|Backup)/'
    r'|macos/Config/(CloudKitSchema\.ckdb|Signing\.xcconfig|Moments-Info\.plist|[^/]*\.entitlements)$'
    r'|scripts/release_mac\.sh$)')
# The three the 12-05 review found missing from it, and the screen-image
# checks file, whose list of hidden photos is the only record of them in
# an older library.
ADDED_SINCE = [
    'macos/Sources/Moments/Decisions/LibraryDecisions.swift',
    'macos/Sources/Moments/Library/ReplicaSnapshotFile.swift',
    'macos/Sources/Moments/Timeline/TripCorrectionLog.swift',
    'macos/Sources/Moments/Import/ScreenImageSweep.swift',
]
UI_PATHS = '.github/ci-paths/ui-tests.txt'
UI = "# Files ui-tests.yml uses\nmacos/Sources/**\nmacos/Config/**\nscripts/release_mac.sh\n"
SCHEMA = 'macos/Config/CloudKitSchema.ckdb'
BINARY = bytes(range(256))
MARK = '// high' + '-risk: '   # split, so this file is not marked itself
NOT_MARK = '// not-high' + '-risk: '


class Repo:
    """A throwaway repository: `commit` writes files (None deletes) and
    returns the new commit."""

    def __init__(self, tmp: str):
        self.root = Path(tmp)
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.email', 't@example.invalid')
        self.git('config', 'user.name', 't')

    def git(self, *args: str) -> str:
        return subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, files: dict) -> str:
        for path, body in files.items():
            p = self.root / path
            if body is None:
                p.unlink()
            else:
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(body) if isinstance(body, bytes) else p.write_text(body)
        self.git('add', '-A')
        self.git('commit', '-qm', 'change', '--allow-empty')
        return self.git('rev-parse', 'HEAD')


class Marks(unittest.TestCase):
    def test_a_comment_line_of_its_own_marks_a_file_in_each_kind_of_file(self):
        for text in [MARK + 'the store\nimport Foundation\n',
                     '#!/bin/sh\n# high' + '-risk: the store\n',
                     '<dict>\n\t<!-- high' + '-risk: the store -->\n</dict>\n']:
            with self.subTest(text=text):
                self.assertEqual(risk.high_risk_reason(text), 'the store')

    def test_what_is_not_a_mark(self):
        for text in [NOT_MARK + 'a cache\n',
                     'let a = 1 ' + MARK + 'after code\n',
                     MARK + '<what it keeps>\n',
                     '/// high' + '-risk: a doc comment is not a line comment\n',
                     'import Foundation\n']:
            with self.subTest(text=text):
                self.assertIsNone(risk.high_risk_reason(text))

    def test_only_the_examples_placeholders_are_skipped(self):
        self.assertEqual(risk.high_risk_reason(MARK + '<the store>\n'), '<the store>')
        self.assertIsNone(risk.high_risk_reason(NOT_MARK + '<why>\n' + MARK + '<存的是什么>\n'))

    def test_marks_give_their_kind_reason_and_line(self):
        text = 'import Foundation\n' + NOT_MARK + 'a cache\n' + MARK + '\n'
        self.assertEqual(risk.marks(text), [(False, 'a cache', 2), (True, '', 3)])


class Changes(unittest.TestCase):
    """What ui-tests.yml asks: why a pull request is high-risk, or ''."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Repo(self.tmp.name)
        self.base = self.repo.commit({
            'macos/Sources/Moments/Store.swift': MARK + 'the store\nlet a = 1\n',
            'macos/Sources/Moments/View.swift': 'let b = 1\n',
            'macos/Sources/Moments/日记.swift': MARK + 'a diary\n',
            'macos/Sources/Moments/Resources/Outline.bin': BINARY,
            'macos/project.yml': '        # Bump MARKETING_VERSION by hand\n        MARKETING_VERSION: "0.10.0"\n',
            SCHEMA: 'DEFINE SCHEMA\n',
            'docs/notes.md': 'notes\n',
        })

    def changes(self, files: dict) -> str:
        self.repo.git('checkout', '-q', '-B', 'pr', self.base)
        head = self.repo.commit(files)
        return risk.changes(self.base, head, root=self.repo.root)

    def test_a_change_to_a_marked_file_is_high_risk(self):
        reason = self.changes({'macos/Sources/Moments/Store.swift': MARK + 'the store\nlet a = 2\n'})
        self.assertEqual(reason, 'pull request changes macos/Sources/Moments/Store.swift (high-risk: the store)')

    def test_a_file_that_loses_its_mark_or_is_deleted_or_moved_still_counts(self):
        self.assertIn('Store.swift', self.changes({'macos/Sources/Moments/Store.swift': 'let a = 1\n'}))
        self.assertIn('Store.swift', self.changes({'macos/Sources/Moments/Store.swift': None}))
        self.repo.git('checkout', '-q', '-B', 'pr', self.base)
        self.repo.git('mv', 'macos/Sources/Moments/Store.swift', 'macos/Sources/Moments/Kept.swift')
        (self.repo.root / 'macos/Sources/Moments/Kept.swift').write_text('let a = 1\n')
        head = self.repo.commit({})
        self.assertIn('Store.swift', risk.changes(self.base, head, root=self.repo.root))

    def test_stored_data_and_the_version_count_without_a_mark(self):
        model = self.changes({'macos/Sources/Moments/View.swift': 'import SwiftData\n\n@Model\nfinal class A {}\n'})
        self.assertEqual(model, 'pull request changes macos/Sources/Moments/View.swift, which declares stored data (@Model)')
        bump = self.changes({'macos/project.yml': '        # Bump MARKETING_VERSION by hand\n        MARKETING_VERSION: "0.11.0"\n'})
        self.assertEqual(bump, 'pull request changes the app version')
        comment = self.changes({'macos/project.yml': '        # Bump MARKETING_VERSION per release\n        MARKETING_VERSION: "0.10.0"\n'})
        self.assertEqual(comment, '')

    def test_an_ordinary_change_is_not(self):
        self.assertEqual(self.changes({'macos/Sources/Moments/View.swift': 'let b = 2\n'}), '')

    def test_the_cloudkit_schema_counts_without_a_mark(self):
        reason = self.changes({SCHEMA: 'DEFINE SCHEMA\n\nRECORD TYPE Place (\n);\n'})
        self.assertEqual(reason, f'pull request changes {SCHEMA} (high-risk: {risk.UNMARKABLE[SCHEMA]})')

    def test_a_binary_file_is_read_without_stopping(self):
        self.assertEqual(self.changes({'macos/Sources/Moments/Resources/Outline.bin': BINARY[::-1],
                                       'macos/Sources/Moments/Resources/New.bin': b'\xff\xfe' + BINARY}), '')

    def test_a_file_with_a_name_beyond_ascii_counts(self):
        self.assertEqual(self.changes({'macos/Sources/Moments/日记.swift': MARK + 'a diary\nlet d = 1\n'}),
                         'pull request changes macos/Sources/Moments/日记.swift (high-risk: a diary)')

    def test_a_markdown_heading_is_not_a_mark(self):
        self.assertEqual(self.changes({'docs/notes.md': '# high' + '-risk: files\n'}), '')

    def test_only_the_pull_requests_own_changes_count(self):
        # main changed the marked file after the branch was made; the
        # pull request did not.
        self.repo.git('checkout', '-q', '-B', 'pr', self.base)
        head = self.repo.commit({'macos/Sources/Moments/View.swift': 'let b = 2\n'})
        self.repo.git('checkout', '-q', 'main')
        main = self.repo.commit({'macos/Sources/Moments/Store.swift': MARK + 'the store\nlet a = 3\n'})
        self.assertEqual(risk.changes(main, head, root=self.repo.root), '')


class Check(unittest.TestCase):
    """What guard.yml asks: does every file that should say so?"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Repo(self.tmp.name)
        self.base = self.repo.commit({
            UI_PATHS: UI,
            SCHEMA: 'DEFINE SCHEMA\n',
            'macos/Config/CloudKitSchema.deployed.ckdb': 'DEFINE SCHEMA\n',
            'macos/Sources/Moments/Sync/A.swift': MARK + 'sync\n',
            'macos/Sources/Moments/Sync/B.swift': MARK + 'sync\n',
            'macos/Sources/Moments/Library/Snapshot.swift': MARK + 'a snapshot\n',
            'macos/Sources/Moments/Library/View.swift': 'let b = 1\n',
        })

    def problems(self, files: dict, base: str | None = None) -> list[str]:
        self.repo.commit(files)
        return [f'{p.file}: {p.message}' for p in risk.check(base, root=self.repo.root)]

    def test_a_file_that_writes_encoded_data_says_which_it_is(self):
        writes = 'let data = try JSONEncoder().encode(x)\ntry data.write(to: url)\n'
        found = self.problems({'macos/Sources/Moments/Library/Cache.swift': writes})
        self.assertEqual(len(found), 1)
        self.assertIn('Library/Cache.swift', found[0])
        self.assertEqual(self.problems({'macos/Sources/Moments/Library/Cache.swift': NOT_MARK + 'a cache\n' + writes}), [])

    def test_a_file_that_opens_a_store_says_which_it_is(self):
        self.assertEqual(len(self.problems({'macos/Sources/Moments/Store.swift': 'let c = try ModelContainer(for: A.self)\n'})), 1)
        self.assertEqual(self.problems({'macos/Sources/Moments/Store.swift': MARK + 'the store\nlet c = try ModelContainer(for: A.self)\n'}), [])

    def test_what_does_not_ask(self):
        self.assertEqual(self.problems({
            'macos/Sources/Moments/Library/Encode.swift': 'let data = try JSONEncoder().encode(x)\n',
            'macos/Sources/Moments/Library/Thumbs.swift': 'try data.write(to: url)\n',
            'macos/Sources/Moments/Library/Said.swift': '// JSONEncoder().encode(x) then data.write(to: url)\n',
            'macos/Sources/Moments/Library/Model.swift': 'let m = try MLModel(contentsOf: url, configuration: MLModelConfiguration())\n',
        }), [])

    def test_a_mark_says_what_the_file_keeps(self):
        for text in [MARK + '\nlet b = 1\n', MARK + '<what it keeps>\nlet b = 1\n', '# high' + '-risk:\n']:
            with self.subTest(text=text):
                self.repo.git('reset', '-q', '--hard', self.base)
                path = 'scripts/release_mac.sh' if text.startswith('#') else 'macos/Sources/Moments/Library/View.swift'
                found = self.problems({path: text})
                self.assertEqual(len(found), 1)
                self.assertIn('没写原因', found[0])

    def test_a_placeholder_is_no_reason_anywhere(self):
        found = self.problems({'scripts/restore_library.sh': '#!/bin/sh\n# high' + '-risk: <what it keeps>\n'})
        self.assertEqual(len(found), 1)
        self.assertIn('没写原因', found[0])

    def test_an_example_in_backticks_is_not_a_mark(self):
        # How the script's own docstring shows a mark.
        files = {'scripts/explain.py': '"""\n`' + MARK + '<what it keeps>`\n"""\n'}
        self.assertEqual(self.problems(files), [])
        self.assertNotIn('scripts/explain.py', risk.high_risk_files(self.repo.root))

    def test_the_unmarkable_files_stay_and_start_the_ui_workflow(self):
        found = self.problems({SCHEMA: None})
        self.assertEqual(len(found), 1)
        self.assertIn('UNMARKABLE', found[0])
        self.repo.git('reset', '-q', '--hard', self.base)
        found = self.problems({UI_PATHS: UI.replace('macos/Config/**\n', '')})
        self.assertEqual(len(found), len(risk.UNMARKABLE))
        self.assertTrue(any(SCHEMA in problem for problem in found))

    def test_it_reads_the_ui_workflows_list_as_main_s_batch_does(self):
        # check() reads .github/ci-paths/ui-tests.txt itself; main's batch
        # reads it with main_batch_gate.ci_paths. Whatever the batch counts as
        # starting ui-tests.yml, check() counts too: comments and blank lines
        # are no patterns, and a line counts without the spaces around it.
        import main_batch_gate as gate   # beside check_high_risk.py, on its path
        found = self.problems({UI_PATHS: '# Only the configuration\n\n   macos/Config/**  \n\t# and nothing more\n'})
        with mock.patch.object(gate, 'ROOT', self.repo.root):
            kind, patterns = gate.ci_paths('ui-tests.yml')
        self.assertEqual(patterns, ['macos/Config/**'])
        missed = sorted(p for p in risk.high_risk_files(self.repo.root) if not gate.triggers([p], kind, patterns))
        self.assertEqual(missed, ['macos/Sources/Moments/Library/Snapshot.swift',
                                  'macos/Sources/Moments/Sync/A.swift', 'macos/Sources/Moments/Sync/B.swift'])
        self.assertEqual(sorted(problem.split(':')[0] for problem in found), missed)

    def test_a_marked_file_starts_the_ui_workflow(self):
        found = self.problems({'docs/notes.swift': MARK + 'nothing the app is built from\n'})
        self.assertEqual(len(found), 1)
        self.assertIn('docs/notes.swift', found[0])

    def test_a_new_file_in_a_folder_of_high_risk_files_says_which_it_is(self):
        found = self.problems({'macos/Sources/Moments/Sync/C.swift': 'let c = 1\n'}, base=self.base)
        self.assertEqual(len(found), 1)
        self.assertIn('Sync/', found[0])
        self.repo.git('reset', '-q', '--hard', self.base)
        self.assertEqual(self.problems({'macos/Sources/Moments/Sync/C.swift': NOT_MARK + 'a view\n'}, base=self.base), [])
        self.repo.git('reset', '-q', '--hard', self.base)
        self.assertEqual(self.problems({'macos/Sources/Moments/Library/New.swift': 'let c = 1\n',
                                        'macos/Sources/Moments/Fresh/New.swift': 'let c = 1\n'}, base=self.base), [])

    def test_a_new_folder_inside_a_folder_of_high_risk_files_counts_as_joining_it(self):
        found = self.problems({'macos/Sources/Moments/Sync/Parts/C.swift': 'let c = 1\n'}, base=self.base)
        self.assertEqual(len(found), 1)
        self.assertIn('`macos/Sources/Moments/Sync/`', found[0])


class TheRepository(unittest.TestCase):
    def test_every_file_that_should_say_does(self):
        problems = [p.show() for p in risk.check(root=ROOT)]
        self.assertEqual(problems, [])

    def test_what_the_old_list_covered_stays_high_risk(self):
        high = risk.high_risk_files(ROOT)
        covered = [path for path in risk.git('ls-files', root=ROOT).splitlines() if OLD_LIST.match(path)]
        self.assertGreater(len(covered), 40)
        for path in covered + ADDED_SINCE:
            with self.subTest(path=path):
                self.assertIn(path, high, (
                    f'{path} was high-risk under the old hand-written list in ui-tests.yml, so it needs '
                    'a `high-risk:` mark (`not-high-risk:` is not enough here). To take a file off, '
                    'change OLD_LIST or ADDED_SINCE in this test in the same PR and say why.'))

    def test_the_cloudkit_schema_is_high_risk_without_a_mark(self):
        # The CloudKit Console imports the needed schema as it is, and
        # cloudkit_schema.py writes both files whole.
        for path in ('macos/Config/CloudKitSchema.ckdb', 'macos/Config/CloudKitSchema.deployed.ckdb'):
            with self.subTest(path=path):
                self.assertIn(path, risk.UNMARKABLE)
                self.assertTrue((ROOT / path).exists())

if __name__ == '__main__':
    unittest.main()
