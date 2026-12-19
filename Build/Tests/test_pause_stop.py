"""Exercise the scheduled pause rule with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ScheduledPauseTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_scheduled_pause_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native scheduled pause tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-pause-stop-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in ["0038-pause-stops-on-shown-frame.patch"]:
                self.run_checked(
                    ["git", "apply", "--include=player/pause_stop.h", str(ROOT / "Build/Patches/mpv" / patch)],
                    cwd=work,
                    env=env,
                )
            binary = work / "pause-stop"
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
                    str(ROOT / "Build/Tests/NativeHDR/pause_stop.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("Scheduled pause: halfway through the last frame, past and implausible deadlines, and its report passed", result.stdout)
            self.assertIn("Playback time after a frame step: the stepped frame unless the VO presents on the pause clock passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
