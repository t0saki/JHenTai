#!/usr/bin/env bash
# Tests of fetch_cover_model.sh, without network: the "curl" that it finds is a script of this file. Each case runs with
# the one tool for checksums, with the other and with both, as the runners differ in that.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/fetch_cover_model.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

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

expect_failure() {
  CHECKS=$((CHECKS + 1))
  [ "$STATUS" -ne 0 ] || problem "it should have failed"
}

# The checksum of "the model" and a line feed, written down so that no tool is checked against itself
SHA256=7276fd6245992f4813a511df25c33edb9893e95194b401c231ccbd4ea362a47f
URL=https://github.example/somebody/JHenTai/releases/download/models-1/model.onnx

# Whatever else is on the machine must not be found, or a missing tool would not be missing
for TOOLS in shasum sha256sum both; do
  mkdir -p "$WORK/$TOOLS"
  for TOOL in bash basename cat; do
    ln -s "$(command -v "$TOOL")" "$WORK/$TOOLS/$TOOL"
  done
  for TOOL in shasum sha256sum; do
    if [ "$TOOLS" = "$TOOL" ] || [ "$TOOLS" = both ]; then
      ln -s "$(command -v "$TOOL")" "$WORK/$TOOLS/$TOOL"
    fi
  done
  cat > "$WORK/$TOOLS/curl" << 'CURL'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$WORK/arguments"
OUTPUT=
PREVIOUS=
for ARGUMENT in "$@"; do
  if [ "$PREVIOUS" = -o ]; then
    OUTPUT=$ARGUMENT
  fi
  PREVIOUS=$ARGUMENT
done
# The URL comes last. With another one there is an error, as from a server.
if [ "$ANSWER" = error ] || [ "$PREVIOUS" != "$URL" ]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit 22
fi
cat "$WORK/answers/$ANSWER" > "$OUTPUT"
CURL
  chmod +x "$WORK/$TOOLS/curl"
done

mkdir "$WORK/answers" "$WORK/assets"
echo "the model" > "$WORK/answers/right"
echo "<html>not the model</html>" > "$WORK/answers/wrong"
: > "$WORK/answers/empty"

# run <answer of curl> <tools>
run() {
  CASE="$1, with $2"
  echo "- $CASE"
  STATUS=0
  rm -f "$WORK/assets/model.onnx" "$WORK/arguments"
  env -i PATH="$WORK/$2" WORK="$WORK" URL="$URL" ANSWER="$1" \
    COVER_MODEL="$WORK/assets/model.onnx" COVER_MODEL_TAG=models-1 COVER_MODEL_SHA256="$SHA256" \
    GITHUB_SERVER_URL=https://github.example GITHUB_REPOSITORY=somebody/JHenTai \
    bash "$SCRIPT" > "$WORK/log" 2>&1 || STATUS=$?
}

for TOOLS in shasum sha256sum both; do
  run right "$TOOLS"
  expect "status" 0 "$STATUS"
  expect "the model" "the model" "$(cat "$WORK/assets/model.onnx" || true)"
  for ANSWER in wrong empty; do
    run "$ANSWER" "$TOOLS"
    expect_failure
  done
  run error "$TOOLS"
  expect "status" 22 "$STATUS"
done

CASE="limits of the download"
echo "- $CASE"
# Nobody is there to cancel a download that hangs, or to start it again. --fail is the "f" of the first argument.
for OPTION in -fsSL --retry-all-errors; do
  expect "times that curl gets $OPTION" 1 "$(grep -cxF -e "$OPTION" "$WORK/arguments" || true)"
done
# Seconds, bytes per second, and attempts. The file has 17 MB. Whoever changes these should know what they are for.
for LIMIT in "--connect-timeout 30" "--speed-limit 20000" "--speed-time 60" "--max-time 600" "--retry 5" "--retry-delay 5"; do
  expect "value of ${LIMIT% *}" "${LIMIT#* }" "$(grep -xF -A 1 -e "${LIMIT% *}" "$WORK/arguments" | tail -n +2 || true)"
done

CASE="shasum is preferred"
echo "- $CASE"
mkdir "$WORK/prefer"
cp -P "$WORK/both"/* "$WORK/prefer/"
rm "$WORK/prefer/sha256sum"
printf '#!/usr/bin/env bash\necho "this is not the tool of Linux" >&2\nexit 1\n' > "$WORK/prefer/sha256sum"
chmod +x "$WORK/prefer/sha256sum"
run right prefer
expect "status" 0 "$STATUS"

CASE="a missing setting"
echo "- $CASE"
for MISSING in COVER_MODEL COVER_MODEL_TAG COVER_MODEL_SHA256 GITHUB_SERVER_URL GITHUB_REPOSITORY; do
  STATUS=0
  rm -f "$WORK/arguments"
  SETTINGS=()
  for SETTING in COVER_MODEL="$WORK/assets/model.onnx" COVER_MODEL_TAG=models-1 COVER_MODEL_SHA256="$SHA256" \
      GITHUB_SERVER_URL=https://github.example GITHUB_REPOSITORY=somebody/JHenTai; do
    [ "${SETTING%%=*}" = "$MISSING" ] || SETTINGS+=("$SETTING")
  done
  env -i PATH="$WORK/both" WORK="$WORK" URL="$URL" ANSWER=right "${SETTINGS[@]}" bash "$SCRIPT" > "$WORK/log" 2>&1 || STATUS=$?
  expect_failure
  expect "downloads without $MISSING" "" "$(cat "$WORK/arguments" 2> /dev/null || true)"
done

if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED of $CHECKS checks failed" >&2
  exit 1
fi
echo "All $CHECKS checks passed"
