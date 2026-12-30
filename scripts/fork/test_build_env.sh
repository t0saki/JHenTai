#!/usr/bin/env bash
# Tests of build_env.sh. It finds the workflow by its own place, so each case is a copy of it next to a small workflow.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/scripts/fork" "$WORK/.github/workflows"
cp "$SCRIPTS/build_env.sh" "$WORK/scripts/fork/"

FAILED=0
CHECKS=0
CASE=

problem() {
  echo "FAILED: $CASE: $1" >&2
  FAILED=$((FAILED + 1))
}

# expect <what> <expected> <actual>
expect() {
  CHECKS=$((CHECKS + 1))
  [ "$2" = "$3" ] || problem "$1: expected \"$2\", got \"$3\""
}

# case_is <name>: takes the "env" block at the top of the workflow from the standard input
case_is() {
  CASE=$1
  echo "- $CASE"
  {
    printf 'name: Fork build\n\non:\n  workflow_dispatch:\n\nenv:\n'
    cat
    printf '\njobs:\n  test:\n    runs-on: ubuntu-latest\n    env:\n      OF_A_JOB: job\n      VERSION: 0.0.1\n'
  } > "$WORK/.github/workflows/fork_android.yml"
}

# run <names...>
run() {
  STATUS=0
  OUTPUT=$(bash "$WORK/scripts/fork/build_env.sh" "$@" 2> "$WORK/errors") || STATUS=$?
}

# expect_refused <name>: nothing about it may get into the file that the next steps take their values from
expect_refused() {
  run "$1"
  expect "status for $1" 1 "$STATUS"
  expect "output for $1" "" "$OUTPUT"
  expect "error for $1" "::error::$1 is not set once, as a plain value, in fork_android.yml" "$(cat "$WORK/errors")"
}

case_is "plain values, in the order that was asked for" << 'ENV'
  VERSION: 3.44.8
  MODEL: assets/fork/cover/a_b-1.onnx
ENV
run MODEL VERSION
expect "status" 0 "$STATUS"
expect "output" $'MODEL=assets/fork/cover/a_b-1.onnx\nVERSION=3.44.8' "$OUTPUT"

case_is "comments and quotes" << 'ENV'
  # VERSION: 1.0.0
  VERSION: 3.44.8 # keep in sync, 'quoted'
  QUOTED: '15.1'
  BOTH: '15.2'   # why
  SPACES:   x  
ENV
run VERSION QUOTED BOTH SPACES
expect "status" 0 "$STATUS"
expect "output" $'VERSION=3.44.8\nQUOTED=15.1\nBOTH=15.2\nSPACES=x' "$OUTPUT"

case_is "missing values" << 'ENV'
  VERSION_2: 1
  MY_VERSION: 1
  # COMMENTED: 1
  EMPTY:
  ONLY_A_COMMENT: # 1
  NO_VALUE: ''
ENV
for NAME in MISSING OF_A_JOB VERSION COMMENTED EMPTY ONLY_A_COMMENT NO_VALUE; do
  expect_refused "$NAME"
done

case_is "doubled values" << 'ENV'
  VERSION: 3.44.8
  OTHER: 1
  VERSION: 3.44.9
  SAME: 1
  SAME: 1
ENV
expect_refused VERSION
expect_refused SAME

case_is "values that are not plain" << 'ENV'
  DOUBLE_QUOTES: "1"
  EXPRESSION: ${{ github.ref_name }}
  TWO_WORDS: a b
  BLOCK: |
  COMMAND: $(id)
  COLON: a:b
  # Without a space in front of it, this is no comment
  HASH: a#b
ENV
for NAME in DOUBLE_QUOTES EXPRESSION TWO_WORDS BLOCK COMMAND COLON HASH; do
  expect_refused "$NAME"
done

case_is "one bad value among good ones" << 'ENV'
  GOOD: 1
  BAD: "1"
  LAST: 1
ENV
run GOOD BAD LAST
expect "status" 1 "$STATUS"
expect "output" "GOOD=1" "$OUTPUT"

CASE="the real workflow has what fork_sync.yml asks for"
echo "- $CASE"
cp "$SCRIPTS/../../.github/workflows/fork_android.yml" "$WORK/.github/workflows/"
for NAME in FLUTTER_VERSION COVER_MODEL COVER_MODEL_TAG COVER_MODEL_SHA256; do
  run "$NAME"
  expect "status for $NAME" 0 "$STATUS"
done

if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED of $CHECKS checks failed" >&2
  exit 1
fi
echo "All $CHECKS checks passed"
