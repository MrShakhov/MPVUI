"""Exercise the VideoToolbox return-at-IDR classifier and states with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class HardwareDecoderReturnTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_return_policy_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native return tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-hwdec-return-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            self.run_checked(
                [
                    "git",
                    "apply",
                    "--include=video/decode/hwdec_return.h",
                    str(ROOT / "Build/Patches/mpv/0032-videotoolbox-return-at-idr.patch"),
                ],
                cwd=work,
                env=env,
            )
            binary = work / "return"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str(work / "video/decode"),
                    str(ROOT / "Build/Tests/NativeHDR/hwdec_return.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("return states passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
