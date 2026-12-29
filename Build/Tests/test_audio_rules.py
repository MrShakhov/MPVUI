"""Exercise the rules of starting and joining audio with sanitizers."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
START_PATCH = "0060-avfoundation-start-at-host-time"


class AudioRuleTests(unittest.TestCase):
    def check(self, name, header, patches):
        """Compile a test in NativeAudio against a header that the patches add, and run it."""
        compiler = shutil.which("clang")
        self.assertIsNotNone(compiler, "Native audio tests require clang")
        with tempfile.TemporaryDirectory(prefix="mpvui-audio-rules-") as directory:
            work = Path(directory)
            env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
            files = [str(ROOT / f"Build/Patches/mpv/{patch}.patch") for patch in patches]
            self.run_checked(["git", "apply", f"--include={header}", *files], cwd=work, env=env)
            (work / "common").mkdir()
            (work / "common/common.h").write_text("#define MP_NOPTS_VALUE (-0x1p+63)\n")
            binary = work / name
            options = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined"]
            includes = ["-I", str(work), "-I", str((work / header).parent)]
            source = str(ROOT / f"Build/Tests/NativeAudio/{name}.c")
            self.run_checked([compiler, *options, *includes, source, "-o", str(binary)])
            self.assertIn("passed", self.run_checked([str(binary)]).stdout)

    def run_checked(self, arguments, **kwargs):
        result = subprocess.run(arguments, capture_output=True, text=True, **kwargs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_start_at_a_host_time(self):
        self.check("host_start", "audio/out/ao_avfoundation_start.h", [START_PATCH])

    def test_passthrough_preroll(self):
        self.check("passthrough_preroll", "audio/out/ao_avfoundation_preroll.h", [START_PATCH])

    def test_audio_that_begins_after_the_picture(self):
        self.check("audio_start_lag", "player/audio_start_lag.h", [START_PATCH, "0069-count-the-gap-before-late-audio"])

    def test_audio_the_output_holds_is_buffered(self):
        self.check("cache_level", "player/cache_level.h", ["0065-cache-level-counts-queued-audio"])

    def test_audio_track_joins_the_picture(self):
        self.check("audio_join", "player/audio_join.h", ["0068-join-audio-at-the-picture"])


if __name__ == "__main__":
    unittest.main()
