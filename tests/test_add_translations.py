"""Tests for scripts/add_translations.py, including --table for feature catalogs."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('add_translations', ROOT / 'scripts' / 'add_translations.py')
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

EMPTY_XCODE_CATALOG = (
    '{\n'
    '  "sourceLanguage" : "en",\n'
    '  "strings" : {\n'
    '\n'
    '  },\n'
    '  "version" : "1.0"\n'
    '}\n'
)

COMPACT_EMPTY_CATALOG = (
    '{\n'
    '  "sourceLanguage" : "en",\n'
    '  "strings" : {},\n'
    '  "version" : "1.0"\n'
    '}\n'
)


class AddTranslationsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.resources = self.root / 'Resources'
        self.resources.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
        return path

    def test_table_inserts_into_empty_feature_catalog_in_sorted_order(self):
        catalog = self.write('Resources/Translation.xcstrings', EMPTY_XCODE_CATALOG)
        tsv = self.write('new.tsv', '# comment\nZebra\t斑马\tZebra\nalpha\t阿尔法\tAlpha\nMiddle\t中间\tMitte\n')
        MODULE.main(['--table', 'Translation', str(tsv)], resources_dir=self.resources)
        data = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data['strings'].keys()), ['alpha', 'Middle', 'Zebra'])
        self.assertEqual(data['strings']['Middle']['localizations']['zh-Hans']['stringUnit']['value'], '中间')
        self.assertEqual(data['strings']['Middle']['localizations']['de']['stringUnit']['value'], 'Mitte')
        self.assertEqual(data['strings']['Middle']['localizations']['en']['stringUnit']['value'], 'Middle')

        # A second run inserts before, between, and after existing keys while keeping Xcode layout.
        tsv2 = self.write('more.tsv', 'Aardvark\t土豚\tErdferkel\nBeta\t贝塔\tBeta\nzeta\t泽塔\tZeta\n')
        MODULE.main(['--table', 'Translation', str(tsv2)], resources_dir=self.resources)
        data2 = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data2['strings'].keys()), ['Aardvark', 'alpha', 'Beta', 'Middle', 'Zebra', 'zeta'])

    def test_table_handles_compact_empty_catalog_and_plurals(self):
        catalog = self.write('Resources/Recent.xcstrings', COMPACT_EMPTY_CATALOG)
        tsv = self.write('new.tsv', 'Recent memories\t最近的回忆\tNeueste Erinnerungen\n')
        plurals = self.write('plurals.json', json.dumps({
            '%lld updates': {
                'en': ['%lld update', '%lld updates'],
                'de': ['%lld Aktualisierung', '%lld Aktualisierungen'],
                'zh-Hans': '%lld 条更新',
            }
        }))
        MODULE.main(['--table', 'Recent', str(tsv), str(plurals)], resources_dir=self.resources)
        data = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data['strings'].keys()), ['%lld updates', 'Recent memories'])
        self.assertIn('variations', data['strings']['%lld updates']['localizations']['de'])

    def test_table_accepts_optional_xcstrings_suffix_and_sort(self):
        catalog = self.write('Resources/Settings.xcstrings', json.dumps({
            'sourceLanguage': 'en',
            'strings': {
                'Zeta': {'localizations': {'de': MODULE.unit('Z'), 'en': MODULE.unit('Zeta'), 'zh-Hans': MODULE.unit('Z')}},
                'Alpha': {'localizations': {'de': MODULE.unit('A'), 'en': MODULE.unit('Alpha'), 'zh-Hans': MODULE.unit('A')}},
            },
            'version': '1.0',
        }, indent=2, separators=(',', ' : ')) + '\n')
        MODULE.main(['--sort', '--table', 'Settings.xcstrings'], resources_dir=self.resources)
        data = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data['strings'].keys()), ['Alpha', 'Zeta'])

    def test_legacy_positional_catalog_interface_is_unchanged(self):
        catalog = self.write('Resources/Localizable.xcstrings', EMPTY_XCODE_CATALOG)
        tsv = self.write('legacy.tsv', 'Hello\t你好\tHallo\n')
        MODULE.main([str(catalog), str(tsv)], resources_dir=self.resources)
        data = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data['strings'].keys()), ['Hello'])

        # Legacy --sort CATALOG
        tsv2 = self.write('legacy2.tsv', 'Apple\t苹果\tApfel\n')
        MODULE.main([str(catalog), str(tsv2)], resources_dir=self.resources)
        MODULE.main(['--sort', str(catalog)], resources_dir=self.resources)
        data2 = json.loads(catalog.read_text(encoding='utf-8'))
        self.assertEqual(list(data2['strings'].keys()), ['Apple', 'Hello'])

    def test_rejects_duplicate_keys_unknown_table_and_path_traversal(self):
        self.write('Resources/Review.xcstrings', EMPTY_XCODE_CATALOG)
        tsv = self.write('one.tsv', 'Review\t回顾\tRückblick\n')
        MODULE.main(['--table', 'Review', str(tsv)], resources_dir=self.resources)
        with self.assertRaises(SystemExit) as ctx:
            MODULE.main(['--table', 'Review', str(tsv)], resources_dir=self.resources)
        self.assertIn('already in the catalog', str(ctx.exception))

        with self.assertRaises(SystemExit) as ctx:
            MODULE.main(['--table', 'NoSuchTable', str(tsv)], resources_dir=self.resources)
        self.assertIn('unknown string table', str(ctx.exception))

        with self.assertRaises(SystemExit) as ctx:
            MODULE.main(['--table', '../Review', str(tsv)], resources_dir=self.resources)
        self.assertIn('invalid table name', str(ctx.exception))


if __name__ == '__main__':
    unittest.main()
