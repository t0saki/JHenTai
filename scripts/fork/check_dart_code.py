#!/usr/bin/env python3
"""Checks that the build of the app knows which repository it comes from (--dart-define=FORK_REPOSITORY).

  check_dart_code.py FILE   with the compiled Dart code: libapp.so of Android, App.framework/App of iOS

A define that got lost makes no build fail, the app only stops to look for updates.

It is not enough to look for the name: the code contains it anyway, in the URL of a cover model that can be downloaded.
The define is a text of its own, so there is no slash in front of it.
"""

import os
from pathlib import Path
import re
import sys


def contains_define(code, repository):
    return re.search(rb"(?<!/)" + re.escape(repository.encode()) + rb"(?!/)", code) is not None


def main():
    repository = os.environ["GITHUB_REPOSITORY"]
    if len(sys.argv) != 2 or "/" not in repository:
        sys.exit("Usage: GITHUB_REPOSITORY=owner/name check_dart_code.py FILE")
    if not contains_define(Path(sys.argv[1]).read_bytes(), repository):
        sys.exit(f"::error::FORK_REPOSITORY is not in {sys.argv[1]}, the app would never find an update")
    print(f"FORK_REPOSITORY is in {sys.argv[1]}")


if __name__ == "__main__":
    main()
