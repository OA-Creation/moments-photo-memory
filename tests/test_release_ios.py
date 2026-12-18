"""scripts/release_ios.sh and scripts/iphone_selfcheck.sh, checked through
their --dry-run plans (signing and devices exist only on the owner's Mac)."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RELEASE = ROOT / "scripts" / "release_ios.sh"
SELFCHECK = ROOT / "scripts" / "iphone_selfcheck.sh"


def run(script, *arguments, team="ABCDE12345", extra=None):
    environment = {k: v for k, v in os.environ.items() if not k.startswith(("MOMENTS_TEAM_ID", "MOMENTS_ASC_"))}
    if team is not None:
        environment["MOMENTS_TEAM_ID"] = team
    environment.update(extra or {})
    return subprocess.run(["bash", str(script), *arguments, "--dry-run"],
                          cwd=ROOT, env=environment, capture_output=True, text=True)


class ReleaseIOSTests(unittest.TestCase):
    def plan(self, *arguments, **keywords):
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory]))
        out = Path(directory) / "builds.noindex" / "x"
        result = run(RELEASE, "--out", str(out), *arguments, **keywords)
        return result, out

    def test_archives_the_real_identity_for_icloud_production(self):
        result, _ = self.plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = result.stdout
        self.assertIn("xcodebuild archive", plan)
        self.assertIn("-scheme MomentsPhone", plan)
        self.assertIn("generic/platform=iOS", plan)
        self.assertIn("MOMENTS_PHONE_BUNDLE_ID=com.momentsphotomemory.Moments ", plan)
        self.assertIn("MOMENTS_PHONE_DISPLAY_NAME=Moments ", plan)
        self.assertIn("MOMENTS_PHONE_APP_GROUP=group.com.momentsphotomemory.Moments", plan)
        self.assertIn("MOMENTS_PHONE_ENTITLEMENTS=Config/MomentsPhone.entitlements", plan)
        self.assertIn("MOMENTS_SHARE_EXT_ENTITLEMENTS=Config/MomentsShareExtension.entitlements", plan)
        self.assertIn("MOMENTS_PHONE_ICLOUD_CONTAINER=iCloud.com.momentsphotomemory.Moments", plan)
        self.assertIn("MOMENTS_PHONE_ICLOUD_ENVIRONMENT=Production", plan)
        self.assertIn("MOMENTS_APS_ENVIRONMENT=production", plan)
        self.assertIn("DEVELOPMENT_TEAM=ABCDE12345", plan)
        self.assertNotIn(".dev", plan)

    def test_uploads_only_when_asked(self):
        result, out = self.plan()
        self.assertEqual(result.stdout.count("xcodebuild -exportArchive"), 1)
        self.assertIn("ExportOptions.plist", result.stdout)
        self.assertNotIn("ExportOptions-upload.plist", result.stdout)
        self.assertIn("uploaded: no", result.stdout)
        options = (out / "ExportOptions.plist").read_text()
        self.assertIn("<string>app-store-connect</string>", options)
        self.assertIn("<key>destination</key>\n\t<string>export</string>", options)

        result, out = self.plan("--upload")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("xcodebuild -exportArchive"), 2)
        self.assertIn("ExportOptions-upload.plist", result.stdout)
        upload = (out / "ExportOptions-upload.plist").read_text()
        self.assertIn("<key>destination</key>\n\t<string>upload</string>", upload)

    def test_api_key_goes_to_every_xcodebuild_that_signs(self):
        result, _ = self.plan("--upload", extra={
            "MOMENTS_ASC_KEY_PATH": "/keys/AuthKey.p8", "MOMENTS_ASC_KEY_ID": "KEY", "MOMENTS_ASC_ISSUER_ID": "ISSUER"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("-authenticationKeyPath /keys/AuthKey.p8"), 3)
        result, _ = self.plan(extra={"MOMENTS_ASC_KEY_PATH": "/keys/AuthKey.p8"})
        self.assertNotEqual(result.returncode, 0)

    def test_refuses_without_a_team_or_outside_noindex(self):
        result, _ = self.plan(team=None)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no team", result.stderr)
        result = run(RELEASE, "--out", "/tmp/not-indexed-guard/x")
        self.assertEqual(result.returncode, 2)

    def test_one_version_for_both_apps(self):
        project = (ROOT / "macos/project.yml").read_text()
        phone = project.split("  MomentsPhone:\n", 1)[1].split("\n  MomentsPhoneTests:\n", 1)[0]
        mac = project.split("  MomentsPhone:\n", 1)[0]
        version = lambda block: block.split("MARKETING_VERSION:", 1)[1].split("\n", 1)[0].strip().strip('"')
        self.assertEqual(version(phone), version(mac))

    def test_iphone_app_explains_photos_access_in_three_languages(self):
        import json
        project = (ROOT / "macos/project.yml").read_text()
        phone = project.split("  MomentsPhone:\n", 1)[1].split("\n  MomentsPhoneTests:\n", 1)[0]
        self.assertIn("INFOPLIST_KEY_NSPhotoLibraryUsageDescription:", phone)
        catalog = json.loads((ROOT / "macos/Sources/MomentsPhone/App/InfoPlist.xcstrings").read_text())
        languages = catalog["strings"]["NSPhotoLibraryUsageDescription"]["localizations"]
        self.assertEqual(set(languages), {"en", "de", "zh-Hans"})

    def test_iphone_app_explains_microphone_access_in_four_languages(self):
        import json
        expected_copy = {
            "de": "Moments nutzt das Mikrofon, damit du Spracherinnerungen und die Geräusche des Augenblicks zu deinen Fotos aufnehmen kannst. Aufnahmen bleiben in deiner Mediathek und in den Kapiteln, die du teilst.",
            "en": "Moments uses the microphone so you can record voice memories and the sounds around a photo. Recordings stay in your library and the chapters you choose to share.",
            "es": "Moments usa el micrófono para que puedas grabar recuerdos de voz y el sonido del momento junto a tus fotos. Las grabaciones se quedan en tu biblioteca y en los capítulos que elijas compartir.",
            "zh-Hans": "Moments 需要使用麦克风，帮你把此刻的声音和想说的话留成照片下的语音回忆。录音只保存在你的资料库和你选择共享的篇章里。",
        }
        project = (ROOT / "macos/project.yml").read_text(encoding="utf-8")
        phone = project.split("  MomentsPhone:\n", 1)[1].split("\n  MomentsPhoneTests:\n", 1)[0]
        self.assertIn(f'INFOPLIST_KEY_NSMicrophoneUsageDescription: "{expected_copy["en"]}"', phone)
        self.assertNotIn("INFOPLIST_KEY_NSSpeechRecognitionUsageDescription", phone)
        catalog = json.loads((ROOT / "macos/Sources/MomentsPhone/App/InfoPlist.xcstrings").read_text(encoding="utf-8"))
        self.assertNotIn("NSSpeechRecognitionUsageDescription", catalog["strings"])
        languages = catalog["strings"]["NSMicrophoneUsageDescription"]["localizations"]
        self.assertEqual(set(languages), set(expected_copy))
        for lang, expected in expected_copy.items():
            unit = languages[lang]["stringUnit"]
            self.assertEqual(unit["state"], "translated")
            self.assertEqual(unit["value"], expected)

    def test_release_ios_script_checks_microphone_usage_description_and_syntax(self):
        bash_bin = "/bin/bash" if Path("/bin/bash").exists() else "bash"
        syntax = subprocess.run([bash_bin, "-n", str(RELEASE)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)
        script = RELEASE.read_text(encoding="utf-8")
        self.assertIn('[[ -n "$(value NSMicrophoneUsageDescription)" ]]', script)


class SelfCheckScriptTests(unittest.TestCase):
    def test_install_signs_the_test_app_for_the_phone(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run(SELFCHECK, "install", "--out", directory)
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = result.stdout
        self.assertIn("-scheme MomentsPhone", plan)
        self.assertIn("-configuration Debug", plan)
        self.assertIn("-allowProvisioningDeviceRegistration", plan)
        self.assertIn("DEVELOPMENT_TEAM=ABCDE12345", plan)
        # The test app as committed: no real identity, no iCloud.
        self.assertNotIn("MOMENTS_PHONE_BUNDLE_ID", plan)
        self.assertNotIn("MOMENTS_PHONE_ENTITLEMENTS", plan)
        self.assertIn("devicectl device install app", plan)

    def test_sample_and_collect_trade_files_with_the_test_app_only(self):
        with tempfile.TemporaryDirectory() as directory:
            sample = run(SELFCHECK, "sample", "--out", directory)
            collect = run(SELFCHECK, "collect", "--out", directory)
        for result in (sample, collect):
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("--domain-identifier com.momentsphotomemory.Moments.dev", result.stdout)
            self.assertIn("swiftc -O", result.stdout)
        self.assertIn("devicectl device copy to", sample.stdout)
        self.assertIn("Documents/SelfCheck/mac-sample.json", sample.stdout)
        self.assertIn("sample 20", sample.stdout)
        self.assertIn("devicectl device copy from", collect.stdout)
        self.assertIn("Documents/SelfCheck/phone-report.json", collect.stdout)
        self.assertIn(" verify ", collect.stdout)

    def test_files_never_go_into_the_repository(self):
        result = run(SELFCHECK, "collect", "--out", str(ROOT / "selfcheck-out"))
        self.assertEqual(result.returncode, 2)
        self.assertFalse((ROOT / "selfcheck-out").exists())

    def test_file_names_match_the_app(self):
        swift = (ROOT / "macos/Sources/MomentsPhone/Debug/SelfCheck.swift").read_text()
        script = SELFCHECK.read_text()
        helper = (ROOT / "scripts/iphone_selfcheck_mac.swift").read_text()
        for name in ('"SelfCheck"', '"mac-sample.json"', '"phone-report.json"', '"com.momentsphotomemory.Moments.dev"'):
            if name == '"com.momentsphotomemory.Moments.dev"':
                self.assertIn(name.strip('"'), (ROOT / "macos/Config/MomentsPhone.xcconfig").read_text())
                continue
            self.assertIn(name, swift)
        self.assertIn('container_dir="Documents/SelfCheck"', script)
        self.assertIn('"moments-selfcheck-sample-1"', swift)
        self.assertIn('"moments-selfcheck-sample-1"', helper)


if __name__ == "__main__":
    unittest.main()
