"""Exercise the rules for audio that outputs queue ahead of what is heard with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AudioQueueRulesTests(unittest.TestCase):
    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def check(self, patch, header, source, message):
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native audio queue tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-audio-queue-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            self.run_checked(
                ["git", "apply", f"--include={header}", str(ROOT / "Build/Patches/mpv" / patch)],
                cwd=work,
                env=env,
            )
            binary = work / "check"
            self.run_checked(
                [
                    compiler,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-I",
                    str((work / header).parent),
                    str(ROOT / "Build/Tests/NativeHDR" / source),
                    "-o",
                    str(binary),
                ],
            )
            self.assertIn(message, self.run_checked([str(binary)]).stdout)

    def test_read_ahead_with_sanitizers(self):
        self.check(
            "0047-avfoundation-pcm-queued-before-start.patch",
            "audio/out/ao_read_ahead.h",
            "read_ahead.c",
            "end of short reads and underruns passed",
        )

    def test_cache_level_with_sanitizers(self):
        self.check(
            "0049-cache-level-counts-queued-audio.patch",
            "player/cache_level.h",
            "cache_level.c",
            "audio the output holds passed",
        )


if __name__ == "__main__":
    unittest.main()
