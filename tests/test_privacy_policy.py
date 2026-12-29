"""The privacy policy in the apps and docs/privacy.md say the same."""
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOMENTS = ROOT / 'macos' / 'Sources' / 'Moments'
SOURCE = (MOMENTS / 'Settings' / 'PrivacyPolicy.swift').read_text(encoding='utf-8')
LANGUAGES = {'Privacy Policy': 'en', 'Datenschutzerklärung': 'de', '隐私说明': 'zh-Hans'}


def words(key, table, language):
    catalog = json.loads((MOMENTS / 'Resources' / f'{table}.xcstrings').read_text(encoding='utf-8'))
    found = catalog['strings'][key].get('localizations', {}).get(language)
    return found['stringUnit']['value'] if found or language != 'en' else key


def in_the_app(language):
    """(heading, text) of every part, as PrivacyPolicy.parts lists them."""
    body = SOURCE[SOURCE.index('static var parts'):SOURCE.index('struct PrivacyPolicyText')]
    literal = r'String\(localized: "([^"]+)"(?:, table: "(\w+)")?\)'
    parts = re.findall(rf'Part\(\s*title: {literal},\s*text: (?:{literal}|contact)\s*\)', body)
    if len(parts) != body.count('Part('):
        raise AssertionError('a part is written in a way this test cannot read')
    contact = re.search(r'static let contact = "(.*)"', SOURCE).group(1)
    return [(words(title, table or 'Localizable', language),
             words(text, text_table or 'Localizable', language) if text else contact)
            for title, table, text, text_table in parts]


def in_the_document():
    text = (ROOT / 'docs' / 'privacy.md').read_text(encoding='utf-8')
    found = {}
    for section in re.split(r'^## ', text, flags=re.M)[1:]:
        name, _, rest = section.partition('\n')
        parts = [part.partition('\n') for part in re.split(r'^### ', rest, flags=re.M)[1:]]
        found[LANGUAGES[name.strip()]] = [(title.strip(), body.strip()) for title, _, body in parts]
    return found


class PrivacyPolicyTests(unittest.TestCase):
    def test_the_document_says_what_the_apps_show(self):
        document = in_the_document()
        self.assertEqual(set(document), set(LANGUAGES.values()))
        for language, parts in document.items():
            with self.subTest(language=language):
                self.assertEqual(parts, in_the_app(language))

    def test_it_names_who_answers(self):
        self.assertTrue(in_the_app('en')[-1][1], 'PrivacyPolicy.contact is empty: it waits for the owner')


if __name__ == '__main__':
    unittest.main()
