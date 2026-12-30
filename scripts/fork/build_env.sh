#!/usr/bin/env bash
# Prints values out of the "env" block of .github/workflows/fork_android.yml as NAME=value lines, for $GITHUB_ENV.
# So that fork_sync.yml tests with the same versions as the build, and they are written down in one place only.
#
#   build_env.sh FLUTTER_VERSION COVER_MODEL ...
set -euo pipefail

BUILD_WORKFLOW="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows/fork_android.yml"

for NAME in "$@"; do
  # Two spaces: the block at the top of the file, not the one of a job. Without a comment behind it, and without quotes.
  VALUE=$(sed -n "s/^  ${NAME}: *//p" "$BUILD_WORKFLOW" | sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' -e "s/^'\(.*\)'\$/\1/")
  if ! [[ $VALUE =~ ^[A-Za-z0-9._/+-]+$ ]]; then
    echo "::error::${NAME} is not set once, as a plain value, in fork_android.yml" >&2
    exit 1
  fi
  echo "${NAME}=${VALUE}"
done
