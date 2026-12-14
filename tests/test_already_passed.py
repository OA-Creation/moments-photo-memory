"""Tests for scripts/already_passed.py: when a pull request's Mac checks
can stand on an earlier pass."""
import importlib.util, os, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('already_passed', ROOT / 'scripts' / 'already_passed.py')
ap = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ap)

PATHS = ['macos/Sources/**', '.github/workflows/ui-tests.yml']


class Repo:
    def __init__(self):
        self.dir = tempfile.TemporaryDirectory()
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.email', 't@example.com')
        self.git('config', 'user.name', 't')

    def git(self, *args):
        return subprocess.run(['git', *args], cwd=self.dir.name, capture_output=True, text=True, check=True).stdout.strip()

    def commit(self, files, message='c'):
        for name, text in files.items():
            path = Path(self.dir.name, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git('add', '-A')
        self.git('commit', '-q', '-m', message)
        return self.git('rev-parse', 'HEAD')


class AlreadyPassed(unittest.TestCase):
    def setUp(self):
        self.repo = Repo()
        self.old = os.getcwd()
        os.chdir(self.repo.dir.name)
        r = self.repo
        r.commit({'macos/Sources/a.swift': 'a\n' * 5, 'macos/Sources/b.swift': 'b\n' * 5, 'AGENTS.md': 'one\ntwo\n'})
        r.git('checkout', '-q', '-b', 'pr')
        self.first = r.commit({'macos/Sources/a.swift': 'a\na\nA\na\na\n', 'AGENTS.md': 'one\ntwo pr\n'})
        r.git('checkout', '-q', 'main')
        self.main = r.commit({'macos/Sources/b.swift': 'b\nB\nb\nb\nb\n', 'AGENTS.md': 'one\ntwo main\n'})

    def tearDown(self):
        os.chdir(self.old)
        self.repo.dir.cleanup()

    def merge_main_into_pr(self):
        r = self.repo
        r.git('checkout', '-q', 'pr')
        subprocess.run(['git', 'merge', '-q', 'main', '-m', 'merge'], cwd=r.dir.name, capture_output=True)
        Path(r.dir.name, 'AGENTS.md').write_text('one\ntwo pr and main\n')  # settle the conflict
        r.git('add', '-A')
        r.git('commit', '-q', '--no-edit')
        return r.git('rev-parse', 'HEAD')

    def test_taking_in_main_and_settling_a_docs_conflict_needs_no_new_run(self):
        head = self.merge_main_into_pr()
        skip, reason = ap.decide('ui-tests.yml', head, self.main, PATHS, [(1, self.first)])
        self.assertTrue(skip, reason)

    def test_a_new_change_to_the_app_runs_again(self):
        self.merge_main_into_pr()
        head = self.repo.commit({'macos/Sources/a.swift': 'a\na\nA\nA2\na\n'})
        skip, _ = ap.decide('ui-tests.yml', head, self.main, PATHS, [(1, self.first)])
        self.assertFalse(skip)

    def test_no_earlier_pass_runs(self):
        head = self.merge_main_into_pr()
        self.assertFalse(ap.decide('ui-tests.yml', head, self.main, PATHS, [])[0])

    def test_an_unknown_earlier_commit_is_ignored(self):
        head = self.merge_main_into_pr()
        self.assertFalse(ap.decide('ui-tests.yml', head, self.main, PATHS, [(1, '0' * 40)])[0])

    def test_a_change_outside_the_paths_skips_without_an_earlier_pass(self):
        r = self.repo
        r.git('checkout', '-q', '-b', 'docs', self.main)
        head = r.commit({'AGENTS.md': 'one\ntwo docs\n'})
        skip, reason = ap.decide('ui-tests.yml', head, self.main, PATHS, [])
        self.assertTrue(skip, reason)
        self.assertIn('touches none', reason)

    def test_reads_the_paths_list(self):
        for workflow in ('ui-tests.yml', 'macos.yml'):
            paths = ap.workflow_paths(workflow)
            self.assertIn('.github/workflows/' + workflow, paths)
            self.assertFalse([p for p in paths if p.startswith('#')])
        self.assertIn('macos/Sources/**', ap.workflow_paths('ui-tests.yml'))
        self.assertIn('macos/**', ap.workflow_paths('.github/workflows/macos.yml'))

    def test_the_mac_workflows_never_start_on_a_pull_request_or_the_queue(self):
        # A pull request's Mac checks run on the owner's Mac (AGENTS.md,
        # "Threads and work split"); GitHub's Macs run only by hand and from
        # main's batch, so nothing queues for one on a pull request.
        import yaml
        for workflow in ('ui-tests.yml', 'macos.yml', 'ios.yml'):
            text = (ROOT / '.github' / 'workflows' / workflow).read_text()
            triggers = yaml.safe_load(text)[True]
            self.assertNotIn('pull_request', triggers, workflow)
            self.assertNotIn('pull_request_target', triggers, workflow)
            self.assertNotIn('merge_group', triggers, workflow)
            self.assertIn('workflow_dispatch', triggers, workflow)

    def test_a_draft_run_never_passes(self):
        # A draft's run would otherwise end green and count as an earlier
        # pass, so the Mac jobs would skip once the PR is ready.
        import yaml
        for workflow in ('ui-tests.yml', 'macos.yml'):
            jobs = yaml.safe_load((ROOT / '.github' / 'workflows' / workflow).read_text())['jobs']
            self.assertIn('pull_request.draft', jobs['passed']['if'])
            first = jobs['plan' if workflow == 'ui-tests.yml' else 'pick']
            self.assertIn('pull_request.draft', first['if'])


if __name__ == '__main__':
    unittest.main()
