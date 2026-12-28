"""Exercise the delayed audio start schedule (audio-prepare-paused) with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AudioStartLagTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_audio_start_lag_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native audio start lag tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-start-lag-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            self.run_checked(
                [
                    "git",
                    "apply",
                    "--include=player/audio_start_lag.h",
                    str(ROOT / "Build/Patches/mpv/0037-avfoundation-start-at-host-time.patch"),
                    str(ROOT / "Build/Patches/mpv/0063-count-the-gap-before-late-audio.patch"),
                ],
                cwd=work,
                env=env,
            )
            binary = work / "audio_start_lag"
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
                    str(ROOT / "Build/Tests/NativeHDR/audio_start_lag.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("lag, prepare decision, scheduled start, rest at a pause and unscheduled lag passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
