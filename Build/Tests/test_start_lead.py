"""Exercise the start rule with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class StartLeadTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_start_lead_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native start tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-start-lead-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in ["0060-start-a-queue-lead-ahead.patch"]:
                self.run_checked(
                    ["git", "apply", "--include=player/start_lead.h", str(ROOT / "Build/Patches/mpv" / patch)],
                    cwd=work,
                    env=env,
                )
            binary = work / "start-lead"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str(work / "player"),
                    str(ROOT / "Build/Tests/NativeHDR/start_lead.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("Start with a lead: the first new frame is due one queue lead after the ask passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
