#!/usr/bin/env python3
"""Before a release: every local check and the active GitHub check status in
one command, without starting any disabled GitHub Mac workflow.

  python3 scripts/preflight.py                # local checks + local Mac build/tests + active GitHub status
  python3 scripts/preflight.py --local-only   # only the checks this machine runs itself
  python3 scripts/preflight.py --no-mac-checks # skip local Xcode build and headless Mac tests
  python3 scripts/preflight.py --no-wait      # read GitHub status once; exit 3 if still running
  python3 scripts/preflight.py --out DIR      # default: qa/preflight/<date>-<commit>

Three parts, each reported in Chinese:

1. Local repository checks: what guard.yml and linux.yml check in Python
   (documents, design rules, privacy, core UI-test list, tour self-check,
   approved mock-up lists, high-risk marks, iPhone shared-source list,
   CloudKit Production schema readiness, and the scripts' unit tests in a
   Python environment that has PyYAML).
2. Local Mac build and headless tests (queued through `mac-ci-turn` when
   installed, never opening a window or stealing focus): MomentsCore tests
   and Date operator check, XcodeGen, Debug build + headless MomentsTests +
   Date symbol check, Release build + arm64 arch check + Date symbol check,
   MomentsUITests compile-only (`build-for-testing`), and localization
   export + check_localization.py.
3. Active GitHub checks on this exact commit (read-only via `gh`, never
   dispatching any workflow): the three checks that still run on GitHub
   (`MomentsCore tests` and `Repository checks` in linux.yml, and
   `Docs and design guard` in guard.yml).

Disabled GitHub Mac workflows (macos.yml, ui-tests.yml, ios.yml,
main-batch.yml) are never started or polled. Real-window UI tests and
release tours run separately inside the headless Tart VM on the owner's Mac
when needed.

DIR/report.md lists every result with its link; DIR/result.json says which
commit was checked, whether every part ran and whether all passed, which is
what scripts/release_mac.sh goes by. Exit code is 0 when everything passed,
1 when something failed, 3 when GitHub is still running (after --no-wait or
--timeout).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_mockups  # noqa: E402  (beside this script)

PART_LOCAL = "本机检查"
PART_MAC = "本机 Mac 编译与单测"
PART_GITHUB = "GitHub 上这个提交的检查"

# The three GitHub checks that remain enabled for PRs and main.
ACTIVE_GITHUB_CHECKS: tuple[tuple[str, str, str], ...] = (
    ("linux.yml", "MomentsCore tests", "MomentsCore 包测试（linux.yml）"),
    ("linux.yml", "Repository checks", "仓库检查（linux.yml）"),
    ("guard.yml", "Docs and design guard", "文档与规范检查（guard.yml）"),
)

PASS, FAIL, RUNNING, SKIPPED = "pass", "fail", "running", "skipped"
MARK = {PASS: "✓", FAIL: "✗", RUNNING: "…", SKIPPED: "–"}


@dataclass
class Result:
    part: str
    name: str
    state: str
    detail: str = ""
    link: str = ""
    seconds: float | None = None

    def line(self) -> str:
        text = f"{MARK[self.state]} {self.name}"
        if self.seconds is not None:
            text += f"（{self.seconds:.0f} 秒）" if self.seconds >= 1 else "（不到 1 秒）"
        if self.detail:
            text += f"：{self.detail}"
        return text


@dataclass
class Report:
    sha: str
    ref: str
    results: list[Result] = field(default_factory=list)
    mockups: list[str] = field(default_factory=list)
    echo: bool = True

    def add(self, result: Result) -> Result:
        self.results.append(result)
        if self.echo:
            print(result.line() + (f"  {result.link}" if result.link else ""), flush=True)
        return result

    @property
    def state(self) -> str:
        states = {r.state for r in self.results}
        if FAIL in states:
            return FAIL
        if RUNNING in states:
            return RUNNING
        return PASS

    def result(self, complete: bool) -> dict:
        """result.json: the commit checked, whether every part ran (no
        --local-only or --no-mac-checks, and Mac tools were available) and
        the verdict."""
        return {"commit": self.sha, "ref": self.ref, "complete": complete, "state": self.state}

    def markdown(self) -> str:
        verdict = {
            PASS: "全部通过",
            FAIL: "有没通过的项",
            RUNNING: "GitHub 上还在跑，过会儿用同样的命令再运行一次取结果",
        }[self.state]
        lines = [
            f"# 发版前巡检：{verdict}",
            "",
            f"提交 `{self.sha[:7]}`（{self.ref}），{datetime.now().strftime('%Y-%m-%d %H:%M')}",
            "",
        ]
        ordered_parts = [PART_LOCAL, PART_MAC, PART_GITHUB]
        for row in self.results:
            if row.part not in ordered_parts:
                ordered_parts.append(row.part)
        for part in ordered_parts:
            rows = [r for r in self.results if r.part == part]
            if not rows:
                continue
            lines += [f"## {part}", ""]
            for row in rows:
                lines.append(f"- {row.line()}" + (f"（[看运行]({row.link})）" if row.link else ""))
            lines.append("")
        if self.mockups:
            lines += ["## 定过的样稿", ""] + self.mockups + [""]
        return "\n".join(lines)


# Helpers -------------------------------------------------------------------

def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=True).stdout


def repo_name() -> str:
    url = git("remote", "get-url", "origin").strip()
    match = re.search(r"github\.com[:/]+([^/]+/[^/]+?)(\.git)?/?$", url)
    if not match:
        sys.exit(f"origin is not a GitHub repository: {url}")
    return match.group(1)


def safe_name(text: str) -> str:
    return re.sub(r"[\\/:*?\"<>|\n\r\t\s]+", "-", text).strip("-")[:60] or "check"


IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".webp"}


def compare_mockups(out: Path, rows: list[dict] | None = None, language: str = "zh-Hans") -> list[str]:
    """Each mock-up the owner approved (docs/design/approved/) beside the
    local tour's shot of it, in DIR/mockups/, and DIR/mockups.md listing them.
    A mock-up that is not an image on this machine (an HTML sample, a link) is
    listed by path beside the shot instead. Returns the report's lines."""
    rows = check_mockups.pairs(ROOT) if rows is None else rows
    if not rows:
        return []

    def shots_in(variant: str) -> dict[str, Path]:
        folder = out / "shots" / variant
        return {path.name.split(" ", 1)[0].removesuffix(".jpg"): path for path in folder.glob("*.jpg")} if folder.exists() else {}

    mac_shots = shots_in(language)
    phone_shots = [shots_in(f"iphone-{language}-{appearance}") for appearance in ("light", "dark")]
    page = [
        "# 定过的样稿和这次巡检的截图",
        "",
        "每张对照图左边是 maple 定的样稿，右边是这次巡检截到的样子。逐张对，样稿上有、截图里没有或不一样的，列给 maple。",
        "",
    ]
    try:
        import PIL  # noqa: F401  (scripts/tour-requirements.txt)
        can_draw = True
    except ImportError:
        can_draw = False
        page += ["没装 Pillow（`pip install -r scripts/tour-requirements.txt`），这次只列出样稿和截图在哪，没拼对照图。", ""]
    side_by_side_made = 0
    for row in rows:
        sources = phone_shots if row.get("phone") else [mac_shots]
        found = [shots[stop] for stop in row["stops"] for shots in sources if stop in shots]
        mockup = Path(row["mockup"])
        if not mockup.is_absolute():
            mockup = ROOT / mockup
        page += [f"## {row['id']}：{row['page']}", "", f"- 样稿上有的：{row['approved']}（{row['date']} 定）"]
        drawn = False
        if can_draw and found and mockup.suffix.lower() in IMAGE_SUFFIXES and mockup.is_file():
            target = out / "mockups" / f"{row['id']}.jpg"
            try:
                side_by_side(mockup, found, target)
                drawn = True
            except Exception as error:  # one bad image must not cost the rest
                page.append(f"- 没能拼这张（{type(error).__name__}：{error}）")
        if drawn:
            side_by_side_made += 1
            page.append(f"- 对照图：`{target}`")
        else:
            page.append(f"- 样稿：{row['mockup']}")
            if found:
                page.append("- 截图：" + "、".join(f"`{path}`" for path in found))
            else:
                page.append("- 截图：" + ("巡检没截到这一站" if row["stops"] else "巡检里没有这一站，要人看"))
        page.append("")
    (out / "mockups.md").write_text("\n".join(page), encoding="utf-8")
    return [f"- {len(rows)} 行定稿，拼好 {side_by_side_made} 张对照图，逐张对完把出入列给 maple：`{out / 'mockups.md'}`"]


def side_by_side(mockup: Path, shots: list[Path], target: Path, height: int = 900) -> None:
    from PIL import Image  # scripts/tour-requirements.txt

    images = []
    for path in [mockup, *shots]:
        with Image.open(path) as image:
            image = image.convert("RGB")
            images.append(image.resize((max(1, round(image.width * height / image.height)), height)))
    gap = 24
    canvas = Image.new("RGB", (sum(i.width for i in images) + gap * (len(images) + 1), height + 2 * gap), (246, 241, 232))
    x = gap
    for image in images:
        canvas.paste(image, (x, gap))
        x += image.width + gap
    target.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(target, "JPEG", quality=85)


def wrap_turn(command: list[str], have=shutil.which) -> list[str]:
    """Queue heavy local builds and tests through mac-ci-turn when installed."""
    return ["mac-ci-turn", *command] if have("mac-ci-turn") else command


def python_has_yaml(python: str) -> bool:
    done = subprocess.run([python, "-c", "import yaml"], capture_output=True, text=True)
    return done.returncode == 0


def resolve_test_python(
    explicit: str | None = None,
    venv_dir: Path | None = None,
    base_python: str | None = None,
    has_yaml=python_has_yaml,
    runner=subprocess.run,
) -> tuple[str | None, str]:
    """Return (python_executable, note) for `unittest discover -s tests`.
    Several workflow tests import PyYAML (`yaml`). On macOS, /usr/bin/python3
    does not ship PyYAML, so this reuses an existing venv (.venv or
    qa/preflight/.venv) or provisions one automatically; on failure it
    returns an actionable setup hint."""
    hint = (
        "请先准备含 PyYAML 的虚拟环境："
        "`python3 -m venv .venv && .venv/bin/pip install pyyaml`，"
        "再用 `.venv/bin/python3 scripts/preflight.py`（或传 `--python .venv/bin/python3`）"
    )
    if explicit:
        if has_yaml(explicit):
            return explicit, ""
        return None, f"指定的 Python（{explicit}）缺少 PyYAML；{hint}"

    base = base_python or sys.executable or "python3"
    if has_yaml(base):
        return base, ""

    target_venv = venv_dir or (ROOT / "qa" / "preflight" / ".venv")
    candidates = [ROOT / ".venv" / "bin" / "python3", target_venv / "bin" / "python3"]
    for candidate in candidates:
        if candidate.is_file() and has_yaml(str(candidate)):
            return str(candidate), f"使用已装 PyYAML 的虚拟环境（{candidate}）"

    target_venv.parent.mkdir(parents=True, exist_ok=True)
    venv_python = target_venv / "bin" / "python3"
    env = dict(os.environ, PIP_DISABLE_PIP_VERSION_CHECK="1")
    created = runner([base, "-m", "venv", str(target_venv)], capture_output=True, text=True, env=env)
    if created.returncode != 0:
        err = (created.stderr or created.stdout).strip().splitlines()
        reason = err[-1] if err else f"exit {created.returncode}"
        return None, f"当前 Python 缺少 PyYAML，自动创建虚拟环境失败（{reason}）；{hint}"

    installed = runner([str(venv_python), "-m", "pip", "install", "-q", "pyyaml"], capture_output=True, text=True, env=env)
    if installed.returncode != 0 or not has_yaml(str(venv_python)):
        err = (installed.stderr or installed.stdout).strip().splitlines()
        reason = err[-1] if err else f"exit {installed.returncode}"
        return None, f"当前 Python 缺少 PyYAML，自动安装 PyYAML 失败（{reason}）；{hint}"

    return str(venv_python), f"已自动创建含 PyYAML 的虚拟环境（{target_venv}）"


def _format_cmd(command: list[str], python: str) -> str:
    if command and command[0] == python:
        return " ".join(["python3", *command[1:]])
    return " ".join(command)


def _run_step(
    report: Report,
    part: str,
    name: str,
    commands: list[list[str]],
    out: Path | None,
    python: str,
    note: str = "",
) -> bool:
    start = time.monotonic()
    failed: tuple[list[str], str] | None = None
    for command in commands:
        done = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
        if done.returncode != 0:
            failed = (command, (done.stdout + done.stderr).strip())
            break
    seconds = time.monotonic() - start
    if failed:
        command, output = failed
        detail = f"`{_format_cmd(command, python)}` 没通过"
        if out is not None and output:
            log_file = out / "logs" / f"{safe_name(name)}.log"
            log_file.parent.mkdir(parents=True, exist_ok=True)
            log_file.write_text(output + "\n", encoding="utf-8")
            detail += f"（日志：`{log_file}`）"
        report.add(Result(part, name, FAIL, detail, seconds=seconds))
        if output:
            tail = "\n".join(output.splitlines()[-25:])
            print("    " + tail.replace("\n", "\n    "), flush=True)
        return False
    report.add(Result(part, name, PASS, note, seconds=seconds))
    return True


# Part 1: local repository checks -------------------------------------------

def local_checks(
    python: str | None = None,
    test_python: str | None = None,
) -> list[tuple[str, list[list[str]] | None, str]]:
    """(name, commands, why it cannot run). The commands of one check run in
    order and stop at the first failure."""
    py = python or sys.executable or "python3"
    checks: list[tuple[str, list[list[str]] | None, str]] = [
        ("文档没有过时（check_docs）", [[py, "scripts/check_docs.py"]], ""),
        ("设计规范（check_design）", [[py, "scripts/check_design.py"]], ""),
        ("隐私（check_privacy）", [[py, "scripts/check_privacy.py"]], ""),
        ("核心界面测试清单（check_ui_core_tests）", [[py, "scripts/check_ui_core_tests.py"]], ""),
        ("巡检测试本身（check_tour）", [[py, "scripts/check_tour.py"]], ""),
        ("定稿清单（check_mockups）", [[py, "scripts/check_mockups.py"]], ""),
        ("高风险标记（check_high_risk）", [[py, "scripts/check_high_risk.py", "check"]], ""),
        ("iPhone 共享源码清单（ios_shared_sources）", [[py, "scripts/ios_shared_sources.py", "--check"]], ""),
        # A build that writes a record type or field Production lacks cannot
        # sync for real users: the deploy (with the owner's go-ahead) comes first.
        ("iCloud 正式环境已有所需结构（cloudkit_schema --release）", [[py, "scripts/cloudkit_schema.py", "--release"]], ""),
    ]
    if test_python:
        checks.append(("脚本的测试", [[test_python, "-m", "unittest", "discover", "-s", "tests", "-p", "test_*.py"]], ""))
    else:
        checks.append(("脚本的测试", None, "缺少 PyYAML 环境"))
    return checks


def run_local(
    report: Report,
    out: Path | None = None,
    *,
    explicit_python: str | None = None,
) -> None:
    part = PART_LOCAL
    dirty = git("status", "--porcelain", "--untracked-files=no")
    if dirty.strip():
        report.add(Result(part, "工作区和提交一致", FAIL, "有没提交的改动：本机检查的不是 GitHub 上那个提交，先提交或收起再跑"))
    python = sys.executable or "python3"
    test_python, test_note = resolve_test_python(explicit=explicit_python)
    for name, commands, reason in local_checks(python=python, test_python=test_python):
        if commands is None:
            report.add(Result(part, name, FAIL, test_note or reason))
            continue
        note = test_note if name == "脚本的测试" else ""
        _run_step(report, part, name, commands, out, python, note=note)


# Part 2: local Mac build and headless tests --------------------------------

def mac_checks(
    out: Path,
    have=shutil.which,
    python: str | None = None,
) -> list[tuple[str, list[list[str]] | None, str]]:
    """Local Mac build and headless test checks, queued through mac-ci-turn
    when installed. Never opens a window or steals foreground focus."""
    py = python or sys.executable or "python3"
    loc_dir = out / "localizations"
    checks: list[tuple[str, list[list[str]] | None, str]] = []

    if have("swift"):
        checks.append((
            "MomentsCore 包测试与日期比较检查",
            [
                wrap_turn(["swift", "test", "--package-path", "macos/MomentsCore"], have),
                ["bash", "scripts/check_date_operators.sh", "MomentsCore", "macos/MomentsCore/Sources/MomentsCore"],
            ],
            "",
        ))
    else:
        checks.append(("MomentsCore 包测试与日期比较检查", None, "这台机器没有 Swift"))

    have_xcode = bool(have("xcodegen") and have("xcodebuild"))
    if not have_xcode:
        why = "这台机器没有 xcodegen 或 xcodebuild（本机 Mac 编译与无头单测需要在 Mac 上跑）"
        checks.append(("生成 Xcode 工程（xcodegen）", None, why))
        checks.append(("Mac Debug 编译与无头单元测试（MomentsTests）", None, why))
        checks.append(("Mac Release 编译与架构检查（arm64）", None, why))
        checks.append(("Mac 界面测试编译（MomentsUITests，仅编译不弹窗）", None, why))
        checks.append(("多语言翻译检查（check_localization）", None, why))
        return checks

    checks.append((
        "生成 Xcode 工程（xcodegen）",
        [["xcodegen", "generate", "--spec", "macos/project.yml"]],
        "",
    ))
    checks.append((
        "Mac Debug 编译与无头单元测试（MomentsTests）",
        [
            wrap_turn([
                "xcodebuild",
                "-project", "macos/Moments.xcodeproj",
                "-scheme", "Moments",
                "-destination", "platform=macOS",
                "-derivedDataPath", "macos/.derivedData",
                "CODE_SIGNING_ALLOWED=NO",
                "build", "test",
            ], have),
            ["bash", "scripts/check_date_symbols.sh", "macos/.derivedData/Build/Products/Debug/Moments.app"],
        ],
        "",
    ))
    checks.append((
        "Mac Release 编译与架构检查（arm64）",
        [
            wrap_turn([
                "xcodebuild",
                "-project", "macos/Moments.xcodeproj",
                "-scheme", "Moments",
                "-configuration", "Release",
                "-destination", "generic/platform=macOS",
                "-derivedDataPath", "macos/.derivedData",
                "CODE_SIGNING_ALLOWED=NO",
                "build",
            ], have),
            ["bash", "scripts/check_app_archs.sh", "macos/.derivedData/Build/Products/Release/Moments.app"],
            ["bash", "scripts/check_date_symbols.sh", "macos/.derivedData/Build/Products/Release/Moments.app"],
        ],
        "",
    ))
    checks.append((
        "Mac 界面测试编译（MomentsUITests，仅编译不弹窗）",
        [
            wrap_turn([
                "xcodebuild",
                "-project", "macos/Moments.xcodeproj",
                "-scheme", "MomentsUITests",
                "-destination", "platform=macOS",
                "-derivedDataPath", "macos/.derivedData",
                "CODE_SIGNING_ALLOWED=NO",
                "build-for-testing",
            ], have),
        ],
        "",
    ))
    checks.append((
        "多语言翻译检查（check_localization）",
        [
            wrap_turn([
                "xcodebuild",
                "-exportLocalizations",
                "-project", "macos/Moments.xcodeproj",
                "-localizationPath", str(loc_dir),
                "-exportLanguage", "de",
                "-exportLanguage", "zh-Hans",
                "CODE_SIGNING_ALLOWED=NO",
            ], have),
            [py, "scripts/check_localization.py", str(loc_dir)],
        ],
        "",
    ))
    return checks


def _snapshot_xcstrings(root: Path = ROOT) -> dict[Path, bytes]:
    """Snapshot .xcstrings files before `xcodebuild -exportLocalizations`,
    which rewrites String Catalogs in place and would otherwise dirty the
    working tree right before a release."""
    return {path: path.read_bytes() for path in sorted(root.glob("macos/**/*.xcstrings")) if path.is_file()}


def _restore_xcstrings(snapshot: dict[Path, bytes]) -> None:
    for path, data in snapshot.items():
        if not path.is_file() or path.read_bytes() != data:
            path.write_bytes(data)


def run_mac(report: Report, out: Path, have=shutil.which) -> bool:
    """Runs Part 2 and returns True when every Mac check actually ran (not
    skipped due to missing Swift/Xcode)."""
    part = PART_MAC
    python = sys.executable or "python3"
    ran_all = True
    xcodegen_failed = False
    for name, commands, skipped in mac_checks(out, have=have, python=python):
        if commands is None:
            ran_all = False
            report.add(Result(part, name, SKIPPED, skipped))
            continue
        if xcodegen_failed and name != "MomentsCore 包测试与日期比较检查":
            report.add(Result(part, name, FAIL, "前面生成 Xcode 工程失败，未继续"))
            continue
        if name == "多语言翻译检查（check_localization）":
            shutil.rmtree(out / "localizations", ignore_errors=True)
            snapshot = _snapshot_xcstrings()
            try:
                ok = _run_step(report, part, name, commands, out, python)
            finally:
                _restore_xcstrings(snapshot)
        else:
            ok = _run_step(report, part, name, commands, out, python)
        if name == "生成 Xcode 工程（xcodegen）" and not ok:
            xcodegen_failed = True
    return ran_all


# Part 3: read-only GitHub status for the 3 active checks -------------------

class GitHub:
    """Read-only GitHub calls through the gh CLI. Never dispatches workflows."""

    def __init__(self, repo: str):
        self.repo = repo

    def api(self, path: str) -> dict | list:
        command = ["gh", "api", f"repos/{self.repo}/{path}"]
        done = subprocess.run(command, capture_output=True, text=True)
        if done.returncode != 0:
            raise RuntimeError(f"gh api {path}: {(done.stderr or done.stdout).strip()[:300]}")
        return json.loads(done.stdout) if done.stdout.strip() else {}

    def branch_head(self, branch: str) -> str | None:
        try:
            return self.api(f"branches/{branch}")["commit"]["sha"]
        except (RuntimeError, KeyError, TypeError):
            return None

    def runs_for(self, sha: str) -> list[dict]:
        runs: list[dict] = []
        for page in range(1, 6):
            data = self.api(f"actions/runs?head_sha={sha}&per_page=100&page={page}")
            batch = data.get("workflow_runs", [])
            runs += batch
            if len(batch) < 100:
                break
        return runs

    def jobs(self, run_id: int) -> list[dict]:
        return self.api(f"actions/runs/{run_id}/jobs?per_page=100").get("jobs", [])


def jobs_state(jobs: list[dict], names: tuple[str, ...]) -> str | None:
    """PASS when every named job succeeded, FAIL when one ended otherwise,
    RUNNING while one is unfinished, None when the run does not list all."""
    by_name = {job["name"]: job for job in jobs}
    if not all(name in by_name for name in names):
        return None
    chosen = [by_name[name] for name in names]
    if any(job.get("status") != "completed" for job in chosen):
        return RUNNING
    return PASS if all(job.get("conclusion") == "success" for job in chosen) else FAIL


def read_github_checks(github: GitHub, sha: str) -> list[tuple[str, str, str, str | None, dict | None]]:
    """Read the 3 active GitHub checks on `sha` without starting anything.
    Returns [(workflow, job_name, display_name, state_or_None, run_or_None)]."""
    runs = github.runs_for(sha)
    jobs_cache: dict[int, list[dict]] = {}

    def jobs_of(run_id: int) -> list[dict]:
        if run_id not in jobs_cache:
            jobs_cache[run_id] = github.jobs(run_id)
        return jobs_cache[run_id]

    found: list[tuple[str, str, str, str | None, dict | None]] = []
    for workflow, job_name, display_name in ACTIVE_GITHUB_CHECKS:
        candidates = sorted(
            (r for r in runs if r.get("path", "").endswith(f"/{workflow}")),
            key=lambda r: r["created_at"],
            reverse=True,
        )
        chosen: tuple[str | None, dict | None] = (None, None)
        skipped_fallback: tuple[str, dict] | None = None
        for run in candidates[:5]:
            jobs = jobs_of(run["id"])
            job = next((j for j in jobs if j["name"] == job_name), None)
            if job is None:
                if run.get("status") != "completed":
                    chosen = (RUNNING, run)
                    break
                skipped_fallback = skipped_fallback or (FAIL, run)
                continue
            if job.get("status") != "completed":
                chosen = (RUNNING, run)
                break
            conclusion = job.get("conclusion")
            if conclusion == "success":
                chosen = (PASS, run)
                break
            if conclusion == "skipped":
                # merge_group skips guard.yml intentionally; keep looking for
                # a non-skipped run on this same commit before failing.
                skipped_fallback = skipped_fallback or (FAIL, run)
                continue
            chosen = (FAIL, run)
            break
        if chosen[0] is None and skipped_fallback is not None:
            chosen = skipped_fallback
        found.append((workflow, job_name, display_name, chosen[0], chosen[1]))
    return found


def collect_github(
    report: Report,
    github: GitHub,
    *,
    wait: bool = True,
    timeout_minutes: float = 30,
    interval: float = 20,
    tries: int = 5,
) -> None:
    """Part 3: read (and optionally wait for) the 3 active GitHub checks on
    this commit. Never dispatches any workflow."""
    part = PART_GITHUB
    deadline = time.monotonic() + timeout_minutes * 60
    last: dict[str, str | None] = {}
    failures = 0

    while True:
        try:
            checks = read_github_checks(github, report.sha)
            failures = 0
        except RuntimeError as error:
            failures += 1
            if not wait or failures >= tries:
                raise
            print(f"… GitHub 没回答（第 {failures} 次）：{error}", flush=True)
            time.sleep(interval)
            continue

        if all(state is None for _, _, _, state, _ in checks):
            head = github.branch_head(report.ref)
            if head != report.sha:
                raise RuntimeError(
                    f"GitHub 上的 {report.ref} 指向 {str(head)[:7]}，不是这个提交 {report.sha[:7]}："
                    "先推上去，或用 --local-only 只跑本机检查"
                )

        if not wait or all(state != RUNNING for _, _, _, state, _ in checks) or time.monotonic() > deadline:
            break

        for _, job_name, display_name, state, _ in checks:
            if last.get(job_name) != state and state is not None:
                print(f"{MARK[state]} {display_name}", flush=True)
                last[job_name] = state
        time.sleep(interval)

    for workflow, _, display_name, state, run in checks:
        link = run.get("html_url", "") if run else ""
        if state is None:
            report.add(Result(
                part,
                display_name,
                FAIL,
                f"GitHub 上没查到这个提交的 {workflow} 运行记录（仅在 main 推送或 PR 上触发；只跑本机请加 --local-only）",
            ))
        elif state == RUNNING:
            detail = "GitHub 上还在跑，过会儿用同样的命令再查一次" if not wait else "等太久了，还没跑完"
            report.add(Result(part, display_name, RUNNING, detail, link=link))
        else:
            report.add(Result(part, display_name, state, link=link))


def remote(report: Report, args) -> None:
    if not shutil.which("gh"):
        raise RuntimeError("这台机器没有 gh 命令行，查不了 GitHub 上的 3 项检查状态（--local-only 只跑本机检查）")
    github = GitHub(repo_name())
    collect_github(report, github, wait=not args.no_wait, timeout_minutes=args.timeout)


# Entry point ----------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, help="where the report goes (default: qa/preflight/<date>-<commit>)")
    parser.add_argument("--ref", help="the branch name to check on GitHub (default: the branch you are on)")
    parser.add_argument("--local-only", action="store_true", help="skip reading GitHub's 3 active checks")
    parser.add_argument("--no-mac-checks", action="store_true", help="skip local Mac build and headless tests")
    parser.add_argument("--no-wait", action="store_true", help="do not wait when GitHub's 3 checks are still running")
    parser.add_argument("--timeout", type=float, default=30, help="minutes to wait for GitHub's 3 checks (default 30)")
    parser.add_argument("--python", help="Python interpreter with PyYAML for running tests/")
    args = parser.parse_args(argv)

    sha = git("rev-parse", "HEAD").strip()
    ref = args.ref or git("rev-parse", "--abbrev-ref", "HEAD").strip()
    out = args.out or ROOT / "qa" / "preflight" / f"{datetime.now().strftime('%Y-%m-%d')}-{sha[:7]}"
    out.mkdir(parents=True, exist_ok=True)
    report = Report(sha, ref)
    print(f"发版前巡检：提交 {sha[:7]}（{ref}），结果写到 {out}", flush=True)

    run_local(report, out, explicit_python=args.python)
    mac_complete = False
    if not args.no_mac_checks:
        mac_complete = run_mac(report, out)
    if not args.local_only:
        try:
            remote(report, args)
        except RuntimeError as error:
            report.add(Result(PART_GITHUB, "连上 GitHub", FAIL, str(error)))

    complete = (not args.local_only) and (not args.no_mac_checks) and mac_complete
    write_report(out, report, complete=complete)
    print(f"\n报告：{out / 'report.md'}")
    return {PASS: 0, FAIL: 1, RUNNING: 3}[report.state]


def write_report(out: Path, report: Report, complete: bool) -> None:
    """report.md for the owner, result.json for scripts/release_mac.sh."""
    (out / "report.md").write_text(report.markdown(), encoding="utf-8")
    (out / "result.json").write_text(json.dumps(report.result(complete), indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    sys.exit(main())
