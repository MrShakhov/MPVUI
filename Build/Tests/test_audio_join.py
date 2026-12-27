"""Exercise when an audio track joins the picture with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AudioJoinTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_audio_join_with_sanitizers(self):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native audio tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-audio-join-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            for patch in ["0062-join-audio-at-the-picture.patch"]:
                self.run_checked(
                    ["git", "apply", "--include=player/audio_join.h", str(ROOT / "Build/Patches/mpv" / patch)],
                    cwd=work,
                    env=env,
                )
            (work / "common").mkdir()
            (work / "common/common.h").write_text("#define MP_NOPTS_VALUE (-0x1p+63)\n")
            binary = work / "audio-join"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str(work),
                    "-I",
                    str(work / "player"),
                    str(ROOT / "Build/Tests/NativeHDR/audio_join.c"),
                    "-o",
                    str(binary),
                ],
            )
            result = self.run_checked([str(binary)])
            self.assertIn("Audio join: the wait counts from the start passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
