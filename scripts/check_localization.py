#!/usr/bin/env python3
"""Fail when a user-visible string has no German or Chinese translation.

Reads the .xcloc bundles written by `xcodebuild -exportLocalizations`, which
holds every string Xcode extracted from the Swift sources merged with the
String Catalogs, so a string added in code but never translated shows up
here even though it is missing from Localizable.xcstrings.

Xcode 27.3 also exports some keys a second time with `%@` where the code
passes a whole number and the app looks up `%lld`. The export can't tell that
from a text passed there, which German and Chinese readers would see in
English, so a `%@` key is never let through just because a `%lld` form exists.
NUMBER_KEYS lists the keys read in the code, with every place that uses them.
Such a key passes only while the same catalog has the `%lld` form translated
and the code uses it in exactly those places.

Also fails when a catalog lists a key twice, or has singular and plural forms
that never show the number: Xcode refuses to compile those.

Usage: check_localization.py EXPORT_DIR
"""
import json
import re
import sys
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path

NS = {'x': 'urn:oasis:names:tc:xliff:document:1.2'}
LANGUAGES = ('de', 'zh-Hans')
DONE_STATES = {'translated', 'final', 'signed-off', 'needs-review-l10n'}

# A whole number in a text: %lld, %2$lld, or %arg inside a substitution.
NUMBER = re.compile(r'%(\d+\$)?(arg|l{0,2}[du])')

CATALOGS = 'Sources/Moments/Resources/'
# Key as exported: the catalogs it may come from, and every place that uses it
# (file, what stands in the brackets; for a key with several values all of
# them, joined by ", ") with exactly how often. A use too few
# fails as well: its free slot would let an unread one in. Before changing the
# list, read the place in the code: it must pass an Int there. Not noticed: a
# type changed under the same name, and a key in a multi-line or raw string.
NUMBER_KEYS = {
    '%@ photos': (['Localizable', 'Friends'], {
        ('Moments/Backup/BackupViews.swift', 'photos'): 1,
        ('Moments/Library/CalendarBrowseModel.swift', 'cell.photoCount'): 1,
        ('Moments/Library/CalendarBrowseView.swift', 'day.photoCount'): 1,
        ('Moments/Library/CalendarBrowseView.swift', 'month.photoCount'): 1,
        ('Moments/Library/CalendarBrowseView.swift', 'yearSummary.photoCount'): 1,
        ('Moments/Library/LibraryClues.swift', 'photoCount'): 1,
        ('Moments/Library/LibraryView.swift', 'cachedVisibleCount'): 1,
        ('Moments/Map/MapScreen.swift', 'photoCount'): 3,
        ('Moments/Places/KnownPlacesViews.swift', 'city.photos'): 1,
        ('Moments/Sharing/FriendAddViews.swift', 'count'): 1,
        ('Moments/Sharing/FriendChaptersViews.swift', 'card.photos'): 1,
        ('Moments/Sharing/FriendReadingViews.swift', 'count'): 1,
        ('Moments/Timeline/TripsScreen.swift', 'count'): 1,
        ('MomentsPhone/Chapters/ChapterCardContextPreview.swift', 'card.photoCount'): 1,
        ('MomentsPhone/Chapters/ChapterCardRow.swift', 'card.photoCount'): 1,
        ('MomentsPhone/Chapters/ChapterCardRow.swift', 'displayedPhotoCount'): 1,
        ('MomentsPhone/Chapters/PhoneFootprintsMapView.swift', 'chapter.photoCount'): 1,
        ('MomentsPhone/Chapters/PhoneFootprintsMapView.swift', 'country.photoCount'): 1,
        ('MomentsPhone/Chapters/PhoneFootprintsMapView.swift', 'pin.photoCount'): 1,
        ('MomentsPhone/Moments/MomentsCalendarView.swift', 'cell.photoCount'): 1,
        ('MomentsPhone/Moments/MomentsCalendarView.swift', 'day.photoCount'): 1,
        ('MomentsPhone/Moments/MomentsCalendarView.swift', 'month.photoCount'): 1,
        ('MomentsPhone/Moments/MomentsCalendarView.swift', 'yearSummary.photoCount'): 1,
        ('MomentsPhone/Settings/PhoneShareChaptersPickerView.swift', 'card.photoCount'): 1,
        ('MomentsPhone/Settings/PhoneSharingManageView.swift', 'card.photoCount'): 1,
        ('MomentsShareExtension/ShareExtensionView.swift', 'shownCount'): 1,
    }),
    'All photos (%@)': (['Localizable'], {
        ('Moments/Export/MemoryBookSheet.swift', 'counts.all'): 1,
        ('MomentsPhone/Export/PhoneChapterBookSheet.swift', 'allCount'): 2,
        ('MomentsPhone/Recent/RecentComponents.swift', 'group.totalCount'): 1,
    }),
    'Only photos with memories (%@)': (['Localizable'], {
        ('Moments/Export/MemoryBookSheet.swift', 'counts.withMemories'): 1,
        ('MomentsPhone/Export/PhoneChapterBookSheet.swift', 'withMemories'): 2,
    }),
    '%@ photos landed here — add it to your footprints?': (['MainWindow', 'Recent'], {
        ('Moments/Map/MacWishlistPanel.swift', 'prompt.photoCount'): 1,
        ('MomentsPhone/Chapters/PhoneWishlistSheet.swift', 'prompt.photoCount'): 1,
    }),
    '%@ circles': (['Recent'], {
        ('MomentsPhone/Design/RecipientSendControl.swift', 'options.count'): 2,
    }),
    '%@ members': (['Recent'], {
        ('MomentsPhone/Recent/CircleManageSheet.swift', 'circle.memberCount'): 1,
    }),
    '%@ places to visit': (['Recent'], {
        ('MomentsPhone/Chapters/PhoneFootprintsMapView.swift', 'count'): 1,
    }),
    '%@ selected': (['Recent'], {
        ('MomentsPhone/Recent/RecipientPickerSheet.swift', 'state.selectedSharedOptions.count'): 1,
    }),
    'Keep only the %@ loaded photos': (['Recent'], {
        ('MomentsShareExtension/ShareExtensionView.swift', 'count'): 1,
    }),
    'Send only the %@ loaded photos': (['Recent'], {
        ('MomentsShareExtension/ShareExtensionView.swift', 'count'): 1,
    }),
    '%@ left.': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'waiting'): 1,
        ('Moments/Sharing/FriendAddViews.swift', 'flow.left'): 1,
        ('Moments/Sharing/FriendBringList.swift', 'flow.left'): 1,
        ('Moments/Sharing/FriendPeopleViews.swift', 'count'): 1,
        ('Moments/Sharing/FriendStayViews.swift', 'count'): 1,
    }),
    '%@ photos can’t be loaded now': (['Friends'], {
        ('Moments/Sharing/FriendAddViews.swift', 'count'): 1,
    }),
    'Up to 60 at a time. Once it’s ready, add the other %@ with one more click.': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'waiting'): 1,
    }),
    '%@ photos from your partner': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'photos'): 1,
    }),
    '%@ texts from your partner': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'texts'): 1,
    }),
    '%@ private texts': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'omissions.privateTexts'): 1,
    }),
    '%@ texts still syncing': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'omissions.syncingTexts'): 1,
    }),
    '%@ photos not added yet': (['Friends'], {
        ('Moments/FriendChapters/FriendStartSheet.swift', 'flow.left'): 1,
    }),
    '%@ texts (short)': (['Friends'], {
        ('Moments/Sharing/FriendStayViews.swift', 'count'): 1,
    }),
    '%@ texts can’t be opened. The files are still here.': (['Friends'], {
        ('Moments/Sharing/FriendMyWordsViews.swift', 'model.damaged'): 1,
    }),
    'Keep the %@ photos you added before?': (['Friends'], {
        ('Moments/Sharing/FriendStayViews.swift', 'photos'): 1,
    }),
    'The %@ photos you added are removed too. Your words stay, and so does what others wrote. After leaving you can’t change or delete words here.': (['Friends'], {
        ('Moments/Sharing/FriendStayViews.swift', 'photos'): 1,
    }),
    'The %@ photos you added are removed too. After leaving you can’t change or delete words here.': (['Friends'], {
        ('Moments/Sharing/FriendStayViews.swift', 'photos'): 1,
    }),
    'This shared chapter is deleted for good, with its %@ photos and everyone’s words. Save the photos you want first. Your own chapters, photos and memories don’t change.': (['Friends'], {
        ('Moments/FriendChapters/FriendEndViews.swift', 'asked.photos'): 1,
    }),
    'added %@': (['Friends'], {
        ('Moments/Sharing/FriendPeopleViews.swift', 'photos'): 1,
    }),
    'Started this chapter · added %@': (['Friends'], {
        ('Moments/Sharing/FriendPeopleViews.swift', 'photos'): 1,
    }),
    'Add %@ photos': (['Friends'], {
        ('Moments/FriendChapters/FriendStartPages.swift', 'flow.round?.photos.count ?? 0'): 1,
        ('Moments/Sharing/FriendAddViews.swift', 'flow.round?.photos.count ?? 0'): 1,
    }),
    'Without a date: %@. They go to the end of the chapter.': (['Friends'], {
        ('Moments/Sharing/FriendAddViews.swift', 'round.undated'): 1,
    }),
    'Photo %@ is downloading from iCloud. Nothing has been added yet.': (['Friends'], {
        ('MomentsPhone/FriendChapters/FriendAddSheet.swift', 'current'): 1,
    }),
    'Photo %@ of %@. Some have to be downloaded from iCloud first.': (['Friends'], {
        ('Moments/FriendChapters/FriendAddSheet.swift', 'current, total'): 1,
        ('Moments/FriendChapters/FriendStartSheet.swift', 'current, total'): 1,
        ('Moments/Sharing/FriendBringList.swift', 'current, total'): 1,
    }),
    'Undo within %@ s to stop notifications': (['Recent'], {
        ('MomentsPhone/Design/UndoSendBanner.swift', 'seconds'): 1,
    }),
}
# Names of the widget and share extension bundles. They are the app's own
# names, the same in every language; any other value fails.
BUNDLE_NAMES = {
    ('Config/en.lproj/MomentsMacWidgets-InfoPlist.strings', 'CFBundleDisplayName'): {'Moments'},
    ('Config/en.lproj/MomentsMacWidgets-InfoPlist.strings', 'CFBundleName'): {'MomentsMacWidgets'},
    ('Config/en.lproj/MomentsPhoneWidgets-InfoPlist.strings', 'CFBundleDisplayName'): {'Moments', 'Moments 测试版'},
    ('Config/en.lproj/MomentsPhoneWidgets-InfoPlist.strings', 'CFBundleName'): {'MomentsPhoneWidgets'},
    # Shown in the share sheet: "Moments" in a release, "Moments 测试版" in a test build.
    ('Config/en.lproj/MomentsShareExtension-InfoPlist.strings', 'CFBundleDisplayName'): {'Moments', 'Moments 测试版'},
    ('Config/en.lproj/MomentsShareExtension-InfoPlist.strings', 'CFBundleName'): {'MomentsShareExtension'},
}


def places_using(key, sources):
    """Where, and how often, the code writes `key` with a value for each `%@`."""
    before, *after = key.split('%@')
    after = [*(f'{part}\\(' for part in after[:-1]), f'{after[-1]}"']
    start = f'"{before}\\('
    found = Counter()
    for path in sorted(sources.rglob('*.swift')):
        text = path.read_text(encoding='utf-8')
        if f'"{key}"' in text:
            found[path.relative_to(sources).as_posix(), '%@'] += 1
        at = text.find(start)
        while at >= 0:
            end, values = at + len(start), []
            for part in after:
                value, depth = end, 1
                while end < len(text) and text[end] != '\n' and depth:
                    depth += {'(': 1, ')': -1}.get(text[end], 0)
                    end += 1
                if depth or not text.startswith(part, end):
                    break
                values.append(text[value:end - 1])
                end += len(part)
            # `defaultValue:` belongs to a key of its own.
            if len(values) == len(after) and not text[:at].rstrip().endswith('defaultValue:'):
                found[path.relative_to(sources).as_posix(), ', '.join(values)] += 1
            at = text.find(start, at + 1)
    return found


def used_only_where_read(key, sources):
    """Whether the uses of `key` are exactly the listed ones."""
    return places_using(key, sources) == NUMBER_KEYS[key][1]


def string_units(node):
    """Every text of one language of a catalog entry, plural forms included."""
    if 'stringUnit' in node:
        yield node['stringUnit']
    for forms in node.get('variations', {}).values():
        for form in forms.values():
            yield from string_units(form)


def number_form_translated(catalog, key, language):
    """Whether `catalog` has the `%lld` form of `key` in `language`."""
    if not catalog.is_file():
        return False
    entry = json.loads(catalog.read_text(encoding='utf-8'))['strings'].get(key.replace('%@', '%lld'), {})
    units = list(string_units(entry.get('localizations', {}).get(language, {})))
    return bool(units) and all(u.get('state') == 'translated' and u.get('value', '').strip() for u in units)


def numbered(key):
    """`key` as Xcode writes the source of one with several values: "%1$@ of %2$@"."""
    first, *rest = key.split('%@')
    return first + ''.join(f'%{number}$@{part}' for number, part in enumerate(rest, 1))


def is_export_fault(unit, language, macos):
    """Whether Xcode reports a gap that no reader meets."""
    file, key = unit['file'], unit['id']
    if unit['source'] in BUNDLE_NAMES.get((file, key), ()):
        return True
    if key not in NUMBER_KEYS or unit['source'] not in (key, numbered(key)):
        return False
    catalogs, _ = NUMBER_KEYS[key]
    return (
        file in {f'{CATALOGS}{name}.xcstrings' for name in catalogs}
        and number_form_translated(macos / file, key, language)
        and used_only_where_read(key, macos / 'Sources')
    )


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


def plurals_without_number(catalog):
    """(key, language) whose singular and plural forms never show the number."""
    found = []

    def look(node, place):
        if not isinstance(node, dict):
            return
        forms = node.get('variations', {}).get('plural')
        if forms and not any(NUMBER.search(u.get('value', '')) for form in forms.values() for u in string_units(form)):
            found.append(place)
        for child in node.values():
            look(child, place)

    for key, entry in json.loads(catalog.read_text(encoding='utf-8'))['strings'].items():
        for language, node in entry.get('localizations', {}).items():
            look(node, (key, language))
    return found


def main():
    export = Path(sys.argv[1])
    root = Path(__file__).resolve().parent.parent
    numberless = {c: f for c in sorted(root.glob('macos/**/*.xcstrings')) if (f := plurals_without_number(c))}
    if numberless:
        for catalog, places in numberless.items():
            for key, language in places:
                print(f'::error::{catalog.relative_to(root)}: "{key}" ({language}) has plural forms without the number; '
                      'use one key for one and another for several')
        return 1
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
            if is_export_fault(unit, language, root / 'macos'):
                continue
            # By file too: the same key can be missing in several of them.
            entry = problems.setdefault((unit['file'], unit['id']), {**unit, 'languages': []})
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
