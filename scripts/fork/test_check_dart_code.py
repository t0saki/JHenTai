#!/usr/bin/env python3
"""Tests of check_dart_code.py. The bytes around the texts are what Dart 3 writes: their length, and no end."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from check_dart_code import contains_define

SCRIPT = Path(__file__).with_name("check_dart_code.py")
URL = b"\x01\xf8https://github.com/somebody/JHenTai/releases/tag/fork-assets-1\x8ararr;"


class CheckDartCodeTests(unittest.TestCase):
    def test_define(self):
        self.assertTrue(contains_define(URL + b"\xa0somebody/JHenTai\x86CNY", "somebody/JHenTai"))

    def test_the_length_in_front_can_look_like_a_letter(self):
        for length in (b"a", b"Z", b"0", b"_"):
            self.assertTrue(contains_define(length + b"somebody/JHenTai\x86CNY", "somebody/JHenTai"))

    def test_upper_and_lower_case(self):
        self.assertFalse(contains_define(b"\xa0Somebody/jhentai\x86CNY", "somebody/JHenTai"))

    def test_only_in_a_url(self):
        self.assertFalse(contains_define(URL, "somebody/JHenTai"))

    def test_a_slash_on_one_side_only(self):
        self.assertFalse(contains_define(b"\x9d/somebody/JHenTai\x86CNY", "somebody/JHenTai"))
        self.assertFalse(contains_define(b"\x9dsomebody/JHenTai/\x86CNY", "somebody/JHenTai"))

    def test_missing(self):
        self.assertFalse(contains_define(b"\x86CNY", "somebody/JHenTai"))

    def test_name_is_not_a_pattern(self):
        self.assertFalse(contains_define(b"\xa0some-body/x\x86CNY", "some.body/x"))


class CommandLineTests(unittest.TestCase):
    """The way that CI calls it. What counts there is the status."""

    def run_script(self, code, repository, *more):
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / "libapp.so"
            file.write_bytes(code)
            return subprocess.run([sys.executable, "-I", SCRIPT, file, *more], capture_output=True, encoding="utf-8",
                                  env={**os.environ, "GITHUB_REPOSITORY": repository})

    def test_with_the_define(self):
        # Two names, so that it can't be one that is written down in the script
        for name in ("somebody/JHenTai", "someone-else/App.2"):
            with self.subTest(name=name):
                result = self.run_script(URL + b"\xa0" + name.encode() + b"\x86CNY", name)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("FORK_REPOSITORY is in", result.stdout)

    def test_without_the_define(self):
        for code in (URL, b"", b"\xa0somebody/JHenTai/\x86", b"\xa0/somebody/JHenTai\x86"):
            with self.subTest(code=code):
                result = self.run_script(code, "somebody/JHenTai")
                self.assertEqual(result.returncode, 1)
                self.assertTrue(result.stderr.startswith("::error::FORK_REPOSITORY is not in"), result.stderr)
                self.assertEqual(result.stdout, "")

    def test_with_the_define_of_another_repository(self):
        self.assertEqual(self.run_script(b"\xa0somebody/JHenTai\x86CNY", "other/JHenTai").returncode, 1)

    def test_wrong_usage(self):
        code = b"\xa0somebody/JHenTai\x86CNY"
        for result in (self.run_script(code, "JHenTai"), self.run_script(code, "somebody/JHenTai", "more")):
            self.assertEqual(result.returncode, 1)
            self.assertIn("Usage:", result.stderr)


if __name__ == "__main__":
    unittest.main()
