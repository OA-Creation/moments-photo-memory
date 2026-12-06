#!/usr/bin/env python3
"""Build the offline place data the app ships for naming places Apple's
geocoder cannot: country outlines, towns and time-zone outlines.

    build_offline_places.py [--sources DIR] [--out DIR]

Downloads the pinned public sources into --sources (default: a cache folder
outside the repository), checks their SHA-256, simplifies the outlines and
writes three files into --out (default: the app's Resources folder):

- OfflineCountries.bin: Natural Earth 1:10m admin-0 countries (public
  domain), by ISO 3166-1 alpha-2 code as Apple's geocoder gives it: an
  area Natural Earth leaves without one takes its ISO country's (Northern
  Cyprus CY, Somaliland SO), and an island of a country whose towns all
  have another code takes theirs (Reunion RE, Svalbard SJ). Simplified to
  0.005 degrees, small rings (Vatican, Monaco) more finely.
- OfflineTowns.bin: Natural Earth 1:10m populated places (public domain),
  with their English, Chinese and German names; Chinese names written in
  traditional characters are converted to simplified ones with OpenCC's
  character table (Apache-2.0, used only while building).
- OfflineTimeZones.bin: timezone-boundary-builder's zones since 1970 (ODbL,
  built from OpenStreetMap data), by tz identifier, simplified to 0.01
  degrees, small rings more finely.

Outlines are rings of points in 1/10000 degree steps, each stored as the
zigzag varint step from the point before (latitude, then longitude); the
file layout is in OfflinePlaces.swift. The output is the same byte for byte
on every run, so scripts/check_privacy.py pins it by hash.
"""
import argparse
import hashlib
import json
import struct
import urllib.request
import zipfile
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'macos' / 'Sources' / 'Moments' / 'Resources' / 'OfflinePlaces'
NATURAL_EARTH = 'https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/'
SOURCES = {
    'ne_10m_admin_0_countries.geojson': (
        NATURAL_EARTH + 'ne_10m_admin_0_countries.geojson',
        '239eec57ac17f100a11e2536cffc56752c318b50ae765b0918ff7aab4ce8f255',
    ),
    'ne_10m_populated_places.geojson': (
        NATURAL_EARTH + 'ne_10m_populated_places.geojson',
        '9b8e3de09048ef00dfc70357dbb9fa324493f214b5e0ae4daf1aa79a8d10116b',
    ),
    'timezones-1970.geojson.zip': (
        'https://github.com/evansiroky/timezone-boundary-builder/releases/download/2026f/timezones-1970.geojson.zip',
        '68e52c459f6d5c71566a92e7a451680ca4ce2ac026953c4e5dc6b2411a3b717f',
    ),
    'TSCharacters.txt': (
        'https://raw.githubusercontent.com/BYVoid/OpenCC/ver.1.1.9/data/dictionary/TSCharacters.txt',
        '6b5a0a799bea2bb22c001f635eaa3fc2904310f0c08addbff275477a80ecf09a',
    ),
}
STEPS_PER_DEGREE = 10_000
COUNTRY_TOLERANCE = 0.005
ZONE_TOLERANCE = 0.01
# A ring is simplified to at most this share of its own size, so a small
# country or enclave keeps its shape.
SMALL_RING_SHARE = 1 / 20


def source(folder, name):
    url, expected = SOURCES[name]
    path = folder / name
    if not path.exists():
        folder.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(url) as response:
            path.write_bytes(response.read())
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != expected:
        raise SystemExit(f'{name}: SHA-256 {digest}, expected {expected}. Delete it to download again.')
    return path


def simplify(points, tolerance):
    """Douglas-Peucker on a closed ring, in degrees."""
    count = len(points)
    if count < 4:
        return points
    keep = np.zeros(count, dtype=bool)
    keep[0] = keep[-1] = True
    stack = [(0, count - 1)]
    while stack:
        start, end = stack.pop()
        if end <= start + 1:
            continue
        inner = points[start + 1:end] - points[start]
        chord = points[end] - points[start]
        length = float(np.hypot(chord[0], chord[1]))
        if length == 0:
            distances = np.hypot(inner[:, 0], inner[:, 1])
        else:
            distances = np.abs(chord[0] * inner[:, 1] - chord[1] * inner[:, 0]) / length
        farthest = int(np.argmax(distances))
        if distances[farthest] > tolerance:
            middle = start + 1 + farthest
            keep[middle] = True
            stack.append((start, middle))
            stack.append((middle, end))
    return points[keep]


def polygons(geometry):
    """Each polygon as a list of rings (outer first), (longitude, latitude)."""
    parts = geometry['coordinates'] if geometry['type'] == 'MultiPolygon' else [geometry['coordinates']]
    for polygon in parts:
        yield [np.asarray(ring, dtype=np.float64)[:, :2] for ring in polygon]


def rings(geometry):
    for polygon in polygons(geometry):
        yield from polygon


def inside(ring, longitudes, latitudes):
    """Which points the ring surrounds (even-odd), vectorised over points."""
    result = np.zeros(len(longitudes), dtype=bool)
    x1, y1 = ring[:-1, 0], ring[:-1, 1]
    x2, y2 = ring[1:, 0], ring[1:, 1]
    for index in range(len(longitudes)):
        x, y = longitudes[index], latitudes[index]
        crosses = (y1 > y) != (y2 > y)
        with np.errstate(divide='ignore', invalid='ignore'):
            at = x1 + (y - y1) * (x2 - x1) / (y2 - y1)
        result[index] = bool(np.count_nonzero(crosses & (x < at)) % 2)
    return result


def steps(ring, tolerance):
    """The simplified ring as (latitude, longitude) steps, or None when it
    shrinks below a triangle."""
    extent = float(max(np.ptp(ring[:, 0]), np.ptp(ring[:, 1])))
    simplified = simplify(ring, min(tolerance, extent * SMALL_RING_SHARE))
    points = np.round(simplified[:, ::-1] * STEPS_PER_DEGREE).astype(np.int64)
    distinct = np.ones(len(points), dtype=bool)
    distinct[1:] = np.any(points[1:] != points[:-1], axis=1)
    points = points[distinct]
    if len(points) >= 2 and np.array_equal(points[0], points[-1]):
        points = points[:-1]
    return points if len(points) >= 3 else None


def varint(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def zigzag(value):
    return varint((value << 1) if value >= 0 else ((-value << 1) - 1))


def text(value):
    data = value.encode('utf-8')
    return varint(len(data)) + data


def areas_file(magic, areas):
    """areas: {name: [rings of int steps]}, written in name order."""
    out = bytearray(magic + struct.pack('<I', len(areas)))
    for name in sorted(areas):
        out += text(name)
        out += varint(len(areas[name]))
        for ring in areas[name]:
            out += varint(len(ring))
            previous = (0, 0)
            for latitude, longitude in ring.tolist():
                out += zigzag(latitude - previous[0]) + zigzag(longitude - previous[1])
                previous = (latitude, longitude)
    return bytes(out)


def valid(code):
    return isinstance(code, str) and len(code) == 2 and code.isalpha() and code.isascii()


def country_codes(features):
    """Each feature's ISO 3166-1 alpha-2 code by its ADM0_A3, as Apple's
    geocoder gives it: Natural Earth's own (ISO_A2_EH), else its ISO
    country's (ADM0_ISO, an alpha-3). Areas with neither (disputed reefs,
    military bases) are left out; a point there takes its nearest town's."""
    alpha3 = {}
    for properties in features:
        if valid(properties.get('ISO_A2_EH')) and properties.get('ISO_A3_EH', '-99') != '-99':
            alpha3.setdefault(properties['ISO_A3_EH'], properties['ISO_A2_EH'].upper())
    codes = {}
    for properties in features:
        code = properties.get('ISO_A2_EH')
        if not valid(code):
            code = alpha3.get(properties.get('ADM0_ISO'))
        if valid(code):
            codes[properties['ADM0_A3']] = code.upper()
    return codes


def countries(features, codes, towns):
    """towns: (longitudes, latitudes, codes) arrays, to give an island its
    towns' own code."""
    town_longitudes, town_latitudes, town_codes = towns
    areas = {}
    for feature in features:
        code = codes.get(feature['properties']['ADM0_A3'])
        if code is None:
            continue
        for polygon in polygons(feature['geometry']):
            outer = polygon[0]
            near = np.flatnonzero(
                (town_longitudes >= outer[:, 0].min()) & (town_longitudes <= outer[:, 0].max())
                & (town_latitudes >= outer[:, 1].min()) & (town_latitudes <= outer[:, 1].max())
            )
            found = {town_codes[i] for i in near[inside(outer, town_longitudes[near], town_latitudes[near])]}
            part = found.pop() if len(found) == 1 and code not in found else code
            for ring in polygon:
                simplified = steps(ring, COUNTRY_TOLERANCE)
                if simplified is not None:
                    areas.setdefault(part, []).append(simplified)
    return areas_file(b'MOA1', areas), len(areas), sum(len(ring) for parts in areas.values() for ring in parts)


def zones(path):
    archive = zipfile.ZipFile(path)
    (member,) = [name for name in archive.namelist() if name.endswith('.json')]
    areas = {}
    for feature in json.loads(archive.read(member))['features']:
        for ring in rings(feature['geometry']):
            simplified = steps(ring, ZONE_TOLERANCE)
            if simplified is not None:
                areas.setdefault(feature['properties']['tzid'], []).append(simplified)
    return areas_file(b'MOA1', areas), len(areas), sum(len(ring) for parts in areas.values() for ring in parts)


def simplified_chinese(path):
    """OpenCC's traditional-to-simplified character table: the first
    simplified form of each character."""
    table = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        fields = line.split()
        if len(fields) >= 2 and len(fields[0]) == 1:
            table[ord(fields[0])] = fields[1]
    return table


def town_rows(features, codes, simplified):
    rows = []
    for properties in features:
        code = properties.get('ISO_A2')
        if not valid(code):
            code = codes.get(properties.get('ADM0_A3'))
        if not valid(code):
            continue
        english = (properties.get('NAME_EN') or properties.get('NAME') or '').strip()
        if not english:
            continue
        chinese = (properties.get('NAME_ZH') or properties.get('NAME_ZHT') or english).strip().translate(simplified)
        german = (properties.get('NAME_DE') or english).strip()
        latitude = round(properties['LATITUDE'] * STEPS_PER_DEGREE)
        longitude = round(properties['LONGITUDE'] * STEPS_PER_DEGREE)
        rows.append((latitude, longitude, code.upper(), english, chinese, german))
    return sorted(set(rows))


def towns_file(rows):
    out = bytearray(b'MOT1' + struct.pack('<I', len(rows)))
    for latitude, longitude, code, english, chinese, german in rows:
        out += zigzag(latitude) + zigzag(longitude) + code.encode('ascii')
        out += text(english) + text(chinese) + text(german)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--sources', type=Path, default=Path.home() / '.cache' / 'moments-offline-places')
    parser.add_argument('--out', type=Path, default=OUT)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    country_features = json.loads(source(args.sources, 'ne_10m_admin_0_countries.geojson').read_text())['features']
    town_features = [feature['properties'] for feature in json.loads(source(args.sources, 'ne_10m_populated_places.geojson').read_text())['features']]
    codes = country_codes([feature['properties'] for feature in country_features])
    rows = town_rows(town_features, codes, simplified_chinese(source(args.sources, 'TSCharacters.txt')))

    data = towns_file(rows)
    (args.out / 'OfflineTowns.bin').write_bytes(data)
    print(f'OfflineTowns.bin: {len(rows)} towns, {len(data):,} bytes')

    located = (
        np.array([row[1] / STEPS_PER_DEGREE for row in rows]),
        np.array([row[0] / STEPS_PER_DEGREE for row in rows]),
        [row[2] for row in rows],
    )
    data, count, points = countries(country_features, codes, located)
    (args.out / 'OfflineCountries.bin').write_bytes(data)
    print(f'OfflineCountries.bin: {count} countries, {points} points, {len(data):,} bytes')

    data, count, points = zones(source(args.sources, 'timezones-1970.geojson.zip'))
    (args.out / 'OfflineTimeZones.bin').write_bytes(data)
    print(f'OfflineTimeZones.bin: {count} zones, {points} points, {len(data):,} bytes')


if __name__ == '__main__':
    main()
