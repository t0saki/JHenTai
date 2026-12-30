#!/usr/bin/env bash
# Runs every test of this directory: test_*.sh and test_*.py. A new one is found by its name. All of them run, also after
# one that failed, and the status is 1 if any did. fork_android.yml and fork_sync.yml call this.
set -euo pipefail

cd "$(dirname "$0")"
FAILED=()

for TEST in test_*.sh; do
  if [ "$TEST" = test_all.sh ]; then
    continue
  fi
  echo "== $TEST"
  bash "$TEST" || FAILED+=("$TEST")
done

echo "== test_*.py"
# -I as in every call of Python in the workflows. Here it only keeps the settings of the machine out: unittest puts this
# directory first in the search path itself. -B leaves no files behind.
python3 -I -B -m unittest discover -s . || FAILED+=("test_*.py")

if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "::error::Tests of scripts/fork failed: ${FAILED[*]}"
  exit 1
fi
echo "All tests of scripts/fork passed"
