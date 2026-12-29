import hashlib
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = sorted((ROOT / '.github' / 'workflows').glob('*.yml'))
ACTIONS = sorted((ROOT / '.github' / 'actions').glob('*/action.yml'))
XCODEGEN = ROOT / '.github' / 'actions' / 'setup-xcodegen' / 'action.yml'
# Workflows whose token may write, and why (see AGENTS.md, CI).
WRITES = {
    'main-batch.yml': {'actions', 'statuses'},   # starts the batch's runs, sets batch-checks
}
# Jobs whose token may write, and why: the legacy runner-pick jobs still
# carry actions: write for scripts/mac_pick.py, release-mac.yml's release
# job uploads signed assets to a draft Release, and invitation-page.yml
# publishes to GitHub Pages.
JOB_WRITES = {
    ('invitation-page.yml', 'publish'): {'pages', 'id-token'},
    ('ios.yml', 'pick'): {'actions'},
    ('macos.yml', 'pick'): {'actions'},
    ('release-mac.yml', 'release'): {'contents'},
    ('ui-tests.yml', 'plan'): {'actions'},
}


def read_permissions(lines: list[str], n: int, indent: int) -> dict[str, str]:
    """The `permissions` key on lines[n], `indent` spaces in: {scope: level},
    {} for none, or {'*': 'read-all' or 'write-all'}. Any other form fails,
    so that no write hides from the tests in a form they do not read."""
    value = lines[n].split(':', 1)[1].split('#')[0].strip()
    if value.strip('\'"') in ('read-all', 'write-all'):
        return {'*': value.strip('\'"')}
    if value == '{}':
        return {}
    if value:
        raise ValueError(f'line {n + 1}: write `permissions` as a block, one scope a line: {lines[n].strip()}')
    entries = {}
    for following in lines[n + 1:]:
        stripped = following.strip()
        if not stripped or stripped.startswith('#'):
            continue
        depth = len(following) - len(following.lstrip(' '))
        if depth <= indent:
            break
        entry = re.fullmatch(r'([\w-]+):[ \t]*([\'"]?)(read|write|none)\2[ \t]*(#.*)?', stripped)
        if entry is None or depth != indent + 2:
            raise ValueError(f'unreadable permission: {following}')
        entries[entry.group(1)] = entry.group(3)
    return entries


def writes(entries: dict[str, str]) -> set[str]:
    if entries.get('*') == 'write-all':
        return {'*'}
    return {scope for scope, level in entries.items() if level == 'write'}


def top_level_permissions(text: str) -> dict[str, str]:
    lines = text.splitlines()
    n = next((n for n, line in enumerate(lines) if line.startswith('permissions:')), None)
    return {} if n is None else read_permissions(lines, n, 0)


def job_permissions(text: str) -> dict[str, dict[str, str]]:
    """Each job's own `permissions`, by job id (see read_permissions)."""
    lines = text.splitlines()
    start = next(n for n, line in enumerate(lines) if line.startswith('jobs:'))
    found, job = {}, None
    for n in range(start + 1, len(lines)):
        name = re.match(r'[ ]{2}([\w-]+):[ \t]*(#.*)?$', lines[n])
        if name:
            job = name.group(1)
        elif job is not None and re.match(r'[ ]{4}permissions:', lines[n]):
            found[job] = read_permissions(lines, n, 4)
    return found


def without_comment_lines(text: str) -> str:
    return '\n'.join(line for line in text.splitlines() if not line.lstrip().startswith('#'))


def step_script(text: str, name: str) -> str:
    lines = text.splitlines()
    i = next(n for n, line in enumerate(lines) if line.strip() == f'- name: {name}')
    i = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
    indent = len(lines[i]) - len(lines[i].lstrip())
    body = []
    for line in lines[i + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return textwrap.dedent('\n'.join(body))


class WorkflowHardening(unittest.TestCase):
    """What AGENTS.md says CI runs: pinned actions, a read-only token unless the
    workflow or a job asks for more, checkouts without credentials, a checked
    XcodeGen."""

    def test_every_outside_action_is_pinned_to_a_commit_with_its_version(self):
        found = 0
        for path in WORKFLOWS + ACTIONS:
            for number, line in enumerate(path.read_text().splitlines(), 1):
                match = re.match(r'\s*(?:- )?uses:\s*(\S+)', line)
                if not match or match.group(1).startswith('./'):
                    continue
                found += 1
                with self.subTest(file=path.name, line=number):
                    self.assertRegex(line, r'uses: [\w.-]+/[\w./-]+@[0-9a-f]{40} # v\d')
        self.assertGreater(found, 20)

    def test_every_container_image_is_pinned_to_a_digest(self):
        found = 0
        for path in WORKFLOWS:
            for number, line in enumerate(path.read_text().splitlines(), 1):
                match = re.match(r'\s*(?:container|image):\s*(\S+)', line)
                if not match:
                    continue
                found += 1
                with self.subTest(file=path.name, line=number):
                    self.assertRegex(match.group(1), r'^[\w./-]+:[\w.-]+@sha256:[0-9a-f]{64}$')
        self.assertEqual(found, 1)

    def test_a_workflows_token_writes_only_where_it_has_to(self):
        for path in WORKFLOWS:
            text = path.read_text()
            with self.subTest(file=path.name):
                self.assertRegex(text, r'(?m)^permissions:')
                self.assertEqual(writes(top_level_permissions(text)), WRITES.get(path.name, set()))

    def test_a_jobs_token_writes_only_where_it_has_to(self):
        found, blocks = {}, 0
        for path in WORKFLOWS:
            for job, entries in job_permissions(path.read_text()).items():
                blocks += 1
                if writes(entries):
                    found[(path.name, job)] = writes(entries)
        self.assertGreater(blocks, 5)
        self.assertEqual(found, JOB_WRITES)

    def test_the_permissions_reader_reads_each_form_or_fails(self):
        read = lambda block: job_permissions('jobs:\n  a:\n    runs-on: x\n' + block)['a']
        self.assertEqual(read("    permissions:\n      actions: write  # why\n\n      # a note\n      contents: 'read'\n    steps: []\n"),
                         {'actions': 'write', 'contents': 'read'})
        self.assertEqual(read('    permissions: {}\n'), {})
        self.assertEqual(writes(read("    permissions: 'write-all'\n")), {'*'})
        for block in ('    permissions: { actions: write }\n', '    permissions:\n      actions: [write]\n',
                      '    permissions:\n      actions: write\n        contents: read\n'):
            with self.subTest(block=block), self.assertRaises(ValueError):
                read(block)

    def test_each_version_of_an_action_is_one_commit(self):
        commits = {}
        for path in WORKFLOWS + ACTIONS:
            for line in path.read_text().splitlines():
                match = re.match(r'\s*(?:- )?uses:\s*([\w.-]+/[\w.-]+)[\w./-]*@([0-9a-f]{40}) # (v[\w.]+)', line)
                if match:
                    commits.setdefault((match.group(1), match.group(3)), set()).add(match.group(2))
        self.assertGreater(len(commits), 3)
        for (action, version), found in sorted(commits.items()):
            with self.subTest(action=action, version=version):
                self.assertEqual(len(found), 1, f'{action} {version} is pinned to {len(found)} commits: {sorted(found)}')

    def test_nothing_in_ci_pushes_or_keeps_a_credential(self):
        for path in WORKFLOWS + ACTIONS:
            code = without_comment_lines(path.read_text())
            with self.subTest(file=path.name):
                self.assertNotRegex(code, r'\bgit(?:\s+-{1,2}[\w-]+(?:[= ]\S+)?)*\s+push\b')
                self.assertNotRegex(code, r'(?i)extraheader|credential[.-]helper|persist-credentials:\s*true')

    def test_every_checkout_keeps_no_credentials(self):
        found = 0
        for path in WORKFLOWS:
            lines = path.read_text().splitlines()
            for number, line in enumerate(lines):
                if not re.match(r'\s*(?:- )?uses: actions/checkout@', line):
                    continue
                found += 1
                indent = len(line) - len(line.lstrip(' -'))
                step = []
                for following in lines[number + 1:]:
                    if following.strip() and (len(following) - len(following.lstrip(' ')) < indent
                                              or following.lstrip().startswith('- ')):
                        break
                    step.append(following.split('#')[0])
                with self.subTest(file=path.name, line=number + 1):
                    self.assertIn('persist-credentials: false', '\n'.join(step))
        self.assertGreater(found, 5)

    def test_dependabot_proposes_only_actions_once_a_month_majors_apart(self):
        text = without_comment_lines((ROOT / '.github' / 'dependabot.yml').read_text())
        self.assertEqual(re.findall(r'package-ecosystem: (\S+)', text), ['github-actions'])
        listed = lambda key: re.findall(r'- (\S+)', re.search(rf'{key}:\n((?:[ ]+- .*\n?)+)', text).group(1))
        # The workflows (from /) and the composite actions.
        self.assertEqual(listed('directories'), ['/', '/.github/actions/*'])
        self.assertEqual(re.findall(r'interval: (\S+)', text), ['monthly'])
        # One group for minor and patch versions; each major in a PR of its own.
        self.assertEqual(listed('update-types'), ['minor', 'patch'])

    def test_xcodegen_is_used_only_when_its_zip_matches_the_pinned_sha256(self):
        text = XCODEGEN.read_text()
        self.assertRegex(text, r"sha256:\n\s+description: .*\n\s+default: '[0-9a-f]{64}'",
                         'pin the SHA-256 of xcodegen.zip (a Mac run prints it when it does not match)')

    def test_xcodegen_is_cached_under_its_sha256(self):
        text = XCODEGEN.read_text()
        for key in ('path', 'key'):
            values = re.findall(rf'(?m)^\s+{key}: (.*)$', text)
            with self.subTest(key=key):
                self.assertEqual(len(values), 2)
                for value in values:
                    self.assertIn('${{ inputs.version }}-${{ inputs.sha256 }}', value)
        self.assertIn('shared="$HOME/.xcodegen-$VERSION-$SHA256"', text)


@unittest.skipUnless(all(shutil.which(tool) for tool in ('bash', 'unzip', 'shasum', 'perl')),
                     'needs bash, unzip, shasum and perl')
class XcodeGenDownload(unittest.TestCase):
    """The action's own step, on a stand-in zip that a stand-in curl hands
    over."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.home = self.tmp / 'home'
        self.home.mkdir()
        self.zip = self.make_zip('release.zip', '#!/bin/sh\necho 2.49.0\n')
        self.sha = hashlib.sha256(self.zip.read_bytes()).hexdigest()
        self.bin = self.tmp / 'bin'
        self.bin.mkdir()
        self.downloads = self.tmp / 'downloads.txt'
        # With OTHER_JOB set, another job finishes its copy there meanwhile:
        # while this one downloads (curl), or just before it moves its own
        # copy in (perl's rename).
        other = ('if [ -n "${OTHER_JOB:-}" ] && [ ! -e "$OTHER_JOB" ]; then\n'
                 '  mkdir "$OTHER_JOB"; cp "%s" "$OTHER_JOB/xcodegen.zip"; echo theirs > "$OTHER_JOB/theirs.txt"\n'
                 'fi\n' % self.zip)
        curl = self.bin / 'curl'
        curl.write_text('#!/bin/sh\n'
                        f'echo "$@" >> "{self.downloads}"\n'
                        'while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done\n'
                        f'cp "{self.zip}" "$out"\n'
                        '[ "${OTHER_JOB_WHEN:-}" = curl ] && {\n' + other + '}\n'
                        'exit 0\n')
        perl = self.bin / 'perl'
        perl.write_text('#!/bin/sh\n'
                        '[ "${OTHER_JOB_WHEN:-}" = rename ] && {\n' + other + '}\n'
                        f'exec "{shutil.which("perl")}" "$@"\n')
        for tool in (curl, perl):
            tool.chmod(0o755)
        self.script = step_script(XCODEGEN.read_text(), 'Get XcodeGen')

    def make_zip(self, name: str, body: str) -> Path:
        path = self.tmp / name
        with zipfile.ZipFile(path, 'w') as archive:
            info = zipfile.ZipInfo('xcodegen/bin/xcodegen')
            info.create_system = 3
            info.external_attr = 0o755 << 16
            archive.writestr(info, body)
        return path

    def run_step(self, sha: str, **extra: str) -> subprocess.CompletedProcess:
        temp = Path(tempfile.mkdtemp(dir=self.tmp))
        self.path_file = temp / 'github_path'
        env = dict(os.environ, HOME=str(self.home), VERSION='2.49.0', SHA256=sha, RUNNER_TEMP=str(temp),
                   GITHUB_PATH=str(self.path_file), PATH=f'{self.bin}{os.pathsep}{os.environ["PATH"]}', **extra)
        return subprocess.run(['bash', '-c', self.script], env=env, capture_output=True, text=True)

    def folder(self, sha: str) -> Path:
        return self.home / f'.xcodegen-2.49.0-{sha}'

    def used(self) -> str:
        """What the xcodegen the step put on PATH says."""
        bin_dir = Path(self.path_file.read_text().strip())
        self.assertFalse(str(bin_dir).startswith(str(self.home)), 'XcodeGen runs from the job\'s own folder')
        return subprocess.run([bin_dir / 'xcodegen'], capture_output=True, text=True, check=True).stdout

    def download_count(self) -> int:
        return len(self.downloads.read_text().splitlines()) if self.downloads.exists() else 0

    def test_a_matching_zip_is_kept_and_used_from_then_on(self):
        done = self.run_step(self.sha)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.used(), '2.49.0\n')
        self.assertEqual(sorted(p.name for p in self.folder(self.sha).iterdir()), ['xcodegen.zip'])
        done = self.run_step(self.sha)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn('XcodeGen 2.49.0 from', done.stdout)
        self.assertEqual(self.used(), '2.49.0\n')
        self.assertEqual(self.download_count(), 1)
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), [self.folder(self.sha).name])

    def test_a_zip_that_does_not_match_is_not_used_and_nothing_else_is_touched(self):
        old = self.home / '.xcodegen-2.49.0' / 'xcodegen' / 'bin'
        old.mkdir(parents=True)
        (old / 'xcodegen').write_text('in use by another job\n')
        done = self.run_step('0' * 64)
        self.assertEqual(done.returncode, 1)
        self.assertIn(f'has SHA-256 {self.sha}, not {"0" * 64}', done.stdout)
        self.assertFalse(self.path_file.exists())
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), ['.xcodegen-2.49.0'])
        self.assertEqual((old / 'xcodegen').read_text(), 'in use by another job\n')

    def test_a_changed_zip_in_the_shared_folder_is_not_run_and_is_left_alone(self):
        # As a cache entry or the owner's Mac could hold it.
        changed = self.make_zip('changed.zip', '#!/bin/sh\necho changed\n').read_bytes()
        self.folder(self.sha).mkdir()
        (self.folder(self.sha) / 'xcodegen.zip').write_bytes(changed)
        done = self.run_step(self.sha)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn('::warning::', done.stdout)
        self.assertEqual(self.used(), '2.49.0\n')
        self.assertEqual(self.download_count(), 1)
        self.assertEqual((self.folder(self.sha) / 'xcodegen.zip').read_bytes(), changed)
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), [self.folder(self.sha).name])

    def test_a_copy_another_job_finished_first_is_kept(self):
        for when in ('curl', 'rename'):
            with self.subTest(another_job_finishes_during=when):
                theirs = self.folder(self.sha)
                done = self.run_step(self.sha, OTHER_JOB=str(theirs), OTHER_JOB_WHEN=when)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                if when == 'rename':
                    self.assertIn('Another job put XcodeGen 2.49.0', done.stdout)
                self.assertEqual(self.used(), '2.49.0\n')
                self.assertEqual(sorted(p.name for p in theirs.iterdir()), ['theirs.txt', 'xcodegen.zip'])
                self.assertEqual(sorted(p.name for p in self.home.iterdir()), [theirs.name])
                shutil.rmtree(theirs)


if __name__ == '__main__':
    unittest.main()
