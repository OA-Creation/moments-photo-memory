#!/usr/bin/env python3
"""Build the offline place data the app ships for naming places Apple's
geocoder cannot: country outlines, towns and time-zone outlines.

    build_offline_places.py [--sources DIR] [--out DIR]

Downloads the pinned public sources into --sources (default: a cache folder
outside the repository), checks their SHA-256, simplifies the outlines and
writes three files into --out (default: the app's Resources folder):

- OfflineCountries.bin: Natural Earth 1:10m admin-0 countries (public
  domain), by ISO 3166-1 alpha-2 code, simplified to 0.005 degrees.
- OfflineTowns.bin: Natural Earth 1:10m populated places (public domain),
  with their English, Chinese and German names.
- OfflineTimeZones.bin: timezone-boundary-builder's zones since 1970 (ODbL,
  built from OpenStreetMap data), by tz identifier, simplified to 0.01
  degrees.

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
}
STEPS_PER_DEGREE = 10_000
COUNTRY_TOLERANCE = 0.005
ZONE_TOLERANCE = 0.01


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


def rings(geometry):
    polygons = geometry['coordinates'] if geometry['type'] == 'MultiPolygon' else [geometry['coordinates']]
    for polygon in polygons:
        for ring in polygon:
            yield np.asarray(ring, dtype=np.float64)[:, :2]


def steps(ring, tolerance):
    """The simplified ring as (latitude, longitude) steps, or None when it
    shrinks below a triangle."""
    simplified = simplify(ring, tolerance)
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


def countries(path):
    areas = {}
    for feature in json.loads(path.read_text())['features']:
        properties = feature['properties']
        code = properties.get('ISO_A2_EH') or properties.get('ISO_A2')
        # Disputed and leased areas carry no code; a point there falls back
        # to its nearest town.
        if not code or len(code) != 2 or not code.isalpha():
            continue
        for ring in rings(feature['geometry']):
            simplified = steps(ring, COUNTRY_TOLERANCE)
            if simplified is not None:
                areas.setdefault(code.upper(), []).append(simplified)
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


def towns(path):
    rows = []
    for feature in json.loads(path.read_text())['features']:
        properties = feature['properties']
        code = properties.get('ISO_A2') or ''
        if len(code) != 2 or not code.isalpha():
            continue
        english = (properties.get('NAME_EN') or properties.get('NAME') or '').strip()
        if not english:
            continue
        chinese = (properties.get('NAME_ZH') or properties.get('NAME_ZHT') or english).strip()
        german = (properties.get('NAME_DE') or english).strip()
        latitude = round(properties['LATITUDE'] * STEPS_PER_DEGREE)
        longitude = round(properties['LONGITUDE'] * STEPS_PER_DEGREE)
        rows.append((latitude, longitude, code.upper(), english, chinese, german))
    rows = sorted(set(rows))
    out = bytearray(b'MOT1' + struct.pack('<I', len(rows)))
    for latitude, longitude, code, english, chinese, german in rows:
        out += zigzag(latitude) + zigzag(longitude) + code.encode('ascii')
        out += text(english) + text(chinese) + text(german)
    return bytes(out), len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--sources', type=Path, default=Path.home() / '.cache' / 'moments-offline-places')
    parser.add_argument('--out', type=Path, default=OUT)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    data, count, points = countries(source(args.sources, 'ne_10m_admin_0_countries.geojson'))
    (args.out / 'OfflineCountries.bin').write_bytes(data)
    print(f'OfflineCountries.bin: {count} countries, {points} points, {len(data):,} bytes')

    data, count = towns(source(args.sources, 'ne_10m_populated_places.geojson'))
    (args.out / 'OfflineTowns.bin').write_bytes(data)
    print(f'OfflineTowns.bin: {count} towns, {len(data):,} bytes')

    data, count, points = zones(source(args.sources, 'timezones-1970.geojson.zip'))
    (args.out / 'OfflineTimeZones.bin').write_bytes(data)
    print(f'OfflineTimeZones.bin: {count} zones, {points} points, {len(data):,} bytes')


if __name__ == '__main__':
    main()
