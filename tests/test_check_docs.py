import importlib.util
import io
import os
from pathlib import Path
import subprocess
from unittest import mock
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("check_docs", ROOT / "scripts" / "check_docs.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

AGENTS = """# Rules

See `docs/architecture.md`, `scripts/check_x.py` and `dist/`.
For example `MomentsUITests/MomentsUITests/testFoo`.

## CI

| Workflow | What |
|---|---|
| `linux.yml` | tests |

## Other
"""

ARCHITECTURE = """# Map

<!-- directories: macos/Sources/Moments -->
| Directory | What |
|---|---|
| `macos/Sources/Moments/A` | the A screen |
<!-- end directories -->

<!-- directories: macos/Sources/MomentsPhone -->
| Directory | What |
|---|---|
| `macos/Sources/MomentsPhone/C` | the C screen on iPhone |
<!-- end directories -->

<!-- directories: macos/MomentsCore/Sources/MomentsCore -->
| Directory | What |
|---|---|
| `macos/MomentsCore/Sources/MomentsCore/B` | B logic |
<!-- end directories -->

<!-- directories: . -->
| Directory | What |
|---|---|
| `.github` | CI |
| `docs` | docs |
| `macos` | app |
| `scripts` | checks |
<!-- end directories -->

<!-- checks: scripts/check_* -->
| Check | Stops | Runs in |
|---|---|---|
| `scripts/check_x.py` | x | `linux.yml` |
<!-- end checks -->
"""


class Fixture:
    """A small git repository shaped like this one."""

    def __init__(self, directory: str):
        self.root = Path(directory)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")
        self.write(".gitignore", "/dist/\nmacos/Config/Local.xcconfig\n")
        self.write("AGENTS.md", AGENTS)
        self.write("docs/architecture.md", ARCHITECTURE)
        self.write(".github/workflows/linux.yml", "name: Linux\n")
        self.write("scripts/check_x.py", "print('x')\n")
        self.write("macos/Sources/Moments/A/A.swift", "struct A {}\n")
        self.write("macos/Sources/MomentsPhone/C/C.swift", "struct C {}\n")
        self.write("macos/MomentsCore/Sources/MomentsCore/B/B.swift", "struct B {}\n")
        self.write(
            "macos/Tests/MomentsUITests/MomentsUITests.swift",
            "final class MomentsUITests: XCTestCase {\n    func testFoo() {}\n}\n",
        )
        self.commit("start")

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-c", "commit.gpgsign=false", *args],
            cwd=self.root, capture_output=True, text=True, check=True,
        ).stdout

    def write(self, name: str, text: str) -> None:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def problems(self, base=None, body=""):
        return MODULE.run(MODULE.Repo(self.root), base, body)


class CheckDocsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.repo = Fixture(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def messages(self, base=None, body=""):
        return [problem.message for problem in self.repo.problems(base, body)]

    def test_the_fixture_is_clean(self):
        self.assertEqual(self.messages(), [])

    def test_this_repository_is_clean(self):
        self.assertEqual([p.show() for p in MODULE.run(MODULE.Repo(ROOT))], [])

    def test_a_path_that_is_gone_is_reported_with_its_line(self):
        self.repo.write("docs/notes.md", "# Notes\n\nRun `scripts/gone.py` first.\n")
        problems = self.repo.problems()
        self.assertEqual(len(problems), 1)
        self.assertEqual((problems[0].file, problems[0].line), ("docs/notes.md", 3))
        self.assertIn("scripts/gone.py", problems[0].message)

    def test_placeholders_runtime_files_and_ignored_paths_pass(self):
        self.repo.write("docs/notes.md", (
            "# Notes\n\n`scripts/<name>.py`, `report.json`, `summary.md`, `logs/app.log`,\n"
            "`macos/Config/Local.xcconfig`, `Local.xcconfig`, `dist/`, `origin/main`,\n"
            "`https://example.com/a/b`, `tests/check-*.mjs`.\n"
        ))
        self.assertEqual(self.messages(), [])

    def test_a_bare_source_name_must_exist_somewhere(self):
        self.repo.write("docs/notes.md", "# Notes\n\n`A.swift` and `Gone.swift`.\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("Gone.swift", messages[0])

    def test_a_path_inside_a_code_block_is_checked(self):
        self.repo.write("docs/notes.md", "# Notes\n\n```sh\npython3 scripts/gone.py --base origin/main\n```\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("scripts/gone.py", messages[0])

    def test_a_short_folder_path_resolves_anywhere_in_the_tree(self):
        self.repo.write("docs/notes.md", "# Notes\n\n`MomentsCore/B` and `MomentsCore/Gone`.\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MomentsCore/Gone", messages[0])

    def test_a_renamed_test_is_reported(self):
        self.repo.write(
            "macos/Tests/MomentsUITests/MomentsUITests.swift",
            "final class MomentsUITests: XCTestCase {\n    func testBar() {}\n}\n",
        )
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("testFoo", messages[0])

    def test_iphone_tests_and_folders_are_checked_too(self):
        self.repo.write(
            "macos/Tests/MomentsPhoneUITests/ChaptersTourUITests.swift",
            "final class ChaptersTourUITests: XCTestCase {\n    func testTour() {}\n}\n",
        )
        self.repo.write("docs/notes.md", (
            "# Notes\n\n`MomentsPhoneUITests/ChaptersTourUITests/testTour`, "
            "`MomentsPhoneUITests/ChaptersTourUITests/testGone`, `MomentsPhone/Gone`.\n"
        ))
        messages = self.messages()
        self.assertEqual(len(messages), 2, messages)
        self.assertTrue(any("testGone" in m for m in messages))
        self.assertTrue(any("MomentsPhone/Gone" in m for m in messages))

    def test_the_area_rules_are_checked_like_the_documents(self):
        self.repo.write(
            "docs/architecture.md",
            ARCHITECTURE.replace("| `.github` |", "| `.claude` | rules |\n| `.github` |"),
        )
        self.repo.write(".claude/rules/ui.md", "# UI\n\nRun `scripts/gone.py`.\n")
        self.repo.commit("rules")
        problems = self.repo.problems()
        self.assertEqual([(p.file, p.line) for p in problems], [(".claude/rules/ui.md", 3)])
        self.assertIn("scripts/gone.py", problems[0].message)

    def test_archived_documents_are_not_checked(self):
        self.repo.write("docs/archive/old.md", "# Old\n\n`scripts/gone.py`\n")
        self.assertEqual(self.messages(), [])

    def test_the_ci_table_must_match_the_workflows(self):
        self.repo.write(".github/workflows/new.yml", "name: New\n")
        self.repo.write("AGENTS.md", AGENTS.replace("| `linux.yml` | tests |", "| `linux.yml` | tests |\n| `old.yml` | gone |"))
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("new.yml" in m for m in messages))
        self.assertTrue(any("old.yml" in m for m in messages))

    def test_a_new_source_directory_needs_a_row_and_a_gone_one_loses_it(self):
        self.repo.write("macos/Sources/Moments/C/C.swift", "struct C {}\n")
        (self.repo.root / "macos/MomentsCore/Sources/MomentsCore/B/B.swift").unlink()
        self.repo.write("macos/MomentsCore/Sources/MomentsCore/D/D.swift", "struct D {}\n")
        messages = self.messages()
        self.assertTrue(any("macos/Sources/Moments/C" in m for m in messages))
        self.assertTrue(any("macos/MomentsCore/Sources/MomentsCore/B" in m for m in messages))
        self.assertTrue(any("macos/MomentsCore/Sources/MomentsCore/D" in m for m in messages))

    def test_a_new_check_needs_a_row(self):
        self.repo.write("scripts/check_y.py", "print('y')\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("scripts/check_y.py", messages[0])

    def test_a_row_without_a_description_is_reported(self):
        self.repo.write("docs/architecture.md", ARCHITECTURE.replace("| the A screen |", "|  |"))
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("macos/Sources/Moments/A", messages[0])

    def test_changing_a_workflow_without_its_document_fails_on_a_pull_request(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Run on push")
        messages = self.messages(base="main")
        self.assertEqual(len(messages), 1)
        self.assertIn("AGENTS.md", messages[0])
        self.assertIn("Docs-not-needed", messages[0])

    def test_changing_the_document_too_passes(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.write("AGENTS.md", AGENTS + "\nLinux runs on push.\n")
        self.repo.commit("Run on push")
        self.assertEqual(self.messages(base="main"), [])

    def test_a_reason_in_a_commit_message_or_the_description_passes(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Rename a step\n\nDocs-not-needed: only a step name changed")
        self.assertEqual(self.messages(base="main"), [])
        self.repo.git("commit", "-q", "--amend", "-m", "Rename a step")
        self.assertEqual(len(self.messages(base="main")), 1)
        self.assertEqual(self.messages(base="main", body="Fix.\n\n文档无需更新：只改了步骤名\n"), [])

    def test_a_reason_from_an_earlier_squash_merged_pull_request_does_not_pass(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Run on push\n\nDocs-not-needed: only the trigger changed")
        # The first pull request is squash-merged; the branch carries on.
        self.repo.git("checkout", "-q", "main")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Run on push (#1)")
        self.repo.git("checkout", "-q", "topic")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\njobs: {}\n")
        self.repo.commit("Add the jobs")
        messages = self.messages(base="main")
        self.assertEqual(len(messages), 1)
        self.assertIn("AGENTS.md", messages[0])
        self.assertEqual(self.messages(base="main", body="Docs-not-needed: the jobs are empty\n"), [])

    def test_an_empty_reason_does_not_pass(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Rename")
        self.assertEqual(len(self.messages(base="main", body="Docs-not-needed:\n")), 1)


    def test_a_github_path_is_checked(self):
        self.repo.write("docs/notes.md", "# Notes\n\n`.github/workflows/linux.yml`, `.github/workflows/gone.yml`.\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn(".github/workflows/gone.yml", messages[0])

    def test_ordinary_words_with_a_slash_are_not_paths(self):
        self.repo.write("docs/notes.md", (
            "# Notes\n\n`actions/checkout@v4`, `actions/cache`, `Import/Export`, `Settings/General`,\n"
            "`A.swift:120:5`, `Info.plist`, `timings.txt`, `refs/pull/N/merge`, `MomentsTests/A`.\n"
        ))
        self.repo.write("macos/Tests/MomentsTests/A/ATests.swift", "final class ATests {}\n")
        self.assertEqual(self.messages(), [])

    def test_links_between_documents_are_checked(self):
        self.repo.write("docs/notes.md", (
            "# Notes\n\n[map](architecture.md), [rules](../AGENTS.md), [top](#notes),\n"
            "[web](https://example.com/x), [gone](old-plan.md).\n"
        ))
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("old-plan.md", messages[0])

    def test_the_top_level_table_and_a_removed_check(self):
        self.repo.write("tools/x.py", "print('x')\n")
        (self.repo.root / "scripts/check_x.py").unlink()
        self.repo.write("scripts/run.py", "print('run')\n")
        self.repo.commit("A tools folder, no check")
        messages = self.messages()
        self.assertTrue(any("`tools`" in m for m in messages))
        self.assertTrue(any("scripts/check_x.py" in m for m in messages))

    def test_an_untracked_tool_folder_needs_no_row(self):
        self.repo.write(".claude/settings.json", "{}\n")
        self.assertEqual(self.messages(), [])

    def test_a_missing_table_marker_is_reported(self):
        self.repo.write("docs/architecture.md", ARCHITECTURE.replace("<!-- checks: scripts/check_* -->", ""))
        messages = self.messages()
        self.assertTrue(any("checks: scripts/check_*" in m for m in messages))

    def test_changing_the_sharing_lab_needs_its_document(self):
        self.repo.write("docs/sharing-lab.md", "# Lab\n")
        self.repo.write("scripts/sharing_lab.py", "print('lab')\n")
        self.repo.commit("Lab")
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write("scripts/sharing_lab.py", "print('lab 2')\n")
        self.repo.commit("Change the lab")
        messages = self.messages(base="main")
        self.assertEqual(len(messages), 1)
        self.assertIn("docs/sharing-lab.md", messages[0])

    def test_every_coupled_path_exists_in_this_repository(self):
        repo = MODULE.Repo(ROOT)
        for rule in MODULE.COUPLINGS:
            self.assertTrue(repo.exists(rule["doc"]), rule["doc"])
            for code in rule["code"]:
                self.assertTrue(repo.exists(code), code)

    def test_the_reason_must_be_on_its_own_line_and_not_the_placeholder(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Rename")
        self.assertEqual(len(self.messages(base="main", body="Docs-not-needed:\n## Verification\n")), 1)
        self.assertEqual(len(self.messages(base="main", body="Docs-not-needed: <原因>\n")), 1)
        self.assertEqual(self.messages(base="main", body="Why.\r\nDocs-not-needed: a step name only\r\nMore.\r\n"), [])

    def test_main_exit_codes_and_the_actions_format(self):
        with mock.patch("sys.stdout", new=io.StringIO()):
            self.assertEqual(MODULE.main([]), 0)
        problem = MODULE.Problem("AGENTS.md", 3, "缺了\n两行")
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}):
            self.assertEqual(problem.show(), "::error file=AGENTS.md,line=3::缺了%0A两行")
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": ""}):
            self.assertEqual(problem.show(), "AGENTS.md:3: 缺了\n两行")


    def test_dot_slash_short_source_paths_and_anchors_are_checked(self):
        self.repo.write("docs/notes.md", (
            "# Notes\n\n`./scripts/check_x.py`, `./scripts/gone.py`, `Sharing/Gone.swift`,\n"
            "`scripts/check_x.py#L3`, `docs/gone.md#heading`, `../scripts/check_x.py`, `../gone.py`.\n"
        ))
        messages = self.messages()
        self.assertEqual(len(messages), 4, messages)
        for gone in ("scripts/gone.py", "Sharing/Gone.swift", "docs/gone.md", "gone.py"):
            self.assertTrue(any(gone in m for m in messages), gone)

    def test_a_renamed_plist_is_caught_but_apples_generic_name_is_not(self):
        self.repo.write("macos/Config/Moments-Info.plist", "<plist/>\n")
        self.repo.write("docs/notes.md", "# Notes\n\n`Moments-Info.plist` and Apple's `Info.plist`.\n")
        self.assertEqual(self.messages(), [])
        (self.repo.root / "macos/Config/Moments-Info.plist").rename(self.repo.root / "macos/Config/App-Info.plist")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("Moments-Info.plist", messages[0])

    def test_link_forms(self):
        self.repo.write("docs/my notes.md", "# Mine\n")
        self.repo.write("docs/notes.md", (
            "# Notes\n\n[a](<my notes.md>), [b](my%20notes.md), [c](../dist/report.html),\n"
            "`[not a link](gone.md)` in code.\n"
        ))
        self.assertEqual(self.messages(), [])
        self.repo.write("docs/notes.md", "# Notes\n\n[a](<old name.md>)\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("old name.md", messages[0])

    def test_paths_outside_the_repository_are_not_claims(self):
        self.repo.write("docs/notes.md", (
            "# Notes\n\n```sh\ncd macos/MomentsCore\ncd ../..\ngit worktree add ../moments-wt\n```\n"
            "`../../elsewhere/x.py`, then `macos/Config/Local.xcconfig`.\n"
        ))
        self.assertEqual(self.messages(), [])

    def test_a_quoted_placeholder_is_not_a_reason(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.repo.write(".github/workflows/linux.yml", "name: Linux\non: push\n")
        self.repo.commit("Rename")
        self.assertEqual(len(self.messages(base="main", body='Docs-not-needed: "<原因>"\n')), 1)

    def test_main_fails_with_problems_and_explains_a_bad_base(self):
        self.repo.write("docs/notes.md", "# Notes\n\n`scripts/gone.py`\n")
        with mock.patch.object(MODULE, "ROOT", self.repo.root), mock.patch("sys.stdout", new=io.StringIO()) as out:
            self.assertEqual(MODULE.main([]), 1)
            self.assertIn("scripts/gone.py", out.getvalue())
        with mock.patch.object(MODULE, "ROOT", self.repo.root), mock.patch("sys.stdout", new=io.StringIO()) as out:
            self.assertEqual(MODULE.main(["--base", "origin/nope"]), 2)
            self.assertIn("--base", out.getvalue())



TEMPO_SWIFT = """import Foundation

public enum MotionStep: String, CaseIterable, Sendable {
    /// Press.
    case press
    case pop
    case glass
}

public struct MotionTempo: Equatable, Sendable {
    public let duration: Double
    public let bounce: Double

    public init(duration: Double, bounce: Double) {
        self.duration = duration
        self.bounce = bounce
    }
}

public enum MotionPlatform: Sendable {
    case phone
    case mac

    public static var current: MotionPlatform {
        #if os(macOS)
        return .mac
        #else
        return .phone
        #endif
    }
}

extension MotionStep {
    public func tempo(on platform: MotionPlatform) -> MotionTempo? {
        switch (self, platform) {
        case (.press, .phone): return MotionTempo(duration: 0.15, bounce: 0)
        case (.press, .mac): return MotionTempo(duration: 0.12, bounce: 0)
        case (.pop, _): return MotionTempo(duration: 0.30, bounce: 0.30)
        case (.glass, .phone): return MotionTempo(duration: 0.40, bounce: 0.20)
        case (.glass, .mac): return nil
        }
    }
}

public enum MotionTiming {
    /// Between followers.
    public static let staggerStep: Double = 0.04
    public static let maxStaggered = 6

    public static func inkRevealDuration(characters: Int) -> Double {
        min(0.35 + Double(max(characters, 0)) * 0.018, 1.4)
    }
}
"""

PAPER_SWIFT = """import SwiftUI

enum Motion {
    static let press = Animation.tempo(.press)
    static let pop = Animation.tempo(.pop)
    static let settle = Animation.easeOut(duration: MotionTiming.settle)
    static let confirmationLifetime: Duration = .seconds(MotionTiming.confirmationLifetime)

    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

extension Animation {
    static func tempo(_ step: MotionStep) -> Animation {
        guard let tempo = step.tempo(on: MotionPlatform.current) else { return .default }
        return .spring(duration: tempo.duration, bounce: tempo.bounce)
    }
}

extension View {
    func entrance(_ index: Int, after base: Double = 0.08) -> some View {
        modifier(Entrance(delay: base))
    }
}
"""

PLANE_SWIFT = """public enum PaperPlaneIntro {
    public struct Dot {
        public static let size: Double = 9
    }
    public static let canvas: Double = 1024
    public static let duration: Double = 1.0
    static let glide: Double = 56
}
"""

MOTION_DOC = """# 动效规范

<!-- motion: tempos -->
| 档位 | 用在哪 | iPhone | Mac | 回弹 | Mac 里写 |
|---|---|---|---|---|---|
| `press` | 按下 | 0.15 | 0.12 | 0 | `Motion.press` |
| `pop` | 小勾 | 0.30 | 0.30 | 0.30 | `Motion.pop` |
| `glass` | 玻璃 | 0.40 | 系统 | 0.20 | 用系统自己的动画 |
<!-- end motion -->

<!-- motion: numbers -->
| 名字 | 数值 | 用在哪 |
|---|---|---|
| `MotionTiming.staggerStep` | 0.04 秒 | 错开 |
| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |
| `MotionTiming.inkRevealDuration()` | min(0.35 + 0.018 × 字数, 1.4) 秒 | 墨水 |
| `RemovalMotion.leavingScale` | 0.7 | 离开时缩到 |
| `ViewerZoomPath.minimumVisibleShare` | 0.5 | 格子露出多少才飞 |
| `ViewerZoomPath.sharpRevealDelay()` | 不早于 0.15 秒 | 清晰图 |
| `PaperPlaneIntro.duration` | 1.0 秒 | 纸飞机 |
| `PaperPlaneIntro.glide` | 56 点 | 滑进来 |
| `View.entrance()` | 0.08 秒 | 跟随者 |
<!-- end motion -->
"""

CORE = "macos/MomentsCore/Sources/MomentsCore/"


class MotionGuideTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.repo = Fixture(self.directory.name)
        self.repo.write(CORE + "Design/MotionTempo.swift", TEMPO_SWIFT)
        self.repo.write(CORE + "Design/RemovalMotion.swift",
                        "public enum RemovalMotion {\n    public static let leavingScale: Double = 0.7\n}\n")
        self.repo.write(CORE + "Design/ViewerZoomPath.swift", (
            "public enum ViewerZoomPath {\n"
            "    public static let minimumVisibleShare: Double = 0.5\n"
            "    public static func sharpRevealDelay(elapsed: Double, earliest: Double = 0.15) -> Double {\n"
            "        max(0, earliest - elapsed)\n    }\n}\n"))
        self.repo.write(CORE + "Media/PaperPlaneIntro.swift", PLANE_SWIFT)
        self.repo.write("macos/Sources/Moments/Design/Paper.swift", PAPER_SWIFT)
        self.repo.write("docs/architecture.md", ARCHITECTURE.replace(
            "| `macos/Sources/Moments/A` | the A screen |",
            "| `macos/Sources/Moments/A` | the A screen |\n| `macos/Sources/Moments/Design` | the look |").replace(
            "| `macos/MomentsCore/Sources/MomentsCore/B` | B logic |",
            "| `macos/MomentsCore/Sources/MomentsCore/B` | B logic |\n"
            "| `macos/MomentsCore/Sources/MomentsCore/Design` | motion |\n"
            "| `macos/MomentsCore/Sources/MomentsCore/Media` | media |"))
        self.repo.write("docs/design/motion.md", MOTION_DOC)
        self.repo.commit("Motion")

    def tearDown(self):
        self.directory.cleanup()

    def problems(self, base=None, body=""):
        return self.repo.problems(base, body)

    def messages(self):
        return [problem.message for problem in self.problems()]

    def change(self, name, old, new):
        path = self.repo.root / name
        text = path.read_text()
        self.assertIn(old, text)
        path.write_text(text.replace(old, new, 1))

    def test_a_guide_that_matches_the_code_passes(self):
        self.assertEqual([p.show() for p in self.problems()], [])

    def test_a_changed_tempo_is_reported_on_its_row_with_both_numbers(self):
        self.change(CORE + "Design/MotionTempo.swift", "(.press, .phone): return MotionTempo(duration: 0.15",
                    "(.press, .phone): return MotionTempo(duration: 0.18")
        problems = self.problems()
        self.assertEqual(len(problems), 1)
        self.assertEqual((problems[0].file, problems[0].line), ("docs/design/motion.md", 6))
        self.assertIn("0.15", problems[0].message)
        self.assertIn("0.18", problems[0].message)
        self.assertIn("iPhone", problems[0].message)

    def test_a_shared_tempo_and_the_bounce_are_checked_on_both_platforms(self):
        self.change(CORE + "Design/MotionTempo.swift", "(.pop, _): return MotionTempo(duration: 0.30, bounce: 0.30)",
                    "(.pop, _): return MotionTempo(duration: 0.30, bounce: 0.42)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("回弹", messages[0])
        self.assertIn("0.42", messages[0])

    def test_the_system_animation_is_written_without_a_number(self):
        self.change("docs/design/motion.md", "| 0.40 | 系统 | 0.20 |", "| 0.40 | 0.34 | 0.20 |")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("系统", messages[0])
        self.change(CORE + "Design/MotionTempo.swift", "(.glass, .mac): return nil",
                    "(.glass, .mac): return MotionTempo(duration: 0.34, bounce: 0.20)")
        self.assertEqual(self.messages(), [])

    def test_a_new_step_needs_a_row_and_a_gone_one_loses_it(self):
        self.change(CORE + "Design/MotionTempo.swift", "    case glass\n", "    case glass, drift\n")
        self.change(CORE + "Design/MotionTempo.swift", "(.glass, .mac): return nil",
                    "(.glass, .mac): return nil\n        case (.drift, _): return MotionTempo(duration: 1, bounce: 0)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`drift`", messages[0])
        self.change(CORE + "Design/MotionTempo.swift", "    case pop\n", "")
        self.assertTrue(any("读不懂" in m and "pop" in m for m in self.messages()))
        self.assertFalse(any("删掉这一行" in m for m in self.messages()))
        self.change(CORE + "Design/MotionTempo.swift",
                    "        case (.pop, _): return MotionTempo(duration: 0.30, bounce: 0.30)\n", "")
        self.assertTrue(any("`pop`" in m and "已经没有了" in m for m in self.messages()))

    def test_a_tempo_the_code_does_not_say_is_reported(self):
        self.change(CORE + "Design/MotionTempo.swift", "        case (.press, .mac): return MotionTempo(duration: 0.12, bounce: 0)\n", "")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("读不懂", messages[0])
        self.assertNotIn("删掉这一行", messages[0])

    def test_the_mac_name_must_be_the_one_in_paper_swift(self):
        self.change("macos/Sources/Moments/Design/Paper.swift", "static let pop = Animation.tempo(.pop)",
                    "static let success = Animation.tempo(.pop)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`Motion.success`", messages[0])
        self.assertIn("名字和档位一样", messages[0])
        self.change("macos/Sources/Moments/Design/Paper.swift", "static let success = Animation.tempo(.pop)",
                    "static let pop = Animation.tempo(.pop)")
        self.change("docs/design/motion.md", "| `Motion.pop` |", "| `Motion.quick` |")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("应为 `Motion.pop`", messages[0])
        self.change("docs/design/motion.md", "| `Motion.quick` |", "| `Motion.pop` |")
        self.change("docs/design/motion.md", "| 用系统自己的动画 |", "| `Motion.glass` |")
        self.assertTrue(any("没有 `Motion.glass`" in m for m in self.messages()))

    def test_a_changed_number_is_reported(self):
        self.change(CORE + "Design/MotionTempo.swift", "staggerStep: Double = 0.04", "staggerStep: Double = 0.05")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("0.04", messages[0])
        self.assertIn("0.05", messages[0])

    def test_a_new_motion_number_needs_a_row_but_icon_geometry_does_not(self):
        self.change(CORE + "Design/RemovalMotion.swift", "leavingScale: Double = 0.7\n",
                    "leavingScale: Double = 0.7\n    public static let patience: TimeInterval = 3\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("RemovalMotion.patience", messages[0])
        self.change(CORE + "Media/PaperPlaneIntro.swift", "canvas: Double = 1024", "canvas: Double = 2048")
        self.assertEqual(len(self.messages()), 1)

    def test_a_number_inside_a_function_is_checked(self):
        self.change(CORE + "Design/MotionTempo.swift", "* 0.018, 1.4)", "* 0.02, 1.4)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("inkRevealDuration", messages[0])
        self.change(CORE + "Design/MotionTempo.swift", "* 0.02, 1.4)", "* 0.018, 1.4)")
        self.change("macos/Sources/Moments/Design/Paper.swift", "base: Double = 0.08", "base: Double = 0.1")
        self.assertEqual(len(self.messages()), 1)

    def test_a_row_for_something_gone_or_unknown_is_reported(self):
        self.change(CORE + "Media/PaperPlaneIntro.swift", "    static let glide: Double = 56\n", "")
        self.change("docs/design/motion.md", "`View.entrance()`", "`Grid.entrance()`")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("glide" in m and "删掉这一行" in m for m in messages))
        self.assertTrue(any("MOTION_NUMBERS" in m for m in messages))

    def test_a_nested_type_and_a_comment_are_not_read_as_numbers(self):
        self.change(CORE + "Design/MotionTempo.swift", "    /// Between followers.\n",
                    "    // public static let old: Double = 9\n    /* public static let staggerStep: Double = 0.9\n"
                    "       static let older = 3 */\n    /// Between followers.\n")
        self.assertEqual(self.messages(), [])

    def test_both_tables_must_be_there_once(self):
        self.change("docs/design/motion.md", "<!-- motion: numbers -->", "<!-- motion: tempos -->")
        messages = self.messages()
        self.assertTrue(any("motion: numbers" in m for m in messages))
        self.assertTrue(any("各一次" in m for m in messages))

    def test_the_guide_cannot_disappear(self):
        (self.repo.root / "docs/design/motion.md").unlink()
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("动效规范不见了", messages[0])

    def test_changing_the_tempos_needs_the_guide_on_a_pull_request(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.change(CORE + "Design/MotionTempo.swift", "/// Press.", "/// Press and hold.")
        self.repo.commit("Reword")
        messages = [p.message for p in self.problems(base="main")]
        self.assertEqual(len(messages), 1)
        self.assertIn("docs/design/motion.md", messages[0])
        self.assertEqual([p.message for p in self.problems(base="main", body="Docs-not-needed: a comment\n")], [])

    def test_code_the_check_cannot_read_never_asks_to_delete_rows(self):
        for name, old, new in (
            (CORE + "Design/MotionTempo.swift", "public enum MotionStep:", "public enum MotionSteps:"),
            (CORE + "Design/MotionTempo.swift", "public enum MotionTiming {", "public enum MotionTimes {"),
            (CORE + "Design/MotionTempo.swift", "public func tempo(on", "public func speed(on"),
            (CORE + "Design/MotionTempo.swift", "        case (.glass, .mac): return nil\n",
             "        case (.glass, .mac): return nil\n        default: return nil\n"),
            (CORE + "Design/MotionTempo.swift", "case (.press, .phone): return MotionTempo(duration: 0.15, bounce: 0)",
             "case (.press, .phone) where true: return MotionTempo(duration: 0.5, bounce: 0)"),
            (CORE + "Design/RemovalMotion.swift", "public enum RemovalMotion {", "public enum Removal {"),
            ("macos/Sources/Moments/Design/Paper.swift", "enum Motion {", "enum Motions {"),
            (CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04",
             "    public static let staggerStep: Double =\n        0.42"),
            (CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04",
             "    public static var staggerStep: Double { 0.42 }"),
            (CORE + "Design/MotionTempo.swift", "    case glass\n", "    case glass // fine\n    case glass2(Double)\n"),
            (CORE + "Design/MotionTempo.swift", "public static func inkRevealDuration",
             "public static func\n    inkRevealDuration"),
            ("macos/Sources/Moments/Design/Paper.swift", "static let press = Animation.tempo(.press)",
             "static var press: Animation { .tempo(.press) }"),
            ("macos/Sources/Moments/Design/Paper.swift", "static let press = Animation.tempo(.press)",
             "static let press =\n        Animation.tempo(.press)"),
            (CORE + "Design/MotionTempo.swift", "        switch (self, platform) {\n",
             "        if self == .press, platform == .mac { return MotionTempo(duration: 0.5, bounce: 0) }\n"
             "        switch (self, platform) {\n"),
            (CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04\n",
             "    #if os(macOS)\n    public static let staggerStep: Double = 0.3\n    #else\n"
             "    public static let staggerStep: Double = 0.04\n    #endif\n"),
            (CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6\n",
             "    public static let staggerStep2 = 1, maxStaggered = 6\n"),
            (CORE + "Design/MotionTempo.swift", "        return .mac\n", "        return .phone\n"),
            ("macos/Sources/Moments/Design/Paper.swift", "return .spring(duration: tempo.duration, bounce: tempo.bounce)",
             "return .spring(duration: tempo.duration * 1.5, bounce: tempo.bounce)"),
        ):
            with self.subTest(new=new):
                self.change(name, old, new)
                try:
                    messages = self.messages()
                    self.assertTrue(messages)
                    self.assertFalse(any("删掉这一行" in m for m in messages), messages)
                finally:
                    self.change(name, new, old)
                self.assertEqual(self.messages(), [])

    def test_the_code_files_can_go_missing_loudly(self):
        def guide_messages():
            return [p.message for p in self.problems() if p.file == "docs/design/motion.md"]
        (self.repo.root / "macos/Sources/Moments/Design/Paper.swift").unlink()
        self.assertTrue(any("读不懂" in m and "Paper.swift" in m for m in guide_messages()))
        (self.repo.root / CORE / "Design/MotionTempo.swift").unlink()
        messages = guide_messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTempo.swift", messages[0])

    def test_a_mac_name_that_left_its_tempo_is_reported(self):
        self.change("macos/Sources/Moments/Design/Paper.swift", "static let press = Animation.tempo(.press)",
                    "static let press = Animation.spring(duration: 0.2)")
        messages = self.messages()
        self.assertEqual(len(messages), 1, messages)
        self.assertIn("不认得", messages[0])

    def test_a_constant_with_attributes_is_still_read(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04",
                    "    @available(macOS 14, *) nonisolated(unsafe) public static var staggerStep: Double = 0.42")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("0.42", messages[0])

    def test_a_row_without_backticks_is_reported(self):
        self.change("docs/design/motion.md", "| `PaperPlaneIntro.duration` | 1.0 秒 |", "| PaperPlaneIntro.duration | 9 秒 |")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("反引号", messages[0])

    def test_attributes_and_modifiers_on_a_declaration_are_read(self):
        self.change(CORE + "Design/MotionTempo.swift", "public enum MotionStep:", "@frozen public enum MotionStep:")
        self.change(CORE + "Design/MotionTempo.swift", "    case glass\n", "    @available(*, deprecated) case glass\n")
        self.change(CORE + "Design/MotionTempo.swift", "public enum MotionTiming {", "@MainActor public enum MotionTiming {")
        self.change(CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6",
                    "    nonisolated public static let maxStaggered: Int = 6")
        self.assertEqual(self.messages(), [])

    def test_a_step_with_a_raw_value_still_needs_a_row(self):
        self.change(CORE + "Design/MotionTempo.swift", "    case glass\n", "    case glass\n    case snap = \"snap\"\n")
        self.change(CORE + "Design/MotionTempo.swift", "(.glass, .mac): return nil",
                    "(.glass, .mac): return nil\n        case (.snap, _): return MotionTempo(duration: 0.1, bounce: 0.5)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`snap`", messages[0])

    def test_a_tempo_for_a_step_that_is_not_declared_is_reported(self):
        self.change(CORE + "Design/MotionTempo.swift", "(.glass, .mac): return nil",
                    "(.glass, .mac): return nil\n        case (.drift, _): return MotionTempo(duration: 1, bounce: 0)")
        self.assertTrue(any("drift" in m and "读不懂" in m for m in self.messages()))

    def test_a_row_written_twice_is_reported(self):
        self.change("docs/design/motion.md", "| `pop` | 小勾 |", "| `press` | 又一行 | 9 | 9 | 9 | `Motion.zzz` |\n| `pop` | 小勾 |")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("两次", messages[0])

    def test_bounces_that_differ_are_written_per_platform(self):
        self.change(CORE + "Design/MotionTempo.swift", "(.press, .mac): return MotionTempo(duration: 0.12, bounce: 0)",
                    "(.press, .mac): return MotionTempo(duration: 0.12, bounce: 0.1)")
        self.assertEqual(len(self.messages()), 1)
        self.change("docs/design/motion.md", "| 0.15 | 0.12 | 0 |", "| 0.15 | 0.12 | 0 / 0.1 |")
        self.assertEqual(self.messages(), [])

    def test_a_row_needs_every_cell_and_a_use(self):
        self.change("docs/design/motion.md", "| `pop` | 小勾 | 0.30 | 0.30 | 0.30 | `Motion.pop` |", "| `pop` | 小勾 | 0.30 |")
        self.change("docs/design/motion.md", "| `press` | 按下 |", "| `press` |  |")
        self.change("docs/design/motion.md", "| 0.7 | 离开时缩到 |", "| 0.7 |  |")
        messages = self.messages()
        self.assertEqual(len(messages), 3)
        self.assertTrue(any("五格" in m for m in messages))
        self.assertEqual(sum("还没写用在哪" in m for m in messages), 2)

    def test_an_unknown_table_is_reported(self):
        self.change("docs/design/motion.md", "<!-- motion: numbers -->", "<!-- motion: figures -->")
        messages = self.messages()
        self.assertTrue(any("motion: figures" in m for m in messages))
        self.assertTrue(any("少了受检查的表" in m for m in messages))

    def test_a_nested_type_in_a_type_whose_numbers_all_need_rows_is_loud(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6\n",
                    "    public static let maxStaggered = 6\n    enum Wait {\n        static let indicatorDelay: Double = 0.4\n    }\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("读不懂", messages[0])
        self.assertIn("Wait", messages[0])

    def test_a_constant_that_is_not_a_plain_number_is_reported(self):
        self.change(CORE + "Design/MotionTempo.swift", "staggerStep: Double = 0.04", "staggerStep: Double = 0.02 * 2")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("直接写在声明那一行的一个数", messages[0])
        self.change(CORE + "Design/MotionTempo.swift", "staggerStep: Double = 0.02 * 2", "staggerStep: Double = 0_0.04")
        self.assertEqual(self.messages(), [])

    def test_the_numbers_of_a_function_are_compared_in_order(self):
        self.change(CORE + "Design/MotionTempo.swift", "min(0.35 + Double(max(characters, 0)) * 0.018, 1.4)",
                    "min(0.018 + Double(max(characters, 0)) * 0.35, 1.4)")
        self.assertEqual(len(self.messages()), 1)
        self.change(CORE + "Design/MotionTempo.swift", "min(0.018 + Double(max(characters, 0)) * 0.35, 1.4)",
                    "min(0.35 + Double(max(characters, 0)) * 0.018, 1)")
        self.change("docs/design/motion.md", "0.018 × 字数, 1.4)", "0.018 × 字数, 1)")
        self.assertEqual(self.messages(), [])

    def test_a_function_without_numbers_asks_for_the_constant(self):
        self.change(CORE + "Design/MotionTempo.swift", "min(0.35 + Double(max(characters, 0)) * 0.018, 1.4)",
                    "min(start + Double(characters) * step, longest)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("没有写死的数", messages[0])

    def test_every_member_of_motion_plays_what_the_guide_shows(self):
        paper = "macos/Sources/Moments/Design/Paper.swift"
        for old, new in (
            ("Animation.easeOut(duration: MotionTiming.settle)", "Animation.easeOut(duration: 0.25)"),
            ("Animation.easeOut(duration: MotionTiming.settle)", "Animation.easeOut(duration: MotionTiming.settle * 2)"),
            ("Animation.easeOut(duration: MotionTiming.settle)", "Animation.easeOut(duration: MotionTiming.fadeIn)"),
            (".seconds(MotionTiming.confirmationLifetime)", ".seconds(4)"),
            ("reduceMotion ? nil : animation", "reduceMotion ? .easeOut(duration: 0.5) : animation"),
            ("    static let settle =", "    static let slow = Animation.easeOut(duration: 0.9)\n    static let settle ="),
        ):
            with self.subTest(new=new):
                self.change(paper, old, new)
                try:
                    messages = self.messages()
                    self.assertEqual(len(messages), 1, messages)
                    self.assertIn("不认得", messages[0])
                finally:
                    self.change(paper, new, old)

    def test_a_fade_or_tempo_pointed_elsewhere_never_blames_a_correct_row(self):
        paper = "macos/Sources/Moments/Design/Paper.swift"
        for old, new in (
            ("static let settle = Animation.easeOut(duration: MotionTiming.settle)", "static let settle = Animation.tempo(.press)"),
            ("static let press = Animation.tempo(.press)", "static let press = Animation.tempo(.pop)"),
            ("    static let press =", "    static let slide = Animation.tempo(.pop)\n    static let press ="),
            ("    static let settle =", "    enum Extra {\n        static let blink = Animation.easeOut(duration: 0.9)\n    }\n    static let settle ="),
        ):
            with self.subTest(new=new):
                self.change(paper, old, new)
                try:
                    problems = self.problems()
                    self.assertTrue(problems)
                    self.assertTrue(all(p.line == 1 for p in problems), [p.show() for p in problems])
                finally:
                    self.change(paper, new, old)

    def test_the_leading_dot_form_is_the_same_member(self):
        self.change("macos/Sources/Moments/Design/Paper.swift",
                    "static let settle = Animation.easeOut(duration: MotionTiming.settle)",
                    "static let settle: Animation = .easeOut(duration: MotionTiming.settle)")
        self.assertEqual(self.messages(), [])

    def test_one_line_and_indented_extensions_are_read(self):
        self.repo.write(CORE + "Design/More.swift", "extension MotionTiming { static let flightHold: Double = 0.3 }\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTiming.flightHold", messages[0])
        self.repo.write(CORE + "Design/More.swift",
                        "#if os(macOS)\n    extension MotionTiming {\n        static let flightHold: Double = 0.3\n    }\n#endif\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTiming.flightHold", messages[0])
        self.repo.write("macos/Sources/Moments/Design/More.swift",
                        "extension Motion { static let fadeOut = Animation.easeOut(duration: 0.4) }\n")
        (self.repo.root / CORE / "Design/More.swift").unlink()
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("Motion.fadeOut", messages[0])

    def test_a_type_declared_in_a_way_the_check_cannot_read_is_loud(self):
        self.repo.write(CORE + "Design/More.swift",
                        "@available(*, deprecated, renamed: \"f()\") extension MotionTiming {\n    static let x = 1\n}\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("读不懂", messages[0])
        self.assertIn("More.swift", messages[0])

    def test_a_nested_type_of_the_same_name_elsewhere_is_another_type(self):
        self.repo.write("macos/Sources/Moments/A/Board.swift",
                        "struct Board {\n    private enum Motion {\n        static let wobble = 0.9\n    }\n"
                        "    enum View: String { case grid, map }\n}\n")
        self.assertEqual(self.messages(), [])

    def test_renaming_paper_swift_keeps_the_check_working(self):
        paper = self.repo.root / "macos/Sources/Moments/Design/Paper.swift"
        self.repo.write("macos/Sources/Moments/Design/Look.swift", paper.read_text())
        paper.unlink()
        self.assertEqual([p.message for p in self.problems() if p.file == "docs/design/motion.md"], [])
        self.change("macos/Sources/Moments/Design/Look.swift", "static let pop = Animation.tempo(.pop)", "")
        self.assertTrue(any("Motion.pop" in m for m in self.messages()))

    def test_a_constant_equal_to_another_or_computed_keeps_its_row(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6\n",
                    "    public static let maxStaggered = 6\n    public static let hoverStep: Double = staggerStep\n"
                    "    public static var lifetime: Duration { .seconds(2.5) }\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTiming.hoverStep", messages[0])
        self.change("docs/design/motion.md", "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |",
                    "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |\n| `MotionTiming.hoverStep` | 0.04 秒 | 悬停 |\n"
                    "| `MotionTiming.lifetime()` | 2.5 秒 | 停多久 |")
        self.assertEqual(self.messages(), [])
        self.change(CORE + "Design/MotionTempo.swift", "staggerStep: Double = 0.04", "staggerStep: Double = 0.05")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(all("0.05" in m for m in messages))
        self.change(CORE + "Design/MotionTempo.swift", ".seconds(2.5)", ".seconds(3)")
        self.assertEqual(len(self.messages()), 3)

    def test_an_equal_constant_that_is_changed_after_all_is_loud(self):
        tempo = CORE + "Design/MotionTempo.swift"
        self.change(tempo, "    public static let maxStaggered = 6\n",
                    "    public static let maxStaggered = 6\n    public static let hoverStep: Double = staggerStep\n")
        self.change("docs/design/motion.md", "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |",
                    "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |\n| `MotionTiming.hoverStep` | 0.04 秒 | 悬停 |")
        self.assertEqual(self.messages(), [])
        for old, new in (
            ("hoverStep: Double = staggerStep\n", "hoverStep: Double = staggerStep\n        * 0.75\n"),
            ("    public static let hoverStep: Double = staggerStep\n",
             "    #if os(iOS)\n    public static let hoverStep: Double = staggerStep\n    #else\n"
             "    public static let hoverStep: Double = 0.03\n    #endif\n"),
        ):
            with self.subTest(new=new):
                self.change(tempo, old, new)
                try:
                    messages = self.messages()
                    self.assertEqual(len(messages), 1, messages)
                    self.assertIn("hoverStep", messages[0])
                    self.assertIn("这一行留着", messages[0])
                finally:
                    self.change(tempo, new, old)

    def test_a_chain_of_equal_constants_does_not_depend_on_order(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6\n",
                    "    public static let maxStaggered = 6\n    public static let first: Double = second\n"
                    "    public static let second: Double = staggerStep\n")
        self.change("docs/design/motion.md", "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |",
                    "| `MotionTiming.maxStaggered` | 6 样 | 最多几样 |\n| `MotionTiming.first` | 0.04 秒 | 一 |\n"
                    "| `MotionTiming.second` | 0.04 秒 | 二 |")
        self.assertEqual(self.messages(), [])

    def test_a_computed_or_stored_row_with_the_wrong_brackets_says_so(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04\n",
                    "    public static var staggerStep: Double { 0.04 }\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`MotionTiming.staggerStep()`", messages[0])
        self.change(CORE + "Design/MotionTempo.swift", "    public static var staggerStep: Double { 0.04 }\n",
                    "    public static let staggerStep: Double = 0.04\n")
        self.change("docs/design/motion.md", "| `MotionTiming.maxStaggered` |", "| `MotionTiming.maxStaggered()` |")
        messages = self.messages()
        self.assertTrue(any("去掉括号" in m for m in messages), messages)
        self.assertFalse(any("删掉这一行" in m for m in messages), messages)

    def test_an_attribute_with_nested_parentheses_is_not_a_continuation(self):
        self.change(CORE + "Design/MotionTempo.swift", "    public static let maxStaggered = 6\n",
                    "    public static let maxStaggered = 6\n    @available(*, deprecated, renamed: \"inkRevealDuration(characters:)\")\n")
        self.assertEqual(self.messages(), [])

    def test_a_value_carried_on_to_the_next_line_is_loud(self):
        paper = "macos/Sources/Moments/Design/Paper.swift"
        for name, old, new in (
            (paper, "    static let press = Animation.tempo(.press)\n",
             "    static let press = Animation.tempo(.press)\n        .speed(0.5)\n"),
            (paper, "    static let settle = Animation.easeOut(duration: MotionTiming.settle)\n",
             "    static let settle = Animation.easeOut(duration: MotionTiming.settle)\n        .delay(0.3)\n"),
            (CORE + "Design/MotionTempo.swift", "    public static let staggerStep: Double = 0.04\n",
             "    public static let staggerStep: Double = 0.04\n        * 2\n"),
        ):
            with self.subTest(new=new):
                self.change(name, old, new)
                try:
                    messages = self.messages()
                    self.assertEqual(len(messages), 1, messages)
                    self.assertNotIn("删掉这一行", messages[0])
                finally:
                    self.change(name, new, old)

    def test_a_module_qualified_extension_is_read(self):
        self.repo.write(CORE + "Design/More.swift", "extension MomentsCore.MotionTiming {\n    static let linger: Double = 0.7\n}\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTiming.linger", messages[0])

    def test_a_missing_end_marker_on_the_last_table_is_reported_once(self):
        self.change("docs/design/motion.md", "| `View.entrance()` | 0.08 秒 | 跟随者 |\n<!-- end motion -->\n",
                    "| `View.entrance()` | 0.08 秒 | 跟随者 |\n\n## 6. 场景\n\n| 什么 | 怎么动 |\n|---|---|\n| 照片 | `open` |\n"
                    "| `Grid.cell` | 飞 |\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1, messages)
        self.assertIn("end motion", messages[0])

    def test_a_missing_end_marker_is_reported_once(self):
        self.change("docs/design/motion.md", "<!-- end motion -->\n\n<!-- motion: numbers -->", "\n<!-- motion: numbers -->")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("end motion", messages[0])

    def test_pinned_bodies_are_checked(self):
        for old, new in (
            ("self.duration = duration", "self.duration = duration * 0.8"),
            ("        return .mac\n", "        return .phone\n"),
        ):
            with self.subTest(new=new):
                self.change(CORE + "Design/MotionTempo.swift", old, new)
                try:
                    messages = self.messages()
                    self.assertEqual(len(messages), 1)
                    self.assertIn("改回原样", messages[0])
                finally:
                    self.change(CORE + "Design/MotionTempo.swift", new, old)

    def test_a_motion_member_written_per_platform_is_unreadable(self):
        self.change("macos/Sources/Moments/Design/Paper.swift", "    static let pop = Animation.tempo(.pop)\n",
                    "    #if os(iOS)\n    static let pop = Animation.tempo(.pop)\n    #else\n"
                    "    static let pop = Animation.spring(duration: 0.5, bounce: 0.3)\n    #endif\n")
        messages = self.messages()
        self.assertTrue(messages)
        self.assertTrue(all("读不懂" in m for m in messages), messages)

    def test_members_moved_to_another_file_are_still_found(self):
        paper = "macos/Sources/Moments/Design/Paper.swift"
        self.change(paper, "    static let pop = Animation.tempo(.pop)\n", "")
        self.repo.write("macos/Sources/Moments/Design/MotionExtras.swift",
                        "extension Motion {\n    static let pop = Animation.tempo(.pop)\n}\n")
        self.assertEqual(self.messages(), [])
        text = (self.repo.root / paper).read_text()
        start = text.index("extension View {")
        (self.repo.root / paper).write_text(text[:start])
        self.repo.write("macos/Sources/Moments/Design/Entrance.swift", text[start:])
        self.assertEqual(self.messages(), [])
        self.change("macos/Sources/Moments/Design/Entrance.swift", "base: Double = 0.08", "base: Double = 0.2")
        self.assertEqual(len(self.messages()), 1)

    def test_a_constant_added_in_an_extension_elsewhere_needs_a_row(self):
        self.repo.write(CORE + "Design/More.swift", "extension MotionTiming {\n    static let linger: Double = 0.7\n}\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("MotionTiming.linger", messages[0])

    def test_a_row_written_twice_in_the_architecture_map_is_reported(self):
        text = (self.repo.root / "docs/architecture.md").read_text()
        self.repo.write("docs/architecture.md", text.replace(
            "| `docs` | docs |", "| `docs` | docs |\n| `docs` | again |"))
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("两次", messages[0])

    def test_this_repository_has_every_tempo_and_number(self):
        repo = MODULE.Repo(ROOT)
        text = repo.text(MODULE.MOTION_DOC)
        blocks = {arg: rows for _, arg, _, rows, _ in MODULE.table_blocks(text, ("motion",))}
        steps = MODULE.read_steps(repo.text(MODULE.MOTION_TEMPO))
        self.assertGreaterEqual(len(steps), 8)
        self.assertEqual(set(blocks["tempos"]), set(steps))
        self.assertGreaterEqual(len(blocks["numbers"]), 15)
        self.assertEqual(MODULE.check_motion(repo), [])


UI_PAPER = """import SwiftUI

enum Paper {
    static let canvas = Color(red: 0.984, green: 0.945, blue: 0.918)
    static let content = canvas
    static let ink = Color(red: 0.227, green: 0.165, blue: 0.141)
}

enum PaperType {
    static let title = Font.system(size: 21, weight: .medium, design: .serif)
    static let memory = Font.system(.body, design: .serif)
}

enum PaperRadius {
    static let photo: CGFloat = 6
    static let card: CGFloat = 12
}

enum PaperMetrics {
    static let screenInset: CGFloat = 34
    static let steps: [CGFloat] = [10, 12, 16]
}
"""


def ui_doc(rules):
    rows = "\n".join(f"| `{rule}` | 拦 | 改 |" for rule in rules)
    return f"""# 界面规范

<!-- ui: colours -->
| 名字 | 色值 | 用在哪 |
|---|---|---|
| `Paper.canvas` | #FBF1EA | 底色（`Paper.content` 是同一个） |
| `Paper.ink` | #3A2A24 | 字 |
<!-- end ui -->

<!-- ui: type -->
| 名字 | 字号 | 用在哪 |
|---|---|---|
| `PaperType.title` | 21 | 标题 |
| `PaperType.memory` | 正文 13 衬线 | 回忆 |
<!-- end ui -->

<!-- ui: corners -->
| 名字 | 圆角 | 用在哪 |
|---|---|---|
| `PaperRadius.photo` | 6 | 照片 |
| `PaperRadius.card` | 12 | 卡片 |
<!-- end ui -->

- 8 点以上只用 `PaperMetrics.steps` 里的档：10、12、16。
- 页面左右 `PaperMetrics.screenInset`（34）。

<!-- ui: rules -->
| 规则 | 拦什么 | 改成 |
|---|---|---|
{rows}
<!-- end ui -->
"""


class UIGuideTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.repo = Fixture(self.directory.name)
        spec = importlib.util.spec_from_file_location("check_design_for_docs", ROOT / "scripts" / "check_design.py")
        design = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(design)
        self.rules = design.ui_rules()
        self.repo.write("scripts/check_design.py", (ROOT / "scripts" / "check_design.py").read_text())
        self.repo.write("macos/Sources/Moments/Design/Paper.swift", UI_PAPER)
        self.repo.write("docs/architecture.md", ARCHITECTURE.replace(
            "| `macos/Sources/Moments/A` | the A screen |",
            "| `macos/Sources/Moments/A` | the A screen |\n| `macos/Sources/Moments/Design` | the look |").replace(
            "| `scripts/check_x.py` | x | `linux.yml` |",
            "| `scripts/check_x.py` | x | `linux.yml` |\n| `scripts/check_design.py` | design | `linux.yml` |"))
        self.repo.write("docs/design/ui.md", ui_doc(self.rules))
        self.repo.commit("Look")

    def tearDown(self):
        self.directory.cleanup()

    def messages(self, base=None, body=""):
        return [problem.message for problem in self.repo.problems(base, body)]

    def change(self, name, old, new):
        path = self.repo.root / name
        text = path.read_text()
        self.assertIn(old, text)
        path.write_text(text.replace(old, new, 1))

    def paper(self, old, new):
        self.change("macos/Sources/Moments/Design/Paper.swift", old, new)

    def doc(self, old, new):
        self.change("docs/design/ui.md", old, new)

    def test_a_spec_that_matches_the_code_passes(self):
        self.assertEqual([p.show() for p in self.repo.problems()], [])

    def test_a_changed_colour_is_reported_on_its_row_with_both_values(self):
        self.paper("ink = Color(red: 0.227", "ink = Color(red: 0.300")
        problems = self.repo.problems()
        self.assertEqual(len(problems), 1)
        self.assertIn("#4C2A24", problems[0].message)
        self.assertIn("#3A2A24", problems[0].message)
        text = (self.repo.root / "docs/design/ui.md").read_text().splitlines()
        self.assertIn("`Paper.ink`", text[problems[0].line - 1])

    def test_a_new_colour_needs_a_row_but_another_name_for_one_does_not(self):
        self.paper("    static let content = canvas\n",
                   "    static let content = canvas\n    static let page = content\n"
                   "    static let sage = Color(red: 0.365, green: 0.478, blue: 0.310)\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`Paper.sage`（#5D7A4F）", messages[0])
        self.assertIn("maple", messages[0])

    def test_a_renamed_colour_loses_its_row(self):
        self.paper("static let ink =", "static let text =")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("`Paper.text`" in m for m in messages))
        self.assertTrue(any("`Paper.ink`" in m and "找不到" in m for m in messages))

    def test_type_sizes_and_text_styles_are_checked(self):
        self.paper("Font.system(size: 21,", "Font.system(size: 20,")
        self.paper("Font.system(.body, design: .serif)", "Font.system(.callout, design: .serif)")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("`PaperType.title`" in m and "20" in m and "21" in m for m in messages))
        self.assertTrue(any("`PaperType.memory`" in m and "12" in m and "13" in m for m in messages))

    def test_a_type_the_check_cannot_measure_is_reported(self):
        self.paper("    static let memory = Font.system(.body, design: .serif)\n",
                   "    static let memory = Font.system(.body, design: .serif)\n"
                   "    static let custom = Font.custom(\"Hoefler\", size: 14)\n")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`PaperType.custom`", messages[0])

    def test_corners_are_checked_both_ways(self):
        self.paper("static let card: CGFloat = 12", "static let card: CGFloat = 11")
        self.paper("    static let photo: CGFloat = 6\n", "    static let photo: CGFloat = 6\n    static let sheet: CGFloat = 16\n")
        self.doc("| `PaperRadius.card` | 12 | 卡片 |", "| `PaperRadius.card` | 12 | 卡片 |\n| `PaperRadius.gone` | 3 | 没了 |")
        messages = self.messages()
        self.assertEqual(len(messages), 3)
        self.assertTrue(any("`PaperRadius.card`" in m and "11" in m for m in messages))
        self.assertTrue(any("`PaperRadius.sheet`（16）" in m for m in messages))
        self.assertTrue(any("`PaperRadius.gone`" in m and "找不到" in m for m in messages))

    def test_spacing_steps_and_named_insets_match_the_code(self):
        self.paper("[10, 12, 16]", "[10, 12, 14, 16]")
        self.doc("`PaperMetrics.screenInset`（34）", "`PaperMetrics.screenInset`（32）")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("10、12、14、16" in m and "10、12、16" in m for m in messages))
        self.assertTrue(any("screenInset" in m and "34" in m and "32" in m for m in messages))
        self.doc("`PaperMetrics.screenInset`（32）", "`PaperMetrics.pageInset`（34）")
        self.assertTrue(any("pageInset" in m and "找不到" in m for m in self.messages()))

    def test_the_steps_sentence_must_be_there(self):
        self.doc("- 8 点以上只用 `PaperMetrics.steps` 里的档：10、12、16。\n", "")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("PaperMetrics.steps", messages[0])

    def test_every_rule_about_the_look_has_a_row_and_no_row_is_made_up(self):
        self.doc(f"| `{self.rules[0]}` | 拦 | 改 |\n", "| `made-up` | 拦 | 改 |\n")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any(f"`{self.rules[0]}`" in m and "还没写进" in m for m in messages))
        self.assertTrue(any("`made-up`" in m for m in messages))

    def test_a_rule_that_is_not_about_the_look_may_be_listed(self):
        self.doc(f"| `{self.rules[0]}` | 拦 | 改 |\n", f"| `{self.rules[0]}` | 拦 | 改 |\n| `silent-save` | 拦 | 改 |\n")
        self.assertEqual(self.messages(), [])

    def test_markers_loose_rows_and_unknown_tables_are_reported(self):
        self.doc("| `Paper.ink` | #3A2A24 | 字 |\n<!-- end ui -->", "| Paper.ink | #3A2A24 | 字 |\n<!-- end ui -->")
        self.assertTrue(any("反引号" in m for m in self.messages()))
        self.doc("| Paper.ink | #3A2A24 | 字 |\n<!-- end ui -->", "| `Paper.ink` | #3A2A24 | 字 |")
        self.assertTrue(any("end ui" in m for m in self.messages()))
        self.doc("<!-- ui: corners -->", "<!-- ui: shapes -->")
        messages = self.messages()
        self.assertTrue(any("`<!-- ui: shapes -->`" in m for m in messages))
        self.assertTrue(any("`<!-- ui: corners -->`" in m for m in messages))

    def test_a_row_written_twice_is_reported(self):
        self.doc("| `PaperRadius.card` | 12 | 卡片 |", "| `PaperRadius.card` | 12 | 卡片 |\n| `PaperRadius.card` | 12 | 又一次 |")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("两次", messages[0])

    def test_the_spec_may_not_go_while_the_tiers_are_there(self):
        (self.repo.root / "docs/design/ui.md").unlink()
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("界面规范不见了", messages[0])

    def test_changing_paper_swift_needs_the_spec_on_a_pull_request(self):
        self.repo.git("checkout", "-q", "-b", "topic")
        self.paper("static let card: CGFloat = 12", "static let card: CGFloat = 12 // cards")
        self.repo.commit("Touch the look")
        messages = self.messages(base="main")
        self.assertEqual(len(messages), 1)
        self.assertIn("docs/design/ui.md", messages[0])
        self.assertEqual(self.messages(base="main", body="Docs-not-needed: a comment only\n"), [])

    def test_this_repository_lists_every_colour_type_corner_and_rule(self):
        repo = MODULE.Repo(ROOT)
        text = repo.text(MODULE.UI_DOC)
        blocks = {arg: rows for _, arg, _, rows, _ in MODULE.table_blocks(text, ("ui",))}
        self.assertGreaterEqual(len(blocks["colours"]), 14)
        self.assertGreaterEqual(len(blocks["type"]), 6)
        self.assertEqual(len(blocks["corners"]), 6)
        self.assertEqual(len(blocks["phone-corners"]), 6)
        self.assertTrue(set(self.rules) <= set(blocks["rules"]))
        self.assertEqual(MODULE.check_ui(repo), [])


PHONE_METRICS = """import SwiftUI

enum PhoneRadius {
    static let card: CGFloat = 26
    static let panel: CGFloat = 34
}

enum PhoneMetrics {
    static let screenInset: CGFloat = 16
}
"""


class PhoneUIGuideTests(unittest.TestCase):
    """The same spec once colours come in day and night pairs, type tiers
    have an iPhone text style, and the iPhone has corners of its own."""

    tearDown = UIGuideTests.tearDown
    messages = UIGuideTests.messages
    change = UIGuideTests.change
    paper = UIGuideTests.paper
    doc = UIGuideTests.doc

    def test_a_spec_that_matches_the_code_passes(self):
        self.assertEqual([p.show() for p in self.repo.problems()], [])

    def setUp(self):
        UIGuideTests.setUp(self)
        self.paper("    static let canvas = Color(red: 0.984, green: 0.945, blue: 0.918)\n",
                   "    static let canvas = pair(light: Color(red: 0.984, green: 0.945, blue: 0.918), "
                   "dark: Color(red: 0.122, green: 0.102, blue: 0.090))\n")
        self.paper("    static let title = Font.system(size: 21, weight: .medium, design: .serif)\n",
                   "    static let title = platform(mac: Font.system(size: 21, weight: .medium, design: .serif), "
                   "phone: Font.system(.title3, design: .serif, weight: .semibold))\n")
        self.repo.write("macos/Sources/MomentsPhone/Design/PhoneMetrics.swift", PHONE_METRICS)
        self.change("docs/architecture.md", "| `macos/Sources/MomentsPhone/C` | the C screen on iPhone |",
                    "| `macos/Sources/MomentsPhone/C` | the C screen on iPhone |\n"
                    "| `macos/Sources/MomentsPhone/Design` | the iPhone look |")
        self.doc("| 名字 | 色值 | 用在哪 |\n|---|---|---|\n| `Paper.canvas` | #FBF1EA | 底色",
                 "| 名字 | 色值 | 深色 | 用在哪 |\n|---|---|---|---|\n| `Paper.canvas` | #FBF1EA | #1F1A17 | 底色")
        self.doc("| `Paper.ink` | #3A2A24 | 字 |", "| `Paper.ink` | #3A2A24 | — | 字 |")
        self.doc("| 名字 | 字号 | 用在哪 |\n|---|---|---|\n| `PaperType.title` | 21 | 标题 |",
                 "| 名字 | Mac 字号 | iPhone | 用在哪 |\n|---|---|---|---|\n| `PaperType.title` | 21 | `.title3`（默认 20） | 标题 |")
        self.doc("| `PaperType.memory` | 正文 13 衬线 | 回忆 |", "| `PaperType.memory` | 正文 13 衬线 | — | 回忆 |")
        self.doc("<!-- ui: rules -->", "<!-- ui: phone-corners -->\n| 名字 | 圆角 | 用在哪 |\n|---|---|---|\n"
                 "| `PhoneRadius.card` | 26 | 卡片 |\n| `PhoneRadius.panel` | 34 | 面板 |\n<!-- end ui -->\n\n"
                 "- iPhone 页面左右 `PhoneMetrics.screenInset`（16）。\n\n<!-- ui: rules -->")
        self.repo.commit("iPhone look")

    def test_the_night_value_is_checked_too(self):
        self.paper("dark: Color(red: 0.122,", "dark: Color(red: 0.200,")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("深色值", messages[0])
        self.assertIn("#331A17", messages[0])
        self.assertIn("#1F1A17", messages[0])

    def test_a_pair_needs_its_night_column(self):
        self.doc("| `Paper.canvas` | #FBF1EA | #1F1A17 | 底色", "| `Paper.canvas` | #FBF1EA | 底色")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("#1F1A17", messages[0])
        self.assertIn("第 3 格", messages[0])

    def test_the_iphone_text_style_is_checked(self):
        self.paper("phone: Font.system(.title3,", "phone: Font.system(.title2,")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("`.title2`", messages[0])
        self.paper("phone: Font.system(.title2, design: .serif, weight: .semibold)",
                   "phone: Font.system(size: 20, design: .serif)")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("文字档", messages[0])

    def test_the_mac_size_of_a_tier_written_per_platform_is_still_checked(self):
        self.paper("platform(mac: Font.system(size: 21,", "platform(mac: Font.system(size: 22,")
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("22", messages[0])
        self.assertIn("21", messages[0])
        self.paper("phone: Font.system(.title3, design: .serif, weight: .semibold)", "phone: Font.custom(\"X\", size: 20)")
        messages = self.messages()
        self.assertEqual(len(messages), 2, messages)
        self.assertTrue(any("iPhone" in m and "文字档" in m for m in messages))
        self.assertTrue(any("22" in m and "21" in m for m in messages))

    def test_a_pair_the_check_cannot_read_is_said_plainly(self):
        self.paper("dark: Color(red: 0.122, green: 0.102, blue: 0.090))", "dark: Paper.night(0.122))")
        messages = self.messages()
        self.assertEqual(len(messages), 1, messages)
        self.assertIn("`Paper.canvas`", messages[0])
        self.assertIn("读不懂", messages[0])

    def test_iphone_corners_and_distances_are_checked(self):
        self.change("macos/Sources/MomentsPhone/Design/PhoneMetrics.swift", "card: CGFloat = 26", "card: CGFloat = 24")
        self.change("macos/Sources/MomentsPhone/Design/PhoneMetrics.swift", "screenInset: CGFloat = 16", "screenInset: CGFloat = 20")
        messages = self.messages()
        self.assertEqual(len(messages), 2)
        self.assertTrue(any("`PhoneRadius.card`" in m and "24" in m and "26" in m for m in messages))
        self.assertTrue(any("`PhoneMetrics.screenInset`" in m and "20" in m and "16" in m for m in messages))

    def test_the_iphone_corner_table_must_be_there_once_the_iphone_has_corners(self):
        text = (self.repo.root / "docs/design/ui.md").read_text()
        start, end = text.index("<!-- ui: phone-corners -->"), text.index("<!-- ui: rules -->")
        (self.repo.root / "docs/design/ui.md").write_text(text[:start] + text[end:])
        messages = self.messages()
        self.assertEqual(len(messages), 1)
        self.assertIn("phone-corners", messages[0])

    def test_changing_the_iphone_design_folder_needs_the_spec_on_a_pull_request(self):
        self.repo.git("checkout", "-q", "-b", "phone")
        self.change("macos/Sources/MomentsPhone/Design/PhoneMetrics.swift", "card: CGFloat = 26", "card: CGFloat = 26 // cards")
        self.repo.commit("Touch the iPhone look")
        messages = self.messages(base="main")
        self.assertEqual(len(messages), 1)
        self.assertIn("docs/design/ui.md", messages[0])
        self.assertIn("MomentsPhone/Design", messages[0])


if __name__ == "__main__":
    unittest.main()
