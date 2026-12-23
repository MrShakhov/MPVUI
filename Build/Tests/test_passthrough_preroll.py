"""Exercise the AVFoundation passthrough preroll state machine with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AVFoundationPassthroughPrerollTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_passthrough_preroll_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native preroll tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-preroll-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in ("0037-avfoundation-start-at-host-time", "0054-passthrough-prepares-before-its-start"):
                self.run_checked(
                    [
                        "git",
                        "apply",
                        "--include=audio/out/ao_avfoundation_preroll.h",
                        str(ROOT / f"Build/Patches/mpv/{patch}.patch"),
                    ],
                    cwd=work,
                    env=env,
                )
            binary = work / "passthrough_preroll"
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
                    str(ROOT / "Build/Tests/NativeHDR/passthrough_preroll.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("prepared, parked, slow, interrupted, failed and restarted passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
