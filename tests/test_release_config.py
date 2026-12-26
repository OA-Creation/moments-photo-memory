"""Release identity, entitlements and the Developer ID release script.

The Mac build itself runs on the hosted runner; these checks cover what a
Linux sandbox can see: the committed configuration and the script's plan
(--dry-run prints the commands instead of running them).
"""
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MACOS = ROOT / "macos"
SCRIPT = ROOT / "scripts" / "release_mac.sh"
BUNDLE_ID = "com.momentsphotomemory.Moments"
CONTAINER = "iCloud.com.momentsphotomemory.Moments"


def xcconfig(name):
    values = {}
    for line in (MACOS / "Config" / name).read_text(encoding="utf-8").splitlines():
        line = line.split("//", 1)[0].strip()
        if "=" in line and not line.startswith("#"):
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip()
    return values


class ReleaseConfigurationTests(unittest.TestCase):
    def test_signing_config_names_the_final_identity_and_stays_unsigned(self):
        values = xcconfig("Signing.xcconfig")
        self.assertEqual(values["MOMENTS_BUNDLE_ID"], BUNDLE_ID)
        self.assertEqual(values["MOMENTS_ICLOUD_CONTAINER"], CONTAINER)
        self.assertEqual(values["PRODUCT_BUNDLE_IDENTIFIER"], "$(MOMENTS_BUNDLE_ID)")
        self.assertEqual(values["CODE_SIGNING_ALLOWED"], "NO")
        # CI signs UI-test builds ad hoc; an ad-hoc app claiming iCloud is
        # killed at launch, so committed builds carry no entitlements.
        self.assertEqual(values["MOMENTS_ENTITLEMENTS"], "")
        self.assertEqual(values["MOMENTS_HARDENED_RUNTIME"], "NO")

    def test_local_example_does_not_override_the_identity(self):
        values = xcconfig("Local.xcconfig.example")
        self.assertNotIn("MOMENTS_BUNDLE_ID", values)
        self.assertNotIn("MOMENTS_ICLOUD_CONTAINER", values)

    def test_entitlements_declare_cloudkit_push_and_photos(self):
        with open(MACOS / "Config" / "Moments.entitlements", "rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertEqual(entitlements["com.apple.developer.icloud-services"], ["CloudKit"])
        self.assertEqual(
            entitlements["com.apple.developer.icloud-container-identifiers"],
            ["$(MOMENTS_ICLOUD_CONTAINER)"],
        )
        self.assertEqual(entitlements["com.apple.developer.aps-environment"], "$(MOMENTS_APS_ENVIRONMENT)")
        self.assertIs(entitlements["com.apple.security.personal-information.photos-library"], True)
        self.assertIs(entitlements["com.apple.security.device.audio-input"], True)
        # Not sandboxed: the app reads folders and other placeholder builds' settings.
        self.assertNotIn("com.apple.security.app-sandbox", entitlements)

    def test_mac_microphone_usage_description_and_four_language_catalog(self):
        expected_copy = {
            "de": "Moments nutzt das Mikrofon, damit du Spracherinnerungen und die Geräusche des Augenblicks zu deinen Fotos aufnehmen kannst. Aufnahmen bleiben in deiner Mediathek und in den Kapiteln, die du teilst.",
            "en": "Moments uses the microphone so you can record voice memories and the sounds around a photo. Recordings stay in your library and the chapters you choose to share.",
            "es": "Moments usa el micrófono para que puedas grabar recuerdos de voz y el sonido del momento junto a tus fotos. Las grabaciones se quedan en tu biblioteca y en los capítulos que elijas compartir.",
            "zh-Hans": "Moments 需要使用麦克风，帮你把此刻的声音和想说的话留成照片下的语音回忆。录音只保存在你的资料库和你选择共享的篇章里。",
        }
        project = (MACOS / "project.yml").read_text(encoding="utf-8")
        app_block = project.split("  Moments:\n", 1)[1].split("\n  MomentsTests:\n", 1)[0]
        self.assertIn(f'INFOPLIST_KEY_NSMicrophoneUsageDescription: "{expected_copy["en"]}"', app_block)
        # SpeechAnalyzer on macOS 26+ uses no legacy SFSpeechRecognizer prompt;
        # NSSpeechRecognitionUsageDescription stays a prepared conditional fallback only.
        self.assertNotIn("INFOPLIST_KEY_NSSpeechRecognitionUsageDescription", app_block)

        catalog = json.loads((MACOS / "Sources/Moments/Resources/InfoPlist.xcstrings").read_text(encoding="utf-8"))
        self.assertNotIn("NSSpeechRecognitionUsageDescription", catalog["strings"])
        entry = catalog["strings"]["NSMicrophoneUsageDescription"]["localizations"]
        self.assertEqual(set(entry), set(expected_copy))
        for lang, expected in expected_copy.items():
            unit = entry[lang]["stringUnit"]
            self.assertEqual(unit["state"], "translated")
            self.assertEqual(unit["value"], expected)

    def test_info_plist_exposes_the_container_and_accepts_shares(self):
        with open(MACOS / "Config" / "Moments-Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["MomentsCloudKitContainerIdentifier"], "$(MOMENTS_ICLOUD_CONTAINER)")
        self.assertIs(info["CKSharingSupported"], True)

    def test_project_wires_entitlements_version_icon_and_runtime_into_the_app_only(self):
        project = (MACOS / "project.yml").read_text(encoding="utf-8")
        app_block = project.split("  Moments:\n", 1)[1].split("\n  MomentsTests:\n", 1)[0]
        for setting in (
            "INFOPLIST_FILE: Config/Moments-Info.plist",
            "CODE_SIGN_ENTITLEMENTS: $(MOMENTS_ENTITLEMENTS)",
            "ENABLE_HARDENED_RUNTIME: $(MOMENTS_HARDENED_RUNTIME)",
            "ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon",
        ):
            self.assertIn(setting, app_block)
        self.assertRegex(app_block, r'MARKETING_VERSION: "\d+\.\d+\.\d+"')
        # Each app and widget extension carries its own entitlements. The UI test
        # runner has its own, which may only let it listen (a fake AI service on 127.0.0.1).
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_ENTITLEMENTS)"), 1)
        phone_block = project.split("  MomentsPhone:\n", 1)[1].split("\n  MomentsPhoneTests:\n", 1)[0]
        self.assertIn("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_PHONE_ENTITLEMENTS)", phone_block)
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_MAC_WIDGET_ENTITLEMENTS)"), 1)
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_PHONE_WIDGET_ENTITLEMENTS)"), 1)
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_SHARE_EXT_ENTITLEMENTS)"), 1)
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS"), 6)
        ui_tests_block = project.split("\n  MomentsUITests:\n", 1)[1].split("\nschemes:\n", 1)[0]
        self.assertIn("CODE_SIGN_ENTITLEMENTS: Tests/MomentsUITests/MomentsUITests.entitlements", ui_tests_block)
        with open(MACOS / "Tests/MomentsUITests/MomentsUITests.entitlements", "rb") as handle:
            self.assertEqual(plistlib.load(handle), {"com.apple.security.network.server": True})
        self.assertIn("ARCHS: arm64", project)

    def test_iphone_test_app_never_names_icloud_or_the_real_identity(self):
        config = (MACOS / "Config/MomentsPhone.xcconfig").read_text(encoding="utf-8")
        settings = dict(
            line.split("=", 1) for line in config.splitlines()
            if "=" in line and not line.lstrip().startswith(("//", "#"))
        )
        settings = {key.strip(): value.strip() for key, value in settings.items()}
        self.assertEqual(settings["MOMENTS_PHONE_BUNDLE_ID"], "com.momentsphotomemory.Moments.dev")
        self.assertEqual(settings["MOMENTS_PHONE_ICLOUD_CONTAINER"], "")
        self.assertEqual(settings["MOMENTS_PHONE_APP_GROUP"], "")
        self.assertEqual(settings["MOMENTS_PHONE_ENTITLEMENTS"], "")
        self.assertEqual(settings["MOMENTS_PHONE_WIDGET_ENTITLEMENTS"], "")
        self.assertEqual(settings["MOMENTS_SHARE_EXT_ENTITLEMENTS"], "")
        self.assertEqual(settings["MOMENTS_PHONE_ICLOUD_ENVIRONMENT"], "Development")
        self.assertIn("#include? \"LocalPhone.xcconfig\"", config)
        info = (MACOS / "Config/MomentsPhone-Info.plist").read_text(encoding="utf-8")
        self.assertIn("<string>$(MOMENTS_PHONE_ICLOUD_CONTAINER)</string>", info)
        self.assertIn("<key>ITSAppUsesNonExemptEncryption</key>\n\t<false/>", info)

    def test_app_icon_is_one_icon_composer_bundle_with_light_and_dark_artwork(self):
        import json
        bundle = MACOS / "Sources/Moments/AppIcon.icon"
        icon = json.loads((bundle / "icon.json").read_text(encoding="utf-8"))
        # An AppIcon set in the asset catalog would compete with the bundle.
        self.assertFalse((MACOS / "Sources/Moments/Assets.xcassets/AppIcon.appiconset").exists())

        def by_appearance(specializations):
            return {entry.get("appearance", "base"): entry["value"] for entry in specializations}

        fills = by_appearance(icon["fill-specializations"])
        self.assertEqual(set(fills), {"base", "dark"})
        self.assertNotEqual(fills["base"], fills["dark"])
        layers = [layer for group in icon["groups"] for layer in group["layers"]]
        self.assertEqual(len(layers), 1)
        images = by_appearance(layers[0]["image-name-specializations"])
        self.assertEqual(images, {"base": "art-light.svg", "dark": "art-dark.svg"})
        for name in images.values():
            svg = (bundle / "Assets" / name).read_text(encoding="utf-8")
            self.assertIn('viewBox="0 0 1024 1024"', svg)
            # The background comes from the fill; the artwork stays transparent.
            self.assertNotIn("<rect", svg)


    def test_first_launch_plane_is_the_icons_plane(self):
        import re
        art = (MACOS / "Sources/Moments/AppIcon.icon/Assets/art-light.svg").read_text(encoding="utf-8")
        plane = (MACOS / "Sources/Moments/Assets.xcassets/PaperPlane.imageset/PaperPlane.svg").read_text(encoding="utf-8")
        # The icon draws the plane in its own units, moved so its anchor point
        # (-20, 4) sits on the rest position; PaperPlaneIntro.planeImageBox is
        # the image's viewBox moved by that same anchor.
        group = re.search(r'translate\(20 -4\)">(.*)</g></g></svg>', art, re.S)
        self.assertIsNotNone(group)
        self.assertIn('viewBox="-150 -102 309 175"', plane)
        self.assertEqual(re.search(r'<svg[^>]*>(.*)</svg>', plane, re.S).group(1), group.group(1))
        intro = (MACOS / "MomentsCore/Sources/MomentsCore/Media/PaperPlaneIntro.swift").read_text(encoding="utf-8")
        self.assertIn("planeImageBox = (x: -130.0, y: -106.0, width: 309.0, height: 175.0)", intro)


class ReleaseScriptTests(unittest.TestCase):
    def run_script(self, *arguments, team="ABCDE12345"):
        environment = dict(os.environ)
        environment.pop("MOMENTS_TEAM_ID", None)
        if team is not None:
            environment["MOMENTS_TEAM_ID"] = team
        return subprocess.run(
            ["bash", str(SCRIPT), "--dry-run", *arguments],
            cwd=ROOT, env=environment, capture_output=True, text=True,
        )

    def test_dry_run_plans_archive_export_checks_and_notarization(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "builds.noindex" / "x"
            result = self.run_script("--notarize", "--out", str(out))
            self.assertEqual(result.returncode, 0, result.stderr)
            plan = result.stdout
            self.assertIn("xcodebuild archive", plan)
            self.assertIn("ARCHS=arm64", plan)
            # Developer ID allows only the Production CloudKit environment.
            self.assertIn("MOMENTS_APS_ENVIRONMENT=production", plan)
            self.assertIn("MOMENTS_ENTITLEMENTS=Config/Moments.entitlements", plan)
            self.assertIn("MOMENTS_HARDENED_RUNTIME=YES", plan)
            self.assertIn("DEVELOPMENT_TEAM=ABCDE12345", plan)
            self.assertIn("xcodebuild -exportArchive", plan)
            self.assertIn("check_app_archs.sh", plan)
            self.assertIn("check_date_symbols.sh", plan)
            self.assertIn("ln -s /Applications", plan)
            self.assertIn("hdiutil create -volname Moments", plan)
            self.assertIn("-format UDZO", plan)
            self.assertRegex(plan, r"Moments_macOS_arm64_\d+\.\d+\.\d+\.dmg")
            self.assertIn("codesign --force --sign", plan)
            self.assertIn("notarytool submit", plan)
            self.assertIn("--keychain-profile moments-notary", plan)
            self.assertIn("stapler staple", plan)
            self.assertIn("stapler validate", plan)
            # Sparkle's helpers are signed by the Developer ID export (never
            # --deep, never re-signed by hand); the script checks each one.
            self.assertNotRegex(plan, r"codesign --force[^\n]*Sparkle")
            self.assertNotRegex(plan, r"codesign --force[^\n]*--deep")
            script = SCRIPT.read_text(encoding="utf-8")
            self.assertIn("for part in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app", script)
            for check in ("'^Authority=Developer ID Application'", "'flags=.*runtime'", "'^Timestamp='"):
                self.assertIn(check, script.split("for part in XPCServices", 1)[1].split("done", 1)[0])
            self.assertLess(plan.index("hdiutil create"), plan.index("notarytool submit"))
            self.assertLess(plan.index("notarytool submit"), plan.index("stapler staple"))
            self.assertNotIn("git tag", plan)
            self.assertNotIn("git push", plan)
            # The fallback makes no appcast, and says its DMG is not for a Release.
            self.assertIn("no Sparkle signature or appcast.xml: install it by hand, never attach it to a GitHub Release", plan)
            self.assertIn("It makes no appcast.xml and no Sparkle signature", script)
            with open(out / "ExportOptions.plist", "rb") as handle:
                options = plistlib.load(handle)
            self.assertEqual(options["method"], "developer-id")
            self.assertEqual(options["teamID"], "ABCDE12345")
            # Export refuses "Development" for developer-id; leave it to the profile.
            self.assertNotIn("iCloudContainerEnvironment", options)

    def test_without_notarize_nothing_goes_to_apple(self):
        with tempfile.TemporaryDirectory() as directory:
            result = self.run_script("--out", str(Path(directory) / "b.noindex"))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("notarytool", result.stdout)
            self.assertIn("notarized: no", result.stdout)

    def test_refuses_output_outside_a_noindex_folder(self):
        with tempfile.TemporaryDirectory() as directory:
            result = self.run_script("--out", str(Path(directory) / "plain"))
            self.assertEqual(result.returncode, 2)
            self.assertIn(".noindex", result.stderr)

    def test_refuses_without_a_team(self):
        if (MACOS / "Config" / "Local.xcconfig").exists():
            self.skipTest("a local signing config is present")
        result = self.run_script(team=None)
        self.assertEqual(result.returncode, 1)
        self.assertIn("DEVELOPMENT_TEAM", result.stderr)

    def test_rejects_the_removed_cloudkit_environment_option(self):
        result = self.run_script("--cloudkit-env", "development")
        self.assertEqual(result.returncode, 2)

    def test_script_holds_no_credentials(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"--password\s+\S", text))
        self.assertNotIn("APPLE_ID=", text)

    def test_cloud_release_workflow_triggers_only_on_tags_and_dispatch(self):
        workflow = (ROOT / ".github" / "workflows" / "release-mac.yml").read_text(encoding="utf-8")
        # Never run on daily PRs or merge-queue groups.
        on_block = workflow.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
        self.assertIn("tags:\n      - 'v*'", on_block)
        self.assertIn("workflow_dispatch:", on_block)
        self.assertNotIn("pull_request", on_block)
        self.assertNotIn("merge_group", on_block)
        # Never cache signing or release outputs.
        self.assertNotIn("actions/cache", workflow)
        # Required verification, notarization, and packaging steps.
        for expected in (
            "release_tag:",
            "APPLE_CERTIFICATE",
            "APPLE_CERTIFICATE_PASSWORD",
            "APPLE_PROVISIONING_PROFILE",
            "APPLE_TEAM_ID",
            "APPLE_ID",
            "APPLE_PASSWORD",
            "scripts/check_app_archs.sh",
            "scripts/check_date_symbols.sh",
            "codesign --verify --deep --strict",
            "Moments_macOS_arm64_${VERSION}.dmg",
            'hdiutil create -volname "Moments" -srcfolder "$dmg_root" -ov -format UDZO "$dmg_path"',
            "xcrun notarytool submit",
            "xcrun stapler staple",
            "xcrun stapler validate",
            "BUILD-INFO.txt",
            "docs/release-notes/${VERSION}.md",
            "--notes-file",
            "--draft",
            "gh release delete-asset",
        ):
            self.assertIn(expected, workflow)
        self.assertNotIn("Moments-${VERSION}-${BUILD_NUMBER}.zip", workflow)

    def test_release_notes_0_11_0_is_bilingual(self):
        notes = (ROOT / "docs" / "release-notes" / "0.11.0.md").read_text(encoding="utf-8")
        self.assertIn("## 中文", notes)
        self.assertIn("## English", notes)
        self.assertLess(notes.index("## 中文"), notes.index("## English"))

    def test_current_release_notes_1_0_0_is_bilingual_and_plain_language(self):
        project = (MACOS / "project.yml").read_text(encoding="utf-8")
        match = re.search(r'MARKETING_VERSION:\s*"(\d+\.\d+\.\d+)"', project)
        self.assertIsNotNone(match)
        version = match.group(1)
        notes = (ROOT / "docs" / "release-notes" / f"{version}.md").read_text(encoding="utf-8")
        self.assertIn(f"# Moments {version}", notes)
        self.assertIn("## 中文", notes)
        self.assertIn("## English", notes)
        self.assertLess(notes.index("## 中文"), notes.index("## English"))
        self.assertIn(f"Moments_macOS_arm64_{version}.dmg", notes)
        for jargon in ("SwiftData", "PhotoReplica", "CKSyncEngine", "HMAC", "LazyVStack"):
            self.assertNotIn(jargon, notes)


def load_preflight():
    spec = importlib.util.spec_from_file_location("preflight", ROOT / "scripts" / "preflight.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules.setdefault("preflight", module)
    spec.loader.exec_module(module)
    return module


class ReleaseGateTests(unittest.TestCase):
    """The release goes ahead only on the commit the newest preflight checked
    whole and passed (or with --force), and never with uncommitted changes.
    The script runs in a small repository of its own, so this working tree
    does not matter, and with stand-ins for Apple's tools that stop it right
    after the checks, so nothing is ever built here."""

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        base = Path(self.folder.name)
        self.root = base / "repo"
        (self.root / "scripts").mkdir(parents=True)
        (self.root / "macos" / "Config").mkdir(parents=True)
        shutil.copy(SCRIPT, self.root / "scripts" / "release_mac.sh")
        shutil.copy(MACOS / "Config" / "Signing.xcconfig", self.root / "macos" / "Config" / "Signing.xcconfig")
        (self.root / "macos" / "project.yml").write_text('settings:\n  MARKETING_VERSION: "1.0"\n', encoding="utf-8")
        self.git("init", "-q")
        self.git("add", "-A")
        self.git("commit", "-qm", "synthetic")
        self.head = self.git("rev-parse", "HEAD")
        # Apple's tools, standing in: the first one called ends the run.
        self.tools = base / "bin"
        self.tools.mkdir()
        for name in ("xcodebuild", "xcodegen", "xcrun", "codesign", "ditto", "hdiutil", "spctl", "plutil", "shasum"):
            tool = self.tools / name
            tool.write_text(f"#!/bin/sh\necho 'stand-in {name}' >&2\nexit 99\n")
            tool.chmod(0o755)
        self.out = base / "builds.noindex" / "x"
        self.preflight = load_preflight()

    def git(self, *arguments):
        return subprocess.run(["git", "-c", "init.defaultBranch=main", "-c", "user.name=Synthetic",
                               "-c", "user.email=synthetic@example.invalid", *arguments],
                              cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def checked(self, name, commit=None, state="pass", complete=True, age=0):
        """A preflight run's folder, as scripts/preflight.py writes it."""
        folder = self.root / "qa" / "preflight" / name
        folder.mkdir(parents=True)
        report = self.preflight.Report(commit or self.head, "main", echo=False)
        report.results.append(self.preflight.Result("本机检查", "synthetic", state))
        self.preflight.write_report(folder, report, complete=complete)
        stamp = 1_700_000_000 - age
        os.utime(folder / "result.json", (stamp, stamp))
        return folder

    def release(self, *arguments):
        environment = dict(os.environ, MOMENTS_TEAM_ID="ABCDE12345", PATH=f"{self.tools}:{os.environ['PATH']}")
        return subprocess.run(["bash", str(self.root / "scripts" / "release_mac.sh"), "--out", str(self.out), *arguments],
                              cwd=self.root, env=environment, capture_output=True, text=True)

    def assertStops(self, result, why):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(why, result.stderr)
        self.assertNotIn("stand-in", result.stderr)

    def assertGoesOn(self, result):
        # Past the checks, the first of Apple's tools stops it.
        self.assertEqual(result.returncode, 99, result.stdout + result.stderr)
        self.assertIn("stand-in xcodebuild", result.stderr)

    def test_a_passed_preflight_of_this_commit_lets_it_go_on(self):
        self.checked("2026-12-06-synthetic")
        result = self.release()
        self.assertGoesOn(result)
        self.assertIn("the preflight passed on", result.stdout)

    def test_stops_without_a_preflight(self):
        self.assertStops(self.release(), "no preflight result")

    def test_stops_on_a_preflight_of_another_commit(self):
        self.checked("2026-12-05-other", commit="f" * 40)
        self.assertStops(self.release(), "checked fffffff, not")

    def test_stops_on_a_failed_or_partial_preflight(self):
        self.checked("failed", state="fail")
        self.assertStops(self.release(), "did not pass (fail")
        shutil.rmtree(self.root / "qa")
        self.checked("local-only", complete=False)
        self.assertStops(self.release(), "left parts out")

    def test_the_newest_preflight_counts_unless_one_is_named(self):
        passed = self.checked("earlier", age=3600)
        self.checked("later", state="fail")
        self.assertStops(self.release(), "did not pass")
        self.assertGoesOn(self.release("--preflight", str(passed)))

    def test_force_goes_on_with_a_warning(self):
        result = self.release("--force")
        self.assertGoesOn(result)
        self.assertIn("no preflight result; releasing anyway (--force)", result.stderr)

    def test_uncommitted_changes_stop_it_even_with_force(self):
        self.checked("2026-12-06-synthetic")
        (self.root / "macos" / "project.yml").write_text('settings:\n  MARKETING_VERSION: "1.1"\n', encoding="utf-8")
        self.assertStops(self.release("--force"), "uncommitted changes")

    def test_a_dry_run_only_reports_what_would_stop_it(self):
        result = self.release("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no preflight result", result.stderr)
        self.assertIn("xcodebuild archive", result.stdout)


def extract_workflow_run_scripts(workflow_text):
    """Return [(step_name, script_text)] for every `run:` step in a workflow."""
    lines = workflow_text.splitlines()
    scripts = []
    step_name = "<unnamed>"
    i = 0
    while i < len(lines):
        stripped = lines[i].strip()
        if stripped.startswith("- name:"):
            step_name = stripped.split(":", 1)[1].strip()
            i += 1
            continue
        if stripped.startswith("name:") and lines[i] == stripped:
            i += 1
            continue
        if stripped.startswith("name:") and re.match(r"^\s+name:\s+", lines[i]):
            # Handles steps where `- id:` comes before `name:`.
            step_name = stripped.split(":", 1)[1].strip()
            i += 1
            continue
        if stripped == "run: |":
            indent = len(lines[i]) - len(lines[i].lstrip(" "))
            body = []
            i += 1
            while i < len(lines):
                line = lines[i]
                if line.strip() and (len(line) - len(line.lstrip(" ")) <= indent):
                    break
                body.append(line)
                i += 1
            scripts.append((step_name, textwrap.dedent("\n".join(body))))
            continue
        if stripped.startswith("run: "):
            scripts.append((step_name, stripped.split(":", 1)[1].strip() + "\n"))
        i += 1
    return scripts


class CloudReleaseWorkflowTests(unittest.TestCase):
    WORKFLOW_PATH = ROOT / ".github" / "workflows" / "release-mac.yml"
    SYSTEM_BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

    def setUp(self):
        self.workflow_text = self.WORKFLOW_PATH.read_text(encoding="utf-8")
        self.scripts = extract_workflow_run_scripts(self.workflow_text)

    def script_for(self, step_name):
        matches = [body for name, body in self.scripts if name == step_name]
        self.assertEqual(len(matches), 1, f"expected one step named {step_name!r}")
        return matches[0]

    def validate(self, **inputs):
        """The Linux check of a run by hand, in this repository, with made-up secrets."""
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            output.touch()
            secrets = ("APPLE_CERTIFICATE", "APPLE_CERTIFICATE_PASSWORD", "APPLE_PROVISIONING_PROFILE",
                       "APPLE_MAC_WIDGET_PROVISIONING_PROFILE", "APPLE_TEAM_ID", "APPLE_ID", "APPLE_PASSWORD")
            result = subprocess.run(
                [self.SYSTEM_BASH, "-c", self.script_for("Check version alignment and required secrets")],
                cwd=ROOT, capture_output=True, text=True,
                env={"PATH": os.environ["PATH"], "HOME": tmp, "EVENT_NAME": "workflow_dispatch", "GITHUB_OUTPUT": str(output),
                     "GITHUB_REF_TYPE": "branch", "GITHUB_REF_NAME": "main",
                     "MOMENTS_FEEDBACK_HOST": "", "SPARKLE_ED_PRIVATE_KEY": "", **dict.fromkeys(secrets, "synthetic"), **inputs},
            )
            return result, output.read_text(encoding="utf-8")

    def test_a_signing_rehearsal_never_leads_to_a_release(self):
        for notarize in ("true", "false"):
            result, output = self.validate(INPUT_VERIFY_SIGNING="true", INPUT_NOTARIZE=notarize)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"notarize={notarize}\ncreate_release=false\ntag=\n", output)
        for asked in ({"INPUT_CREATE_RELEASE": "true"}, {"INPUT_RELEASE_TAG": "v1.2.0"}):
            result, output = self.validate(INPUT_VERIFY_SIGNING="true", **asked)
            self.assertEqual(result.returncode, 1)
            self.assertIn("verify_signing publishes nothing", result.stdout)
            self.assertEqual(output, "")
        # Without it a run by hand still needs its tag.
        result, _ = self.validate(INPUT_CREATE_RELEASE="false")
        self.assertIn("requires the checked-out commit to match", result.stdout)
        self.assertEqual(result.returncode, 1)

    def test_the_signing_rehearsal_only_reads_and_keeps_nothing(self):
        jobs = re.split(r"(?m)^  (?=[\w-]+:$)", self.workflow_text.split("\njobs:\n", 1)[1])
        job = {text.split(":", 1)[0]: text for text in jobs if text.strip()}
        rehearsal = job["rehearse-signing"]
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.verify_signing\n", rehearsal)
        self.assertIn("    permissions:\n      contents: read\n    env:", rehearsal)
        self.assertIn("CREATE_RELEASE: 'false'\n", rehearsal)
        self.assertIn("REHEARSAL: 'true'\n", rehearsal)
        # The same steps as the release, so what passes here is what ships.
        self.assertIn("    steps: *mac-release-steps\n", rehearsal)
        self.assertIn("    steps: &mac-release-steps\n", job["release"])
        self.assertIn("    if: ${{ !inputs.verify_signing }}\n", job["release"])
        self.assertIn("&& !inputs.verify_signing\n", job["unsigned"])

        steps = re.split(r"(?m)^      - ", job["release"])[1:]
        leaving = [step for step in steps if "upload-artifact" in step or "python3 scripts/sparkle_appcast.py" in step]
        self.assertEqual(len(leaving), 3)
        for step in leaving:
            self.assertRegex(step, r"(?m)^        if: .*env\.REHEARSAL != 'true'$")
        publishing = [step for step in steps if "github.token" in step or "gh release" in step]
        self.assertEqual(len(publishing), 1)
        self.assertIn("if: env.CREATE_RELEASE == 'true'\n", publishing[0])

    def test_both_signed_builds_keep_the_certificate_holders_name_out_of_the_public_log(self):
        for name, kind, step, shown in (
            ("release-mac.yml", "Developer ID Application", "Configure temporary keychain, Developer ID certificate and provisioning profile",
             'echo "SIGNING_IDENTITY=$identity"'),
            ("release-ios-testflight.yml", "Apple Distribution", "Install Apple Distribution identity and App Store profiles",
             'echo "SIGNER_SHA1=$SIGNER_SHA1"'),
        ):
            with self.subTest(name):
                scripts = extract_workflow_run_scripts((self.WORKFLOW_PATH.parent / name).read_text(encoding="utf-8"))
                script = next(body for title, body in scripts if title == step)
                self.assertRegex(script, r"(?m)^security set-key-partition-list .* >/dev/null$")
                # Run the masking lines themselves, with a made-up identity.
                lines = [line for line in script.splitlines() if re.match(r'identity="|holder=|echo "::add-mask::', line)]
                self.assertEqual(len(lines), 4)
                self.assertLess(script.index(lines[-1]), script.index(shown))
                fake = f"""security() {{ echo '  1) {"A" * 40} "{kind}: Synthetic Person (ABCDE12345)"'; }}; keychain=none\n"""
                result = subprocess.run([self.SYSTEM_BASH, "-c", fake + "\n".join(lines)], capture_output=True, text=True)
                self.assertEqual(result.stdout.splitlines(),
                                 [f"::add-mask::{kind}: Synthetic Person (ABCDE12345)", "::add-mask::Synthetic Person"], result.stderr)

    def test_all_release_workflow_scripts_pass_bash_syntax_check(self):
        self.assertGreaterEqual(len(self.scripts), 8)
        for name, script in self.scripts:
            with self.subTest(step=name):
                result = subprocess.run(
                    [self.SYSTEM_BASH, "-n"],
                    input=script,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, f"{name}: {result.stderr}")

    def test_no_bash32_unbound_empty_array_expansion_in_release_workflow(self):
        for name, script in self.scripts:
            empty_arrays = re.findall(r"(?m)^\s*([A-Za-z_][A-Za-z0-9_]*)=\(\)\s*$", script)
            for var in empty_arrays:
                # Match bare "${var[@]}" / "${var[*]}" not preceded by `${var[@]+`
                # and not guarded by an enclosing `if [[ ${#var[@]} -gt 0 ]]` block.
                bare_expansion = re.compile(rf'(?<!\+)"\$\{{{var}\[[@*]\]\}}"')
                guard = re.compile(rf"\$\{{#{var}\[[@*]\]\}}\s*-gt\s*0")
                if bare_expansion.search(script):
                    with self.subTest(step=name, array=var):
                        self.assertRegex(
                            script,
                            guard,
                            f"step {name!r} expands empty array {var!r} without Bash 3.2 `set -u` guard",
                        )

    def test_configure_step_detects_xcode_managed_provisioning_profile(self):
        script = self.script_for("Configure temporary keychain, Developer ID certificate and provisioning profile")
        self.assertIn("Print :IsXcodeManaged", script)
        self.assertIn("PROFILE_IS_XCODE_MANAGED=$profile_is_xcode_managed", script)

    def test_archive_step_runs_under_system_bash_with_empty_and_set_feedback_host(self):
        script = self.script_for("Archive and export Developer ID app")
        profile_uuid = "11111111-2222-3333-4444-555555555555"
        team_id = "ABCDE12345"
        identity = f"Developer ID Application: Synthetic ({team_id})"

        cases = (
            ("empty_auto", "", "true"),
            ("unset_auto", None, "true"),
            ("configured_manual", "relay.example.workers.dev", "false"),
        )
        for label, feedback_host, is_xcode_managed in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                repo = base / "repo"
                (repo / "macos" / "Config").mkdir(parents=True)
                shutil.copy(
                    MACOS / "Config" / "Moments.entitlements",
                    repo / "macos" / "Config" / "Moments.entitlements",
                )
                runner_temp = base / "runner_temp"
                runner_temp.mkdir()
                github_env = base / "github_env"
                github_env.write_text("", encoding="utf-8")
                bin_dir = base / "bin"
                bin_dir.mkdir()
                xcodebuild_log = base / "xcodebuild.log"
                codesign_log = base / "codesign.log"
                stub = bin_dir / "xcodebuild"
                stub.write_text(
                    "#!/bin/sh\n"
                    f'printf "%s\\n" "$*" >> "{xcodebuild_log}"\n'
                    "exit 0\n",
                    encoding="utf-8",
                )
                stub.chmod(0o755)
                codesign_stub = bin_dir / "codesign"
                codesign_stub.write_text(
                    "#!/bin/sh\n"
                    f'printf "%s\\n" "$*" >> "{codesign_log}"\n'
                    "exit 0\n",
                    encoding="utf-8",
                )
                codesign_stub.chmod(0o755)

                env = {
                    "PATH": f"{bin_dir}:{os.environ['PATH']}",
                    "RUNNER_TEMP": str(runner_temp),
                    "GITHUB_ENV": str(github_env),
                    "VERSION": "0.11.0",
                    "BUILD_NUMBER": "42",
                    "APPLE_TEAM_ID": team_id,
                    "SIGNING_IDENTITY": identity,
                    "PROFILE_UUID": profile_uuid,
                    "PROFILE_IS_XCODE_MANAGED": is_xcode_managed,
                }
                if feedback_host is not None:
                    env["MOMENTS_FEEDBACK_HOST"] = feedback_host

                result = subprocess.run(
                    [self.SYSTEM_BASH, "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

                local_xcconfig = (repo / "macos" / "Config" / "Local.xcconfig").read_text(encoding="utf-8")
                self.assertIn("CODE_SIGNING_ALLOWED = NO", local_xcconfig)
                self.assertIn("CODE_SIGNING_REQUIRED = NO", local_xcconfig)
                self.assertNotIn("CODE_SIGN_STYLE = Manual", local_xcconfig)
                self.assertNotIn("PROVISIONING_PROFILE_SPECIFIER", local_xcconfig)
                self.assertIn(f"DEVELOPMENT_TEAM = {team_id}", local_xcconfig)
                self.assertIn("MOMENTS_ENTITLEMENTS = Config/Moments.entitlements", local_xcconfig)
                self.assertIn("MOMENTS_HARDENED_RUNTIME = YES", local_xcconfig)
                self.assertIn("MOMENTS_APS_ENVIRONMENT = production", local_xcconfig)
                if feedback_host:
                    self.assertIn(f"MOMENTS_FEEDBACK_HOST = {feedback_host}", local_xcconfig)
                else:
                    self.assertNotIn("MOMENTS_FEEDBACK_HOST", local_xcconfig)

                invocations = xcodebuild_log.read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(invocations), 2)
                archive_cmd, export_cmd = invocations
                self.assertIn("archive ", archive_cmd)
                self.assertIn("CURRENT_PROJECT_VERSION=42", archive_cmd)
                # Never pass PROVISIONING_PROFILE_SPECIFIER globally on the command line:
                # SwiftPM target MomentsCore rejects manually specified provisioning profiles.
                self.assertNotIn("PROVISIONING_PROFILE_SPECIFIER", archive_cmd)
                self.assertIn("-exportArchive", export_cmd)

                out_dir = runner_temp / "Moments-Builds.noindex" / "0.11.0-42"
                expanded_ent = plistlib.loads((out_dir / "Moments.expanded.entitlements").read_bytes())
                self.assertEqual(
                    expanded_ent["com.apple.security.application-groups"],
                    ["group.com.momentsphotomemory.Moments"],
                )
                expanded_entitlements_path = out_dir / "Moments.expanded.entitlements"
                expanded_text = expanded_entitlements_path.read_text(encoding="utf-8")
                self.assertNotIn("$(", expanded_text)
                with open(expanded_entitlements_path, "rb") as handle:
                    entitlements = plistlib.load(handle)
                self.assertEqual(entitlements["com.apple.developer.icloud-container-identifiers"], [CONTAINER])
                self.assertEqual(entitlements["com.apple.developer.aps-environment"], "production")
                self.assertIs(entitlements["com.apple.security.personal-information.photos-library"], True)
                self.assertIs(entitlements["com.apple.security.device.audio-input"], True)
                self.assertEqual(entitlements["keychain-access-groups"], [f"{team_id}.{BUNDLE_ID}"])

                codesign_invocations = codesign_log.read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(codesign_invocations), 1)
                self.assertIn("--force --options runtime", codesign_invocations[0])
                self.assertIn(f"--entitlements {expanded_entitlements_path}", codesign_invocations[0])
                self.assertIn("--sign -", codesign_invocations[0])
                self.assertIn("Moments.xcarchive/Products/Applications/Moments.app", codesign_invocations[0])

                with open(out_dir / "ExportOptions.plist", "rb") as handle:
                    options = plistlib.load(handle)
                self.assertEqual(options["method"], "developer-id")
                self.assertEqual(options["teamID"], team_id)
                if is_xcode_managed == "true":
                    self.assertEqual(options["signingStyle"], "automatic")
                    self.assertNotIn("provisioningProfiles", options)
                else:
                    self.assertEqual(options["signingStyle"], "manual")
                    self.assertEqual(options["signingCertificate"], "Developer ID Application")
                    self.assertEqual(options["provisioningProfiles"], {BUNDLE_ID: profile_uuid})
                self.assertIn(f"RELEASE_OUT={out_dir}", github_env.read_text(encoding="utf-8"))

    def test_verify_step_checks_keychain_access_groups_entitlement(self):
        with open(MACOS / "Config" / "Moments.entitlements", "rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertEqual(
            entitlements["keychain-access-groups"],
            [f"$(AppIdentifierPrefix){BUNDLE_ID}"],
        )
        verify_script = self.script_for("Verify signature, entitlements, icon, archs and Date symbols")
        self.assertIn("keychain-access-groups", verify_script)
        self.assertIn("${APPLE_TEAM_ID}.${bundle_id}", verify_script)
        self.assertIn("AppIdentifierPrefix", verify_script)
        self.assertIn("group.com.momentsphotomemory.Moments", verify_script)
        profile_script = self.script_for("Configure temporary keychain, Developer ID certificate and provisioning profile")
        self.assertIn("group.com.momentsphotomemory.Moments", profile_script)
        mac_script = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('MOMENTS_APP_GROUP=$app_group', mac_script)
        self.assertIn('<string>$app_group</string>', mac_script)

    def test_verify_step_and_release_mac_script_check_audio_input_and_microphone_usage(self):
        verify_script = self.script_for("Verify signature, entitlements, icon, archs and Date symbols")
        self.assertIn("com.apple.security.device.audio-input", verify_script)
        self.assertIn("NSMicrophoneUsageDescription", verify_script)
        # audio-input is a local Hardened Runtime entitlement, not a Portal profile capability.
        profile_script = self.script_for("Configure temporary keychain, Developer ID certificate and provisioning profile")
        self.assertNotIn("com.apple.security.device.audio-input", profile_script)

        mac_script = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("com.apple.security.device.audio-input", mac_script)
        self.assertIn("NSMicrophoneUsageDescription", mac_script)

    def test_release_mac_script_passes_system_bash_syntax_check(self):
        result = subprocess.run(
            [self.SYSTEM_BASH, "-n", str(SCRIPT)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_plain_dispatch_is_an_isolated_unsigned_build(self):
        unsigned, signed = self.workflow_text.split("  unsigned:\n")[1].split("  validate:\n")
        self.assertIn("github.event_name == 'workflow_dispatch' && !inputs.create_release && inputs.release_tag == ''", unsigned)
        self.assertIn("github.event_name == 'push' || inputs.create_release || inputs.release_tag != ''", signed)
        self.assertIn("needs: validate", signed)
        for forbidden in ("secrets.", "contents: write", "notarytool", "sparkle_appcast", "gh release"):
            self.assertNotIn(forbidden, unsigned)
        script = self.script_for("Compile unsigned Mac app")
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([self.SYSTEM_BASH, "-c",
                                     'xcodegen() { :; }; xcodebuild() { echo "$@"; }\n' + script],
                                    cwd=tmp, env={"PATH": os.environ["PATH"]}, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build", result.stdout)
        verify = self.script_for("Verify signature, entitlements, icon, archs and Date symbols")
        self.assertIn('verify_signer "$app"', verify)
        self.assertIn('verify_signer "$appex"', verify)
        self.assertIn('"$actual" == "$SIGNING_FINGERPRINT"', verify)

    def test_validate_step_handles_workflow_dispatch_release_tag(self):
        script = self.script_for("Check version alignment and required secrets")
        base_secrets = {
            "APPLE_CERTIFICATE": "stub-cert",
            "APPLE_CERTIFICATE_PASSWORD": "stub-password",
            "APPLE_PROVISIONING_PROFILE": "stub-profile",
            "APPLE_TEAM_ID": "ABCDE12345",
            "APPLE_ID": "release@example.invalid",
            "APPLE_PASSWORD": "stub-notary-password",
            "MOMENTS_FEEDBACK_HOST": "",
            "HAS_SPARKLE_KEY": "true",
            "GITHUB_REPOSITORY": "OA-Creation/Moments",
        }
        cases = (
            ("dispatch_valid_release_tag", "workflow_dispatch", "branch", "main", "true", "false", "v0.11.0", 0, {"tag": "v0.11.0", "create_release": "true", "notarize": "true"}),
            ("dispatch_unnotarized_release_tag_rejected", "workflow_dispatch", "branch", "main", "false", "false", "v0.11.0", 1, "unnotarized"),
            ("dispatch_mismatched_release_tag_rejected", "workflow_dispatch", "branch", "main", "true", "false", "v0.99.0", 1, "does not match MARKETING_VERSION"),
            ("dispatch_invalid_release_tag_rejected", "workflow_dispatch", "branch", "main", "true", "false", "not-a-tag", 1, "stable vX.Y.Z tag"),
            ("dispatch_wrong_commit", "workflow_dispatch", "branch", "main", "true", "false", "v0.11.0", 1, "match the existing tag"),
            ("dispatch_missing_tag", "workflow_dispatch", "branch", "main", "true", "false", "v0.11.0", 1, "match the existing tag"),
            ("dispatch_create_on_tag", "workflow_dispatch", "tag", "v0.11.0", "true", "true", "", 0, {"create_release": "true"}),
            ("tag_push_valid", "push", "tag", "v0.11.0", "", "", "", 0, {"tag": "v0.11.0", "create_release": "true", "notarize": "true"}),
            ("tag_push_without_sparkle_key_rejected", "push", "tag", "v0.11.0", "", "", "", 1, "SPARKLE_ED_PRIVATE_KEY (Sparkle EdDSA private key"),
            # A release's notes are checked here, before the Mac build; a build-only run needs none.
            ("tag_push_without_notes_rejected", "push", "tag", "v0.11.0", "", "", "", 1, "No release notes at docs/release-notes/0.11.0.md"),
            ("tag_push_with_one_language_rejected", "push", "tag", "v0.11.0", "", "", "", 1, "needs a '## 中文' and a '## English' section"),
            ("dispatch_release_tag_without_notes_rejected", "workflow_dispatch", "branch", "main", "true", "false", "v0.11.0", 1, "No release notes"),
        )
        for label, event, ref_type, ref_name, in_notarize, in_create, in_tag, expected_rc, expected in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                repo = base / "repo"
                (repo / "macos").mkdir(parents=True)
                (repo / "macos" / "project.yml").write_text(
                    "targets:\n"
                    "  Moments:\n"
                    '    MARKETING_VERSION: "0.11.0"\n'
                    "  MomentsPhone:\n"
                    '    MARKETING_VERSION: "0.11.0"\n',
                    encoding="utf-8",
                )
                (repo / "scripts").mkdir()
                shutil.copy(ROOT / "scripts" / "sparkle_appcast.py", repo / "scripts" / "sparkle_appcast.py")
                notes = repo / "docs" / "release-notes" / "0.11.0.md"
                notes.parent.mkdir(parents=True)
                if "one_language" in label:
                    notes.write_text("# Moments 0.11.0\n\n## 中文\n新版本。\n", encoding="utf-8")
                elif "without_notes" not in label:
                    notes.write_text("# Moments 0.11.0\n\n## 中文\n新版本。\n\n## English\nA new version.\n", encoding="utf-8")
                gh_output = base / "github_output"
                gh_output.write_text("", encoding="utf-8")
                env = {
                    "PATH": os.environ["PATH"],
                    "GITHUB_OUTPUT": str(gh_output),
                    "GITHUB_REF_TYPE": ref_type,
                    "GITHUB_REF_NAME": ref_name,
                    "EVENT_NAME": event,
                    "INPUT_NOTARIZE": in_notarize,
                    "INPUT_CREATE_RELEASE": in_create,
                    "INPUT_RELEASE_TAG": in_tag,
                    **base_secrets,
                }
                if event == "workflow_dispatch":
                    def git(*args):
                        subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                        *args], cwd=repo, env=env, check=True, capture_output=True)
                    git("init")
                    git("commit", "--allow-empty", "-m", "release")
                    if label != "dispatch_missing_tag":
                        git("tag", "-a", "v0.11.0", "-m", "release")
                    if label == "dispatch_wrong_commit":
                        git("commit", "--allow-empty", "-m", "later")
                if "without_sparkle_key" in label:
                    env["HAS_SPARKLE_KEY"] = "false"
                result = subprocess.run(
                    [self.SYSTEM_BASH, "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, expected_rc, result.stdout + result.stderr)
                if isinstance(expected, dict):
                    outputs = dict(
                        line.split("=", 1)
                        for line in gh_output.read_text(encoding="utf-8").splitlines()
                        if "=" in line
                    )
                    for key, value in expected.items():
                        self.assertEqual(outputs.get(key), value)
                else:
                    self.assertIn(expected, result.stdout + result.stderr)

    def test_dmg_build_notarize_and_post_staple_sha256_under_system_bash(self):
        step_names = [name for name, _ in self.scripts]
        self.assertLess(step_names.index("Build and sign DMG"), step_names.index("Notarize and staple DMG"))
        self.assertLess(step_names.index("Notarize and staple DMG"), step_names.index("Write SHA-256 and BUILD-INFO.txt"))
        self.assertLess(step_names.index("Write SHA-256 and BUILD-INFO.txt"), step_names.index("Create or update GitHub Release"))

        build_script = self.script_for("Build and sign DMG")
        notarize_script = self.script_for("Notarize and staple DMG")
        sha_script = self.script_for("Write SHA-256 and BUILD-INFO.txt")

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            runner_temp = base / "runner_temp"
            release_out = runner_temp / "Moments-Builds.noindex" / "0.11.0-42"
            app_dir = release_out / "export" / "Moments.app" / "Contents"
            app_dir.mkdir(parents=True)
            (app_dir / "Info.plist").write_text("stub", encoding="utf-8")
            github_env = base / "github_env"
            github_env.write_text("", encoding="utf-8")

            bin_dir = base / "bin"
            bin_dir.mkdir()
            hdiutil_log = base / "hdiutil.log"
            srcfolder_entries = base / "srcfolder_entries.txt"
            codesign_log = base / "codesign.log"
            xcrun_log = base / "xcrun.log"

            def write_stub(name, body):
                path = bin_dir / name
                path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
                path.chmod(0o755)

            write_stub("ditto", 'cp -R "$1" "$2"\n')
            write_stub(
                "hdiutil",
                f'printf "%s\\n" "$*" >> "{hdiutil_log}"\n'
                'src=""\n'
                'out=""\n'
                'while [ $# -gt 0 ]; do\n'
                '  if [ "$1" = "-srcfolder" ]; then src="$2"; shift 2; continue; fi\n'
                '  out="$1"; shift\n'
                'done\n'
                f'ls -A "$src" | sort > "{srcfolder_entries}"\n'
                '[ -L "$src/Applications" ] && [ "$(readlink "$src/Applications")" = "/Applications" ] || exit 41\n'
                '[ -d "$src/Moments.app" ] || exit 42\n'
                'printf "unsigned-dmg-payload" > "$out"\n',
            )
            write_stub(
                "codesign",
                f'printf "%s\\n" "$*" >> "{codesign_log}"\n'
                'exit 0\n',
            )
            write_stub(
                "xcrun",
                f'printf "%s\\n" "$*" >> "{xcrun_log}"\n'
                'if [ "$1" = "notarytool" ] && [ "$2" = "submit" ]; then\n'
                '  printf \'{"status":"Accepted","id":"sub-123"}\\n\'\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "stapler" ] && [ "$2" = "staple" ]; then\n'
                '  printf "+stapled-ticket" >> "$3"\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
            )
            write_stub(
                "plutil",
                'key="$2"\n'
                'python3 -c \'import json, sys; data = json.load(sys.stdin); print(data[sys.argv[1]])\' "$key"\n',
            )
            write_stub("sw_vers", 'echo "26.0"\n')

            env = {
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_ENV": str(github_env),
                "RELEASE_OUT": str(release_out),
                "VERSION": "0.11.0",
                "BUILD_NUMBER": "42",
                "COMMIT_SHORT": "abc1234",
                "XCODE_VERSION": "Xcode 26.0",
                "SIGNING_IDENTITY": "Developer ID Application: Synthetic (ABCDE12345)",
                "SIGNING_KEYCHAIN": str(runner_temp / "moments-signing.keychain-db"),
                "NOTARY_PROFILE": "moments-notary-1",
                "NOTARIZE": "true",
                "SIGNED_CONTAINER_ENV": "Production",
                "SIGNED_APS_ENV": "production",
            }

            r1 = subprocess.run([self.SYSTEM_BASH, "-c", build_script], env=env, capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            for line in github_env.read_text(encoding="utf-8").splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    env[k] = v

            dmg_path = Path(env["RELEASE_DMG_PATH"])
            self.assertEqual(dmg_path.name, "Moments_macOS_arm64_0.11.0.dmg")
            self.assertEqual(srcfolder_entries.read_text(encoding="utf-8").splitlines(), ["Applications", "Moments.app"])
            self.assertFalse((release_out / "dmg-root").exists())
            pre_staple_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()

            codesign_calls = codesign_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(codesign_calls), 2)
            self.assertIn("--force --sign Developer ID Application: Synthetic (ABCDE12345) --timestamp", codesign_calls[0])
            self.assertIn("--verify --verbose=2", codesign_calls[1])

            r2 = subprocess.run([self.SYSTEM_BASH, "-c", notarize_script], env=env, capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            post_staple_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
            self.assertNotEqual(pre_staple_sha, post_staple_sha)
            xcrun_calls = xcrun_log.read_text(encoding="utf-8").splitlines()
            self.assertIn(f"notarytool submit {dmg_path}", xcrun_calls[0])
            self.assertIn(f"stapler staple {dmg_path}", xcrun_calls[1])
            self.assertIn(f"stapler validate {dmg_path}", xcrun_calls[2])

            r3 = subprocess.run([self.SYSTEM_BASH, "-c", sha_script], env=env, capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)

            sha_file = Path(f"{dmg_path}.sha256")
            self.assertEqual(
                sha_file.read_text(encoding="utf-8"),
                f"{post_staple_sha}  Moments_macOS_arm64_0.11.0.dmg\n",
            )
            build_info = (Path(env["RELEASE_STAGE"]) / "BUILD-INFO.txt").read_text(encoding="utf-8")
            self.assertIn("artifact: Moments_macOS_arm64_0.11.0.dmg", build_info)
            self.assertIn(f"sha256: {post_staple_sha}", build_info)
            self.assertEqual(
                sorted(p.name for p in Path(env["RELEASE_STAGE"]).iterdir()),
                ["BUILD-INFO.txt", "Moments_macOS_arm64_0.11.0.dmg", "Moments_macOS_arm64_0.11.0.dmg.sha256"],
            )

    def test_release_step_creates_draft_or_updates_existing_and_cleans_legacy_assets(self):
        script = self.script_for("Create or update GitHub Release")
        for mode in ("create_new", "update_published"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                repo = base / "repo"
                (repo / "docs" / "release-notes").mkdir(parents=True)
                (repo / "docs" / "release-notes" / "0.11.0.md").write_text("# Moments 0.11.0\n\n## 中文\n新版本。\n", encoding="utf-8")
                runner_temp = base / "runner_temp"
                stage = runner_temp / "release-upload"
                stage.mkdir(parents=True)
                dmg_path = stage / "Moments_macOS_arm64_0.11.0.dmg"
                sha_path = stage / "Moments_macOS_arm64_0.11.0.dmg.sha256"
                info_path = stage / "BUILD-INFO.txt"
                appcast_path = stage / "appcast.xml"
                appcast_path.write_text("<rss/>\n", encoding="utf-8")
                dmg_path.write_bytes(b"dmg")
                sha_path.write_text("deadbeef  Moments_macOS_arm64_0.11.0.dmg\n", encoding="utf-8")
                info_path.write_text("artifact: Moments_macOS_arm64_0.11.0.dmg\nsha256: deadbeef\n", encoding="utf-8")

                bin_dir = base / "bin"
                bin_dir.mkdir()
                gh_log = base / "gh.log"
                gh_stub = bin_dir / "gh"
                gh_stub.write_text(
                    "#!/bin/sh\n"
                    f'printf "%s\\n" "$*" >> "{gh_log}"\n'
                    'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                    '  if [ "${MOCK_RELEASE_EXISTS:-false}" = "false" ]; then\n'
                    '    exit 1\n'
                    '  fi\n'
                    '  case "$*" in\n'
                    '    *"--json assets"*)\n'
                    '      printf "%s\\n" "Moments-0.11.0-42.zip" "Moments-0.11.0-42.zip.sha256" "BUILD-INFO.txt" "Moments_macOS_arm64_0.11.0.dmg" "Moments_macOS_arm64_0.11.0.dmg.sha256"\n'
                    '      exit 0\n'
                    '      ;;\n'
                    '    *)\n'
                    '      printf \'{"isDraft":false}\\n\'\n'
                    '      exit 0\n'
                    '      ;;\n'
                    '  esac\n'
                    'fi\n'
                    'exit 0\n',
                    encoding="utf-8",
                )
                gh_stub.chmod(0o755)
                jq_stub = bin_dir / "jq"
                jq_stub.write_text(
                    "#!/bin/sh\n"
                    'python3 -c \'import json, sys; print(str(json.load(open(sys.argv[1]))["isDraft"]).lower())\' "$3"\n',
                    encoding="utf-8",
                )
                jq_stub.chmod(0o755)

                env = {
                    "PATH": f"{bin_dir}:{os.environ['PATH']}",
                    "RUNNER_TEMP": str(runner_temp),
                    "RELEASE_STAGE": str(stage),
                    "RELEASE_DMG_PATH": str(dmg_path),
                    "VERSION": "0.11.0",
                    "RELEASE_TAG": "v0.11.0",
                    "GH_TOKEN": "stub-token",
                    "MOCK_RELEASE_EXISTS": "true" if mode == "update_published" else "false",
                }
                result = subprocess.run(
                    [self.SYSTEM_BASH, "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                notes_text = (runner_temp / "release-notes.md").read_text(encoding="utf-8")
                self.assertIn("artifact: Moments_macOS_arm64_0.11.0.dmg", notes_text)
                self.assertIn("sha256: deadbeef", notes_text)

                calls = gh_log.read_text(encoding="utf-8").splitlines()
                if mode == "create_new":
                    create_calls = [c for c in calls if c.startswith("release create ")]
                    self.assertEqual(len(create_calls), 1)
                    self.assertIn("--draft", create_calls[0])
                    self.assertIn(str(dmg_path), create_calls[0])
                    self.assertIn(str(sha_path), create_calls[0])
                    self.assertIn(str(appcast_path), create_calls[0])
                    self.assertNotIn("BUILD-INFO.txt", create_calls[0])
                else:
                    upload_calls = [c for c in calls if c.startswith("release upload ")]
                    self.assertEqual(len(upload_calls), 1)
                    self.assertIn("--clobber", upload_calls[0])
                    self.assertIn(str(dmg_path), upload_calls[0])
                    self.assertIn(str(sha_path), upload_calls[0])
                    self.assertIn(str(appcast_path), upload_calls[0])
                    self.assertNotIn("BUILD-INFO.txt", upload_calls[0])

                    edit_calls = [c for c in calls if c.startswith("release edit ")]
                    self.assertEqual(len(edit_calls), 1)
                    self.assertNotIn("--draft", edit_calls[0])
                    self.assertIn("--title Moments v0.11.0", edit_calls[0])
                    self.assertIn("--notes-file", edit_calls[0])

                    delete_calls = [c for c in calls if c.startswith("release delete-asset ")]
                    self.assertEqual(
                        delete_calls,
                        [
                            "release delete-asset v0.11.0 Moments-0.11.0-42.zip --yes",
                            "release delete-asset v0.11.0 Moments-0.11.0-42.zip.sha256 --yes",
                            "release delete-asset v0.11.0 BUILD-INFO.txt --yes",
                        ],
                    )

    def test_cleanup_step_handles_unset_env_and_removes_local_xcconfig(self):
        script = self.script_for("Clean up temporary keychain and profiles")
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / "repo"
            local_xcconfig = repo / "macos" / "Config" / "Local.xcconfig"
            local_xcconfig.parent.mkdir(parents=True)
            local_xcconfig.write_text("DEVELOPMENT_TEAM = ABCDE12345\n", encoding="utf-8")
            runner_temp = base / "runner_temp"
            runner_temp.mkdir()
            (runner_temp / "developer-id.p12").write_bytes(b"stub")

            result = subprocess.run(
                [self.SYSTEM_BASH, "-c", script],
                cwd=repo,
                env={"PATH": os.environ["PATH"], "RUNNER_TEMP": str(runner_temp), "HOME": str(base)},
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(local_xcconfig.exists())
            self.assertFalse((runner_temp / "developer-id.p12").exists())


if __name__ == "__main__":
    unittest.main()
