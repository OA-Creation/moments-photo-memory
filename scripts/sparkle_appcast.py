#!/usr/bin/env python3
"""Sign a notarized Moments DMG for Sparkle and write the appcast.xml beside it.

    sparkle_appcast.py --app Moments.app --dmg Moments_macOS_arm64_X.Y.Z.dmg \\
        --tag vX.Y.Z --sign-update path/to/sign_update \\
        --notes docs/release-notes/X.Y.Z.md --repository OWNER/REPO \\
        --out appcast.xml [--require-key]
    sparkle_appcast.py --check-notes docs/release-notes/X.Y.Z.md

Run by .github/workflows/release-mac.yml after the DMG is notarized and
stapled (stapling changes the file, so it is signed last). The private
EdDSA key comes only from the environment variable SPARKLE_ED_PRIVATE_KEY
(the repository secret) and goes to Sparkle's own sign_update on standard
input, never on a command line, in a file or in the log.

Before writing anything it checks that the tag is the app's version
(vCFBundleShortVersionString), that the build number is a whole number,
and that the new signature verifies against the SUPublicEDKey inside the
app, the key every installed copy checks updates with. A secret that does
not match that key would ship updates nobody can install, so it stops.

The appcast holds one item: GitHub's releases/latest/download/appcast.xml
always serves the newest published release's file, and never a draft's or a
pre-release's. The release notes are docs/release-notes/<version>.md, split
into its Chinese, English and German sections; Sparkle shows the one in the
person's language (xml:lang), English when none matches. German is required
from 1.2.0; earlier notes have none and German readers get the English.

With --require-key (a release is being made) a missing secret, or release
notes that are missing or lack a language, is an error. Without it (a build-only
run) a missing secret writes nothing and missing notes write the appcast
without them, each with a warning, so a build of a commit whose notes are
not written yet still finishes.

--check-notes only checks a release's notes; the workflow's Linux validate
job runs it before the Mac build starts.
"""
import argparse
import base64
import hashlib
import html
import os
import plistlib
import re
import subprocess
import sys
from email.utils import formatdate
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

KEY_ENV = "SPARKLE_ED_PRIVATE_KEY"
# Heading in the notes -> appcast language, English first (Sparkle's fallback).
HEADINGS = {"## English": "en", "## 中文": "zh-Hans", "## Deutsch": "de"}
# The first release whose notes must have German.
GERMAN_SINCE = (1, 2, 0)
TAG_PATTERN = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


class AppcastError(Exception):
    """A readable reason the appcast cannot be made."""


# --- Ed25519 (RFC 8032, section 6), only to check sign_update's result -------

_P = 2**255 - 19
_D = -121665 * pow(121666, _P - 2, _P) % _P
_Q = 2**252 + 27742317777372353535851937790883648493
_SQRT_M1 = pow(2, (_P - 1) // 4, _P)


def _add(a, b):
    x = (a[1] - a[0]) * (b[1] - b[0]) % _P
    y = (a[1] + a[0]) * (b[1] + b[0]) % _P
    c = 2 * a[3] * b[3] * _D % _P
    dd = 2 * a[2] * b[2] % _P
    e, f, g, h = y - x, dd - c, dd + c, y + x
    return (e * f, g * h, f * g, e * h)


def _mul(s, point):
    result = (0, 1, 1, 0)
    while s > 0:
        if s & 1:
            result = _add(result, point)
        point = _add(point, point)
        s >>= 1
    return result


def _equal(a, b):
    return (a[0] * b[2] - b[0] * a[2]) % _P == 0 and (a[1] * b[2] - b[1] * a[2]) % _P == 0


def _recover_x(y, sign):
    if y >= _P:
        return None
    x2 = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P)
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_P + 3) // 8, _P)
    if (x * x - x2) % _P != 0:
        x = x * _SQRT_M1 % _P
    if (x * x - x2) % _P != 0:
        return None
    if (x & 1) != sign:
        x = _P - x
    return x


_GY = 4 * pow(5, _P - 2, _P) % _P
_GX = _recover_x(_GY, 0)
_G = (_GX, _GY, 1, _GX * _GY % _P)


def _compress(point):
    zinv = pow(point[2], _P - 2, _P)
    x, y = point[0] * zinv % _P, point[1] * zinv % _P
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def _decompress(data):
    if len(data) != 32:
        return None
    y = int.from_bytes(data, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    x = _recover_x(y, sign)
    return None if x is None else (x, y, 1, x * y % _P)


def _hash_mod_q(data):
    return int.from_bytes(hashlib.sha512(data).digest(), "little") % _Q


def ed25519_public_key(seed):
    """The public key of a 32-byte seed (what generate_keys stores)."""
    digest = hashlib.sha512(seed).digest()
    a = int.from_bytes(digest[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return _compress(_mul(a, _G))


def ed25519_sign(seed, message):
    """Only for tests: a synthetic key signing synthetic data."""
    digest = hashlib.sha512(seed).digest()
    a = int.from_bytes(digest[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    public = _compress(_mul(a, _G))
    r = _hash_mod_q(digest[32:] + message)
    big_r = _compress(_mul(r, _G))
    s = (r + _hash_mod_q(big_r + public + message) * a) % _Q
    return big_r + int.to_bytes(s, 32, "little")


def ed25519_verify(public, message, signature):
    if len(public) != 32 or len(signature) != 64:
        return False
    a = _decompress(public)
    r = _decompress(signature[:32])
    if a is None or r is None:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= _Q:
        return False
    h = _hash_mod_q(signature[:32] + public + message)
    return _equal(_mul(s, _G), _add(r, _mul(h, a)))


# --- Reading the app and the notes -------------------------------------------

def read_app(app):
    plist = Path(app) / "Contents" / "Info.plist"
    try:
        with open(plist, "rb") as handle:
            info = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException) as error:
        raise AppcastError(f"Cannot read {plist}: {error}")
    missing = [key for key in ("CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion", "SUPublicEDKey", "SUFeedURL") if not info.get(key)]
    if missing:
        raise AppcastError(f"{plist} has no {', '.join(missing)}.")
    return info


def check_tag(tag, info):
    version = info["CFBundleShortVersionString"]
    if not TAG_PATTERN.match(tag):
        raise AppcastError(f"The release tag must be a stable vX.Y.Z tag; got '{tag}'.")
    if tag != f"v{version}":
        raise AppcastError(f"The release tag {tag} does not match the app's version {version} (CFBundleShortVersionString).")
    if not re.fullmatch(r"[1-9][0-9]*", str(info["CFBundleVersion"])):
        raise AppcastError(f"The build number must be a whole number for Sparkle to compare; got '{info['CFBundleVersion']}'.")


def check_feed(info, repository):
    """The app reads its updates where this release's appcast.xml will be."""
    expected = f"https://github.com/{repository}/releases/latest/download/appcast.xml"
    if info["SUFeedURL"] != expected:
        raise AppcastError(f"SUFeedURL in the app is {info['SUFeedURL']}, not {expected}: installed copies would never read this appcast.")


def public_key_of(info):
    try:
        key = base64.b64decode(info["SUPublicEDKey"], validate=True)
    except ValueError:
        key = b""
    if len(key) != 32:
        raise AppcastError("SUPublicEDKey in the app is not a base64 Ed25519 public key (32 bytes).")
    return key


def _inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    return text


def markdown_to_html(markdown):
    """The little Markdown the release notes use: headings, bullets, bold, code."""
    out, items = [], []

    def flush():
        if items:
            out.append("<ul>" + "".join(f"<li>{item}</li>" for item in items) + "</ul>")
            items.clear()

    for raw in markdown.splitlines():
        line = raw.strip()
        if not line or line == "---":
            flush()
            continue
        if line.startswith("- ") or line.startswith("* "):
            items.append(_inline(line[2:].strip()))
            continue
        flush()
        heading = re.match(r"^(#{1,6})\s+(.*)$", line)
        if heading:
            level = min(len(heading.group(1)) + 1, 6)
            out.append(f"<h{level}>{_inline(heading.group(2))}</h{level}>")
        else:
            out.append(f"<p>{_inline(line)}</p>")
    flush()
    return "\n".join(out)


def read_notes(path):
    """A release's notes, as one HTML text per language; an error says what is missing."""
    path = Path(path)
    if not path.is_file():
        raise AppcastError(f"No release notes at {path}; every release that updates people needs them "
                           "(a '## 中文', a '## English' and a '## Deutsch' section).")
    return split_notes(path.read_text(encoding="utf-8"), path)


def needs_german(path):
    """Notes are named <version>.md; anything else is held to today's rule."""
    version = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", Path(path).stem)
    return version is None or tuple(map(int, version.groups())) >= GERMAN_SINCE


def split_notes(text, path="the release notes"):
    """{'en': ..., 'zh-Hans': ..., 'de': ...} from the sections under HEADINGS."""
    sections, current = {}, None
    for line in text.splitlines():
        language = HEADINGS.get(line.strip())
        if language:
            current = language
            sections[current] = []
        elif current:
            sections[current].append(line)
    required = ["## 中文", "## English"] + (["## Deutsch"] if needs_german(path) else [])
    if any(HEADINGS[heading] not in sections for heading in required):
        names = " and ".join(f"a '{heading}'" for heading in required)
        raise AppcastError(f"{path} needs {names} section, headed exactly so.")
    result = {}
    for language in HEADINGS.values():
        if language not in sections:
            continue
        body = "\n".join(sections[language]).strip()
        if not body:
            raise AppcastError(f"The {language} section of {path} is empty.")
        result[language] = markdown_to_html(body)
    return result


# --- Signing and writing -------------------------------------------------------

def sign(sign_update, dmg, private_key):
    """Sparkle's sign_update, with the key on standard input only."""
    try:
        result = subprocess.run(
            [str(sign_update), "--ed-key-file", "-", "-p", str(dmg)],
            input=private_key.strip() + "\n",
            capture_output=True,
            text=True,
            check=False,
            # The key goes in on standard input only, not in sign_update's environment.
            env={name: value for name, value in os.environ.items() if name != KEY_ENV},
        )
    except OSError as error:
        raise AppcastError(f"Cannot run sign_update ({sign_update}): {error}")
    if result.returncode != 0:
        # sign_update never prints the key; its own message says what failed.
        raise AppcastError(f"sign_update failed ({result.returncode}): {(result.stdout + result.stderr).strip()}")
    signature = result.stdout.strip()
    try:
        raw = base64.b64decode(signature, validate=True)
    except ValueError:
        raw = b""
    if len(raw) != 64:
        raise AppcastError("sign_update did not print an EdDSA signature.")
    return signature, raw


def build_appcast(*, info, url, length, signature, notes, published):
    version = info["CFBundleShortVersionString"]
    build = str(info["CFBundleVersion"])
    minimum = info["LSMinimumSystemVersion"]
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">',
        "  <channel>",
        "    <title>Moments</title>",
        "    <item>",
        f"      <title>{escape(version)}</title>",
        f"      <pubDate>{escape(published)}</pubDate>",
        f"      <sparkle:version>{escape(build)}</sparkle:version>",
        f"      <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>",
        f"      <sparkle:minimumSystemVersion>{escape(minimum)}</sparkle:minimumSystemVersion>",
    ]
    # English first: Sparkle falls back to it for a language with no notes.
    for language, body in (notes or {}).items():
        lines.append(f'      <description sparkle:format="html" xml:lang="{language}"><![CDATA[{body}]]></description>')
    lines += [
        f"      <enclosure url={quoteattr(url)} length=\"{length}\" type=\"application/octet-stream\" sparkle:edSignature={quoteattr(signature)}/>",
        "    </item>",
        "  </channel>",
        "</rss>",
        "",
    ]
    return "\n".join(lines)


def make_appcast(args, environ):
    private_key = environ.get(KEY_ENV, "")
    if not private_key.strip():
        message = (
            f"The repository secret {KEY_ENV} is not set, so the update cannot be signed and "
            "installed copies of Moments would never be offered this version. "
            f"Add it once from the Mac that holds the key (see the PR that added Sparkle): "
            f"security find-generic-password -s https://sparkle-project.org -a ed25519 -w | "
            f"gh secret set {KEY_ENV} -R <owner>/<repo>"
        )
        if args.require_key:
            raise AppcastError(message)
        print(f"::warning::{message} This run makes no release, so no appcast is written.")
        return None

    info = read_app(args.app)
    check_tag(args.tag, info)
    public = public_key_of(info)
    dmg = Path(args.dmg)
    if not dmg.is_file():
        raise AppcastError(f"No DMG at {dmg}.")
    check_feed(info, args.repository)
    try:
        notes = read_notes(args.notes)
    except AppcastError as error:
        if args.require_key:
            raise
        print(f"::warning::{error} This run makes no release, so the appcast goes without notes.")
        notes = None

    signature, raw = sign(args.sign_update, dmg, private_key)
    data = dmg.read_bytes()
    if not ed25519_verify(public, data, raw):
        raise AppcastError(
            f"The signature made with {KEY_ENV} does not verify against SUPublicEDKey in the app. "
            "The secret is not the private half of the key the app ships with; "
            "installed copies would refuse this update."
        )

    url = f"https://github.com/{args.repository}/releases/download/{args.tag}/{dmg.name}"
    appcast = build_appcast(
        info=info,
        url=url,
        length=len(data),
        signature=signature,
        notes=notes,
        published=args.published or formatdate(usegmt=True),
    )
    Path(args.out).write_text(appcast, encoding="utf-8")
    print(f"Wrote {args.out}: Moments {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}), "
          f"{len(data)} bytes, EdDSA signature verified against the app's SUPublicEDKey.")
    return Path(args.out)


def parse(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--app", required=True, help="the exported Moments.app (its Info.plist)")
    parser.add_argument("--dmg", required=True, help="the notarized, stapled DMG")
    parser.add_argument("--tag", required=True, help="the release tag, vX.Y.Z")
    parser.add_argument("--sign-update", required=True, help="Sparkle's sign_update tool")
    parser.add_argument("--notes", required=True, help="docs/release-notes/<version>.md")
    parser.add_argument("--repository", required=True, help="OWNER/REPO the release lives in")
    parser.add_argument("--out", required=True, help="where to write appcast.xml")
    parser.add_argument("--published", help="RFC 2822 date (default: now)")
    parser.add_argument("--require-key", action="store_true",
                        help="a release is being made: a missing secret or missing notes is an error")
    return parser.parse_args(argv)


def main(argv=None, environ=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["--check-notes"]:
        if len(argv) != 2:
            print("usage: sparkle_appcast.py --check-notes docs/release-notes/X.Y.Z.md", file=sys.stderr)
            return 2
        try:
            notes = read_notes(argv[1])
        except AppcastError as error:
            print(f"::error::{error}", file=sys.stderr)
            return 1
        print(f"Release notes {argv[1]} have these languages: {', '.join(notes)}.")
        return 0
    args = parse(argv)
    try:
        make_appcast(args, os.environ if environ is None else environ)
    except AppcastError as error:
        print(f"::error::{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
