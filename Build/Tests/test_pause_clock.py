"""Exercise the VO pause clock and frame ordering with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class VOPauseClockTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_pause_clock_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native pause clock tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-pause-clock-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in [
                "0053-avfoundation-pause-clock.patch",
                "0055-pause-stops-at-once.patch",
                "0059-avfoundation-seek-opens-a-stretch.patch",
                "0064-start-when-the-layer-is-full.patch",
            ]:
                self.run_checked(
                    ["git", "apply", "--include=video/out/vo_pause_clock.h", str(ROOT / "Build/Patches/mpv" / patch)],
                    cwd=work,
                    env=env,
                )
            binary = work / "pause_clock"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str(work / "video/out"),
                    str(ROOT / "Build/Tests/NativeHDR/pause_clock.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("frames before a start and seek stretches passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
