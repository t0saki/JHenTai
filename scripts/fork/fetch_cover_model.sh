#!/usr/bin/env bash
# Puts the built-in cover model of the recommender where the build expects it, see assets/fork/cover/README.md.
# The values come from .github/workflows/fork_android.yml. Runs on Linux and on macOS, whose bash is version 3.
set -euo pipefail

: "${COVER_MODEL:?}" "${COVER_MODEL_TAG:?}" "${COVER_MODEL_SHA256:?}" "${GITHUB_SERVER_URL:?}" "${GITHUB_REPOSITORY:?}"

# A download that stalls is given up and tried again: without the limits, curl waits for as long as the connection stays open
curl -fsSL --connect-timeout 30 --speed-limit 20000 --speed-time 60 --max-time 600 \
  --retry 5 --retry-delay 5 --retry-all-errors -o "$COVER_MODEL" \
  "${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/releases/download/${COVER_MODEL_TAG}/$(basename "$COVER_MODEL")"

# shasum first: macOS has always had it. Its newer versions may have a sha256sum as well, but that is not the one of Linux.
if command -v shasum > /dev/null; then
  echo "${COVER_MODEL_SHA256}  ${COVER_MODEL}" | shasum -a 256 -c -
else
  echo "${COVER_MODEL_SHA256}  ${COVER_MODEL}" | sha256sum -c -
fi
