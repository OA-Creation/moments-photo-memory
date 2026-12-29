"""Check the publishable source tree or the exact staged Git blobs."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
IGNORED={'.git','dist','private-data','local-data','exports','backups','research','qa',
         '__pycache__','node_modules','.venv','.derivedData','DerivedData','build','.build'}
EXACT={'.gitignore','README.md','AGENTS.md','CLAUDE.md','.github/dependabot.yml','demo/sample-data.json','docs/archive/design-notes.html','docs/ui-quality-principles.md',
       'scripts/check_date_symbols.sh','scripts/check_date_operators.sh','scripts/check_date_operators.py','scripts/check_app_archs.sh','scripts/release_mac.sh','scripts/release_ios.sh','scripts/asc_testflight.mjs','scripts/iphone_selfcheck.sh','scripts/iphone_selfcheck_mac.swift','scripts/run_page_probe_local.sh','scripts/sharing_lab_helper.sh','scripts/make_synthetic_import_fixtures.swift','scripts/make_synthetic_photo_folder.swift','scripts/make_synthetic_trip_folders.swift','scripts/ui_core_tests.txt','scripts/tour-requirements.txt',
       'docs/archive/sharing-design.md','docs/archive/README.md','docs/sharing-lab.md','docs/architecture.md','docs/third-party-notices.md','docs/privacy.md',
       # The prototype-era UI principles, superseded by docs/design/ui.md.
       'docs/archive/ui-quality-principles.md',
       # Cases that broke a design rule before scripts/check_design.py existed.
       'scripts/design_baseline.json',
       'macos/Config/Signing.xcconfig','macos/Config/Local.xcconfig.example',
       'macos/Config/Moments.entitlements','macos/Config/Moments-Info.plist',
       # The UI test runner may listen on 127.0.0.1 (a fake AI service).
       'macos/Tests/MomentsUITests/MomentsUITests.entitlements',
       'macos/Config/CloudKitSchema.ckdb',
       # What the container's Production environment holds (type and field names only).
       'macos/Config/CloudKitSchema.deployed.ckdb',
       # The iPhone app: identity and signing, Info.plist keys, entitlements,
       # its privacy manifest, and the generator of its shared sources.
       'macos/Config/MomentsPhone.xcconfig','macos/Config/MomentsPhone-Info.plist',
       'macos/Config/MomentsPhone.entitlements','macos/Config/MomentsPhoneDev.entitlements',
       'macos/Sources/MomentsPhone/App/PrivacyInfo.xcprivacy',
       'macos/Config/MomentsShareExtension.entitlements',
       'macos/Config/MomentsShareExtension-Info.plist',
       'macos/Sources/MomentsShareExtension/PrivacyInfo.xcprivacy',
       # Widget extensions: entitlements, Info.plists and privacy manifest (1C8F.1).
       'macos/Config/MomentsMacWidgets.entitlements','macos/Config/MomentsMacWidgets-Info.plist',
       'macos/Config/MomentsPhoneWidgets.entitlements','macos/Config/MomentsPhoneWidgets-Info.plist',
       'macos/Sources/MomentsWidgets/PrivacyInfo.xcprivacy',
       'macos/Sources/Moments/Assets.xcassets/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/AccentColor.colorset/Contents.json',
       # The iOS type-check of the sources the Mac and iPhone apps share.
       'scripts/check_ios_shared.sh','macos/ios-shared-sources.txt',
       # The app icon (Icon Composer bundle: light and dark artwork as SVG).
       'macos/Sources/Moments/AppIcon.icon/icon.json',
       'macos/Sources/Moments/AppIcon.icon/Assets/art-light.svg',
       'macos/Sources/Moments/AppIcon.icon/Assets/art-dark.svg',
       # The same plane, alone, for the first-launch screen.
       'macos/Sources/Moments/Assets.xcassets/PaperPlane.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/PaperPlane.imageset/PaperPlane.svg',
       'macos/Sources/Moments/Assets.xcassets/PaperPlaneNight.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/PaperPlaneNight.imageset/PaperPlaneNight.svg',
       # The chapter-film style picker's sample frames (pinned below).
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-paper.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-flat.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-brush.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-crayon.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-water.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-pixel.imageset/Contents.json',
       'macos/Sources/Moments/Assets.xcassets/FilmStyle-chalk.imageset/Contents.json'}
# The page an invitation card's code opens (tests/test_invitation_page.py).
EXACT.add('web/index.html')
# The invitation cards' drawings and the fridge's handwriting (vector, drawn by hand).
EXACT|={f'macos/Sources/Moments/Assets.xcassets/Invitation{name}.imageset/{file}'
        for name in ('Cat','Receipt','Photos','Door','Hey','Fridge','FridgeWords-zh','FridgeWords-en','FridgeWords-de')
        for file in ('Contents.json',f'Invitation{name}.svg')}
# Third-party binaries allowed only byte for byte. Regenerate SFace with
# scripts/convert_sface_coreml.py and update these hashes in the same commit.
PINNED={
 'macos/Sources/Moments/People/SFace-LICENSE.txt':'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30',
 'macos/Sources/Moments/People/SFace.mlpackage/Manifest.json':'9a9a0616a0d8c0169fe56b4c7afe25aee2a6c2099881b0d2b598a78bcfd874be',
 'macos/Sources/Moments/People/SFace.mlpackage/Data/com.apple.CoreML/model.mlmodel':'eb4d04780c12c424aca59df914a703a687906a667b7af761fb355f1f4f8a379e',
 'macos/Sources/Moments/People/SFace.mlpackage/Data/com.apple.CoreML/weights/weight.bin':'1b29383ae452c0cba52dbf7158cd84ea3d896b8f05e1bc606edb366b0f3f8c34',
 # Country outlines for trip route maps: Natural Earth 1:50m (public domain),
 # simplified and packed by hand; see WorldOutline.swift for the format.
 # The chapter-film style picker: one frame of the film studio's fictional
 # sample film (drawn by code, no photo, no real person) in each style.
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-paper.imageset/FilmStyle-paper.jpg':'befdeffca6e9df4a25fc2e158df24f95fd871b70225428464e9244aabf05bb39',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-flat.imageset/FilmStyle-flat.jpg':'fe9d20f0f0771d29cd9f468e51a3c234f8ad4ef54e03d0cc139862a06974e4db',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-brush.imageset/FilmStyle-brush.jpg':'c3b5125f0c6b6eee93259afdeb6e1ae9f167b3d2085662248623689b7c740208',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-crayon.imageset/FilmStyle-crayon.jpg':'e0aa84aba47af9d29e2ba143d1b351a4353e538f4f0ac2abaf5681438ed6903d',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-water.imageset/FilmStyle-water.jpg':'32ece52920067679f9c876942689bf23d895ee5731fe7fef352147c31e62105d',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-pixel.imageset/FilmStyle-pixel.jpg':'7323f40ad9c94f1e758ab6e4a527342e7bba17799cb9906d4aca292c8b75c23f',
 'macos/Sources/Moments/Assets.xcassets/FilmStyle-chalk.imageset/FilmStyle-chalk.jpg':'a3abae38555f7b27af726dd11e57011574389a1207015ac55c0de4fc300827b4',
 'macos/Sources/Moments/Resources/WorldOutline.bin':'fced4d2ac26d2c30e25ff10421ff7f196bc8f240c4b56e20516592100f9b8881',
 # Offline place names for the map when Apple's lookup has no answer:
 # Natural Earth 1:10m countries and towns (public domain) and
 # timezone-boundary-builder 2026f zones (ODbL); Chinese names simplified
 # with OpenCC's table while building. Rebuild with
 # scripts/build_offline_places.py and update these hashes in the same commit.
 'macos/Sources/Moments/Resources/OfflinePlaces/OfflineCountries.bin':'b99e0c07883e37b2fd5ee158505a155a2e76bc8a09414e8522623a920ce0e915',
 'macos/Sources/Moments/Resources/OfflinePlaces/OfflineTowns.bin':'77358dd83f08c7f7e479b748bbe0ab7587dd49eb9fdcea449be9f71c67db9a75',
 'macos/Sources/Moments/Resources/OfflinePlaces/OfflineTimeZones.bin':'938d52cc26ebed1fbf221cf491131e8ebbe2391dfcca129eadd7d2d511f9efb9',
 'macos/Sources/Moments/Resources/OfflinePlaces/OfflinePlaces-LICENSE.txt':'4da7a4739a08d0092c02253989ecfb499270ba70189009a226b8e91fee5191c2',
 # Light app icon rendered from AppIcon.icon (256x256 PNG, no metadata) so tools
 # like Orca's sidebar show the project icon without bundling it into the app.
 'icon.png':'150fbb3ec0d8c4ef8b86fd6de0b0449553e5b700323ffa2e2f1dfbd3ce8348a7',
}
# Gitignored per-developer files: skipped when scanning the working tree, and
# never allowlisted, so staging one fails the --staged check.
LOCAL_ONLY={'macos/Config/Local.xcconfig','macos/Config/LocalPhone.xcconfig'}
PATTERNS={
 # /Users/Shared is macOS's folder for all users, not anyone's home.
 'absolute-user-path':r'/(?:Users|home)/(?!Shared/)[^/\s]+/',
 'credential':r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{24,})',
 'private-key':r'-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----',
 'embedded-media':r'data:(?:image|audio|video)/[^;\s"\']+;base64,[A-Za-z0-9+/]{80,}',
 'source-photo-id':r'\bP\d{4}\b',
}

# What may leave the device (AGENTS.md, Privacy): an image goes into a request
# to a language model only from these files, each one flow the owner allowed.
# A new flow is the owner's decision first; then add its file here.
IMAGE_SENDERS={
 # Chapter covers (owner, 2026-12-06): the short list's thumbnails to the
 # person's own AI, once per chapter; and the test that holds what goes out.
 'macos/MomentsCore/Sources/MomentsCore/Chapters/CoverPrompt.swift',
 'macos/MomentsCore/Tests/MomentsCoreTests/Chapters/CoverPickTests.swift',
 # Drawn chapter films (owner, 2026-12-23): at most 12 small photos to the
 # person's own AI when they ask for a film; and the test of the request.
 'macos/MomentsCore/Sources/MomentsCore/DrawnFilm/DrawnFilmRequest.swift',
 'macos/MomentsCore/Tests/MomentsCoreTests/DrawnFilm/DrawnFilmRequestTests.swift',
}
# An image block in Anthropic's or an OpenAI-compatible chat request.
IMAGE_PAYLOAD=r'"image_url"|"type"\s*:\s*"image"|"media_type"\s*:'

def allowed(name):
    path=Path(name)
    if name in EXACT:
        return True
    if path.parts and path.parts[0] == 'macos' and path.suffix in {'.swift', '.yml', '.xcstrings'}:
        return True
    if path.parts[:2] == ('.github', 'workflows') and path.suffix in {'.yml', '.yaml'}:
        return True
    # The design guides in docs/design/: text only, no pictures.
    if len(path.parts) == 3 and path.parts[:2] == ('docs', 'design') and path.suffix == '.md':
        return True
    # The lists of what the owner approved in mock-ups: text only; the
    # mock-up pictures stay in the project folder.
    if len(path.parts) == 4 and path.parts[:3] == ('docs', 'design', 'approved') and path.suffix == '.md':
        return True
    # Bilingual user-facing release notes: text only, no pictures.
    if len(path.parts) == 3 and path.parts[:2] == ('docs', 'release-notes') and path.suffix == '.md':
        return True
    # Rules for coding agents, one file per area, and the reviewers they call:
    # text only.
    if len(path.parts) == 3 and path.parts[:2] in {('.claude', 'rules'), ('.claude', 'agents')} and path.suffix == '.md':
        return True
    # The lists of files each Mac workflow uses: globs, one per line.
    if len(path.parts) == 3 and path.parts[:2] == ('.github', 'ci-paths') and path.suffix == '.txt':
        return True
    if len(path.parts) == 4 and path.parts[:2] == ('.github', 'actions') and path.name in {'action.yml', 'action.yaml'}:
        return True
    return len(path.parts)==2 and path.parts[0] in {'scripts','tests'} and path.suffix=='.py'

def candidates(staged=False):
    if staged:
        result=subprocess.run(['git','ls-files','--cached','-z'],cwd=ROOT,capture_output=True,check=True)
        for raw in result.stdout.split(b'\0'):
            if not raw:continue
            name=raw.decode();data=subprocess.run(['git','show',':'+name],cwd=ROOT,capture_output=True,check=True).stdout
            yield name,data
    else:
        for folder,dirs,files in os.walk(ROOT):
            dirs[:]=[d for d in dirs if d not in IGNORED and not d.endswith(('.xcodeproj','.xcworkspace'))]
            for name in files:
                if name in IGNORED:continue  # a worktree's .git is a file
                path=Path(folder)/name
                if path.relative_to(ROOT).as_posix() in LOCAL_ONLY:continue
                yield path.relative_to(ROOT).as_posix(),path.read_bytes() if not path.is_symlink() else b'\0'

def inspect(name,data):
    if name in PINNED:
        return [] if hashlib.sha256(data).hexdigest()==PINNED[name] else ['pinned-file-changed']
    errors=[]
    if not allowed(name):errors.append('outside-source-allowlist')
    # String Catalogs grow with every translated string; their text is still
    # scanned by every pattern below.
    if len(data)>(2_000_000 if name.endswith('.xcstrings') else 300_000):errors.append('oversized-file')
    try:text=data.decode('utf-8')
    except UnicodeDecodeError:return errors+['binary-file']
    if '\0' in text:errors.append('binary-or-symlink')
    for rule,pattern in PATTERNS.items():
        if re.search(pattern,text):errors.append(rule)
    if name.endswith('.swift') and name not in IMAGE_SENDERS and re.search(IMAGE_PAYLOAD,text):
        errors.append('image-to-ai-outside-allowed-flows')
    if name=='demo/sample-data.json':
        try:
            sample=json.loads(text)
            assert sample['kind']=='synthetic-demo-only'
            assert set(sample)=={'kind','assets','groups','sourceNotes','covers'}
            for asset in sample['assets']:
                assert re.fullmatch(r'D\d{4}',asset['id'])
                assert not any(k in asset for k in ['dataURI','filename','filePath','exif','locationProvenance'])
                assert asset['date'] is None or asset['date'].startswith('2000:')
                if asset['geo']:
                    assert set(asset['geo'])=={'latitude','longitude'}
                    assert 0<=asset['geo']['latitude']<=.02 and 0<=asset['geo']['longitude']<=.02
        except (AssertionError,KeyError,TypeError,ValueError):errors.append('invalid-synthetic-demo')
    return errors

def scan(staged=False):
    failures=[];count=0
    for name,data in candidates(staged):
        count+=1
        for rule in inspect(name,data):failures.append({'file':name,'rule':rule})
    return count,failures

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--staged',action='store_true')
    count,failures=scan(parser.parse_args().staged)
    print(json.dumps({'checked_files':count,'passed':not failures,'failures':failures},ensure_ascii=False,indent=2))
    raise SystemExit(bool(failures))
