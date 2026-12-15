#!/usr/bin/env python3
"""Add or update German and Chinese translations in a String Catalog.

    add_translations.py CATALOG TSV [PLURALS_JSON]
    add_translations.py --table NAME TSV [PLURALS_JSON]
    add_translations.py --sort CATALOG          (one-off: sort an unsorted catalog)
    add_translations.py --sort --table NAME

TSV rows: key<TAB>zh-Hans<TAB>de (English is the key). PLURALS_JSON maps a
key to {"en": [one, other], "de": [one, other], "zh-Hans": other}. Entries
stay in sorted order (see sort_key); each new key is inserted at its sorted
position, so two branches adding text rarely touch the same lines.
Written in Xcode's own layout so Xcode leaves the file as it is.
"""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES_DIR = ROOT / 'macos' / 'Sources' / 'Moments' / 'Resources'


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


def resolve_table(table, resources_dir=RESOURCES_DIR):
    """Resolve a `--table NAME` argument to its `.xcstrings` file in Resources/."""
    name = table[:-len('.xcstrings')] if table.endswith('.xcstrings') else table
    if not name or '/' in name or '\\' in name or name in ('.', '..') or '..' in name:
        sys.exit(f'invalid table name: {table!r}')
    path = Path(resources_dir) / f'{name}.xcstrings'
    if not path.is_file():
        available = sorted(p.stem for p in Path(resources_dir).glob('*.xcstrings'))
        hint = f' (available: {", ".join(available)})' if available else ''
        sys.exit(f'unknown string table {name!r}: {path} does not exist{hint}')
    return path


def insert(text, key, value):
    """Put one entry in `text` at its sorted place (entries are 2-space indented
    under "strings"; the file must already be sorted by sort_key)."""
    lines = json.dumps({key: value}, ensure_ascii=False, indent=2, separators=(',', ' : ')).splitlines()[1:-1]
    body = '\n'.join('  ' + line for line in lines)
    starts = [(m.start(), m.group(1)) for m in re.finditer(r'^    "((?:[^"\\]|\\.)*)" : \{$', text, re.M)]
    if not starts:
        match = re.search(r'"strings"\s*:\s*\{\s*\}', text)
        if not match:
            raise ValueError('could not find empty "strings" object in catalog')
        return text[:match.start()] + '"strings" : {\n' + body + '\n  }' + text[match.end():]
    for pos, raw in starts:
        if sort_key(json.loads('"' + raw + '"')) > sort_key(key):
            return text[:pos] + body + ',\n' + text[pos:]
    end = text.rindex('\n  },\n  "version"')
    return text[:end] + ',\n' + body + text[end:]


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description='Add or update German and Chinese translations in a String Catalog.',
    )
    parser.add_argument('--sort', action='store_true',
                        help='Sort an existing catalog in place by sort_key.')
    parser.add_argument('--table', metavar='NAME',
                        help='Target feature catalog name under macos/Sources/Moments/Resources/ '
                             '(e.g. Translation, Recent, Review, Settings).')
    parser.add_argument('paths', nargs='*',
                        help='With --table: TSV [PLURALS_JSON]. Without --table: CATALOG TSV [PLURALS_JSON] '
                             '(or CATALOG with --sort).')
    args = parser.parse_args(argv)
    if args.sort:
        if args.table:
            if args.paths:
                parser.error('--sort with --table takes no positional arguments')
        elif len(args.paths) != 1:
            parser.error('--sort without --table takes exactly one CATALOG path')
    else:
        expected = (1, 2) if args.table else (2, 3)
        if len(args.paths) not in expected:
            if args.table:
                parser.error('with --table, pass TSV [PLURALS_JSON]')
            parser.error('pass CATALOG TSV [PLURALS_JSON]')
    return args


def main(argv=None, resources_dir=RESOURCES_DIR):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.table:
        catalog_path = resolve_table(args.table, resources_dir=resources_dir)
        rest = args.paths
    else:
        catalog_path = Path(args.paths[0])
        rest = args.paths[1:]

    if args.sort:
        # One-off: put an existing catalog into sort_key order, content unchanged.
        data = json.loads(catalog_path.read_text(encoding='utf-8'))
        data['strings'] = dict(sorted(data['strings'].items(), key=lambda kv: sort_key(kv[0])))
        catalog_path.write_text(
            json.dumps(data, ensure_ascii=False, indent=2, separators=(',', ' : ')) + '\n',
            encoding='utf-8',
        )
        return

    text = catalog_path.read_text(encoding='utf-8')
    existing = json.loads(text)['strings']
    added = {}
    for line in Path(rest[0]).read_text(encoding='utf-8').splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        key, zh, de = line.split('\t')
        added[key] = {'localizations': {'de': unit(de), 'en': unit(key), 'zh-Hans': unit(zh)}}
    if len(rest) > 1:
        for key, forms in json.loads(Path(rest[1]).read_text(encoding='utf-8')).items():
            added[key] = {'localizations': {lang: plural(forms[lang]) for lang in ('de', 'en', 'zh-Hans')}}
    clashes = sorted(set(added) & set(existing))
    if clashes:
        sys.exit('already in the catalog: ' + ', '.join(clashes))
    # Insert as text, one entry at a time at its sorted position, so the rest
    # of the file, and other branches' edits to it, stay untouched.
    for key in sorted(added, key=sort_key):
        text = insert(text, key, added[key])
    json.loads(text)
    catalog_path.write_text(text, encoding='utf-8')


if __name__ == '__main__':
    main()
