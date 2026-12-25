"""Checks for the cloud iOS TestFlight workflow and ASC helper script.

Covers everything verifiable without hitting Apple's live services:
- workflow triggers, permissions, pinned actions, zero caching, secret checks;
- manual Apple Distribution signing, ExportOptions.plist, altool upload,
  always-cleanup of the temporary .p8 key;
- hard security boundary (internal TestFlight groups only, never external
  groups or Beta App Review, and no tester assignment when internal_group
  is blank);
- macOS Bash 3.2 `set -euo pipefail` safety and `/bin/bash -n` syntax check
  for every `run:` block in the workflow;
- Node.js unit checks of `scripts/asc_testflight.mjs` (ES256 JWT generation
  and verification, `isInternalGroup === true` guard, capability payloads,
  and blank internal-group protection).
"""
from __future__ import annotations

import base64
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github" / "workflows" / "release-ios-testflight.yml"
ASC_SCRIPT = ROOT / "scripts" / "asc_testflight.mjs"
MACOS = ROOT / "macos"


def extract_run_blocks(workflow_text: str) -> list[tuple[int, str]]:
    """Extract every `run:` script block from a GitHub Actions YAML file."""
    lines = workflow_text.splitlines()
    blocks: list[tuple[int, str]] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        match = re.match(r"^(\s*)run:\s*(.*)$", line)
        if not match:
            i += 1
            continue
        base_indent = len(match.group(1))
        rest = match.group(2).strip()
        start_line = i + 1
        if rest in ("|", "|-", "|+", ">", ">-", ">+"):
            i += 1
            block_lines: list[str] = []
            content_indent: int | None = None
            while i < len(lines):
                current = lines[i]
                if current.strip() == "":
                    block_lines.append("")
                    i += 1
                    continue
                indent = len(current) - len(current.lstrip(" "))
                if indent <= base_indent:
                    break
                if content_indent is None:
                    content_indent = indent
                block_lines.append(current[min(content_indent, indent):])
                i += 1
            blocks.append((start_line, "\n".join(block_lines).rstrip() + "\n"))
        else:
            blocks.append((start_line, rest + "\n"))
            i += 1
    return blocks


class ReleaseIOSTestFlightWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.workflow = WORKFLOW.read_text(encoding="utf-8")
        self.asc_script = ASC_SCRIPT.read_text(encoding="utf-8")

    def test_triggers_only_on_tags_and_workflow_dispatch(self):
        on_block = self.workflow.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
        self.assertIn("tags:\n      - 'v*'", on_block)
        self.assertIn("workflow_dispatch:", on_block)
        self.assertIn("upload_testflight:", on_block)
        self.assertIn("internal_group:", on_block)
        self.assertIn("version:", on_block)
        self.assertNotIn("pull_request", on_block)
        self.assertNotIn("merge_group", on_block)

    def test_permissions_pinning_history_and_no_release_cache(self):
        self.assertIn("permissions:\n  contents: read", self.workflow)
        self.assertNotIn("contents: write", self.workflow)
        self.assertNotIn("actions/cache", self.workflow)
        self.assertIn("fetch-depth: 0", self.workflow)
        self.assertIn("persist-credentials: false", self.workflow)
        self.assertIn("git rev-list --count HEAD", self.workflow)
        # Every external `uses:` action must be pinned to a 40-char commit SHA.
        for match in re.finditer(r"uses:\s*(\S+)", self.workflow):
            ref = match.group(1)
            if ref.startswith("./"):
                continue
            self.assertRegex(ref, r"^[^@]+@[0-9a-f]{40}$", f"Unpinned action: {ref}")

    def test_required_secrets_signing_export_and_cleanup(self):
        for expected in (
            "APPLE_TEAM_ID",
            "ASC_KEY_ID",
            "ASC_ISSUER_ID",
            "ASC_KEY_P8",
            "vars.IOS_TESTFLIGHT_INTERNAL_GROUP",
            "xcodegen generate --spec macos/project.yml",
            "-scheme MomentsPhone",
            "-configuration Release",
            "-destination 'generic/platform=iOS'",
            "CODE_SIGN_STYLE=Manual",
            "DEVELOPMENT_TEAM=$APPLE_TEAM_ID",
            "CURRENT_PROJECT_VERSION=$BUILD_NUMBER",
            "MOMENTS_PHONE_BUNDLE_ID=com.momentsphotomemory.Moments",
            "MOMENTS_PHONE_APP_GROUP=group.com.momentsphotomemory.Moments",
            "MOMENTS_PHONE_ENTITLEMENTS=Config/MomentsPhone.entitlements",
            "MOMENTS_PHONE_ICLOUD_CONTAINER=iCloud.com.momentsphotomemory.Moments",
            "MOMENTS_PHONE_ICLOUD_ENVIRONMENT=Production",
            "MOMENTS_APS_ENVIRONMENT=production",
            "<string>app-store-connect</string>",
            "<string>manual</string>",
            "xcodebuild -exportArchive",
            "xcrun altool --validate-app --type ios",
            "xcrun altool --upload-app --type ios",
            "ITSAppUsesNonExemptEncryption",
            "NSPhotoLibraryUsageDescription",
            "NSMicrophoneUsageDescription",
            "PrivacyInfo.xcprivacy",
            "Assets.car",
            "embedded.mobileprovision",
            "IPA 已上传内部 TestFlight，当前未指定内部测试组，不会自动分发给任何测试员",
        ):
            self.assertIn(expected, self.workflow)

        # Always clean up the temporary .p8 private key file.
        cleanup_idx = self.workflow.index("Clean up signing files and upload key")
        cleanup_block = self.workflow[cleanup_idx:]
        self.assertIn("if: always()", cleanup_block)
        self.assertIn("rm -f", cleanup_block)
        self.assertIn(".p8", cleanup_block)

    def script(self, name):
        step = self.workflow.split("name: " + name + "\n", 1)[1].split("\n      - ", 1)[0]
        return extract_run_blocks(step)[0][1]

    def test_dispatch_modes_and_required_secrets(self):
        validate, release = self.workflow.split("\n  release:")
        for flag in ("upload_testflight", "verify_signing"):
            self.assertRegex(validate, rf"      {flag}:\n        description: .*\n        type: boolean\n        default: false")
        self.assertNotRegex(validate, r"secrets\.\w+ }}")
        self.assertIn("if: env.SIGN_IOS == 'false'", release)
        self.assertIn("CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build", release)
        self.assertLess(release.index("Verify exported IPA"), release.index("Install temporary App Store"))
        for step in release.split("      - name: ")[1:]:
            if "secrets.ASC_" in step:
                self.assertIn("if: env.UPLOAD_TESTFLIGHT == 'true'", step)
            if "secrets.IOS_" in step or "secrets.APPLE_" in step:
                self.assertIn("if: env.SIGN_IOS == 'true'", step)
        script = self.script("Check version alignment and required secrets")
        version = re.search(r'MARKETING_VERSION: "?([0-9.]+)', (MACOS / "project.yml").read_text())[1]
        flags = re.findall(r"^          (HAS_\w+):", validate, re.M)
        self.assertEqual(len(flags), 9)
        for event, verify, upload, missing, success in (
            ("workflow_dispatch", "", "", "HAS_", True),
            ("workflow_dispatch", "true", "false", "HAS_ASC_", True),
            ("workflow_dispatch", "true", "false", "HAS_IOS_PROFILE_MOMENTS_WIDGET", False),
            ("workflow_dispatch", "false", "true", "HAS_ASC_", False),
            ("workflow_dispatch", "false", "true", "", True),
            ("push", "", "", "", True),
            ("push", "", "", "HAS_IOS_DISTRIBUTION_CERTIFICATE", False),
        ):
            with self.subTest(event=event, missing=missing), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "output"
                env = dict(PATH=os.environ["PATH"], GITHUB_OUTPUT=str(output), INPUT_VERSION="",
                           GITHUB_REF_TYPE="tag", GITHUB_REF_NAME="v" + version, EVENT_NAME=event,
                           INPUT_VERIFY_SIGNING=verify, INPUT_UPLOAD_TESTFLIGHT=upload, INPUT_INTERNAL_GROUP="Staff")
                env.update({key: "false" if missing and key.startswith(missing) else "true" for key in flags})
                result = subprocess.run(["/bin/bash", "-c", script], env=env, cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0 if success else 1, result.stdout + result.stderr)
                if success:
                    values = dict(line.split("=", 1) for line in output.read_text().splitlines())
                    uploading = event == "push" or upload == "true"
                    self.assertEqual(values["upload_testflight"], str(uploading).lower())
                    self.assertEqual(values["sign_ios"], str(uploading or verify == "true").lower())
                    self.assertEqual(values["internal_group"], "Staff" if uploading else "")

    def test_archive_and_export_use_only_per_target_profiles(self):
        script = self.script("Archive and export iPhone app")
        project = (MACOS / "project.yml").read_text()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = dict(PATH=os.environ["PATH"], RUNNER_TEMP=tmp, GITHUB_ENV=str(root / "env"),
                       VERSION="1.2.3", BUILD_NUMBER="42", APPLE_TEAM_ID="TESTTEAM01")
            profiles = {}
            for name, target, suffix in (("PHONE", "MomentsPhone", ""), ("SHARE", "MomentsShareExtension", ".ShareExtension"),
                                         ("WIDGET", "MomentsPhoneWidgets", ".PhoneWidgets")):
                key = f"MOMENTS_{name}_PROFILE"
                settings = project.split(f"\n  {target}:\n", 1)[1].split("\n  Moments", 1)[0]
                self.assertIn(f"PROVISIONING_PROFILE_SPECIFIER: $({key})", settings)
                env[key] = profiles["com.momentsphotomemory.Moments" + suffix] = str(uuid.uuid4())
            stub = """
            xcodebuild() {
              printf '%s\\n' "$@" > "$RUNNER_TEMP/$1.args"
              if [[ "$1" == -exportArchive ]]; then
                mkdir -p "$export_dir"
                touch "$export_dir/MomentsPhone.ipa"
                cp "$export_options" "$RUNNER_TEMP/options"
              fi
            }
            """
            result = subprocess.run(["/bin/bash", "-c", stub + script], env=env, cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            for command in ("archive", "-exportArchive"):
                args = (root / (command + ".args")).read_text()
                self.assertNotRegex(args, r"-allowProvisioning|-authenticationKey|PROVISIONING_PROFILE_SPECIFIER=")
                if command == "archive":
                    self.assertIn("CODE_SIGN_STYLE=Manual", args)
                    self.assertIn("CODE_SIGN_IDENTITY=Apple Distribution", args)
                    for key in env:
                        if key.endswith("_PROFILE"):
                            self.assertIn(f"{key}={env[key]}", args)
            options = plistlib.loads((root / "options").read_bytes())
            self.assertEqual(options["provisioningProfiles"], profiles)
            self.assertEqual(options["teamID"], env["APPLE_TEAM_ID"])
            self.assertEqual(options["signingCertificate"], "Apple Distribution")
            self.assertEqual(options["signingStyle"], "manual")
            self.assertEqual(options["method"], "app-store-connect")
            self.assertEqual(options["destination"], "export")

    def test_archive_and_ipa_reject_replaced_certificates_and_profiles(self):
        script = self.script("Verify exported IPA, signature, entitlements and icon")
        verifier = script.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ios-signing").mkdir()
            env = dict(PATH=tmp + os.pathsep + os.environ["PATH"], RUNNER_TEMP=tmp,
                       SIGNER_SHA1=hashlib.sha1(b"expected").hexdigest().upper())
            for name, command in (("security", 'cat "$4"'), ("codesign", 'cp "$3/leaf" "${2#*=}0"')):
                tool = root / name
                tool.write_text("#!/bin/bash\n" + command + "\n")
                tool.chmod(0o755)
            archived = root / "Applications/MomentsPhone.app"
            exported = root / "Payload/MomentsPhone.app"
            for app in (archived, exported):
                for name, suffix in (("PHONE", ""), ("SHARE", ".ShareExtension"), ("WIDGET", ".PhoneWidgets")):
                    bundle = app if not suffix else app / "PlugIns" / (name + ".appex")
                    bundle.mkdir(parents=True)
                    env[f"MOMENTS_{name}_PROFILE"] = name
                    (bundle / "leaf").write_bytes(b"expected")
                    (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.momentsphotomemory.Moments" + suffix}))
                    (bundle / "embedded.mobileprovision").write_bytes(plistlib.dumps({"UUID": name}))

            def verify():
                return subprocess.run(["python3", "-", str(archived.parent), str(exported)], input=verifier,
                                      cwd=root, env=env, capture_output=True, text=True)

            result = verify()
            self.assertEqual(result.returncode, 0, result.stderr)
            (exported / "PlugIns/SHARE.appex/leaf").write_bytes(b"other")
            self.assertIn("Unexpected signing certificate", verify().stderr)
            (archived / "PlugIns/WIDGET.appex/embedded.mobileprovision").write_bytes(plistlib.dumps({"UUID": "other"}))
            self.assertIn("Unexpected profile", verify().stderr)

    def test_profile_checks_and_cleanup_after_partial_install(self):
        install = self.script("Install Apple Distribution identity and App Store profiles")
        cleanup = self.script("Clean up signing files and upload key")
        app = "com.momentsphotomemory.Moments"
        team = "TESTTEAM01"
        services = "com.apple.developer.icloud-services"
        phone_cases = {
            "explicit": ({}, None),
            "wildcard": ({services: "*"}, None),
            "wildcard-list": ({services: ["*"]}, None),
            "other-service": ({services: ["CloudDocuments"]}, "lacks production CloudKit"),
            "missing-services": ({services: []}, "lacks production CloudKit"),
            "container": ({services: "*", "com.apple.developer.icloud-container-identifiers": []},
                          "lacks production CloudKit"),
            "environment": ({services: "*", "com.apple.developer.icloud-container-environment": ["Development"]},
                            "lacks production CloudKit"),
            "push": ({"aps-environment": "development"}, "lacks production push"),
            "weather": ({"com.apple.developer.weatherkit": False}, "lacks WeatherKit"),
            "one-time-links": ({"com.apple.developer.icloud-extended-share-access": []}, "lacks iCloud extended share access"),
            "journal": ({"com.apple.developer.journal.allow": []}, "lacks Journaling Suggestions"),
            "keychain": ({"keychain-access-groups": []}, "lacks the app keychain group"),
        }
        widget_faults = ("expired", "team", "id", "development", "enterprise", "adhoc", "certificate", "group")
        for fault in (*phone_cases, *widget_faults):
            overrides, reason = phone_cases.get(fault, ({}, None))
            installed = 2 if fault in widget_faults else 0 if reason else 3
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                work = root / "ios-signing"
                env = dict(HOME=tmp, PATH=tmp + os.pathsep + os.environ["PATH"], RUNNER_TEMP=tmp,
                           GITHUB_ENV=str(root / "env"), APPLE_TEAM_ID=team,
                           IOS_DISTRIBUTION_CERTIFICATE="", IOS_DISTRIBUTION_CERTIFICATE_PASSWORD="",
                           TEST_FINGERPRINT=hashlib.sha1(b"synthetic").hexdigest().upper())
                # Stub security for both Bash and Python. Never touch the host keychain.
                tool = root / "security"
                tool.write_text('''#!/bin/bash
                case "$1" in
                  create-keychain) touch "$4" ;;
                  find-identity) echo "1) $TEST_FINGERPRINT \\"Apple Distribution: Test\\"" ;;
                  cms) cat "$4" ;;
                  delete-keychain) touch "$RUNNER_TEMP/deleted" ;;
                esac
                ''')
                tool.chmod(0o755)
                for key, suffix in (("", ""), ("_SHARE", ".ShareExtension"), ("_WIDGET", ".PhoneWidgets")):
                    ent = {"com.apple.developer.team-identifier": team, "application-identifier": team + "." + app + suffix,
                           "get-task-allow": False, "beta-reports-active": True,
                           "com.apple.security.application-groups": ["group." + app],
                           "aps-environment": "production", "com.apple.developer.icloud-services": ["CloudKit"],
                           "com.apple.developer.icloud-container-identifiers": ["iCloud." + app],
                           "com.apple.developer.icloud-container-environment": ["Production"],
                           "com.apple.developer.icloud-extended-share-access": ["InProcessOneTimeLinks"],
                           "com.apple.developer.weatherkit": True, "com.apple.developer.journal.allow": ["suggestions"],
                           "keychain-access-groups": [team + ".*"]}
                    profile = dict(ExpirationDate=datetime.datetime(2099, 1, 1), TeamIdentifier=[team], Platform=["iOS"],
                                   Entitlements=ent, DeveloperCertificates=[b"synthetic"], UUID=str(uuid.uuid4()))
                    if key == "":
                        ent.update(overrides)
                    if key == "_WIDGET":
                        profile.update({"expired": {"ExpirationDate": datetime.datetime(2000, 1, 1)},
                                        "team": {"TeamIdentifier": ["OTHER"]}, "enterprise": {"ProvisionsAllDevices": True},
                                        "adhoc": {"ProvisionedDevices": ["device"]},
                                        "certificate": {"DeveloperCertificates": [b"other"]}}.get(fault, {}))
                        ent.update({"id": {"application-identifier": team + ".*"}, "development": {"get-task-allow": True},
                                    "group": {"com.apple.security.application-groups": []}}.get(fault, {}))
                    env["IOS_PROFILE_MOMENTS" + key] = base64.b64encode(plistlib.dumps(profile)).decode()
                result = subprocess.run(["/bin/bash", "-c", 'base64() { cat; }\n' + install], cwd=root, env=env,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0 if installed == 3 else 1, result.stderr)
                if reason:
                    self.assertIn("IOS_PROFILE_MOMENTS " + reason, result.stderr)
                self.assertEqual(len(list(root.glob("Library/**/*.mobileprovision"))), installed)
                if installed == 3:
                    env.update(ASC_KEY_ID="TEST", ASC_KEY_P8="synthetic")
                    subprocess.run(["/bin/bash", "-c", self.script("Install temporary App Store Connect API key")],
                                   cwd=root, env=env, check=True)
                    self.assertTrue((work / "private_keys/AuthKey_TEST.p8").exists())
                subprocess.run(["/bin/bash", "-c", cleanup], cwd=root, env=env, check=True)
                self.assertTrue((root / "deleted").exists())
                self.assertFalse(work.exists())
                self.assertFalse(list(root.glob("Library/**/*.mobileprovision")))

    def test_hard_security_boundary_forbids_external_testflight_and_review(self):
        forbidden = (
            "betaAppReviewSubmissions",
            "betaAppReviewSubmission",
            "publicLinkEnabled",
            "publicLinkLimitEnabled",
        )
        for token in forbidden:
            self.assertNotIn(token, self.workflow, f"Forbidden external API token in workflow: {token}")
            self.assertNotIn(token, self.asc_script, f"Forbidden external API token in ASC script: {token}")
        # Never create new beta groups via API (prevents accidental external group creation).
        self.assertNotRegex(self.asc_script, r'api\(\s*["\']POST["\']\s*,\s*["\']/betaGroups["\']')
        self.assertIn("isInternalGroup !== true", self.asc_script)

    def test_all_run_blocks_pass_bash_n_and_avoid_bash32_empty_array_expansion(self):
        blocks = extract_run_blocks(self.workflow)
        self.assertGreaterEqual(len(blocks), 8)
        bash_bin = "/bin/bash" if Path("/bin/bash").exists() else shutil.which("bash")
        self.assertIsNotNone(bash_bin)

        for start_line, script in blocks:
            result = subprocess.run(
                [bash_bin, "-n"],
                input=script,
                text=True,
                capture_output=True,
            )
            self.assertEqual(
                result.returncode,
                0,
                f"bash -n failed for run block at line {start_line}:\n{result.stderr}\n---\n{script}",
            )
            # Detect any array initialized empty (`name=()`) and later expanded bare (`"${name[@]}"`).
            empty_arrays = set(re.findall(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=\(\s*\)", script, re.M))
            for arr_name in empty_arrays:
                bare_expansion = re.search(rf'"\$\{{{re.escape(arr_name)}\[@\]\}}"', script)
                self.assertIsNone(
                    bare_expansion,
                    f"Unsafe Bash 3.2 empty-array expansion for '{arr_name}' in run block at line {start_line}",
                )

    def test_moments_phone_plist_and_entitlements_are_testflight_ready(self):
        with open(MACOS / "Config" / "MomentsPhone-Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        self.assertIs(info["ITSAppUsesNonExemptEncryption"], False)
        self.assertEqual(info["MomentsCloudKitContainerIdentifier"], "$(MOMENTS_PHONE_ICLOUD_CONTAINER)")
        self.assertEqual(info["MomentsAppGroupIdentifier"], "$(MOMENTS_PHONE_APP_GROUP)")
        self.assertIs(info["CKSharingSupported"], True)

        with open(MACOS / "Config" / "MomentsPhone.entitlements", "rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertEqual(entitlements["com.apple.developer.icloud-services"], ["CloudKit"])
        self.assertEqual(
            entitlements["com.apple.developer.icloud-container-identifiers"],
            ["$(MOMENTS_ICLOUD_CONTAINER)"],
        )
        self.assertEqual(
            entitlements["com.apple.developer.icloud-container-environment"],
            "$(MOMENTS_PHONE_ICLOUD_ENVIRONMENT)",
        )
        self.assertEqual(entitlements["aps-environment"], "$(MOMENTS_APS_ENVIRONMENT)")
        self.assertIn("$(AppIdentifierPrefix)com.momentsphotomemory.Moments", entitlements["keychain-access-groups"])
        self.assertEqual(entitlements["com.apple.security.application-groups"], ["$(MOMENTS_APP_GROUP)"])
        # iOS needs no Mac Hardened Runtime audio-input entitlement and no background audio mode.
        self.assertNotIn("com.apple.security.device.audio-input", entitlements)
        self.assertNotIn("audio", info.get("UIBackgroundModes", []))

        privacy_path = MACOS / "Sources" / "MomentsPhone" / "App" / "PrivacyInfo.xcprivacy"
        with open(privacy_path, "rb") as handle:
            phone_privacy = plistlib.load(handle)
        self.assertIs(phone_privacy["NSPrivacyTracking"], False)
        collected = [entry["NSPrivacyCollectedDataType"] for entry in phone_privacy["NSPrivacyCollectedDataTypes"]]
        self.assertEqual(collected, ["NSPrivacyCollectedDataTypeCoarseLocation"])
        privacy_text = privacy_path.read_text(encoding="utf-8")
        self.assertIn("voice recordings", privacy_text)
        self.assertIn("voice transcription runs strictly on-device", privacy_text)
        self.assertIn('[[ -n "$(plist_val NSMicrophoneUsageDescription)" ]]', self.workflow)

        with open(MACOS / "Config" / "MomentsShareExtension-Info.plist", "rb") as handle:
            ext_info = plistlib.load(handle)
        self.assertIs(ext_info["ITSAppUsesNonExemptEncryption"], False)
        self.assertEqual(ext_info["MomentsAppGroupIdentifier"], "$(MOMENTS_PHONE_APP_GROUP)")
        rule = ext_info["NSExtension"]["NSExtensionAttributes"]["NSExtensionActivationRule"]
        self.assertIsInstance(rule, dict, "Share Extension activation rule must be an explicit dictionary, never TRUEPREDICATE")
        self.assertEqual(rule.get("NSExtensionActivationSupportsImageWithMaxCount"), 9)

        with open(MACOS / "Config" / "MomentsShareExtension.entitlements", "rb") as handle:
            ext_ent = plistlib.load(handle)
        self.assertEqual(ext_ent, {"com.apple.security.application-groups": ["$(MOMENTS_PHONE_APP_GROUP)"]})

        with open(MACOS / "Sources" / "MomentsShareExtension" / "PrivacyInfo.xcprivacy", "rb") as handle:
            ext_privacy = plistlib.load(handle)
        self.assertIs(ext_privacy["NSPrivacyTracking"], False)
        ud_reasons = [
            entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in ext_privacy["NSPrivacyAccessedAPITypes"]
            if entry["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryUserDefaults"
        ]
        self.assertEqual(ud_reasons, [["1C8F.1"]])

    def test_asc_testflight_mjs_syntax_jwt_and_internal_group_guard(self):
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is not installed in this environment")

        syntax = subprocess.run([node, "--check", str(ASC_SCRIPT)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)

        test_js = f"""
import assert from "node:assert/strict";
import {{ generateKeyPairSync, verify }} from "node:crypto";
import {{
  NO_INTERNAL_GROUP_MESSAGE,
  assertInternalBetaGroup,
  assignInternalGroup,
  buildCapabilityPayload,
  createAscJwt,
  ensureBundleId,
}} from {json.dumps(ASC_SCRIPT.as_uri())};

// 1. ES256 JWT generation & cryptographic verification using an ephemeral P-256 keypair.
const {{ privateKey, publicKey }} = generateKeyPairSync("ec", {{ namedCurve: "P-256" }});
const jwt = createAscJwt({{
  keyId: "TESTKEY123",
  issuerId: "11111111-2222-3333-4444-555555555555",
  privateKeyPem: privateKey,
  nowSeconds: 1700000000,
  ttlSeconds: 900,
}});
const parts = jwt.split(".");
assert.equal(parts.length, 3);
const header = JSON.parse(Buffer.from(parts[0], "base64url").toString("utf8"));
const payload = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8"));
assert.deepEqual(header, {{ alg: "ES256", kid: "TESTKEY123", typ: "JWT" }});
assert.deepEqual(payload, {{
  iss: "11111111-2222-3333-4444-555555555555",
  iat: 1700000000,
  exp: 1700000900,
  aud: "appstoreconnect-v1",
}});
const ok = verify(
  "sha256",
  Buffer.from(`${{parts[0]}}.${{parts[1]}}`),
  {{ key: publicKey, dsaEncoding: "ieee-p1363" }},
  Buffer.from(parts[2], "base64url"),
);
assert.equal(ok, true, "ES256 signature must verify with ieee-p1363 encoding");

// 2. assertInternalBetaGroup strict internal-only guard.
const internal = assertInternalBetaGroup(
  [{{ id: "g-int", attributes: {{ name: "Moments Internal", isInternalGroup: true }} }}],
  "Moments Internal",
);
assert.equal(internal.id, "g-int");

assert.throws(
  () => assertInternalBetaGroup(
    [{{ id: "g-ext", attributes: {{ name: "Public", isInternalGroup: false }} }}],
    "Public",
  ),
  /Refusing non-internal TestFlight group/,
);
assert.throws(
  () => assertInternalBetaGroup(
    [{{ id: "g-missing-flag", attributes: {{ name: "Mystery" }} }}],
    "Mystery",
  ),
  /Refusing non-internal TestFlight group/,
);
assert.throws(
  () => assertInternalBetaGroup([], "Moments Internal"),
  /No internal TestFlight group named/,
);

// 3. Capability payloads for ICLOUD (XCODE_6) and PUSH_NOTIFICATIONS.
const icloudPayload = buildCapabilityPayload("bid-1", "ICLOUD");
assert.equal(icloudPayload.data.attributes.capabilityType, "ICLOUD");
assert.equal(icloudPayload.data.attributes.settings[0].key, "ICLOUD_VERSION");
assert.equal(icloudPayload.data.attributes.settings[0].options[0].key, "XCODE_6");
const pushPayload = buildCapabilityPayload("bid-1", "PUSH_NOTIFICATIONS");
assert.equal(pushPayload.data.attributes.capabilityType, "PUSH_NOTIFICATIONS");
assert.throws(() => buildCapabilityPayload("bid-1", "UNKNOWN_CAP"));

// 4. Empty internalGroup makes ZERO mutating calls and logs the required Chinese message.
const blankCalls = [];
const blankLogs = [];
const blankResult = await assignInternalGroup({{
  api: async (method, path) => {{
    blankCalls.push([method, path]);
    if (path.startsWith("/apps")) return {{ data: [{{ id: "app-1", attributes: {{ name: "Moments", bundleId: "com.momentsphotomemory.Moments" }} }}] }};
    if (path.startsWith("/builds")) return {{ data: [{{ id: "b-1", attributes: {{ version: "450", processingState: "PROCESSING" }} }}] }};
    throw new Error(`Unexpected call: ${{method}} ${{path}}`);
  }},
  buildNumber: "450",
  internalGroup: "   ",
  log: (...args) => blankLogs.push(args.join(" ")),
  summaryPath: "",
}});
assert.equal(blankResult.assigned, false);
assert.equal(blankCalls.every(([method]) => method === "GET"), true);
assert.equal(blankLogs.includes(NO_INTERNAL_GROUP_MESSAGE), true);

// 5. Non-empty internalGroup refuses external group without POSTing relationships.
const extCalls = [];
await assert.rejects(
  assignInternalGroup({{
    api: async (method, path) => {{
      extCalls.push([method, path]);
      if (path.startsWith("/apps")) return {{ data: [{{ id: "app-1", attributes: {{ name: "Moments", bundleId: "com.momentsphotomemory.Moments" }} }}] }};
      if (path.startsWith("/builds")) return {{ data: [{{ id: "b-1", attributes: {{ version: "451", processingState: "VALID" }} }}] }};
      if (path.startsWith("/betaGroups")) return {{ data: [{{ id: "g-ext", attributes: {{ name: "External Testers", isInternalGroup: false }} }}] }};
      throw new Error(`Unexpected call: ${{method}} ${{path}}`);
    }},
    buildNumber: "451",
    internalGroup: "External Testers",
    log: () => {{}},
    summaryPath: "",
  }}),
  /Refusing non-internal TestFlight group/,
);
assert.equal(extCalls.every(([method]) => method === "GET"), true);

// 6. Non-empty internalGroup attaches build when isInternalGroup === true.
const intCalls = [];
const intResult = await assignInternalGroup({{
  api: async (method, path, body) => {{
    intCalls.push([method, path, body]);
    if (path.startsWith("/apps")) return {{ data: [{{ id: "app-1", attributes: {{ name: "Moments", bundleId: "com.momentsphotomemory.Moments" }} }}] }};
    if (path.startsWith("/builds")) return {{ data: [{{ id: "b-2", attributes: {{ version: "452", processingState: "VALID" }} }}] }};
    if (path.startsWith("/betaGroups?")) return {{ data: [{{ id: "g-int", attributes: {{ name: "Moments Internal", isInternalGroup: true, hasAccessToAllBuilds: false }} }}] }};
    if (method === "POST" && path === "/betaGroups/g-int/relationships/builds") return {{}};
    throw new Error(`Unexpected call: ${{method}} ${{path}}`);
  }},
  buildNumber: "452",
  internalGroup: "Moments Internal",
  log: () => {{}},
  summaryPath: "",
}});
assert.equal(intResult.assigned, true);
assert.deepEqual(intCalls.at(-1), [
  "POST",
  "/betaGroups/g-int/relationships/builds",
  {{ data: [{{ type: "builds", id: "b-2" }}] }},
]);

// 7. ensureBundleId creates missing bundle ID and enables ICLOUD + PUSH_NOTIFICATIONS.
const bidCalls = [];
const bidResult = await ensureBundleId({{
  api: async (method, path, body) => {{
    bidCalls.push([method, path, body]);
    if (method === "GET" && path.startsWith("/bundleIds?")) return {{ data: [] }};
    if (method === "POST" && path === "/bundleIds") return {{ data: {{ id: "bid-99", attributes: {{ identifier: "com.momentsphotomemory.Moments", platform: "UNIVERSAL" }} }} }};
    if (method === "GET" && path.startsWith("/bundleIds/bid-99/bundleIdCapabilities")) return {{ data: [] }};
    if (method === "POST" && path === "/bundleIdCapabilities") return {{ data: {{ id: "cap-x" }} }};
    if (method === "GET" && path.startsWith("/apps?")) return {{ data: [] }};
    throw new Error(`Unexpected call: ${{method}} ${{path}}`);
  }},
  log: () => {{}},
}});
assert.equal(bidResult.resourceId, "bid-99");
assert.deepEqual(bidResult.capabilitiesEnabled, ["ICLOUD", "PUSH_NOTIFICATIONS"]);
assert.equal(bidResult.appExists, false);
console.log("ASC_MJS_TESTS_OK");
"""
        run = subprocess.run([node, "--input-type=module", "-e", test_js], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("ASC_MJS_TESTS_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
