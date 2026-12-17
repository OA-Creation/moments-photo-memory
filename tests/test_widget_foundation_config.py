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


if __name__ == "__main__":
    unittest.main()
