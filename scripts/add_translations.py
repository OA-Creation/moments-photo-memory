#!/usr/bin/env python3
"""Add or update German and Chinese translations in a String Catalog.

    add_translations.py CATALOG TSV [PLURALS_JSON]
    add_translations.py --sort CATALOG     (one-off: sort an unsorted catalog)

TSV rows: key<TAB>zh-Hans<TAB>de (English is the key). PLURALS_JSON maps a
key to {"en": [one, other], "de": [one, other], "zh-Hans": other}. Entries
stay in sorted order (see sort_key); each new key is inserted at its sorted
position, so two branches adding text rarely touch the same lines.
Written in Xcode's own layout so Xcode leaves the file as it is.
"""
import json
import re
import sys
from pathlib import Path


def unit(value):
    return {'stringUnit': {'state': 'translated', 'value': value}}


def plural(forms):
    if isinstance(forms, str):
        return {'variations': {'plural': {'other': unit(forms)}}}
    one, other = forms
    return {'variations': {'plural': {'one': unit(one), 'other': unit(other)}}}


def sort_key(key):
    """The catalog's order: case-insensitive, ties broken by the exact key."""
    return (key.casefold(), key)


def insert(text, key, value):
    """Put one entry in `text` at its sorted place (entries are 2-space indented
    under "strings"; the file must already be sorted by sort_key)."""
    lines = json.dumps({key: value}, ensure_ascii=False, indent=2, separators=(',', ' : ')).splitlines()[1:-1]
    body = '\n'.join('  ' + line for line in lines)
    starts = [(m.start(), m.group(1)) for m in re.finditer(r'^    "((?:[^"\\]|\\.)*)" : \{$', text, re.M)]
    for pos, raw in starts:
        if sort_key(json.loads('"' + raw + '"')) > sort_key(key):
            return text[:pos] + body + ',\n' + text[pos:]
    end = text.rindex('\n  },\n  "version"')
    return text[:end] + ',\n' + body + text[end:]


def main():
    if sys.argv[1] == '--sort':
        # One-off: put an existing catalog into sort_key order, content unchanged.
        path = Path(sys.argv[2])
        data = json.loads(path.read_text())
        data['strings'] = dict(sorted(data['strings'].items(), key=lambda kv: sort_key(kv[0])))
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2, separators=(',', ' : ')) + '\n')
        return
    catalog_path = Path(sys.argv[1])
    text = catalog_path.read_text()
    existing = json.loads(text)['strings']
    added = {}
    for line in Path(sys.argv[2]).read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        key, zh, de = line.split('\t')
        added[key] = {'localizations': {'de': unit(de), 'en': unit(key), 'zh-Hans': unit(zh)}}
    if len(sys.argv) > 3:
        for key, forms in json.loads(Path(sys.argv[3]).read_text()).items():
            added[key] = {'localizations': {lang: plural(forms[lang]) for lang in ('de', 'en', 'zh-Hans')}}
    clashes = sorted(set(added) & set(existing))
    if clashes:
        sys.exit('already in the catalog: ' + ', '.join(clashes))
    # Insert as text, one entry at a time at its sorted position, so the rest
    # of the file, and other branches' edits to it, stay untouched.
    for key in sorted(added, key=sort_key):
        text = insert(text, key, added[key])
    json.loads(text)
    catalog_path.write_text(text)


if __name__ == '__main__':
    main()
