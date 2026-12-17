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

    def test_both_entitlements_declare_application_groups(self):
        with open(MACOS / "Config" / "Moments.entitlements", "rb") as handle:
            mac_ent = plistlib.load(handle)
        self.assertEqual(mac_ent["com.apple.security.application-groups"], ["$(MOMENTS_APP_GROUP)"])

        with open(MACOS / "Config" / "MomentsPhone.entitlements", "rb") as handle:
            phone_ent = plistlib.load(handle)
        self.assertEqual(phone_ent["com.apple.security.application-groups"], ["$(MOMENTS_PHONE_APP_GROUP)"])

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
                ("valid_dict", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 10}}}}, True),
                ("valid_predicate", {"NSExtension": {"NSExtensionAttributes": {"NSExtensionActivationRule": "SUBQUERY(extensionItems, $x, $x.attachments.@count > 0).@count > 0"}}}, True),
            ]

            for label, block in blocks:
                patched = block.replace("/usr/libexec/PlistBuddy", str(plist_buddy))
                for case_name, payload, should_pass in cases:
                    info_path = root / f"{case_name}.plist"
                    with open(info_path, "wb") as h:
                        plistlib.dump(payload, h)
                    script = f"set -euo pipefail\nappex_name=MomentsShareExtension.appex\nappex_info='{info_path}'\n{patched}\n"
                    res = subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True)
                    if should_pass:
                        self.assertEqual(res.returncode, 0, f"{label}/{case_name} unexpectedly failed: {res.stderr}")
                    else:
                        self.assertNotEqual(res.returncode, 0, f"{label}/{case_name} unexpectedly passed")


if __name__ == "__main__":
    unittest.main()
