#!/usr/bin/env python3
"""Before a release: every check in one command, and one overview image of
every page and sheet for the owner to look over.

  python3 scripts/preflight.py                # all of it, on the pushed commit you are on
  python3 scripts/preflight.py --local-only   # only the checks this machine runs itself
  python3 scripts/preflight.py --no-wait      # start what runs on GitHub, then stop; run
                                              # again with the same --out to collect it
  python3 scripts/preflight.py --out DIR      # default: qa/preflight/<date>-<commit>

Three parts, each reported in Chinese:

1. This machine: what guard.yml and linux.yml run (documents, design rules,
   the tour file, privacy, the core UI-test list, the script and prototype
   tests, the Node checks) and the MomentsCore package tests when Swift is installed.
2. GitHub, on this exact commit: linux.yml and guard.yml as they ran on it,
   and the Mac checks: main's batch status (`batch-checks`) when this commit
   was a batch; otherwise macos.yml and the whole UI suite are started on
   this branch and waited for (`--no-mac-checks` leaves them out).
3. The release tours, always on a GitHub Mac: the Mac app's (ui-tests.yml,
   suite "tour") and the iPhone app's (ios.yml, suite "tour"): every page,
   sheet, menu, popover, alert and empty state on synthetic data, in
   Chinese and English, the iPhone's also light and dark. Their overview
   images and single shots are read back from the job logs (a cloud thread
   cannot download artifacts) into DIR: overview-zh-Hans.jpg,
   overview-en.jpg, overview-iphone-<language>-<light|dark>.jpg (four),
   shots/<language>/.

Each mock-up the owner approved (docs/design/approved/) is laid beside the
tour's shot of it (an iPhone list's beside the iPhone tour's, light and
dark) in DIR/mockups/, listed in DIR/mockups.md, for the thread running the
check to compare one by one.

DIR/report.md lists every result with its link; DIR/result.json says which
commit was checked, whether every part ran and whether all passed, which is
what scripts/release_mac.sh goes by. The exit code is 0 when
everything passed, 1 when something failed, 3 when GitHub is still running
(after --no-wait or --timeout). Needs git and, for parts 2 and 3, the gh
command line signed in to this repository. Waiting polls GitHub once a
minute; a person or a cloud thread can run it in the background.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_mockups  # noqa: E402  (beside this script)
import contact_sheet  # noqa: E402

TOUR_JOB = "Release tour (every page and sheet)"
PHONE_TOUR_JOB = "iPhone release tour (every page)"
TOUR_JOBS = {"tour": TOUR_JOB, "phone-tour": PHONE_TOUR_JOB}
UI_PARTS = ("UI suite, part 1 of 2", "UI suite, part 2 of 2")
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
    tour: dict = field(default_factory=dict)
    images: list[str] = field(default_factory=list)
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
        --local-only, --no-mac-checks or --no-tour) and the verdict."""
        return {"commit": self.sha, "ref": self.ref, "complete": complete, "state": self.state}

    def markdown(self) -> str:
        verdict = {PASS: "全部通过", FAIL: "有没通过的项", RUNNING: "GitHub 上还在跑，过会儿用同样的命令再运行一次取结果"}[self.state]
        lines = [f"# 发版前巡检：{verdict}", "",
                 f"提交 `{self.sha[:7]}`（{self.ref}），{datetime.now().strftime('%Y-%m-%d %H:%M')}", ""]
        parts = ["本机检查", "GitHub 上这个提交的检查", "全部页面和弹窗巡检"]
        for part in parts:
            rows = [r for r in self.results if r.part == part]
            if not rows:
                continue
            lines += [f"## {part}", ""]
            for row in rows:
                lines.append(f"- {row.line()}" + (f"（[看运行]({row.link})）" if row.link else ""))
            lines.append("")
        for language, info in sorted(self.tour.items()):
            name = contact_sheet.variant_name(language)
            lines.append(f"### 巡检 · {name}：截到 {info.get('captured', 0)} 张，共 {info.get('shots', 0)} 张")
            for shot in info.get("missing", []):
                lines.append(f"- 没截到 {shot['id']} {shot['group']} · {shot['title']}：{shot['note']}")
            lines.append("")
        if self.images:
            lines += ["## 总览图", ""] + [f"- `{image}`" for image in self.images] + [""]
        if self.mockups:
            lines += ["## 定过的样稿", ""] + self.mockups + [""]
        return "\n".join(lines)


# Part 1: this machine ------------------------------------------------------

def local_checks(have=shutil.which) -> list[tuple[str, list[list[str]] | None, str]]:
    """(name, commands, why it is skipped). The commands of one check run in
    order and stop at the first failure."""
    python = sys.executable or "python3"
    node_checks = sorted(str(p.relative_to(ROOT)) for p in (ROOT / "tests").glob("check-*.mjs"))
    checks: list[tuple[str, list[list[str]] | None, str]] = [
        ("文档没有过时（check_docs）", [[python, "scripts/check_docs.py"]], ""),
        ("设计规范（check_design）", [[python, "scripts/check_design.py"]], ""),
        ("隐私（check_privacy）", [[python, "scripts/check_privacy.py"]], ""),
        ("核心界面测试清单（check_ui_core_tests）", [[python, "scripts/check_ui_core_tests.py"]], ""),
        ("巡检测试本身（check_tour）", [[python, "scripts/check_tour.py"]], ""),
        ("定稿清单（check_mockups）", [[python, "scripts/check_mockups.py"]], ""),
        # A build that writes a record type or field Production lacks cannot
        # sync for real users: the deploy (with the owner's go-ahead) comes first.
        ("iCloud 正式环境已有所需结构（cloudkit_schema --release）", [[python, "scripts/cloudkit_schema.py", "--release"]], ""),
        ("脚本和网页原型的测试", [[python, "-m", "unittest", "discover", "-s", "tests"]], ""),
    ]
    if have("node"):
        checks.append(("Node 检查", [["node", path] for path in node_checks], ""))
    else:
        checks.append(("Node 检查", None, "这台机器没有 node，看 GitHub 上 linux.yml 的结果"))
    if have("swift"):
        checks.append(("MomentsCore 包测试", [["swift", "test", "--package-path", "macos/MomentsCore"]], ""))
    else:
        checks.append(("MomentsCore 包测试", None, "这台机器没有 Swift，看 GitHub 上 linux.yml 和 macos.yml 的结果"))
    return checks


def run_local(report: Report, have=shutil.which) -> None:
    part = "本机检查"
    dirty = git("status", "--porcelain", "--untracked-files=no")
    if dirty.strip():
        report.add(Result(part, "工作区和提交一致", FAIL, "有没提交的改动：本机检查的不是 GitHub 上那个提交，先提交或收起再跑"))
    for name, commands, skipped in local_checks(have):
        if commands is None:
            report.add(Result(part, name, SKIPPED, skipped))
            continue
        start = time.monotonic()
        failed = None
        for command in commands:
            done = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
            if done.returncode != 0:
                failed = (command, (done.stdout + done.stderr).strip())
                break
        seconds = time.monotonic() - start
        if failed:
            command, output = failed
            tail = "\n".join(output.splitlines()[-15:])
            report.add(Result(part, name, FAIL, f"`{' '.join(command[1:] if command[0] == sys.executable else command)}` 没通过", seconds=seconds))
            print("    " + tail.replace("\n", "\n    "), flush=True)
        else:
            report.add(Result(part, name, PASS, seconds=seconds))


# Parts 2 and 3: GitHub -----------------------------------------------------

def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=True).stdout


def repo_name() -> str:
    url = git("remote", "get-url", "origin").strip()
    match = re.search(r"github\.com[:/]+([^/]+/[^/]+?)(\.git)?/?$", url)
    if not match:
        sys.exit(f"origin is not a GitHub repository: {url}")
    return match.group(1)


class GitHub:
    """The few GitHub calls this needs, through the gh command line."""

    def __init__(self, repo: str):
        self.repo = repo

    def api(self, path: str, *fields: str, method: str = "GET") -> dict | list:
        command = ["gh", "api", "-X", method, f"repos/{self.repo}/{path}", *fields]
        done = subprocess.run(command, capture_output=True, text=True)
        if done.returncode != 0:
            raise RuntimeError(f"gh api {path}: {(done.stderr or done.stdout).strip()[:300]}")
        return json.loads(done.stdout) if done.stdout.strip() else {}

    def text(self, path: str) -> str:
        done = subprocess.run(["gh", "api", f"repos/{self.repo}/{path}"], capture_output=True)
        if done.returncode != 0:
            raise RuntimeError(f"gh api {path}: {done.stderr.decode(errors='replace').strip()[:300]}")
        return done.stdout.decode("utf-8", errors="replace")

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

    def run(self, run_id: int) -> dict:
        return self.api(f"actions/runs/{run_id}")

    def jobs(self, run_id: int) -> list[dict]:
        return self.api(f"actions/runs/{run_id}/jobs?per_page=100").get("jobs", [])

    def statuses(self, sha: str) -> list[dict]:
        return self.api(f"commits/{sha}/status").get("statuses", [])

    def dispatch(self, workflow: str, ref: str, inputs: dict[str, str]) -> int | None:
        """Starts a workflow by hand and returns its run's id when GitHub
        says it (else None: `find_dispatched` looks for it)."""
        fields = ["-f", f"ref={ref}"]
        for key, value in inputs.items():
            fields += ["-f", f"inputs[{key}]={value}"]
        try:
            answer = self.api(f"actions/workflows/{workflow}/dispatches", *fields, "-F", "return_run_details=true", method="POST")
        except RuntimeError as error:
            # Only a GitHub that does not know the field gets a second start;
            # any other error may mean the first one went through.
            if "return_run_details" not in str(error):
                raise
            answer = self.api(f"actions/workflows/{workflow}/dispatches", *fields, method="POST")
        run_id = answer.get("workflow_run_id") if isinstance(answer, dict) else None
        return int(run_id) if run_id else None

    def find_dispatched(self, workflow: str, ref: str, since: str, known: set[int]) -> int | None:
        data = self.api(f"actions/workflows/{workflow}/runs?event=workflow_dispatch&branch={ref}&created=%3E%3D{since}&per_page=20")
        runs = [r for r in data.get("workflow_runs", []) if r["id"] not in known]
        return max(runs, key=lambda r: r["created_at"])["id"] if runs else None


def latest(runs: list[dict], workflow: str) -> dict | None:
    """The newest run of a workflow file among `runs`."""
    mine = [r for r in runs if r.get("path", "").endswith(f"/{workflow}")]
    return max(mine, key=lambda r: r["created_at"]) if mine else None


def run_state(run: dict) -> str:
    if run.get("status") != "completed":
        return RUNNING
    return PASS if run.get("conclusion") == "success" else FAIL


def jobs_state(jobs: list[dict], names: tuple[str, ...]) -> str | None:
    """PASS when every named job succeeded, FAIL when one ended otherwise,
    RUNNING while one is unfinished, None when the run has not all of them."""
    by_name = {job["name"]: job for job in jobs}
    if not all(name in by_name for name in names):
        return None
    chosen = [by_name[name] for name in names]
    if any(job.get("status") != "completed" for job in chosen):
        return RUNNING
    return PASS if all(job.get("conclusion") == "success" for job in chosen) else FAIL


def batch_status(statuses: list[dict]) -> dict | None:
    found = [s for s in statuses if s.get("context") == "batch-checks"]
    return max(found, key=lambda s: s.get("updated_at", "")) if found else None


@dataclass
class Watched:
    """A run this script follows until it ends."""
    key: str
    name: str
    workflow: str
    run_id: int | None
    jobs: tuple[str, ...] = ()


def find_run_with_jobs(github: GitHub, runs: list[dict], workflow: str, names: tuple[str, ...]) -> tuple[dict, str] | None:
    """The newest run of `workflow` that has every job in `names`, with its
    state; a failed one only when no passed or unfinished one is there."""
    candidates = sorted((r for r in runs if r.get("path", "").endswith(f"/{workflow}")), key=lambda r: r["created_at"], reverse=True)
    failed = None
    for run in candidates[:10]:
        state = jobs_state(github.jobs(run["id"]), names)
        if state in (PASS, RUNNING):
            return run, state
        if state == FAIL and failed is None:
            failed = (run, state)
    return failed


def collect_remote(report: Report, github: GitHub, args, state: dict) -> list[Watched]:
    """Part 2 and the start of part 3: what already ran on this commit, and
    what has to be started."""
    part = "GitHub 上这个提交的检查"
    sha, ref = report.sha, report.ref
    runs = github.runs_for(sha)
    for workflow, name in (("linux.yml", "Linux 检查（linux.yml）"), ("guard.yml", "文档和规范检查（guard.yml）")):
        run = latest(runs, workflow)
        if run is None:
            report.add(Result(part, name, SKIPPED, "这个提交上没跑过（本机检查已覆盖同样的内容）"))
        else:
            report.add(Result(part, name, run_state(run), link=run["html_url"]))
    watched: list[Watched] = []
    if not args.no_mac_checks:
        status = batch_status(github.statuses(sha))
        if status and status.get("state") == "success":
            report.add(Result(part, "Mac 构建、单元测试和全部界面测试（main 的批次）", PASS, status.get("description", ""), status.get("target_url") or ""))
        elif status and status.get("state") == "pending":
            report.add(Result(part, "Mac 构建、单元测试和全部界面测试（main 的批次）", RUNNING, "批次还在跑", status.get("target_url") or ""))
        else:
            if status:
                report.add(Result(part, "main 的批次", FAIL, status.get("description", ""), status.get("target_url") or ""))
            mac = state.get("macos") or _reuse_mac(github, runs)
            watched.append(Watched("macos", "Mac 构建和单元测试（macos.yml）", "macos.yml", mac))
            ui = state.get("ui")
            if ui is None:
                found = find_run_with_jobs(github, runs, "ui-tests.yml", UI_PARTS)
                ui = found[0]["id"] if found else None
            watched.append(Watched("ui", "全部界面测试（ui-tests.yml）", "ui-tests.yml", ui, UI_PARTS))
    if not args.no_tour:
        # --fresh-tour starts a new tour even when the state file or GitHub
        # already holds one for this commit.
        tour = None if args.fresh_tour else state.get("tour")
        if tour is None and not args.fresh_tour:
            found = find_run_with_jobs(github, runs, "ui-tests.yml", (TOUR_JOB,))
            tour = found[0]["id"] if found and found[1] != FAIL else None
        watched.append(Watched("tour", "全部页面和弹窗巡检（ui-tests.yml 的 tour）", "ui-tests.yml", tour, (TOUR_JOB,)))
        phone = None if args.fresh_tour else state.get("phone-tour")
        if phone is None and not args.fresh_tour:
            found = find_run_with_jobs(github, runs, "ios.yml", (PHONE_TOUR_JOB,))
            phone = found[0]["id"] if found and found[1] != FAIL else None
        watched.append(Watched("phone-tour", "iPhone 全部页面巡检（ios.yml 的 tour）", "ios.yml", phone, (PHONE_TOUR_JOB,)))
    return watched


def _reuse_mac(github: GitHub, runs: list[dict]) -> int | None:
    """The newest macos.yml run on this commit whose jobs ran: a draft PR's
    run skips every job and still reads as passed, so a run counts only when
    none of its jobs was skipped and they passed or are still running. A
    daily check's run (titled "Daily check on ...") leaves out the Release
    build and the translations, so it never counts."""
    candidates = sorted((r for r in runs if r.get("path", "").endswith("/macos.yml")
                         and not (r.get("display_title") or "").startswith("Daily check")),
                        key=lambda r: r["created_at"], reverse=True)
    for run in candidates[:5]:
        jobs = github.jobs(run["id"])
        if not jobs or any(job.get("conclusion") == "skipped" for job in jobs):
            continue
        if run_state(run) in (PASS, RUNNING):
            return run["id"]
    return None


INPUTS = {
    "macos": {"runner": ""},
    "ui": {"suite": "smoke"},
    "tour": {"suite": "tour", "runner": "hosted"},
    "phone-tour": {"suite": "tour"},
}


def start_missing(github: GitHub, watched: list[Watched], ref: str, state: dict) -> None:
    known = {w.run_id for w in watched if w.run_id}
    for item in watched:
        if item.run_id:
            continue
        # Two minutes early, so a clock here running ahead of GitHub's does not hide the run.
        since = (datetime.now(timezone.utc) - timedelta(minutes=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
        run_id = github.dispatch(item.workflow, ref, INPUTS[item.key])
        for _ in range(12):
            if run_id:
                break
            time.sleep(5)
            run_id = github.find_dispatched(item.workflow, ref, since, known)
        if not run_id:
            raise RuntimeError(f"started {item.workflow} on {ref} but could not find its run")
        item.run_id = run_id
        known.add(run_id)
        state[item.key] = run_id
        print(f"… 已在 GitHub 上开始：{item.name}  https://github.com/{github.repo}/actions/runs/{run_id}", flush=True)


def item_state(github: GitHub, item: Watched) -> tuple[str, dict]:
    run = github.run(item.run_id)
    if item.jobs:
        state = jobs_state(github.jobs(item.run_id), item.jobs)
        if state is None:
            state = RUNNING if run.get("status") != "completed" else FAIL
        return state, run
    return run_state(run), run


def wait_for(github: GitHub, watched: list[Watched], timeout_minutes: float, interval: float = 60, tries: int = 5) -> dict[str, tuple[str, dict]]:
    """Polls every run until all ended or time is up. A call to GitHub that
    fails keeps the last known state; only `tries` failures in a row end it."""
    deadline = time.monotonic() + timeout_minutes * 60
    last: dict[str, str] = {}
    states: dict[str, tuple[str, dict]] = {item.key: (RUNNING, {}) for item in watched}
    failures = 0
    while True:
        try:
            states = {item.key: item_state(github, item) for item in watched}
            failures = 0
        except RuntimeError as error:
            failures += 1
            print(f"… GitHub 没回答（第 {failures} 次）：{error}", flush=True)
            if failures >= tries:
                raise
            time.sleep(interval)
            continue
        for item in watched:
            state, run = states[item.key]
            if last.get(item.key) != state:
                print(f"{MARK[state]} {item.name}：{run.get('status')} {run.get('conclusion') or ''}".rstrip(), flush=True)
                last[item.key] = state
        if all(state != RUNNING for state, _ in states.values()) or time.monotonic() > deadline:
            return states
        time.sleep(interval)


def tour_job(github: GitHub, run_id: int, name: str = TOUR_JOB) -> dict | None:
    return next((job for job in github.jobs(run_id) if job["name"] == name), None)


def save_tour(github: GitHub, job: dict, out: Path) -> tuple[dict, list[str]]:
    """The tour's summary and images, from its job log, into `out`."""
    summary, files = contact_sheet.read_printed(github.text(f"actions/jobs/{job['id']}/logs"))
    titles = {}
    for language, info in summary.items():
        for shot in info.get("list", []):
            titles[(language, shot["id"])] = f"{shot['group']} · {shot['title']}"
    images = []
    for name, data in sorted(files.items()):
        parts = Path(name).parts
        if len(parts) == 3 and parts[0] == "shots":
            language, stem = parts[1], Path(parts[2]).stem
            title = safe_name(titles.get((language, stem), ""))
            target = out / "shots" / language / (f"{stem} {title}.jpg" if title else f"{stem}.jpg")
        else:
            target = out / Path(name).name
            images.append(str(target))
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    # The Mac's and the iPhone's tours share one file, by language.
    saved = out / "tour-summary.json"
    every = json.loads(saved.read_text(encoding="utf-8")) if saved.exists() else {}
    every.update(summary)
    saved.write_text(json.dumps(every, ensure_ascii=False, indent=2), encoding="utf-8")
    return summary, images


IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".webp"}


def compare_mockups(out: Path, rows: list[dict] | None = None, language: str = "zh-Hans") -> list[str]:
    """Each mock-up the owner approved (docs/design/approved/) beside the
    tour's shot of it, in DIR/mockups/, and DIR/mockups.md listing them, for
    the thread running the release check to compare one by one. A mock-up
    that is not an image on this machine (an HTML sample, a link) is listed
    by path beside the shot instead. Returns the report's lines."""
    rows = check_mockups.pairs(ROOT) if rows is None else rows
    # A Mac list's stops are the Mac tour's; an iPhone list's are the
    # iPhone tour's, shown light and dark.
    if not rows:
        return []

    def shots_in(variant: str) -> dict[str, Path]:
        folder = out / "shots" / variant
        return {path.name.split(" ", 1)[0].removesuffix(".jpg"): path for path in folder.glob("*.jpg")} if folder.exists() else {}

    mac_shots = shots_in(language)
    phone_shots = [shots_in(f"iphone-{language}-{appearance}") for appearance in ("light", "dark")]
    page = ["# 定过的样稿和这次巡检的截图", "",
            "每张对照图左边是 maple 定的样稿，右边是这次巡检截到的样子。逐张对，样稿上有、截图里没有或不一样的，列给 maple。", ""]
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


def safe_name(text: str) -> str:
    return re.sub(r"[\\/:*?\"<>|\n\r\t]+", " ", text).strip()[:60]


# Everything -----------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, help="where the report and images go (default: qa/preflight/<date>-<commit>)")
    parser.add_argument("--ref", help="the branch GitHub runs on (default: the branch you are on; it must point at this commit)")
    parser.add_argument("--local-only", action="store_true", help="only the checks this machine runs")
    parser.add_argument("--no-mac-checks", action="store_true", help="leave out macos.yml and the whole UI suite")
    parser.add_argument("--no-tour", action="store_true", help="leave out both tours (Mac and iPhone) and their overview images")
    parser.add_argument("--fresh-tour", action="store_true", help="start a new tour even if one already ran on this commit")
    parser.add_argument("--no-wait", action="store_true", help="start what runs on GitHub and stop")
    parser.add_argument("--timeout", type=float, default=150, help="minutes to wait for GitHub (default 150)")
    args = parser.parse_args(argv)

    sha = git("rev-parse", "HEAD").strip()
    ref = args.ref or git("rev-parse", "--abbrev-ref", "HEAD").strip()
    out = args.out or ROOT / "qa" / "preflight" / f"{datetime.now().strftime('%Y-%m-%d')}-{sha[:7]}"
    out.mkdir(parents=True, exist_ok=True)
    report = Report(sha, ref)
    print(f"发版前巡检：提交 {sha[:7]}（{ref}），结果写到 {out}", flush=True)

    run_local(report)
    if not args.local_only:
        state_file = out / "state.json"
        state = json.loads(state_file.read_text()) if state_file.exists() else {}
        if state.get("sha") != sha:
            state = {"sha": sha}
        try:
            remote(report, args, out, state)
        except RuntimeError as error:
            report.add(Result("GitHub 上这个提交的检查", "连上 GitHub", FAIL, str(error)))
        finally:
            state_file.write_text(json.dumps(state, indent=2))
    write_report(out, report, complete=not (args.local_only or args.no_mac_checks or args.no_tour))
    print(f"\n报告：{out / 'report.md'}")
    return {PASS: 0, FAIL: 1, RUNNING: 3}[report.state]


def write_report(out: Path, report: Report, complete: bool) -> None:
    """report.md for the owner, result.json for scripts/release_mac.sh."""
    (out / "report.md").write_text(report.markdown(), encoding="utf-8")
    (out / "result.json").write_text(json.dumps(report.result(complete), indent=2) + "\n", encoding="utf-8")


def remote(report: Report, args, out: Path, state: dict) -> None:
    if not shutil.which("gh"):
        raise RuntimeError("这台机器没有 gh 命令行，GitHub 上的检查和巡检跑不了（--local-only 只跑本机检查）")
    github = GitHub(repo_name())
    head = github.branch_head(report.ref)
    if head != report.sha:
        raise RuntimeError(f"GitHub 上的 {report.ref} 指向 {str(head)[:7]}，不是这个提交 {report.sha[:7]}：先推上去，或用 --ref 指一个指向它的分支")
    watched = collect_remote(report, github, args, state)
    start_missing(github, watched, report.ref, state)
    if args.no_wait:
        for item in watched:
            report.add(Result(part_of(item), item.name, RUNNING, "已开始，过会儿用同样的 --out 再运行一次取结果",
                              f"https://github.com/{github.repo}/actions/runs/{item.run_id}"))
        return
    states = wait_for(github, watched, args.timeout)
    for item in watched:
        state, run = states[item.key]
        detail = "等太久了，还没跑完" if state == RUNNING else ""
        if item.key in TOUR_JOBS and state != RUNNING:
            job = tour_job(github, item.run_id, TOUR_JOBS[item.key])
            if job:
                try:
                    summary, images = save_tour(github, job, out)
                except (OSError, ValueError, RuntimeError) as error:
                    summary, images = {}, []
                    print(f"… 没能从日志取出巡检结果：{error}", flush=True)
                report.tour.update(summary)
                report.images += images
                gone = sum(len(info.get("missing", [])) for info in summary.values())
                if not summary:
                    detail = "日志里没找到总览图"
                    state = FAIL
                elif gone:
                    detail = f"有 {gone} 个页面或弹窗没截到"
        report.add(Result(part_of(item), item.name, state, detail, run.get("html_url", "")))
    if report.tour:
        try:
            report.mockups = compare_mockups(out)
        except Exception as error:  # the comparison must never cost the release report
            report.mockups = [f"- 没能把样稿和截图放在一起（{type(error).__name__}：{error}），要人对照"]


def part_of(item: Watched) -> str:
    return "全部页面和弹窗巡检" if item.key in TOUR_JOBS else "GitHub 上这个提交的检查"


if __name__ == "__main__":
    sys.exit(main())
