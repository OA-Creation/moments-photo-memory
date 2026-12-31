"""check_localization.py lets through only what Xcode 27.3 exports wrongly."""
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
from xml.sax.saxutils import escape, quoteattr

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))

import check_localization as check  # noqa: E402

RESOURCES = 'Sources/Moments/Resources/'
RECENT = RESOURCES + 'Recent.xcstrings'
MAC_WIDGETS = 'Config/en.lproj/MomentsMacWidgets-InfoPlist.strings'
PHONE_WIDGETS = 'Config/en.lproj/MomentsPhoneWidgets-InfoPlist.strings'
SHARE_EXTENSION = 'Config/en.lproj/MomentsShareExtension-InfoPlist.strings'
# What the exports of 9d5cd0b9, 9f3ab992 and (Friends) fc2456eb with Xcode 27.3
# (27C47) hold without German or Chinese.
RECORDED = [
    # Expected, not yet seen in an export: the name was added after them.
    (MAC_WIDGETS, 'CFBundleDisplayName', 'Moments'),
    (MAC_WIDGETS, 'CFBundleName', 'MomentsMacWidgets'),
    (PHONE_WIDGETS, 'CFBundleDisplayName', 'Moments 测试版'),
    (PHONE_WIDGETS, 'CFBundleName', 'MomentsPhoneWidgets'),
    (SHARE_EXTENSION, 'CFBundleDisplayName', 'Moments 测试版'),
    (SHARE_EXTENSION, 'CFBundleName', 'MomentsShareExtension'),
    (RESOURCES + 'Friends.xcstrings', 'Photo %@ of %@. Some have to be downloaded from iCloud first.',
     'Photo %1$@ of %2$@. Some have to be downloaded from iCloud first.'),
    *((RESOURCES + file, key, key) for file, key in (
        ('Localizable.xcstrings', '%@ photos'),
        ('Localizable.xcstrings', 'All photos (%@)'),
        ('Localizable.xcstrings', 'Only photos with memories (%@)'),
        ('Friends.xcstrings', '%@ left.'),
        ('MainWindow.xcstrings', '%@ photos landed here — add it to your footprints?'),
        ('Recent.xcstrings', '%@ circles'),
        ('Recent.xcstrings', '%@ members'),
        ('Recent.xcstrings', '%@ places to visit'),
        ('Recent.xcstrings', '%@ selected'),
        ('Recent.xcstrings', 'Keep only the %@ loaded photos'),
        ('Recent.xcstrings', 'Send only the %@ loaded photos'),
        ('Recent.xcstrings', 'Undo within %@ s to stop notifications'),
    )),
]


class ExportFaults(unittest.TestCase):
    def folder(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        return Path(folder.name)

    def run_check(self, units, root=ROOT):
        """The exit code and the reported (file, key, languages) for an export of `units`."""
        export = self.folder()
        body = ''.join(
            f'<file original={quoteattr(file)}><body><trans-unit id={quoteattr(key)}>'
            f'<source>{escape(source)}</source></trans-unit></body></file>' for file, key, source in units)
        for language in check.LANGUAGES:
            path = export / f'{language}.xcloc/Localized Contents/{language}.xliff'
            path.parent.mkdir(parents=True)
            path.write_text(f'<xliff xmlns="{check.NS["x"]}">{body}</xliff>', encoding='utf-8')
        out = io.StringIO()
        with mock.patch.object(sys, 'argv', ['check', str(export)]), \
                mock.patch.object(check, '__file__', str(root / 'scripts/check_localization.py')), \
                contextlib.redirect_stdout(out):
            code = check.main()
        lines = [json.loads(line[8:]) for line in out.getvalue().splitlines() if line.startswith('MISSING ')]
        return code, [(entry['file'], entry['id'], entry['languages']) for entry in lines]

    # As in RecipientSendControl.swift: the text and its accessibility label.
    uses = 'Text("\\(options.count) circles"); Text("\\(options.count) circles")'

    def small_app(self, code=uses, languages=check.LANGUAGES, state='translated'):
        """A repository with the one key `%lld circles`, used by `code`."""
        root = self.folder()
        text = {'variations': {'plural': {'other': {'stringUnit': {'state': state, 'value': '%lld x'}}}}}
        catalog = root / 'macos' / RECENT
        catalog.parent.mkdir(parents=True)
        catalog.write_text(json.dumps({'strings': {'%lld circles': {
            'localizations': {language: text for language in languages}}}}), encoding='utf-8')
        swift = root / 'macos/Sources/MomentsPhone/Design/RecipientSendControl.swift'
        swift.parent.mkdir(parents=True)
        swift.write_text(code + '\n', encoding='utf-8')
        return root

    circles = (RECENT, '%@ circles', '%@ circles')

    def test_the_recorded_report_passes_on_this_repository(self):
        self.assertEqual(self.run_check(RECORDED), (0, []))

    def test_a_real_gap_beside_them_fails(self):
        new = (RECENT, 'Brand new words', 'Brand new words')
        self.assertEqual(self.run_check([*RECORDED, new]), (1, [(RECENT, 'Brand new words', ['de', 'zh-Hans'])]))

    def test_a_number_form_without_german_fails(self):
        self.assertEqual(self.run_check([self.circles], self.small_app()), (0, []))
        root = self.small_app(languages=['zh-Hans'])
        self.assertEqual(self.run_check([self.circles], root), (1, [(RECENT, '%@ circles', ['de'])]))
        root = self.small_app(state='new')
        self.assertEqual(self.run_check([self.circles], root)[0], 1)

    def test_a_missing_catalog_fails(self):
        root = self.small_app()
        (root / 'macos' / RECENT).unlink()
        self.assertEqual(self.run_check([self.circles], root)[0], 1)

    def test_a_listed_key_fails_once_the_code_passes_something_unread(self):
        for code in ('Text("\\(options.count) circles"); Text("\\(name) circles")',
                     self.uses + '; Text("\\(label(for: x)) circles")',
                     self.uses + '; String(format: String(localized: "%@ circles"), name)',
                     # Another scope's `options`, under a name already read.
                     self.uses + '; Text("\\(options.count) circles")',
                     # A free slot would let the next unread use in.
                     'Text("\\(options.count) circles")',
                     'Text("No use left")'):
            with self.subTest(code=code):
                self.assertEqual(self.run_check([self.circles], self.small_app(code))[0], 1)

    def test_a_key_with_two_values_is_found_with_both(self):
        root = self.small_app('\n'.join((
            'Text("Photo \\(current) of \\(max(total, 1)). Wait."); Text("Photo \\(current) of \\(name). Wait.")',
            # Other keys, or a key of their own.
            'Text("Photo \\(current) of \\(total)."); Text("Photo \\(current). Wait."); Text("Photo \\(current) of 3. Wait.")',
            'Text("Photo \\(current) of \\(total). Wait. More"); String(defaultValue: "Photo \\(current) of \\(total). Wait.")')))
        file = 'MomentsPhone/Design/RecipientSendControl.swift'
        self.assertEqual(check.places_using('Photo %@ of %@. Wait.', root / 'macos/Sources'), {
            (file, 'current, max(total, 1)'): 1, (file, 'current, name'): 1})

    def test_the_numbers_of_two_values_must_be_in_order(self):
        file, key, source = next(unit for unit in RECORDED if '%2$@' in unit[2])
        self.assertEqual(self.run_check([(file, key, key)]), (0, []))
        for wrong in ('%2$@ of %1$@', '%1$@ of %1$@', '%1$@ of %3$@', '%1$@ of %@'):
            with self.subTest(wrong=wrong):
                self.assertEqual(self.run_check([(file, key, source.replace('%1$@ of %2$@', wrong))])[0], 1)

    def test_a_key_that_is_not_listed_fails_even_with_a_number_form(self):
        catalog = RESOURCES + 'Localizable.xcstrings'
        for language in check.LANGUAGES:
            self.assertTrue(check.number_form_translated(ROOT / 'macos' / catalog, '%@ memories', language))
        self.assertEqual(self.run_check([(catalog, '%@ memories', '%@ memories')])[0], 1)

    def test_a_listed_key_fails_in_another_catalog(self):
        other = RESOURCES + 'Review.xcstrings'
        root = self.small_app()
        (root / 'macos' / other).write_bytes((root / 'macos' / RECENT).read_bytes())
        self.assertEqual(self.run_check([self.circles], root)[0], 0)
        self.assertEqual(self.run_check([(other, '%@ circles', '%@ circles')], root)[0], 1)

    def test_the_same_gap_in_two_files_is_reported_for_both(self):
        files = (RECENT, RESOURCES + 'Review.xcstrings')
        self.assertEqual(self.run_check([(file, 'New words', 'New words') for file in files]), (
            1, [(file, 'New words', ['de', 'zh-Hans']) for file in files]))

    def test_a_bundle_name_fails_with_another_value_or_in_another_file(self):
        self.assertEqual(self.run_check([(MAC_WIDGETS, 'CFBundleName', 'Holiday pictures')])[0], 1)
        self.assertEqual(self.run_check([(SHARE_EXTENSION, 'CFBundleDisplayName', 'Send photos')])[0], 1)
        units = [RECORDED[0], ('Config/en.lproj/Other-InfoPlist.strings', 'CFBundleName', 'Other')]
        self.assertEqual(self.run_check(units), (
            1, [('Config/en.lproj/Other-InfoPlist.strings', 'CFBundleName', ['de', 'zh-Hans'])]))

    def catalog(self, forms):
        path = self.folder() / 'Small.xcstrings'
        plural = {name: {'stringUnit': {'state': 'translated', 'value': text}} for name, text in forms.items()}
        path.write_text(json.dumps({'strings': {'Add %lld photos': {'localizations': {
            'de': {'variations': {'plural': plural}}}}}}), encoding='utf-8')
        return path

    def test_plural_forms_that_never_show_the_number_are_found(self):
        """Xcode 27.3 stops the build at these (seen on a481252)."""
        for forms in ({'one': 'Add it', 'other': 'Add them'}, {'other': 'Add %@'}):
            with self.subTest(forms=forms):
                self.assertEqual(check.plurals_without_number(self.catalog(forms)), [('Add %lld photos', 'de')])
        for forms in ({'one': 'Add it', 'other': 'Add %lld'}, {'other': 'Add %2$lld of %1$@'}, {'other': 'Add %arg'}):
            with self.subTest(forms=forms):
                self.assertEqual(check.plurals_without_number(self.catalog(forms)), [])

    def test_no_catalog_has_plural_forms_without_the_number(self):
        """Red here: use one key for one and another for several, chosen in code."""
        for path in sorted((ROOT / 'macos').glob('**/*.xcstrings')):
            with self.subTest(catalog=path.name):
                self.assertEqual(check.plurals_without_number(path), [])

    def test_every_listed_key_holds_on_this_repository(self):
        """Red here: read the new place in the code, then update NUMBER_KEYS."""
        for key, (catalogs, _) in check.NUMBER_KEYS.items():
            with self.subTest(key=key):
                self.assertTrue(check.used_only_where_read(key, ROOT / 'macos/Sources'),
                                check.places_using(key, ROOT / 'macos/Sources'))
                for name in catalogs:
                    for language in check.LANGUAGES:
                        self.assertTrue(check.number_form_translated(
                            ROOT / 'macos' / RESOURCES / f'{name}.xcstrings', key, language))


if __name__ == '__main__':
    unittest.main()
