"""Exercise the AVFoundation audio host start timing with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AVFoundationHostStartTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_host_start_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native host start tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-host-start-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            self.run_checked(
                [
                    "git",
                    "apply",
                    "--include=audio/out/ao_avfoundation_start.h",
                    str(ROOT / "Build/Patches/mpv/0037-avfoundation-start-at-host-time.patch"),
                ],
                cwd=work,
                env=env,
            )
            binary = work / "host_start"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str(work / "audio/out"),
                    str(ROOT / "Build/Tests/NativeHDR/host_start.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("offsets, late starts, starts that never move and restarts on the timeline passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
