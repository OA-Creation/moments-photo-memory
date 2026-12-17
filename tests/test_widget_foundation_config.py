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


if __name__ == "__main__":
    unittest.main()
