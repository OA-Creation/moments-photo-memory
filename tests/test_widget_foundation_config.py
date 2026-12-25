from __future__ import annotations

import plistlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MACOS = ROOT / "macos"


def parse_xcconfig(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith(("//", "#")) or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        values[key.strip()] = value.strip()
    return values


class WidgetFoundationConfigTests(unittest.TestCase):
    def test_app_group_settings_and_unsigned_extension_entitlements(self):
        mac_cfg = parse_xcconfig(MACOS / "Config" / "Signing.xcconfig")
        self.assertEqual(mac_cfg["MOMENTS_APP_GROUP"], "group.com.momentsphotomemory.Moments")
        self.assertEqual(mac_cfg["MOMENTS_MAC_WIDGET_ENTITLEMENTS"], "")

        phone_cfg = parse_xcconfig(MACOS / "Config" / "MomentsPhone.xcconfig")
        self.assertEqual(phone_cfg["MOMENTS_PHONE_APP_GROUP"], "")
        self.assertEqual(phone_cfg["MOMENTS_PHONE_WIDGET_ENTITLEMENTS"], "")
        self.assertEqual(phone_cfg["MOMENTS_SHARE_EXT_ENTITLEMENTS"], "")

        with open(MACOS / "Config" / "Moments-Info.plist", "rb") as handle:
            mac_info = plistlib.load(handle)
        self.assertEqual(mac_info["MomentsAppGroupIdentifier"], "$(MOMENTS_APP_GROUP)")

        with open(MACOS / "Config" / "MomentsPhone-Info.plist", "rb") as handle:
            phone_info = plistlib.load(handle)
        self.assertEqual(phone_info["MomentsAppGroupIdentifier"], "$(MOMENTS_PHONE_APP_GROUP)")

    def test_both_info_plists_register_moments_url_scheme(self):
        for name in ("Moments-Info.plist", "MomentsPhone-Info.plist"):
            with open(MACOS / "Config" / name, "rb") as handle:
                info = plistlib.load(handle)
            schemes = [
                scheme
                for entry in info.get("CFBundleURLTypes", [])
                for scheme in entry.get("CFBundleURLSchemes", [])
            ]
            self.assertIn("moments", schemes, f"{name} must register moments:// URL scheme")

    def test_both_entitlements_declare_application_groups(self):
        with open(MACOS / "Config" / "Moments.entitlements", "rb") as handle:
            mac_ent = plistlib.load(handle)
        self.assertEqual(mac_ent["com.apple.security.application-groups"], ["$(MOMENTS_APP_GROUP)"])

        with open(MACOS / "Config" / "MomentsPhone.entitlements", "rb") as handle:
            phone_ent = plistlib.load(handle)
        self.assertEqual(phone_ent["com.apple.security.application-groups"], ["$(MOMENTS_APP_GROUP)"])

    def test_entitlements_expand_non_empty_placeholders_and_dev_entitlements_omits_app_group(self):
        import re

        combined_cfg = parse_xcconfig(MACOS / "Config" / "Signing.xcconfig")
        combined_cfg.update(parse_xcconfig(MACOS / "Config" / "MomentsPhone.xcconfig"))

        def iter_strings(obj):
            if isinstance(obj, str):
                yield obj
            elif isinstance(obj, list):
                for item in obj:
                    yield from iter_strings(item)
            elif isinstance(obj, dict):
                for val in obj.values():
                    yield from iter_strings(val)

        placeholder_re = re.compile(r"\$\(([A-Za-z0-9_]+)\)")
        builtin_vars = {"AppIdentifierPrefix"}

        for filename in ("Moments.entitlements", "MomentsPhone.entitlements", "MomentsPhoneDev.entitlements"):
            path = MACOS / "Config" / filename
            raw_text = path.read_text(encoding="utf-8")
            self.assertIn("high-risk:", raw_text, f"{filename} must carry a high-risk marker")
            with open(path, "rb") as handle:
                ent = plistlib.load(handle)
            for s in iter_strings(ent):
                for var in placeholder_re.findall(s):
                    if var in builtin_vars:
                        continue
                    self.assertIn(var, combined_cfg, f"{filename} references undefined build setting $({var})")
                    self.assertTrue(
                        combined_cfg[var].strip(),
                        f"{filename} expands $({var}) to an empty string under default xcconfig settings",
                    )

        with open(MACOS / "Config" / "MomentsPhone.entitlements", "rb") as handle:
            prod_ent = plistlib.load(handle)
        with open(MACOS / "Config" / "MomentsPhoneDev.entitlements", "rb") as handle:
            dev_ent = plistlib.load(handle)
        self.assertNotIn("com.apple.security.application-groups", dev_ent)
        expected_dev = {k: v for k, v in prod_ent.items() if k != "com.apple.security.application-groups"}
        self.assertEqual(dev_ent, expected_dev)

        phone_xcconfig_text = (MACOS / "Config" / "MomentsPhone.xcconfig").read_text(encoding="utf-8")
        self.assertIn("MOMENTS_PHONE_ENTITLEMENTS = Config/MomentsPhoneDev.entitlements", phone_xcconfig_text)

    def test_phone_privacy_manifest_declares_1c8f_1_for_app_group_defaults(self):
        with open(MACOS / "Sources" / "MomentsPhone" / "App" / "PrivacyInfo.xcprivacy", "rb") as handle:
            manifest = plistlib.load(handle)
        api_types = {
            entry["NSPrivacyAccessedAPIType"]: entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
        }
        reasons = api_types["NSPrivacyAccessedAPICategoryUserDefaults"]
        self.assertIn("CA92.1", reasons)
        self.assertIn("1C8F.1", reasons)

    def test_widget_extension_entitlements_plists_and_privacy_manifest(self):
        with open(MACOS / "Config" / "MomentsMacWidgets.entitlements", "rb") as handle:
            mac_w = plistlib.load(handle)
        self.assertIs(mac_w["com.apple.security.app-sandbox"], True)
        self.assertEqual(mac_w["com.apple.security.application-groups"], ["$(MOMENTS_APP_GROUP)"])
        self.assertNotIn("com.apple.developer.icloud-services", mac_w)

        with open(MACOS / "Config" / "MomentsPhoneWidgets.entitlements", "rb") as handle:
            phone_w = plistlib.load(handle)
        self.assertEqual(phone_w["com.apple.security.application-groups"], ["$(MOMENTS_PHONE_APP_GROUP)"])
        self.assertNotIn("com.apple.developer.icloud-services", phone_w)

        for plist_name, expected_group in (
            ("MomentsMacWidgets-Info.plist", "$(MOMENTS_APP_GROUP)"),
            ("MomentsPhoneWidgets-Info.plist", "$(MOMENTS_PHONE_APP_GROUP)"),
        ):
            with open(MACOS / "Config" / plist_name, "rb") as handle:
                info = plistlib.load(handle)
            self.assertEqual(info["NSExtension"]["NSExtensionPointIdentifier"], "com.apple.widgetkit-extension")
            self.assertEqual(info["MomentsAppGroupIdentifier"], expected_group)

        with open(MACOS / "Sources" / "MomentsWidgets" / "PrivacyInfo.xcprivacy", "rb") as handle:
            manifest = plistlib.load(handle)
        self.assertIs(manifest["NSPrivacyTracking"], False)
        api_types = {
            entry["NSPrivacyAccessedAPIType"]: entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
        }
        self.assertEqual(api_types["NSPrivacyAccessedAPICategoryUserDefaults"], ["1C8F.1"])

        project = (MACOS / "project.yml").read_text(encoding="utf-8")
        self.assertIn("target: MomentsMacWidgets", project)
        self.assertIn("target: MomentsPhoneWidgets", project)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: $(MOMENTS_BUNDLE_ID).MacWidgets", project)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: $(MOMENTS_PHONE_BUNDLE_ID).PhoneWidgets", project)
        self.assertIn("macos/Sources/MomentsWidgets/**", (ROOT / ".github/ci-paths/ios.txt").read_text(encoding="utf-8"))

    def test_release_scripts_and_workflows_verify_embedded_appex_bundles(self):
        import os
        import subprocess
        import tempfile

        for script_name in ("check_app_archs.sh", "check_date_symbols.sh", "release_mac.sh", "release_ios.sh"):
            script_path = ROOT / "scripts" / script_name
            syntax = subprocess.run(["/bin/bash", "-n", str(script_path)], capture_output=True, text=True)
            self.assertEqual(syntax.returncode, 0, syntax.stderr)

        archs = (ROOT / "scripts" / "check_app_archs.sh").read_text(encoding="utf-8")
        dates = (ROOT / "scripts" / "check_date_symbols.sh").read_text(encoding="utf-8")
        for text in (archs, dates):
            self.assertIn("*.appex", text)
            self.assertIn("Contents/MacOS", text)

        mac_wf = (ROOT / ".github" / "workflows" / "release-mac.yml").read_text(encoding="utf-8")
        for expected in (
            "APPLE_MAC_WIDGET_PROVISIONING_PROFILE",
            "MOMENTS_MAC_WIDGET_ENTITLEMENTS = Config/MomentsMacWidgets.entitlements",
            "MomentsMacWidgets.appex",
            "com.momentsphotomemory.Moments.MacWidgets",
            "com.apple.security.app-sandbox",
            "WIDGET_PROFILE_UUID",
        ):
            self.assertIn(expected, mac_wf)

        ios_wf = (ROOT / ".github" / "workflows" / "release-ios-testflight.yml").read_text(encoding="utf-8")
        for expected in (
            "MomentsPhoneWidgets",
            "MomentsShareExtension",
            "MOMENTS_PHONE_APP_GROUP=group.com.momentsphotomemory.Moments",
            "MOMENTS_PHONE_WIDGET_ENTITLEMENTS=Config/MomentsPhoneWidgets.entitlements",
            "MomentsPhoneWidgets.appex",
            "TRUEPREDICATE",
        ):
            self.assertIn(expected, ios_wf)

        with tempfile.TemporaryDirectory() as tmp:
            env = {k: v for k, v in os.environ.items() if not k.startswith(("MOMENTS_TEAM_ID", "MOMENTS_ASC_"))}
            env["MOMENTS_TEAM_ID"] = "ABCDE12345"

            mac_out = Path(tmp) / "mac.noindex" / "run"
            mac_dry = subprocess.run(
                ["bash", str(ROOT / "scripts" / "release_mac.sh"), "--dry-run", "--out", str(mac_out)],
                cwd=ROOT, env=env, capture_output=True, text=True,
            )
            self.assertEqual(mac_dry.returncode, 0, mac_dry.stderr)
            self.assertIn("MOMENTS_MAC_WIDGET_ENTITLEMENTS=Config/MomentsMacWidgets.entitlements", mac_dry.stdout)
            self.assertIn("MOMENTS_APP_GROUP=group.com.momentsphotomemory.Moments", mac_dry.stdout)

            ios_out = Path(tmp) / "ios.noindex" / "run"
            ios_dry = subprocess.run(
                ["bash", str(ROOT / "scripts" / "release_ios.sh"), "--dry-run", "--out", str(ios_out)],
                cwd=ROOT, env=env, capture_output=True, text=True,
            )
            self.assertEqual(ios_dry.returncode, 0, ios_dry.stderr)
            self.assertIn("MOMENTS_PHONE_APP_GROUP=group.com.momentsphotomemory.Moments", ios_dry.stdout)
            self.assertIn("MOMENTS_PHONE_WIDGET_ENTITLEMENTS=Config/MomentsPhoneWidgets.entitlements", ios_dry.stdout)

    def test_check_app_archs_and_date_symbols_cover_flat_ios_main_executable_and_appex(self):
        import os
        import stat
        import subprocess
        import tempfile

        def write_exec(path: Path, body: str) -> None:
            path.write_text(body, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IXUSR)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub_bin = root / "bin"
            stub_bin.mkdir()
            write_exec(stub_bin / "file", "#!/bin/sh\necho 'Mach-O 64-bit executable arm64'\n")
            write_exec(stub_bin / "lipo", "#!/bin/sh\ncat \"$2\"\n")
            write_exec(stub_bin / "xcrun", "#!/bin/sh\nif [ \"$1\" = \"nm\" ]; then cat \"$3\"; fi\n")
            env = dict(os.environ)
            env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"

            # Flat iOS bundle: DemoPhone.app/DemoPhone + PlugIns/DemoWidgets.appex/DemoWidgets
            ios_app = root / "DemoPhone.app"
            ios_main = ios_app / "DemoPhone"
            ios_appex = ios_app / "PlugIns" / "DemoWidgets.appex" / "DemoWidgets"
            ios_appex.parent.mkdir(parents=True)
            ios_main.write_text("arm64\n", encoding="utf-8")
            ios_appex.write_text("arm64\n", encoding="utf-8")

            # Mac bundle: DemoMac.app/Contents/MacOS/DemoMac + Contents/PlugIns/DemoWidgets.appex/Contents/MacOS/DemoWidgets
            mac_app = root / "DemoMac.app"
            mac_main = mac_app / "Contents" / "MacOS" / "DemoMac"
            mac_appex = mac_app / "Contents" / "PlugIns" / "DemoWidgets.appex" / "Contents" / "MacOS" / "DemoWidgets"
            mac_main.parent.mkdir(parents=True)
            mac_appex.parent.mkdir(parents=True)
            mac_main.write_text("arm64\n", encoding="utf-8")
            mac_appex.write_text("arm64\n", encoding="utf-8")

            for app_path in (ios_app, mac_app):
                r_arch = subprocess.run(["bash", str(ROOT / "scripts/check_app_archs.sh"), str(app_path)], env=env, capture_output=True, text=True)
                self.assertEqual(r_arch.returncode, 0, r_arch.stderr)
                self.assertIn("2 binaries", r_arch.stdout)

                r_date = subprocess.run(["bash", str(ROOT / "scripts/check_date_symbols.sh"), str(app_path)], env=env, capture_output=True, text=True)
                self.assertEqual(r_date.returncode, 0, r_date.stderr)
                self.assertIn("2 binaries", r_date.stdout)

            # Corrupting ONLY the flat iOS main executable must fail both checks.
            ios_main.write_text("x86_64\n", encoding="utf-8")
            bad_arch = subprocess.run(["bash", str(ROOT / "scripts/check_app_archs.sh"), str(ios_app)], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad_arch.returncode, 0)
            self.assertIn("DemoPhone", bad_arch.stderr)

            ios_main.write_text("$s10Foundation4DateV2geoiySbAC_ACtFZ\n", encoding="utf-8")
            bad_date = subprocess.run(["bash", str(ROOT / "scripts/check_date_symbols.sh"), str(ios_app)], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad_date.returncode, 0)
            self.assertIn("DemoPhone", bad_date.stderr)

            # Corrupting ONLY the embedded .appex must also fail.
            ios_main.write_text("arm64\n", encoding="utf-8")
            ios_appex.write_text("x86_64\n", encoding="utf-8")
            bad_ext = subprocess.run(["bash", str(ROOT / "scripts/check_app_archs.sh"), str(ios_app)], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad_ext.returncode, 0)
            self.assertIn("DemoWidgets", bad_ext.stderr)

    def test_share_extension_activation_rule_rejects_missing_and_any_truepredicate(self):
        import re
        import stat
        import subprocess
        import sys
        import tempfile

        def extract_rule_block(path: Path) -> str:
            text = path.read_text(encoding="utf-8")
            m = re.search(r'(if \[\[ "\$appex_name" == \*ShareExtension\.appex \]\]; then.*?fi)', text, re.S)
            self.assertIsNotNone(m, f"missing ShareExtension activation rule block in {path}")
            return m.group(1)

        blocks = [
            ("release_ios.sh", extract_rule_block(ROOT / "scripts" / "release_ios.sh")),
            ("release-ios-testflight.yml", extract_rule_block(ROOT / ".github" / "workflows" / "release-ios-testflight.yml")),
        ]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plist_buddy = root / "PlistBuddy"
            plist_buddy.write_text(
                f"#!{sys.executable}\n"
                "import plistlib, sys\n"
                "cmd, plist_path = sys.argv[2], sys.argv[3]\n"
                "key_path = [p for p in cmd.split(' ', 1)[1].split(':') if p]\n"
                "with open(plist_path, 'rb') as h: cur = plistlib.load(h)\n"
                "for k in key_path:\n"
                "    if isinstance(cur, dict) and k in cur: cur = cur[k]\n"
                "    else: sys.exit(1)\n"
                "print(cur)\n",
                encoding="utf-8",
            )
            plist_buddy.chmod(plist_buddy.stat().st_mode | stat.S_IXUSR)

            cases = [
                ("missing", {"NSExtension": {"NSExtensionAttributes": {}}}, False),
                ("empty", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": ""}}}, False),
                ("whitespace", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "  \n\t "}}}, False),
                ("exact_truepredicate", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "TRUEPREDICATE"}}}, False),
                ("trailing_space", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "TRUEPREDICATE "}}}, False),
                ("lowercase", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "truepredicate"}}}, False),
                ("compound", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "SUBQUERY(x, $y, TRUE) OR TruePredicate"}}}, False),
                ("string_predicate_rejected", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "SUBQUERY(extensionItems, $x, $x.attachments.@count > 0).@count > 0"}}}, False),
                ("over_max_10", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 10}}}}, False),
                ("zero_count", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 0}}}}, False),
                ("wildcard_extra_key", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 9, "NSExtensionActivationSupportsWebURLWithMaxCount": 1}}}}, False),
                ("valid_dict_9", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 9}}}}, True),
                ("valid_dict_1", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 1}}}}, True),
            ]

            for label, block in blocks:
                patched = block.replace("/usr/libexec/PlistBuddy", str(plist_buddy))
                for fmt_name, fmt in (("xml", plistlib.FMT_XML), ("binary", plistlib.FMT_BINARY)):
                    for case_name, payload, should_pass in cases:
                        info_path = root / f"{case_name}-{fmt_name}.plist"
                        with open(info_path, "wb") as h:
                            plistlib.dump(payload, h, fmt=fmt)
                        script = f"set -euo pipefail\nappex_name=MomentsShareExtension.appex\nappex_info='{info_path}'\n{patched}\n"
                        res = subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True)
                        if should_pass:
                            self.assertEqual(res.returncode, 0, f"{label}/{fmt_name}/{case_name} unexpectedly failed: {res.stderr}")
                        else:
                            self.assertNotEqual(res.returncode, 0, f"{label}/{fmt_name}/{case_name} unexpectedly passed")

    def test_extension_entitlements_allowlist_and_app_group_plist_checks(self):
        import re
        import subprocess
        import tempfile

        for path in (ROOT / "scripts" / "release_ios.sh", ROOT / ".github" / "workflows" / "release-ios-testflight.yml"):
            text = path.read_text(encoding="utf-8")
            self.assertIn("Print :MomentsAppGroupIdentifier", text)
            self.assertIn("MomentsShareExtension.appex", text)
            m = re.search(
                r'(python3 -c \'.*?\' "\$appex_ent" "\$app_group" "\$appex_name")',
                text,
                re.S,
            )
            self.assertIsNotNone(m, f"missing extension entitlements allowlist check in {path}")
            ent_block = m.group(1)

            cases = [
                ("valid_min", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "application-identifier": "TEAM.com.momentsphotomemory.Moments.ShareExtension", "com.apple.developer.team-identifier": "TEAM", "beta-reports-active": True, "get-task-allow": False}, True),
                ("wrong_group", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments.dev"]}, False),
                ("get_task_allow", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "get-task-allow": True}, False),
                ("icloud_leak", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "com.apple.developer.icloud-services": ["CloudKit"]}, False),
                ("push_leak", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "aps-environment": "production"}, False),
                ("weatherkit_leak", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "com.apple.developer.weatherkit": True}, False),
                ("keychain_leak", {"com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"], "keychain-access-groups": ["TEAM.com.momentsphotomemory.Moments"]}, False),
            ]
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                for case_name, payload, should_pass in cases:
                    ent_path = root / f"{case_name}.plist"
                    with open(ent_path, "wb") as h:
                        plistlib.dump(payload, h)
                    script = (
                        f"set -euo pipefail\n"
                        f"appex_ent='{ent_path}'\n"
                        f"app_group='group.com.momentsphotomemory.Moments'\n"
                        f"appex_name='MomentsShareExtension.appex'\n"
                        f"{ent_block}\n"
                    )
                    res = subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True)
                    if should_pass:
                        self.assertEqual(res.returncode, 0, f"{path.name}/{case_name} failed: {res.stderr}")
                    else:
                        self.assertNotEqual(res.returncode, 0, f"{path.name}/{case_name} unexpectedly passed")

    def test_release_mac_workflow_keychain_step_validates_weatherkit_and_widget_profile(self):
        import base64
        import os
        import stat
        import subprocess
        import sys
        import tempfile
        import textwrap

        wf_text = (ROOT / ".github" / "workflows" / "release-mac.yml").read_text(encoding="utf-8")
        marker = "      - name: Configure temporary keychain, Developer ID certificate and provisioning profile\n"
        self.assertIn(marker, wf_text)
        rest = wf_text.split(marker, 1)[1]
        run_block = rest.split("        run: |\n", 1)[1].split("\n      - name: ", 1)[0]
        step_script = textwrap.dedent(run_block)

        def b64_plist(payload: dict) -> str:
            return base64.b64encode(plistlib.dumps(payload)).decode("ascii")

        def make_main_profile(*, include_weatherkit: bool = True, include_one_time_links: bool = True, is_xcode_managed: bool = False) -> dict:
            ent = {
                "com.apple.application-identifier": "ABCDE12345.com.momentsphotomemory.Moments",
                "com.apple.developer.aps-environment": "production",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.momentsphotomemory.Moments"],
                "com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"],
            }
            if include_weatherkit:
                ent["com.apple.developer.weatherkit"] = True
            if include_one_time_links:
                ent["com.apple.developer.icloud-extended-share-access"] = ["InProcessOneTimeLinks"]
            return {
                "UUID": "11111111-2222-3333-4444-555555555555",
                "IsXcodeManaged": is_xcode_managed,
                "Entitlements": ent,
            }

        def make_widget_profile(*, get_task_allow: bool = False, provisioned_devices: list[str] | None = None, is_xcode_managed: bool = False) -> dict:
            ent = {
                "com.apple.application-identifier": "ABCDE12345.com.momentsphotomemory.Moments.MacWidgets",
                "com.apple.security.application-groups": ["group.com.momentsphotomemory.Moments"],
            }
            if get_task_allow:
                ent["get-task-allow"] = True
            payload: dict = {
                "UUID": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                "IsXcodeManaged": is_xcode_managed,
                "Entitlements": ent,
            }
            if provisioned_devices is not None:
                payload["ProvisionedDevices"] = provisioned_devices
            return payload

        def run_case(main_profile: dict, widget_profile_b64: str) -> tuple[subprocess.CompletedProcess[str], str]:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                stub_bin = root / "bin"
                stub_bin.mkdir()
                runner_temp = root / "runner-temp"
                runner_temp.mkdir()
                fake_home = root / "home"
                fake_home.mkdir()
                github_env = root / "github.env"
                github_env.write_text("", encoding="utf-8")

                def write_exec(path: Path, body: str) -> None:
                    path.write_text(body, encoding="utf-8")
                    path.chmod(path.stat().st_mode | stat.S_IXUSR)

                write_exec(stub_bin / "uuidgen", "#!/bin/sh\necho 00000000-0000-0000-0000-000000000000\n")
                write_exec(
                    stub_bin / "base64",
                    f"#!{sys.executable}\n"
                    "import base64, sys\n"
                    "sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read()))\n",
                )
                write_exec(
                    stub_bin / "security",
                    "#!/bin/sh\n"
                    "case \"$1\" in\n"
                    "  find-identity) echo '  1) DEADBEEF \"Developer ID Application: Synthetic (ABCDE12345)\"' ;;\n"
                    "  list-keychains) echo '    \"/tmp/login.keychain-db\"' ;;\n"
                    "  cms) cat \"$4\" ;;\n"
                    "  *) exit 0 ;;\n"
                    "esac\n",
                )
                plist_buddy = stub_bin / "PlistBuddy"
                write_exec(
                    plist_buddy,
                    f"#!{sys.executable}\n"
                    "import plistlib, sys\n"
                    "cmd, plist_path = sys.argv[2], sys.argv[3]\n"
                    "key_path = [p for p in cmd.split(' ', 1)[1].split(':') if p]\n"
                    "with open(plist_path, 'rb') as h: cur = plistlib.load(h)\n"
                    "for k in key_path:\n"
                    "    if isinstance(cur, dict) and k in cur: cur = cur[k]\n"
                    "    else: sys.exit(1)\n"
                    "if isinstance(cur, bool): print('true' if cur else 'false')\n"
                    "else: print(cur)\n",
                )

                patched = step_script.replace("/usr/libexec/PlistBuddy", str(plist_buddy))
                env = dict(os.environ)
                env.update({
                    "PATH": f"{stub_bin}:{env.get('PATH', '')}",
                    "HOME": str(fake_home),
                    "RUNNER_TEMP": str(runner_temp),
                    "GITHUB_ENV": str(github_env),
                    "GITHUB_RUN_ID": "12345",
                    "NOTARIZE": "false",
                    "APPLE_TEAM_ID": "ABCDE12345",
                    "APPLE_CERTIFICATE": base64.b64encode(b"fake-p12").decode("ascii"),
                    "APPLE_CERTIFICATE_PASSWORD": "pw",
                    "APPLE_PROVISIONING_PROFILE": b64_plist(main_profile),
                    "APPLE_MAC_WIDGET_PROVISIONING_PROFILE": widget_profile_b64,
                    "APPLE_ID": "",
                    "APPLE_PASSWORD": "",
                })
                res = subprocess.run(["/bin/bash", "-c", patched], cwd=ROOT, env=env, capture_output=True, text=True)
                return res, github_env.read_text(encoding="utf-8")

        # Valid main + valid Developer ID widget profile succeeds and exports WIDGET_PROFILE_UUID.
        ok, gh_env = run_case(make_main_profile(), b64_plist(make_widget_profile()))
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertIn("WIDGET_PROFILE_UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", gh_env)

        # Main profile missing WeatherKit fails early.
        no_wk, _ = run_case(make_main_profile(include_weatherkit=False), b64_plist(make_widget_profile()))
        self.assertNotEqual(no_wk.returncode, 0)
        self.assertIn("WeatherKit", no_wk.stdout + no_wk.stderr)

        # So does one that cannot carry one-time invitation links.
        no_links, _ = run_case(make_main_profile(include_one_time_links=False), b64_plist(make_widget_profile()))
        self.assertNotEqual(no_links.returncode, 0)
        self.assertIn("one-time invitation links", no_links.stdout + no_links.stderr)

        # Empty or whitespace-only widget profile fails when MomentsMacWidgets is present.
        for blank in ("", "   \n\t "):
            empty_w, _ = run_case(make_main_profile(), blank)
            self.assertNotEqual(empty_w.returncode, 0)
            self.assertIn("APPLE_MAC_WIDGET_PROVISIONING_PROFILE", empty_w.stdout + empty_w.stderr)

        # Development widget profile with ProvisionedDevices fails.
        dev_devices, _ = run_case(make_main_profile(), b64_plist(make_widget_profile(provisioned_devices=["UDID-1"])))
        self.assertNotEqual(dev_devices.returncode, 0)
        self.assertIn("ProvisionedDevices", dev_devices.stdout + dev_devices.stderr)

        # Debuggable widget profile (get-task-allow=true) fails.
        dev_debug, _ = run_case(make_main_profile(), b64_plist(make_widget_profile(get_task_allow=True)))
        self.assertNotEqual(dev_debug.returncode, 0)
        self.assertIn("get-task-allow", dev_debug.stdout + dev_debug.stderr)

        # Mismatched IsXcodeManaged between main and widget profile fails.
        mismatch, _ = run_case(
            make_main_profile(is_xcode_managed=False),
            b64_plist(make_widget_profile(is_xcode_managed=True)),
        )
        self.assertNotEqual(mismatch.returncode, 0)
        self.assertIn("IsXcodeManaged", mismatch.stdout + mismatch.stderr)

    def test_release_scripts_reject_bad_app_group_and_mismatched_extension_versions(self):
        import os
        import re
        import shutil
        import subprocess
        import tempfile

        def make_temp_repo(tmp: Path, signing_text: str, project_text: str) -> Path:
            repo = tmp / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "macos" / "Config").mkdir(parents=True)
            shutil.copy2(ROOT / "scripts" / "release_mac.sh", repo / "scripts" / "release_mac.sh")
            shutil.copy2(ROOT / "scripts" / "release_ios.sh", repo / "scripts" / "release_ios.sh")
            (repo / "macos" / "Config" / "Signing.xcconfig").write_text(signing_text, encoding="utf-8")
            (repo / "macos" / "project.yml").write_text(project_text, encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.invalid"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, check=True)
            return repo

        base_signing = (MACOS / "Config" / "Signing.xcconfig").read_text(encoding="utf-8")
        base_project = (MACOS / "project.yml").read_text(encoding="utf-8")

        def run_dry(repo: Path, script_name: str, out_dir: Path) -> subprocess.CompletedProcess[str]:
            env = {k: v for k, v in os.environ.items() if not k.startswith(("MOMENTS_TEAM_ID", "MOMENTS_ASC_"))}
            env["MOMENTS_TEAM_ID"] = "ABCDE12345"
            return subprocess.run(
                ["bash", str(repo / "scripts" / script_name), "--dry-run", "--out", str(out_dir)],
                cwd=repo, env=env, capture_output=True, text=True,
            )

        # Bad App Group values must fail before archiving in both release_mac.sh and release_ios.sh.
        for bad_group in ("", "group.com.momentsphotomemory.Moments.dev", "com.invalid.group"):
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                mutated_signing = base_signing.replace(
                    "MOMENTS_APP_GROUP = group.com.momentsphotomemory.Moments",
                    f"MOMENTS_APP_GROUP = {bad_group}",
                )
                repo = make_temp_repo(tmp_path, mutated_signing, base_project)
                for script_name in ("release_mac.sh", "release_ios.sh"):
                    res = run_dry(repo, script_name, tmp_path / "out.noindex" / script_name)
                    self.assertNotEqual(res.returncode, 0, f"{script_name} accepted bad App Group {bad_group!r}")
                    self.assertNotIn("xcodebuild archive", res.stdout)

        # Mismatched MomentsMacWidgets MARKETING_VERSION fails release_mac.sh before archiving.
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            head, tail = base_project.split("  MomentsMacWidgets:\n", 1)
            mutated_project = head + "  MomentsMacWidgets:\n" + re.sub(r'MARKETING_VERSION: "[^"]+"', 'MARKETING_VERSION: "9.9.9"', tail, count=1)
            self.assertNotEqual(mutated_project, base_project)
            repo = make_temp_repo(tmp_path, base_signing, mutated_project)
            res = run_dry(repo, "release_mac.sh", tmp_path / "out.noindex" / "mac")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("MomentsMacWidgets MARKETING_VERSION", res.stderr)
            self.assertNotIn("xcodebuild archive", res.stdout)

        # Mismatched MomentsPhoneWidgets MARKETING_VERSION fails release_ios.sh before archiving.
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            head, tail = base_project.split("  MomentsPhoneWidgets:\n", 1)
            mutated_project = head + "  MomentsPhoneWidgets:\n" + re.sub(r'MARKETING_VERSION: "[^"]+"', 'MARKETING_VERSION: "9.9.9"', tail, count=1)
            self.assertNotEqual(mutated_project, base_project)
            repo = make_temp_repo(tmp_path, base_signing, mutated_project)
            res = run_dry(repo, "release_ios.sh", tmp_path / "out.noindex" / "ios")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("MomentsPhoneWidgets MARKETING_VERSION", res.stderr)
            self.assertNotIn("xcodebuild archive", res.stdout)

        # Mismatched MomentsShareExtension MARKETING_VERSION fails release_ios.sh before archiving.
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            head, tail = base_project.split("  MomentsShareExtension:\n", 1)
            mutated_project = head + "  MomentsShareExtension:\n" + re.sub(r'MARKETING_VERSION: "[^"]+"', 'MARKETING_VERSION: "9.9.9"', tail, count=1)
            self.assertNotEqual(mutated_project, base_project)
            repo = make_temp_repo(tmp_path, base_signing, mutated_project)
            res = run_dry(repo, "release_ios.sh", tmp_path / "out.noindex" / "ios-share")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("MomentsShareExtension MARKETING_VERSION", res.stderr)
            self.assertNotIn("xcodebuild archive", res.stdout)


if __name__ == "__main__":
    unittest.main()
