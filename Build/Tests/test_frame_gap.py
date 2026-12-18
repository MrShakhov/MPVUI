"""Exercise the frame gap rule of the cadence estimate with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class FrameGapTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_frame_gap_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native frame gap tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-frame-gap-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in ["0033-frame-gap-counts-as-one-frame.patch"]:
                self.run_checked(
                    ["git", "apply", "--include=player/frame_gap.h", str(ROOT / "Build/Patches/mpv" / patch)],
                    cwd=work,
                    env=env,
                )
            binary = work / "frame-gap"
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
                    str(ROOT / "Build/Tests/NativeHDR/frame_gap.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("Frame gap: missing frames, rounded timestamps, real changes and unknown cadence passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
