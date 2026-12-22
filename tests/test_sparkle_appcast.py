"""The Sparkle appcast step of the Mac release (scripts/sparkle_appcast.py).

Everything here is synthetic: a made-up key, a stand-in app and DMG, and a
stand-in sign_update that signs with the same RFC 8032 maths. Sparkle's real
sign_update is run on the hosted Mac by release-mac.yml.
"""
import base64
import importlib.util
import os
import plistlib
import re
import sys
import tempfile
import textwrap
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "sparkle_appcast.py"
WORKFLOW = ROOT / ".github" / "workflows" / "release-mac.yml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
XML_LANG = "{http://www.w3.org/XML/1998/namespace}lang"

spec = importlib.util.spec_from_file_location("sparkle_appcast", SCRIPT)
appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(appcast)

# Synthetic keys, made up for these tests only.
SEED = bytes(range(32))
OTHER_SEED = bytes(range(32, 64))
PRIVATE = base64.b64encode(SEED).decode()
PUBLIC = base64.b64encode(appcast.ed25519_public_key(SEED)).decode()

NOTES = textwrap.dedent("""\
    # Moments 1.1.0

    ## 中文

    **Mac 版**
    - 新增内置更新：以前要自己下载新版；现在 Moments 会提示有新版本。

    ---

    ## English

    **Mac**
    - Built-in updates: you used to download each version yourself; now Moments tells you when one is out.
    """)


GERMAN = textwrap.dedent("""\

    ---

    ## Deutsch

    **Mac**
    - Eingebaute Updates: Jetzt sagt dir Moments Bescheid.
    """)


class Ed25519Tests(unittest.TestCase):
    def test_rfc8032_test_vector_1(self):
        seed = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
        public = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
        signature = bytes.fromhex(
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
            "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
        )
        self.assertEqual(appcast.ed25519_public_key(seed), public)
        self.assertEqual(appcast.ed25519_sign(seed, b""), signature)
        self.assertTrue(appcast.ed25519_verify(public, b"", signature))
        self.assertFalse(appcast.ed25519_verify(public, b"x", signature))


class AppcastStepTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.app = base / "Moments.app"
        (self.app / "Contents").mkdir(parents=True)
        self.write_info()
        self.dmg = base / "Moments_macOS_arm64_1.1.0.dmg"
        self.dmg.write_bytes(b"synthetic dmg " * 1000)
        self.notes = base / "1.1.0.md"
        self.notes.write_text(NOTES, encoding="utf-8")
        self.out = base / "appcast.xml"
        self.argv_log = base / "sign_update.argv"
        self.sign_update = base / "sign_update"
        self.sign_update.write_text(textwrap.dedent(f"""\
            #!{sys.executable}
            import base64, importlib.util, os, sys
            assert "SPARKLE_ED_PRIVATE_KEY" not in os.environ, "the key reached sign_update's environment"
            spec = importlib.util.spec_from_file_location("s", {str(SCRIPT)!r})
            s = importlib.util.module_from_spec(spec); spec.loader.exec_module(s)
            open({str(self.argv_log)!r}, "w").write(repr(sys.argv))
            assert sys.argv[1:4] == ["--ed-key-file", "-", "-p"], sys.argv
            seed = base64.b64decode(sys.stdin.read().strip())
            data = open(sys.argv[4], "rb").read()
            print(base64.b64encode(s.ed25519_sign(seed, data)).decode())
            """), encoding="utf-8")
        self.sign_update.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def write_info(self, version="1.1.0", build="345", public=PUBLIC):
        info = {
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "LSMinimumSystemVersion": "15.0",
            "SUPublicEDKey": public,
            "SUFeedURL": "https://github.com/OA-Creation/moments-photo-memory/releases/latest/download/appcast.xml",
        }
        with open(self.app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump(info, handle)

    def run_step(self, tag="v1.1.0", key=PRIVATE, require=True):
        argv = [
            "--app", str(self.app), "--dmg", str(self.dmg), "--tag", tag,
            "--sign-update", str(self.sign_update), "--notes", str(self.notes),
            "--repository", "OA-Creation/moments-photo-memory", "--out", str(self.out),
            "--published", "Sat, 12 Dec 2026 08:00:00 GMT",
        ]
        if require:
            argv.append("--require-key")
        environ = {} if key is None else {"SPARKLE_ED_PRIVATE_KEY": key}
        from contextlib import redirect_stderr, redirect_stdout
        import io
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = appcast.main(argv, environ)
        return code, out.getvalue() + err.getvalue()

    # --- the secret -----------------------------------------------------------

    def test_a_release_without_the_secret_fails_with_a_readable_error(self):
        for key in (None, "", "  \n"):
            with self.subTest(key=key):
                code, output = self.run_step(key=key)
                self.assertEqual(code, 1)
                self.assertIn("::error::", output)
                self.assertIn("SPARKLE_ED_PRIVATE_KEY is not set", output)
                self.assertIn("gh secret set SPARKLE_ED_PRIVATE_KEY", output)
                self.assertFalse(self.out.exists())

    def test_a_build_only_run_without_the_secret_warns_and_writes_nothing(self):
        code, output = self.run_step(key=None, require=False)
        self.assertEqual(code, 0)
        self.assertIn("::warning::", output)
        self.assertFalse(self.out.exists())

    def test_a_secret_that_is_not_the_apps_key_stops_the_release(self):
        other = base64.b64encode(OTHER_SEED).decode()
        code, output = self.run_step(key=other)
        self.assertEqual(code, 1)
        self.assertIn("does not verify against SUPublicEDKey", output)
        self.assertFalse(self.out.exists())

    def test_the_key_goes_only_to_standard_input_and_is_never_printed(self):
        # In the workflow the key is in the step's environment; sign_update
        # must not inherit it there either.
        with mock.patch.dict(os.environ, {"SPARKLE_ED_PRIVATE_KEY": PRIVATE}):
            code, output = self.run_step()
        self.assertEqual(code, 0, output)
        self.assertNotIn(PRIVATE, output)
        self.assertNotIn(PRIVATE, self.argv_log.read_text())
        self.assertNotIn(PRIVATE, self.out.read_text(encoding="utf-8"))

    # --- the tag and the version ----------------------------------------------

    def test_the_tag_must_be_the_apps_version(self):
        code, output = self.run_step(tag="v1.2.0")
        self.assertEqual(code, 1)
        self.assertIn("does not match the app's version 1.1.0", output)
        self.assertFalse(self.out.exists())

    def test_only_stable_tags_make_an_appcast(self):
        for tag in ("1.1.0", "v1.1", "v1.1.0-beta.1", "v01.1.0"):
            with self.subTest(tag=tag):
                code, output = self.run_step(tag=tag)
                self.assertEqual(code, 1)
                self.assertIn("stable vX.Y.Z", output)

    def test_the_build_number_must_be_a_whole_number(self):
        self.write_info(build="1.0")
        code, output = self.run_step()
        self.assertEqual(code, 1)
        self.assertIn("build number", output)

    def test_release_notes_need_both_languages(self):
        self.notes.write_text("# Moments 1.1.0\n\n## 中文\n- 新版本。\n", encoding="utf-8")
        code, output = self.run_step()
        self.assertEqual(code, 1)
        self.assertIn("'## English'", output)
        self.assertFalse(self.out.exists())

    def test_a_release_without_notes_fails(self):
        self.notes.unlink()
        code, output = self.run_step()
        self.assertEqual(code, 1)
        self.assertIn("No release notes at", output)
        self.assertFalse(self.out.exists())

    def test_a_build_only_run_without_notes_still_writes_a_signed_appcast(self):
        for text in (None, "# Moments 1.1.0\n\n## 中文说明\n新版本。\n"):
            with self.subTest(notes=text):
                if text is None:
                    self.notes.unlink(missing_ok=True)
                else:
                    self.notes.write_text(text, encoding="utf-8")
                code, output = self.run_step(require=False)
                self.assertEqual(code, 0, output)
                self.assertIn("::warning::", output)
                item = ET.parse(self.out).getroot().find("./channel/item")
                self.assertEqual(item.findall("description"), [])
                self.assertIsNotNone(item.find("enclosure").get(f"{SPARKLE}edSignature"))

    def test_check_notes_is_what_the_validate_job_runs(self):
        from contextlib import redirect_stderr, redirect_stdout
        import io
        cases = (
            (NOTES, 0, "these languages: en, zh-Hans"),
            (NOTES + GERMAN, 0, "these languages: en, zh-Hans, de"),
            ("# Moments 1.1.0\n\n## 中文\n新版本。\n", 1, "'## English'"),
            ("# Moments 1.1.0\n\n## 中文\n\n## English\nNew.\n", 1, "zh-Hans section"),
            (NOTES + "\n## Deutsch\n", 1, "de section"),
            (None, 1, "No release notes"),
        )
        for text, expected, message in cases:
            with self.subTest(notes=text):
                if text is None:
                    self.notes.unlink(missing_ok=True)
                else:
                    self.notes.write_text(text, encoding="utf-8")
                out, err = io.StringIO(), io.StringIO()
                with redirect_stdout(out), redirect_stderr(err):
                    code = appcast.main(["--check-notes", str(self.notes)], {})
                self.assertEqual(code, expected)
                self.assertIn(message, out.getvalue() + err.getvalue())

    def test_the_feed_must_be_this_repositorys_latest_appcast(self):
        info_path = self.app / "Contents" / "Info.plist"
        with open(info_path, "rb") as handle:
            info = plistlib.load(handle)
        info["SUFeedURL"] = "https://github.com/someone/else/releases/latest/download/appcast.xml"
        with open(info_path, "wb") as handle:
            plistlib.dump(info, handle)
        code, output = self.run_step()
        self.assertEqual(code, 1)
        self.assertIn("SUFeedURL", output)
        self.assertFalse(self.out.exists())

    # --- the appcast ------------------------------------------------------------

    def test_writes_one_signed_item_for_the_release(self):
        code, output = self.run_step()
        self.assertEqual(code, 0, output)
        root = ET.parse(self.out).getroot()
        items = root.findall("./channel/item")
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertEqual(item.findtext(f"{SPARKLE}version"), "345")
        self.assertEqual(item.findtext(f"{SPARKLE}shortVersionString"), "1.1.0")
        self.assertEqual(item.findtext(f"{SPARKLE}minimumSystemVersion"), "15.0")
        enclosure = item.find("enclosure")
        self.assertEqual(
            enclosure.get("url"),
            "https://github.com/OA-Creation/moments-photo-memory/releases/download/v1.1.0/Moments_macOS_arm64_1.1.0.dmg",
        )
        self.assertEqual(int(enclosure.get("length")), self.dmg.stat().st_size)
        signature = base64.b64decode(enclosure.get(f"{SPARKLE}edSignature"))
        self.assertTrue(appcast.ed25519_verify(base64.b64decode(PUBLIC), self.dmg.read_bytes(), signature))

    def test_release_notes_come_in_each_language(self):
        code, output = self.run_step()
        self.assertEqual(code, 0, output)
        item = ET.parse(self.out).getroot().find("./channel/item")
        notes = {d.get(XML_LANG): d.text for d in item.findall("description")}
        self.assertEqual(set(notes), {"en", "zh-Hans"})
        for description in item.findall("description"):
            self.assertEqual(description.get(f"{SPARKLE}format"), "html")
        self.assertIn("<li>新增内置更新", notes["zh-Hans"])
        self.assertNotIn("Built-in updates", notes["zh-Hans"])
        self.assertIn("<strong>Mac</strong>", notes["en"])
        self.assertNotIn("新增", notes["en"])


    def description_languages(self):
        item = ET.parse(self.out).getroot().find("./channel/item")
        return [d.get(XML_LANG) for d in item.findall("description")]

    def test_german_notes_get_their_own_description_after_english(self):
        self.notes.write_text(NOTES + GERMAN, encoding="utf-8")
        code, output = self.run_step()
        self.assertEqual(code, 0, output)
        # English stays first: Sparkle shows it when no language matches.
        self.assertEqual(self.description_languages(), ["en", "zh-Hans", "de"])
        item = ET.parse(self.out).getroot().find("./channel/item")
        notes = {d.get(XML_LANG): d.text for d in item.findall("description")}
        self.assertIn("Eingebaute Updates", notes["de"])
        self.assertNotIn("Eingebaute", notes["en"])
        self.assertNotIn("Built-in", notes["de"])

    def test_earlier_notes_without_german_fall_back_to_english(self):
        code, output = self.run_step()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.description_languages(), ["en", "zh-Hans"])

    def test_from_1_2_0_the_notes_must_have_german(self):
        for name, ok in (("1.1.9.md", True), ("1.2.0.md", False), ("2.0.0.md", False), ("notes.md", False)):
            with self.subTest(name=name):
                if ok:
                    self.assertNotIn("de", appcast.split_notes(NOTES, name))
                else:
                    with self.assertRaisesRegex(appcast.AppcastError, "'## Deutsch'"):
                        appcast.split_notes(NOTES, name)
                    self.assertIn("de", appcast.split_notes(NOTES + GERMAN, name))

    def test_every_note_in_the_repository_has_its_languages(self):
        # Before a merge, not at the tag: the TestFlight upload never reads the notes.
        paths = sorted((ROOT / "docs" / "release-notes").glob("*.md"))
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(notes=path.name):
                # 0.11.0 to 1.1.1 predate the German section.
                expected = {"en", "zh-Hans", "de"} if appcast.needs_german(path) else {"en", "zh-Hans"}
                self.assertEqual(set(appcast.read_notes(path)), expected)


class ReleaseWorkflowWiringTests(unittest.TestCase):
    def setUp(self):
        self.workflow = WORKFLOW.read_text(encoding="utf-8")

    def step(self, name):
        start = self.workflow.index(f"- name: {name}\n")
        end = self.workflow.find("\n      - ", start + 1)
        return self.workflow[start:] if end < 0 else self.workflow[start:end]

    def test_validate_requires_the_secret_for_every_release(self):
        validate = self.workflow.split("\n  release:\n", 1)[0]
        # Only whether the secret is set reaches the Linux job, never the key.
        self.assertIn("HAS_SPARKLE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY != '' }}", validate)
        self.assertNotIn("SPARKLE_ED_PRIVATE_KEY: ${{", validate)
        self.assertRegex(
            validate,
            r'if \[\[ "\$create_release" == "true" \]\]; then\n\s+\[\[ "\$\{HAS_SPARKLE_KEY:-false\}" == "true" \]\] \|\| missing\+=',
        )
        # The notes are checked there too, before the Mac build, and only for a release.
        self.assertRegex(
            validate,
            r'if \[\[ "\$create_release" == "true" \]\]; then\n\s+python3 scripts/sparkle_appcast.py --check-notes "docs/release-notes/\$\{mac_version\}.md"',
        )

    def test_the_appcast_is_made_after_notarizing_and_stapling(self):
        order = [
            "- name: Notarize and staple DMG",
            "- name: Sign the update and write appcast.xml",
            "- name: Create or update GitHub Release",
        ]
        positions = [self.workflow.index(name) for name in order]
        self.assertEqual(positions, sorted(positions))
        step = self.step("Sign the update and write appcast.xml")
        self.assertIn("SPARKLE_ED_PRIVATE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY }}", step)
        self.assertIn("python3 scripts/sparkle_appcast.py", step)
        self.assertIn("--require-key", step)
        self.assertIn('if [[ "$CREATE_RELEASE" == "true" ]]', step)
        # The key never goes on a command line or into a file in the workflow.
        self.assertNotIn("echo \"$SPARKLE_ED_PRIVATE_KEY\"", self.workflow)
        self.assertNotIn("--ed-key-file", self.workflow)
        self.assertNotIn("generate_keys -x", self.workflow)

    def test_the_appcast_goes_up_with_the_dmg_to_the_same_release(self):
        step = self.step("Create or update GitHub Release")
        self.assertIn('appcast_path="$RELEASE_STAGE/appcast.xml"', step)
        self.assertIn('gh release upload "$RELEASE_TAG" "$dmg_path" "$sha_path" "$appcast_path" --clobber', step)
        self.assertIn('"$dmg_path" "$sha_path" "$appcast_path"', step)
        # New releases start as drafts; latest/download never serves a draft.
        self.assertIn("--draft", step)

    def test_every_sparkle_part_must_carry_developer_id_runtime_and_timestamp(self):
        step = self.step("Verify signature, entitlements, icon, archs and Date symbols")
        self.assertIn("for part in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app", step)
        loop = step.split("for part in XPCServices", 1)[1].split("done", 1)[0]
        for check in ("'^Authority=Developer ID Application'", "'flags=.*runtime'", "'^Timestamp='"):
            self.assertIn(check, loop)
        for key in ("SUFeedURL", "SUPublicEDKey"):
            self.assertIn(key, step)
        # The export signs Sparkle; nothing re-signs it by hand or with --deep.
        self.assertNotRegex(self.workflow, r"codesign --force[^\n]*--deep")
        self.assertNotIn("Sparkle.framework/Versions/B/XPCServices/Installer.xpc\"", self.workflow)


class SparkleWiringTests(unittest.TestCase):
    def test_sparkle_is_pinned_and_linked_into_the_mac_app_only(self):
        project = (ROOT / "macos" / "project.yml").read_text(encoding="utf-8")
        # Pinned by commit, with the release it is beside it: a tag can be moved,
        # and this code gets the key that signs updates.
        package = re.search(r"\n  Sparkle:\n    url: (\S+)\n    revision: ([0-9a-f]{40}) # (\S+)\n", project)
        self.assertIsNotNone(package, "Sparkle must be pinned with revision: <commit> # <version>")
        self.assertEqual(package.group(1), "https://github.com/sparkle-project/Sparkle")
        self.assertRegex(package.group(3), r"^\d+\.\d+\.\d+$")
        # The comment above says how to check the commit against the tag.
        self.assertIn(f"refs/tags/{package.group(3)}", project)
        self.assertIn(package.group(2)[:7], project.split("\n  Sparkle:\n", 1)[0])
        targets = "\n" + project.split("\ntargets:\n", 1)[1]
        mac = targets.split("\n  Moments:\n", 1)[1].split("\n  MomentsTests:\n", 1)[0]
        self.assertIn("- package: Sparkle", mac)
        rest = targets.replace(mac, "")
        self.assertNotIn("Sparkle", rest, "Only the Mac app links Sparkle; the iPhone app updates through TestFlight")
        shared = (ROOT / "macos" / "MomentsPhone-shared.yml").read_text(encoding="utf-8")
        self.assertNotIn("Sparkle", shared)
        self.assertNotIn("AppUpdates.swift", (ROOT / "macos" / "ios-shared-sources.txt").read_text(encoding="utf-8"))

    def test_info_plist_names_the_feed_key_and_automatic_checks(self):
        with open(ROOT / "macos" / "Config" / "Moments-Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(
            info["SUFeedURL"],
            "https://github.com/OA-Creation/moments-photo-memory/releases/latest/download/appcast.xml",
        )
        self.assertEqual(len(base64.b64decode(info["SUPublicEDKey"], validate=True)), 32)
        self.assertIs(info["SUEnableAutomaticChecks"], True)
        # Sparkle's own interval (a day), no system profile, no silent installs.
        for key in ("SUScheduledCheckInterval", "SUEnableSystemProfiling", "SUAutomaticallyUpdate", "SUAllowsAutomaticUpdates"):
            self.assertNotIn(key, info)
        with open(ROOT / "macos" / "Config" / "MomentsPhone-Info.plist", "rb") as handle:
            phone = plistlib.load(handle)
        self.assertFalse([key for key in phone if key.startswith("SU")])


if __name__ == "__main__":
    unittest.main()
