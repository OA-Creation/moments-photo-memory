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


if __name__ == "__main__":
    unittest.main()
