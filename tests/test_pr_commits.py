import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("pr_commits", ROOT / "scripts" / "pr_commits.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class OwnMessagesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")
        self.write("app.txt", "first line\n")
        self.commit("start")
        self.git("checkout", "-q", "-b", "topic")

    def tearDown(self):
        self.directory.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=self.root,
                              capture_output=True, text=True, check=True).stdout

    def write(self, name: str, text: str) -> None:
        (self.root / name).write_text(text)

    def commit(self, message: str, *flags: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", *flags, "-m", message)

    def squash_into_main(self, name: str, text: str) -> None:
        self.git("checkout", "-q", "main")
        self.write(name, text)
        self.commit("Squash (#1)")
        self.git("checkout", "-q", "topic")
        self.git("merge", "-q", "--no-edit", "main")

    def messages(self) -> str:
        return MODULE.own_messages(self.root, "main")

    def test_a_commit_whose_change_is_in_the_pull_request_counts(self):
        self.write("app.txt", "first line\nsecond line\n")
        self.commit("Add a line\n\nReason: mine")
        self.assertIn("Reason: mine", self.messages())

    def test_a_commit_already_squash_merged_into_main_does_not(self):
        self.write("app.txt", "first line\nsecond line\n")
        self.commit("Add a line\n\nReason: old")
        self.squash_into_main("app.txt", "first line\nsecond line\n")
        self.write("app.txt", "first line\nsecond line\nthird line\n")
        self.commit("Add another\n\nReason: new")
        messages = self.messages()
        self.assertIn("Reason: new", messages)
        self.assertNotIn("Reason: old", messages)
        self.assertNotIn("Squash", messages)

    def test_a_removed_line_still_removed_keeps_its_commit(self):
        self.write("app.txt", "")
        self.commit("Remove the line\n\nReason: removed")
        self.write("other.txt", "some other text\n")
        self.commit("More")
        self.assertIn("Reason: removed", self.messages())

    def test_lines_without_letters_do_not_tie_a_commit_to_the_pull_request(self):
        self.write("app.txt", "first line\n}\n")
        self.commit("Brace\n\nReason: brace")
        self.squash_into_main("app.txt", "first line\n}\n")
        self.write("app.txt", "first line\n}\nlast words\n}\n")
        self.commit("Words")
        self.assertNotIn("Reason: brace", self.messages())

    def test_an_empty_commit_counts_only_after_a_commit_that_counts(self):
        self.write("app.txt", "first line\nsecond line\n")
        self.commit("Add a line")
        self.git("commit", "-q", "--allow-empty", "-m", "Note\n\nReason: old note")
        self.squash_into_main("app.txt", "first line\nsecond line\n")
        self.write("app.txt", "first line\nsecond line\nthird line\n")
        self.commit("Add another")
        self.git("commit", "-q", "--allow-empty", "-m", "Note\n\nReason: new note")
        messages = self.messages()
        self.assertIn("Reason: new note", messages)
        self.assertNotIn("Reason: old note", messages)

    def test_an_empty_first_commit_and_a_merge_commit_do_not_count(self):
        self.git("commit", "-q", "--allow-empty", "-m", "Nothing\n\nReason: empty")
        self.git("checkout", "-q", "main")
        self.write("base.txt", "main moved on\n")
        self.commit("Main")
        self.git("checkout", "-q", "topic")
        self.git("merge", "-q", "--no-edit", "-m", "Merge\n\nReason: merge", "main")
        self.write("app.txt", "first line\nmine now\n")
        self.commit("Mine")
        messages = self.messages()
        self.assertIn("Mine", messages)
        self.assertNotIn("Reason: empty", messages)
        self.assertNotIn("Reason: merge", messages)

    def test_a_binary_file_ties_its_commit(self):
        (self.root / "icon.bin").write_bytes(b"\x00\x01\x02binary")
        self.commit("Icon\n\nReason: icon")
        self.assertIn("Reason: icon", self.messages())

    def test_nothing_changed_reads_nothing(self):
        self.assertEqual(self.messages(), "")


if __name__ == "__main__":
    unittest.main()
