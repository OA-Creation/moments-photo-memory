"""Build the isolated #753 iPhone probe. Never install, launch or uninstall an app."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


BUNDLE = "com.momentsphotomemory.Moments.voice753"


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def output(*args):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    require(result.returncode == 0, f"{args[0]} failed (exit {result.returncode}).")
    return result.stdout


def connected_phone(offline=False):
    devices = json.loads(output("xcrun", "devicectl", "list", "devices", "-q", "-j", "-"))
    phones = [d for d in devices["result"]["devices"]
              if d["hardwareProperties"].get("deviceType") == "iPhone"
              and d["connectionProperties"].get("pairingState") == "paired"
              and d["deviceProperties"].get("developerModeStatus") == "enabled"
              and (offline or (d["connectionProperties"].get("transportType") == "wired"
                               and d["connectionProperties"].get("tunnelState") == "connected"))]
    require(len(phones) == 1, "Expected one paired development iPhone.")
    phone = phones[0]
    return phone["hardwareProperties"]["udid"]


def wildcard_profile(udid):
    identities = output("security", "find-identity", "-p", "codesigning", "-v").decode()
    for root in ("Developer/Xcode/UserData", "MobileDevice"):
        folder = Path.home() / "Library" / root / "Provisioning Profiles"
        for file in folder.glob("*.mobileprovision"):
            profile = plistlib.loads(output("security", "cms", "-D", "-i", file))
            team = profile["TeamIdentifier"][0]
            ent = profile["Entitlements"]
            if ("iOS" not in profile["Platform"] or not ent.get("get-task-allow")
                    or ent.get("application-identifier") != team + ".*"
                    or profile["ExpirationDate"] <= datetime.datetime.utcnow()
                    or udid not in profile.get("ProvisionedDevices", [])):
                continue
            for cert in profile["DeveloperCertificates"]:
                fingerprint = hashlib.sha1(cert).hexdigest().upper()
                if any(fingerprint in line and "Apple Development" in line
                       for line in identities.splitlines()):
                    return team, profile["UUID"], fingerprint, file
    raise SystemExit("No local wildcard development profile matches this phone and identity.")


def replace_once(file, old, new):
    source = file.read_text()
    require(source.count(old) == 1, "Recheck probe against " + file.name)
    file.write_text(source.replace(old, new))


def prepare(root):
    # Only the exported tree is edited. Keep the stock app's permission strings,
    # recording, storage and analysis code, with no other targets or URL handlers.
    spec = root / "project.yml"
    source = spec.read_text()
    spec.write_text(source[:source.index("  Sparkle:")] + "\ntargets:\n"
                    + source[source.index("  MomentsPhone:\n"):source.index("      - target: MomentsPhoneWidgets")]
                    + source[source.index("    settings:", source.index("      - target: MomentsShareExtension")):
                             source.index("    scheme:", source.index("  MomentsPhone:\n"))]
                    + "    scheme:\n      gatherCoverageData: false\n")
    info = root / "Config/MomentsPhone-Info.plist"
    data = plistlib.loads(info.read_bytes())
    for key in ("CFBundleURLTypes", "CKSharingSupported"):
        data.pop(key)
    info.write_bytes(plistlib.dumps(data))
    app = root / "Sources/MomentsPhone/App"
    # Even a Home Screen launch opens only the synthetic in-memory library.
    replace_once(app / "PhoneLaunch.swift",
                 "reading(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)",
                 'UserDefaults.standard.register(defaults: ["MomentsVoiceMemories": true])\n'
                 '        return PhoneLaunch(library: .inMemory, scenario: .threeChapters, '
                 'link: .photo("D0028"), isUnitTestHost: false)')
    session = app / "PhoneSession.swift"
    original = session.read_text()
    first = original.index("        let uiVoiceRecorder = ")
    last = original.index("        if VoiceMemoriesFlag.isEnabled", first)
    session.write_text(original[:first] + original[last:])
    replace_once(session, """            voiceRecorder: uiVoiceRecorder,
            voicePlayer: uiVoicePlayer,
            voiceTranscriber: uiVoiceTranscriber,
            voiceMicPermission: .alwaysGranted,""", "            voiceMicPermission: .live,")
    # Persist only fixed stage labels in the test sandbox. No recording, text,
    # personal identifiers or unrestricted system logs are copied to the Mac.
    actions = app / "PhoneActions.swift"
    with actions.open("a") as swift:
        swift.write(r'''
@MainActor private func voice753(_ stage: String) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice753.log")
    let line = "Voice753 " + stage + "\n"
    let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    try? (previous + line).write(to: url, atomically: true, encoding: .utf8)
    print(line, terminator: "")
}
''')
    for old, new in [
        ("let granted = await voiceMicPermission.request()",
         'let granted = await voiceMicPermission.request(); voice753(granted ? "mic granted" : "mic denied")'),
        ("try voiceRecorder.startRecording();", 'try voiceRecorder.startRecording(); voice753("recording");'),
        ("let outcome = await self.voiceTranscriber.transcribe(",
         'voice753("saved, requesting transcription"); let outcome = await self.voiceTranscriber.transcribe('),
        ("let changed = row.transcript != u.transcript",
         'voice753((u.transcript ?? "").isEmpty ? "empty" : "SpeechAnalyzer nonempty"); let changed = row.transcript != u.transcript'),
        ("case .modelDownloadRequired(let localeID, let u):", 'case .modelDownloadRequired(let localeID, let u): voice753("model needed")'),
        ("case .failed(let u):", 'case .failed(let u): voice753("failed")'),
        ("case .unavailable(let u):", 'case .unavailable(let u): voice753("unavailable")'),
    ]:
        replace_once(actions, old, new)


def verify(app, team, uuid):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleDisplayName"] == "Voice753"
            and not info.get("MomentsCloudKitContainerIdentifier") and not info.get("MomentsAppGroupIdentifier")
            and "CFBundleURLTypes" not in info and not (app / "PlugIns").exists(), "Unexpected app identity.")
    require((app / "sample-data.json").is_file(), "Missing synthetic data.")
    catalogs = [app / (language + ".lproj") / "InfoPlist.strings" for language in ("zh-Hans", "en", "es", "de")]
    for strings in [info] + [plistlib.loads(p.read_bytes()) for p in catalogs]:
        require(strings.get("NSMicrophoneUsageDescription") and "NSSpeechRecognitionUsageDescription" not in strings,
                "Unexpected permission strings.")
    output("codesign", "--verify", "--deep", "--strict", app)
    for library in app.glob("*.dylib"):
        output("codesign", "--verify", "--strict", "-R", f'=certificate leaf[subject.OU] = "{team}"', library)
    embedded = plistlib.loads(output("security", "cms", "-D", "-i", app / "embedded.mobileprovision"))
    ent = plistlib.loads(output("codesign", "-d", "--entitlements", "-", "--xml", app))
    require(embedded["UUID"] == uuid and ent.get("application-identifier") == team + "." + BUNDLE
            and ent.get("get-task-allow") and not any("icloud" in k or "application-groups" in k for k in ent),
            "Unexpected signing entitlements.")


def sign_probe(work, profile):
    team, uuid, cert, file = profile
    app = work / "DD/Build/Products/Debug-iphoneos/MomentsPhone.app"
    shutil.copyfile(file, app / "embedded.mobileprovision")
    entitlements = work / "voice.plist"
    entitlements.write_bytes(plistlib.dumps({
        "application-identifier": team + "." + BUNDLE,
        "com.apple.developer.team-identifier": team,
        "get-task-allow": True,
    }))
    # Xcode builds Debug with a separate executable dylib. A top-level
    # signature alone leaves it unsigned even when --deep verification passes.
    for library in app.glob("*.dylib"):
        output("codesign", "--force", "--sign", cert, "--timestamp=none", library)
    output("codesign", "--force", "--sign", cert, "--timestamp=none",
           "--generate-entitlement-der", "--entitlements", entitlements, app)
    verify(app, team, uuid)
    print("Verified", BUNDLE, "at", app)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", required=True, action="store_true",
                        help="Run via mac-ci-turn --build with one wired iPhone. Build from HEAD.")
    parser.add_argument("--offline", action="store_true", help="Build for the sole known paired development iPhone.")
    args = parser.parse_args()
    # mkdtemp keeps the parent private. Use standard installed bundle modes.
    os.umask(0o022)
    os.chdir(Path(__file__).resolve().parents[1])
    profile = wildcard_profile(connected_phone(offline=args.offline))
    work = Path(tempfile.mkdtemp(prefix="voice753-", suffix=".noindex")).resolve()
    print("Private build directory:", work, flush=True)
    archive = work / "source.tar"
    subprocess.run(["git", "archive", "--output", archive, "HEAD", "macos", "demo"], check=True)
    subprocess.run(["tar", "-xf", archive, "-C", work], check=True)
    archive.unlink()
    root = work / "macos"
    prepare(root)
    subprocess.run(["xcodegen", "generate"], cwd=root, check=True)
    settings = [
        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
        "MOMENTS_PHONE_BUNDLE_ID=" + BUNDLE, "MOMENTS_PHONE_DISPLAY_NAME=Voice753",
        "MOMENTS_PHONE_ENTITLEMENTS=", "MOMENTS_PHONE_APP_GROUP=", "MOMENTS_PHONE_ICLOUD_CONTAINER=",
    ]
    with (work / "build.log").open("w") as log:
        result = subprocess.run(["xcodebuild", "-project", "Moments.xcodeproj", "-scheme", "MomentsPhone",
                                 "-configuration", "Debug", "-destination", "generic/platform=iOS",
                                 "-derivedDataPath", work / "DD", *settings, "build"],
                                cwd=root, stdout=log, stderr=subprocess.STDOUT)
    require(result.returncode == 0, "Build failed. Inspect the private build.log locally.")
    sign_probe(work, profile)


if __name__ == "__main__":
    main()
