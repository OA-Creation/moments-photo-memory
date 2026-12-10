"""Release identity, entitlements and the Developer ID release script.

The Mac build itself runs on the hosted runner; these checks cover what a
Linux sandbox can see: the committed configuration and the script's plan
(--dry-run prints the commands instead of running them).
"""
import importlib.util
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
        # Not sandboxed: the app reads folders and other placeholder builds' settings.
        self.assertNotIn("com.apple.security.app-sandbox", entitlements)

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
        # Each app carries its own entitlements. The UI test runner has its
        # own, which may only let it listen (a fake AI service on 127.0.0.1).
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_ENTITLEMENTS)"), 1)
        phone_block = project.split("  MomentsPhone:\n", 1)[1].split("\n  MomentsPhoneTests:\n", 1)[0]
        self.assertIn("CODE_SIGN_ENTITLEMENTS: $(MOMENTS_PHONE_ENTITLEMENTS)", phone_block)
        self.assertEqual(project.count("CODE_SIGN_ENTITLEMENTS"), 3)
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
        self.assertEqual(settings["MOMENTS_PHONE_ENTITLEMENTS"], "")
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
            self.assertIn("notarytool submit", plan)
            self.assertIn("--keychain-profile moments-notary", plan)
            self.assertIn("stapler staple", plan)
            self.assertNotIn("git tag", plan)
            self.assertNotIn("git push", plan)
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
            "APPLE_CERTIFICATE",
            "APPLE_CERTIFICATE_PASSWORD",
            "APPLE_PROVISIONING_PROFILE",
            "APPLE_TEAM_ID",
            "APPLE_ID",
            "APPLE_PASSWORD",
            "scripts/check_app_archs.sh",
            "scripts/check_date_symbols.sh",
            "codesign --verify --deep --strict",
            "xcrun notarytool submit",
            "xcrun stapler staple",
            "BUILD-INFO.txt",
            "docs/release-notes/${VERSION}.md",
            "--notes-file",
            "--draft",
        ):
            self.assertIn(expected, workflow)

    def test_release_notes_0_11_0_is_bilingual(self):
        notes = (ROOT / "docs" / "release-notes" / "0.11.0.md").read_text(encoding="utf-8")
        self.assertIn("## 中文", notes)
        self.assertIn("## English", notes)
        self.assertLess(notes.index("## 中文"), notes.index("## English"))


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
        for name in ("xcodebuild", "xcodegen", "xcrun", "codesign", "ditto", "spctl", "plutil", "shasum"):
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
        if stripped.startswith("name:") and lines[i].lstrip() == stripped:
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
                expanded_entitlements_path = out_dir / "Moments.expanded.entitlements"
                expanded_text = expanded_entitlements_path.read_text(encoding="utf-8")
                self.assertNotIn("$(", expanded_text)
                with open(expanded_entitlements_path, "rb") as handle:
                    entitlements = plistlib.load(handle)
                self.assertEqual(entitlements["com.apple.developer.icloud-container-identifiers"], [CONTAINER])
                self.assertEqual(entitlements["com.apple.developer.aps-environment"], "production")
                self.assertIs(entitlements["com.apple.security.personal-information.photos-library"], True)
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
