#!/usr/bin/env python3
"""Fail when a user-visible string has no German or Chinese translation.

Reads the .xcloc bundles written by `xcodebuild -exportLocalizations`, which
holds every string Xcode extracted from the Swift sources merged with the
String Catalogs, so a string added in code but never translated shows up
here even though it is missing from Localizable.xcstrings.

Also fails when a catalog lists a key twice.

Usage: check_localization.py EXPORT_DIR
"""
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

NS = {'x': 'urn:oasis:names:tc:xliff:document:1.2'}
LANGUAGES = ('de', 'zh-Hans')
DONE_STATES = {'translated', 'final', 'signed-off', 'needs-review-l10n'}


def missing_units(xliff):
    root = ET.parse(xliff).getroot()
    for file in root.findall('x:file', NS):
        original = file.get('original', '')
        for unit in file.iter(f"{{{NS['x']}}}trans-unit"):
            if unit.get('translate') == 'no':
                continue
            source = unit.find('x:source', NS)
            target = unit.find('x:target', NS)
            note = unit.find('x:note', NS)
            text = '' if source is None else ''.join(source.itertext())
            # Numbers and punctuation alone ("%lld", "%@/%@") need no translation.
            if not re.search(r'[^\W\d_]', re.sub(r'%(\d+\$)?(lld|ld|d|@|f|\.\df)', '', text)):
                continue
            translated = (
                target is not None
                and ''.join(target.itertext()).strip()
                and target.get('state', 'translated') in DONE_STATES
            )
            if not translated:
                yield {
                    'file': original,
                    'id': unit.get('id'),
                    'source': text,
                    'note': '' if note is None else ''.join(note.itertext()),
                }


def duplicate_keys(catalog):
    """Keys listed twice, as a git merge of two branches can leave them."""
    found = []

    def collect(pairs):
        seen = set()
        for key, _ in pairs:
            if key in seen:
                found.append(key)
            seen.add(key)
        return dict(pairs)

    json.loads(catalog.read_text(), object_pairs_hook=collect)
    return found


def main():
    export = Path(sys.argv[1])
    root = Path(__file__).resolve().parent.parent
    duplicates = {str(c.relative_to(root)): d for c in sorted(root.glob('macos/**/*.xcstrings')) if (d := duplicate_keys(c))}
    if duplicates:
        for catalog, keys in duplicates.items():
            print(f'::error::{catalog} lists these keys twice: {", ".join(keys)}')
        return 1
    problems = {}
    for language in LANGUAGES:
        xliffs = list(export.glob(f'{language}.xcloc/Localized Contents/{language}.xliff'))
        if not xliffs:
            print(f'::error::no {language} export in {export}')
            return 1
        for unit in missing_units(xliffs[0]):
            entry = problems.setdefault(unit['id'], {**unit, 'languages': []})
            entry['languages'].append(language)
    if not problems:
        print('Every string has de and zh-Hans translations.')
        return 0
    print(f'::error::{len(problems)} strings are missing a de or zh-Hans translation. '
          'Add new keys to their feature catalog under macos/Sources/Moments/Resources/ '
          'with scripts/add_translations.py --table <Name> (or the catalog named below).')
    for entry in sorted(problems.values(), key=lambda e: (e['file'], e['id'])):
        print('MISSING ' + json.dumps(entry, ensure_ascii=False))
    return 1


if __name__ == '__main__':
    sys.exit(main())
