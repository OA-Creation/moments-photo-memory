"""scripts/check_app_archs.sh: arm64 only, except Sparkle's prebuilt framework.

`file` and `lipo` are stand-ins on PATH that read a binary's architectures
from its own text, so the check runs on Linux without real Mach-O files.
"""
import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "check_app_archs.sh"


class CheckAppArchsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.bin = base / "bin"
        self.bin.mkdir()
        # A "binary" is a text file whose first line is its architectures.
        (self.bin / "file").write_text(textwrap.dedent("""\
            #!/bin/sh
            echo "Mach-O universal binary"
            """))
        (self.bin / "lipo").write_text(textwrap.dedent("""\
            #!/bin/sh
            # lipo -archs <file>
            head -n 1 "$2"
            """))
        for tool in ("file", "lipo"):
            (self.bin / tool).chmod(0o755)
        self.app = base / "Moments.app"

    def tearDown(self):
        self.tmp.cleanup()

    def binary(self, relative, archs):
        path = self.app / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(archs + "\n")

    def sparkle(self, archs):
        framework = "Contents/Frameworks/Sparkle.framework"
        for part in ("Versions/B/Sparkle", "Versions/B/Autoupdate",
                     "Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer"):
            self.binary(f"{framework}/{part}", archs)
        (self.app / framework / "Versions" / "Current").symlink_to("B")

    def run_check(self):
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}"}
        return subprocess.run(["bash", str(SCRIPT), str(self.app)], env=env,
                              capture_output=True, text=True)

    def test_an_arm64_app_with_sparkles_universal_framework_passes(self):
        self.binary("Contents/MacOS/Moments", "arm64")
        self.sparkle("x86_64 arm64")
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # The framework binary is counted once, not again through Versions/Current.
        self.assertIn("2 binaries: 1 arm64 only, 1 in Sparkle's prebuilt universal framework", result.stdout)

    def test_sparkle_without_arm64_fails(self):
        self.binary("Contents/MacOS/Moments", "arm64")
        self.sparkle("x86_64")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Sparkle.framework/Versions/B/Sparkle has x86_64", result.stderr)

    def test_a_universal_app_binary_fails_even_beside_sparkle(self):
        self.binary("Contents/MacOS/Moments", "x86_64 arm64")
        self.sparkle("x86_64 arm64")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Contents/MacOS/Moments has x86_64 arm64, expected arm64 only", result.stderr)

    def test_another_universal_framework_fails(self):
        self.binary("Contents/MacOS/Moments", "arm64")
        self.binary("Contents/Frameworks/Other.framework/Versions/A/Other", "x86_64 arm64")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Other.framework/Versions/A/Other has x86_64 arm64", result.stderr)

    def test_an_arm64_only_app_passes(self):
        self.binary("Contents/MacOS/Moments", "arm64")
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 binaries, all arm64 only", result.stdout)


if __name__ == "__main__":
    unittest.main()
