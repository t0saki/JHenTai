#!/usr/bin/env bash
# Tests of sync_upstream.sh with small repositories in a temporary directory. No network, and nothing of the user's
# configuration of git is read. Each case gets a fresh pair of repositories: "upstream", and "fork" as a clone of it.
# "run continue" is a function call with an argument, and some lines in single quotes are for another shell
# shellcheck disable=SC2105,SC2016
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/sync_upstream.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home" GIT_CONFIG_GLOBAL="$WORK/home/gitconfig" GIT_CONFIG_NOSYSTEM=1
# As a hook would set them for the repository it runs in
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
# fork_sync.yml sets these for all of its steps, and one of them runs this file
unset UPSTREAM_FOLLOW UPSTREAM_BRANCH UPSTREAM_TAG WATCHED_WORKFLOWS FORK_PATHS FETCH_SECONDS
# Between two attempts to fetch
export RETRY_PAUSE=0
mkdir "$HOME"
# Settings that somebody may well have, and that the script must not care about
cat > "$GIT_CONFIG_GLOBAL" << 'CONFIG'
[user]
	name = Somebody
	email = somebody@example.invalid
[init]
	defaultBranch = main
[commit]
	gpgSign = true
[merge]
	ff = only
	renames = false
	directoryRenames = true
[rerere]
	enabled = true
	autoUpdate = true
[core]
	quotePath = true
CONFIG

# Stands in front of git while the script runs. A case that puts lines into "$WORK/instead" can make a single command
# fail, or do something else: $COMMAND is the command with its arguments, "$GIT" "$@" the real thing.
GIT=$(command -v git)
export WORK GIT
mkdir "$WORK/bin"
cat > "$WORK/bin/git" << 'SHIM'
#!/usr/bin/env bash
if [ -f "$WORK/instead" ]; then
  ARGUMENTS=("$@")
  while [ "${ARGUMENTS[0]:-}" = -c ]; do
    ARGUMENTS=("${ARGUMENTS[@]:2}")
  done
  COMMAND="${ARGUMENTS[*]}"
  source "$WORK/instead"
fi
exec "$GIT" "$@"
SHIM
chmod +x "$WORK/bin/git"

FAILED=0
CHECKS=0
CASE=
# What the script gets as UPSTREAM_FOLLOW, UPSTREAM_BRANCH and WATCHED_WORKFLOWS. The first part follows the branch, where
# a case doesn't need a tag; how the two ways differ is in the second part.
FOLLOW=branch
FOLLOWED_BRANCH=master
WATCHED=
# And as UPSTREAM_URL
SOURCE="$WORK/upstream"

problem() {
  echo "FAILED: $CASE: $1" >&2
  FAILED=$((FAILED + 1))
}

# expect <what> <expected> <actual>
expect() {
  CHECKS=$((CHECKS + 1))
  [ "$2" = "$3" ] || problem "$1: expected \"$2\", got \"$3\""
}

# expect_summary <text>
expect_summary() {
  CHECKS=$((CHECKS + 1))
  grep -qF -- "$1" "$WORK/summary" || problem "the summary doesn't contain \"$1\""
}

expect_not_in_summary() {
  CHECKS=$((CHECKS + 1))
  if grep -qF -- "$1" "$WORK/summary"; then
    problem "the summary contains \"$1\""
  fi
}

up() { git -C "$WORK/upstream" "$@"; }
fork() { git -C "$WORK/fork" "$@"; }

# put <repository> <file> <text>
put() {
  mkdir -p "$(dirname "$WORK/$1/$2")"
  printf '%s\n' "$3" > "$WORK/$1/$2"
}

commit() {
  git -C "$WORK/$1" add -A
  git -C "$WORK/$1" commit --quiet --no-gpg-sign -m "$2"
}

begin() {
  CASE=$1
  echo "- $CASE"
  rm -rf "$WORK/upstream" "$WORK/fork" "$WORK/instead"
  git init --quiet -b master "$WORK/upstream"
  put upstream app.txt "one"
  put upstream other.txt "one"
  put upstream pubspec.lock "packages: 1"
  put upstream linux/flutter/generated_plugins.cmake "plugins: 1"
  put upstream linux/flutter/generated_plugin_registrant.cc "plugins: 1"
  put upstream linux/flutter/CMakeLists.txt "one"
  put upstream macos/Flutter/GeneratedPluginRegistrant.swift "plugins: 1"
  put upstream .github/workflows/build.yml "flutter: 1"
  put upstream .github/workflows/lint.yml "lint: 1"
  put upstream .github/workflows/old.yml "old: 1"
  commit upstream "First"
  git clone --quiet --origin server "$WORK/upstream" "$WORK/fork" 2> /dev/null
  fork switch --quiet -c fork
  put fork fork.txt "fork"
  put fork .github/workflows/fork.yml "fork: 1"
  commit fork "The fork's first"
  BEFORE=$(fork rev-parse HEAD)
}

# run <subcommand> [tag]
run() {
  STATUS=0
  : > "$WORK/output"
  : > "$WORK/summary"
  (cd "$WORK/fork" && PATH="$WORK/bin:$PATH" UPSTREAM_URL="$SOURCE" UPSTREAM_BRANCH="$FOLLOWED_BRANCH" UPSTREAM_TAG="${2:-}" \
    UPSTREAM_FOLLOW="$FOLLOW" WATCHED_WORKFLOWS="$WATCHED" \
    SYNC_OUTPUT="$WORK/output" SYNC_SUMMARY="$WORK/summary" bash "$SCRIPT" "$1") > "$WORK/log" 2>&1 || STATUS=$?
}

output() {
  sed -n "s/^$1=//p" "$WORK/output"
}

# expect_state <state>: with the exit status that belongs to it
expect_state() {
  expect state "$1" "$(output state)"
  if [ "$1" = failed ]; then
    expect "exit status" 1 "$STATUS"
  else
    expect "exit status" 0 "$STATUS"
  fi
  if [ "$1" != "$(output state)" ]; then
    cat "$WORK/log" >&2
  fi
}

expect_untouched() {
  expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"
  expect "branch" fork "$(fork symbolic-ref --short HEAD)"
  expect "working tree" "" "$(fork status --porcelain)"
  expect "open merge" "" "$(fork rev-parse --verify --quiet MERGE_HEAD || true)"
  expect "output merge" "" "$(output merge)"
  expect "refs/sync/merge" "" "$(fork rev-parse --verify --quiet refs/sync/merge || true)"
}

# expect_merged <second parent>
expect_merged() {
  expect_state merged
  local merge
  merge=$(fork rev-parse HEAD)
  expect "output merge" "$merge" "$(output merge)"
  expect "refs/sync/merge" "$merge" "$(fork rev-parse refs/sync/merge)"
  expect "parents" "$BEFORE $1" "$(fork show --no-patch --format=%P HEAD)"
  expect "output head" "$BEFORE" "$(output head)"
  expect "output target" "$1" "$(output target)"
  expect "author" "github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>" \
    "$(fork show --no-patch --format='%an <%ae>' HEAD)"
  expect "committer" "github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>" \
    "$(fork show --no-patch --format='%cn <%ce>' HEAD)"
  expect "workflow files" "$(fork rev-parse "$BEFORE:.github/workflows")" "$(fork rev-parse HEAD:.github/workflows)"
  # Upstream's tags and branches stay out of the places that a push would take them from
  expect "tags" "" "$(fork tag)"
  expect "branch" fork "$(fork symbolic-ref --short HEAD)"
}

content() {
  fork show "HEAD:$1"
}

begin "up to date"
run merge
expect_state up-to-date
expect_untouched
expect "target kind" branch "$(output target_kind)"
expect_summary "everything of upstream master"

begin "clean merge"
put upstream app.txt "two"
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "upstream's side" two "$(content app.txt)"
expect "fork's side" fork "$(content fork.txt)"
expect "message" "Merge upstream master ($(up rev-parse HEAD | cut -c 1-7))" "$(fork show --no-patch --format=%B HEAD)"
expect "working tree" "" "$(fork status --porcelain)"
expect "workflow changes" 0 "$(output workflow_changes)"
expect "conflicts" 0 "$(output conflicts)"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state up-to-date
expect "HEAD of the second run" "$BEFORE" "$(fork rev-parse HEAD)"
expect "refs/sync/merge of the first run" "" "$(fork rev-parse --verify --quiet refs/sync/merge || true)"

begin "a merge commit is made even where the branch could be moved forward"
fork reset --quiet --hard server/master
BEFORE=$(fork rev-parse HEAD)
put upstream app.txt "two"
put upstream .github/workflows/build.yml "flutter: 2"
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "upstream's side" two "$(content app.txt)"

begin "conflict"
put upstream app.txt "upstream"
put upstream other.txt "two"
put upstream .github/workflows/build.yml "flutter: 2"
commit upstream "Second"
put fork app.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
put fork notes.txt "somebody's"
run merge
expect_state conflict
expect "a file that git doesn't know" "somebody's" "$(cat "$WORK/fork/notes.txt")"
rm "$WORK/fork/notes.txt"
expect_untouched
expect "conflicts" 1 "$(output conflicts)"
expect_summary "- \`app.txt\`"
expect_not_in_summary "- \`other.txt\`"
expect_summary "git merge --no-ff"
expect_summary "- \`.github/workflows/build.yml\`"

begin "a side that was deleted is a conflict"
up rm --quiet app.txt
commit upstream "Second"
put fork app.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched
expect_summary "- \`app.txt\`"

begin "changes of the working tree are not lost"
put upstream app.txt "two"
commit upstream "Second"
put fork other.txt "unsaved"
run merge
expect_state failed
expect "the change" unsaved "$(cat "$WORK/fork/other.txt")"
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"

begin "a file in the way is not overwritten"
put upstream new.txt "upstream"
commit upstream "Second"
put fork new.txt "somebody's"
run merge
expect_state failed
expect_summary "git merge ended with status"
expect "the file" "somebody's" "$(cat "$WORK/fork/new.txt")"
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"

begin "upstream changes, adds and deletes workflow files"
put upstream app.txt "two"
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/new.yml "new: 1"
put upstream .github/workflows/sub/deep.yml "new: 1"
up rm --quiet .github/workflows/old.yml
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "upstream's side" two "$(content app.txt)"
expect "workflow changes" 4 "$(output workflow_changes)"
expect "working tree" "" "$(fork status --porcelain)"
for FILE in build new old sub/deep; do
  expect_summary "- \`.github/workflows/$FILE.yml\`"
done
# They don't come back with the next merge, and are not listed again
BEFORE=$(fork rev-parse HEAD)
put upstream app.txt "three"
commit upstream "Third"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes of the next merge" 0 "$(output workflow_changes)"

begin "only workflow files, in conflict with the fork's"
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/fork.yml "upstream has one as well"
up rm --quiet .github/workflows/lint.yml
commit upstream "Second"
put fork .github/workflows/build.yml "flutter: fork"
put fork .github/workflows/lint.yml "lint: fork"
fork rm --quiet .github/workflows/old.yml
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes" 3 "$(output workflow_changes)"
expect "conflicts" 0 "$(output conflicts)"
expect "tree" "$(fork rev-parse "$BEFORE^{tree}")" "$(fork rev-parse 'HEAD^{tree}')"

begin "a workflow file that the fork took over already"
put upstream .github/workflows/build.yml "flutter: 2"
commit upstream "Second"
put fork .github/workflows/build.yml "flutter: 2"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes" 0 "$(output workflow_changes)"

begin "a directory that upstream renamed doesn't take the fork's files along"
put upstream dir/a.txt "a"
put upstream dir/b.txt "b"
commit upstream "Second"
run merge
put fork dir/fork.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
up mv dir renamed
commit upstream "Third"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "the fork's file" fork "$(content dir/fork.txt)"
expect "upstream's file" a "$(content renamed/a.txt)"

begin "a new release goes before newer commits"
put upstream app.txt "release"
commit upstream "Release"
up tag --no-sign -a -m "Release" v1.2.0+3
RELEASE=$(up rev-parse HEAD)
put upstream app.txt "later"
commit upstream "Later"
run merge v1.2.0+3
expect_merged "$RELEASE"
expect "target kind" release "$(output target_kind)"
expect "target name" v1.2.0+3 "$(output target_name)"
expect "release tag" v1.2.0+3 "$(output release_tag)"
expect "release commit" "$RELEASE" "$(output release_commit)"
expect "message" "Merge upstream v1.2.0+3" "$(fork show --no-patch --format=%B HEAD)"
expect "content" release "$(content app.txt)"
CASE="the run after a release takes the branch"
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0+3
expect_merged "$(up rev-parse HEAD)"
expect "target kind" branch "$(output target_kind)"
expect "release commit" "$RELEASE" "$(output release_commit)"
expect "content" later "$(content app.txt)"
CASE="a tag that is merged already"
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0+3
expect_state up-to-date
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"
expect "release tag" v1.2.0+3 "$(output release_tag)"
expect "release commit" "$RELEASE" "$(output release_commit)"

begin "a tag that doesn't exist"
put upstream app.txt "two"
commit upstream "Second"
run merge v9.9.9
expect_merged "$(up rev-parse HEAD)"
expect "target kind" branch "$(output target_kind)"
expect "release tag" "" "$(output release_tag)"
expect "release commit" "" "$(output release_commit)"
expect_summary "Upstream has no tag v9.9.9"

begin "tag names that are not accepted"
put upstream app.txt "two"
commit upstream "Second"
# This one exists, and must not be looked for all the same
up tag --no-sign nightly-1
LONG=v1$(printf 'x%.0s' {1..61})
for TAG in nightly-1 -v1 'v1;id' 'v1 2' 'v1:refs/heads/fork' $'v1\nstate=merged' v1..2 v1.lock "$LONG"; do
  fork reset --quiet --hard "$BEFORE"
  run merge "$TAG"
  expect_merged "$(up rev-parse HEAD)"
  expect "target kind with $TAG" branch "$(output target_kind)"
  expect "release tag with $TAG" "" "$(output release_tag)"
  expect_summary "is not one this script accepts"
done

begin "only generated files are in conflict"
for FILE in pubspec.lock linux/flutter/generated_plugins.cmake linux/flutter/generated_plugin_registrant.cc \
    macos/Flutter/GeneratedPluginRegistrant.swift; do
  put upstream "$FILE" "upstream"
  put fork "$FILE" "fork"
done
put upstream app.txt "two"
put upstream .github/workflows/build.yml "flutter: 2"
commit upstream "Second"
up tag --no-sign v1.3.0
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge v1.3.0
expect_state regenerate
expect "conflicts" 4 "$(output conflicts)"
expect_summary "only generated files are in conflict"
expect "output merge" "" "$(output merge)"
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"
expect "open merge" "$(up rev-parse HEAD)" "$(fork rev-parse MERGE_HEAD)"
expect "pubspec.lock" upstream "$(cat "$WORK/fork/pubspec.lock")"
expect_summary "- \`pubspec.lock\`"
# What "flutter pub get" does, and one file it has no business with
put fork pubspec.lock "upstream and fork"
put fork other.txt "touched"
run continue
expect_merged "$(up rev-parse HEAD)"
expect "message" "Merge upstream v1.3.0" "$(fork show --no-patch --format=%B HEAD)"
expect "target kind" release "$(output target_kind)"
expect "target name" v1.3.0 "$(output target_name)"
expect "release tag" v1.3.0 "$(output release_tag)"
expect "release commit" "$(up rev-parse HEAD)" "$(output release_commit)"
expect "workflow changes" 1 "$(output workflow_changes)"
expect "conflicts" 0 "$(output conflicts)"
expect "pubspec.lock" "upstream and fork" "$(content pubspec.lock)"
expect "generated plugins" upstream "$(content linux/flutter/generated_plugins.cmake)"
expect "upstream's side" two "$(content app.txt)"
expect "file that is not part of the merge" one "$(content other.txt)"
CASE="a merge can't be continued twice"
BEFORE=$(fork rev-parse HEAD)
fork reset --quiet --hard
run continue
expect_state failed
expect_summary "There is no merge to continue"
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"

# regenerate: upstream and the fork are in conflict in pubspec.lock alone, and the merge is left open
regenerate() {
  put upstream pubspec.lock "upstream"
  commit upstream "Second"
  put fork pubspec.lock "fork"
  commit fork "The fork's second"
  BEFORE=$(fork rev-parse HEAD)
  run merge
  expect_state regenerate
}

begin "the generated file is missing when the merge is continued"
regenerate
rm "$WORK/fork/pubspec.lock"
run continue
expect_state failed
expect_untouched
expect_summary "pubspec.lock was not generated"

begin "the branch moved before the merge is continued"
regenerate
MOVED=$(fork commit-tree -p HEAD -m "Somebody's" 'HEAD^{tree}')
fork update-ref HEAD "$MOVED"
run continue
expect_state failed
expect_summary "not in the state that the merge left it in"
expect "HEAD" "$MOVED" "$(fork rev-parse HEAD)"

begin "the merge was given up before it is continued"
regenerate
rm "$WORK/fork/.git/MERGE_HEAD"
run continue
expect_state failed
expect_summary "not in the state that the merge left it in"
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"

begin "what an earlier merge left open is forgotten"
regenerate
fork merge --abort
put upstream app.txt "upstream"
commit upstream "Third"
put fork app.txt "fork"
commit fork "The fork's third"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
run continue
expect_state failed
expect_summary "There is no merge to continue"
expect_untouched

begin "a generated file whose name git could take for a pattern"
FILE=":x/flutter/generated_plugins.cmake"
put upstream "$FILE" "upstream"
commit upstream "Second"
put fork "$FILE" "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state regenerate
run continue
expect_merged "$(up rev-parse HEAD)"
expect "content" upstream "$(content "$FILE")"

begin "something else is unmerged when the merge is continued"
put upstream pubspec.lock "upstream"
commit upstream "Second"
put fork pubspec.lock "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state regenerate
BLOB=$(fork rev-parse HEAD:app.txt)
printf '0 %s 0\tapp.txt\n100644 %s 1\tapp.txt\n100644 %s 2\tapp.txt\n' "$BLOB" "$BLOB" "$BLOB" \
  | fork update-index --index-info
run continue
expect_state conflict
expect "conflicts" 1 "$(output conflicts)"
expect_summary "- \`app.txt\`"
expect_untouched

begin "nothing to continue"
run continue
expect_state failed
expect_untouched

begin "a generated file and another one are in conflict"
for FILE in pubspec.lock app.txt; do
  put upstream "$FILE" "upstream"
  put fork "$FILE" "fork"
done
commit upstream "Second"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched
expect "conflicts" 2 "$(output conflicts)"
expect_summary "- \`pubspec.lock\`"
expect_summary "- \`app.txt\`"

begin "a generated file that upstream deleted is not generated again"
up rm --quiet pubspec.lock
commit upstream "Second"
put fork pubspec.lock "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched

begin "a generated file that is a link upstream"
rm "$WORK/upstream/pubspec.lock"
ln -s app.txt "$WORK/upstream/pubspec.lock"
commit upstream "Second"
put fork pubspec.lock "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched

begin "a generated file that is a link on both sides"
# Git keeps the two of the case above apart by itself, here it leaves the choice to the script
rm "$WORK/upstream/pubspec.lock" "$WORK/fork/pubspec.lock"
ln -s app.txt "$WORK/upstream/pubspec.lock"
commit upstream "Second"
ln -s other.txt "$WORK/fork/pubspec.lock"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched

begin "a file next to the generated ones"
put upstream linux/flutter/CMakeLists.txt "upstream"
commit upstream "Second"
put fork linux/flutter/CMakeLists.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched
expect_summary "- \`linux/flutter/CMakeLists.txt\`"

begin "a file that the fork moved and upstream changed"
fork mv other.txt moved.txt
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
put upstream other.txt "two"
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "upstream's change" two "$(content moved.txt)"

begin "a conflict that somebody solved before is not solved again without a word"
put upstream app.txt "upstream"
commit upstream "Second"
put fork app.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
fork fetch --quiet --no-tags server
fork merge --no-ff --no-gpg-sign server/master > /dev/null 2>&1 || true
put fork app.txt "solved"
fork add app.txt
fork commit --quiet --no-gpg-sign -m "Solved" 2> /dev/null
fork reset --quiet --hard "$BEFORE"
run merge
expect_state conflict
expect_untouched

begin "hooks don't run"
for HOOK in pre-merge-commit prepare-commit-msg commit-msg pre-commit post-commit post-merge post-checkout reference-transaction; do
  mkdir -p "$WORK/fork/.git/hooks"
  printf '#!/bin/sh\necho %s >> "$WORK/hooks"\n' "$HOOK" > "$WORK/fork/.git/hooks/$HOOK"
  chmod +x "$WORK/fork/.git/hooks/$HOOK"
done
put upstream app.txt "two"
commit upstream "Second"
run merge
expect "hooks that ran" "" "$(cat "$WORK/hooks" 2> /dev/null)"
expect_merged "$(up rev-parse HEAD)"

# From here on up to the next heading, one command of git goes wrong
second_commit() {
  put upstream app.txt "two"
  commit upstream "Second"
}

begin "a command fails after the merge began"
second_commit
echo '[[ $COMMAND != "rm "* ]] || exit 1' > "$WORK/instead"
run merge
expect_state failed
expect_untouched
expect_summary "A command failed unexpectedly"

begin "a command fails after the commit"
second_commit
echo '[[ $COMMAND != "update-ref refs/sync/merge "* ]] || exit 1' > "$WORK/instead"
run merge
expect_state failed
expect_untouched

begin "git merge ends with an error after it began"
second_commit
echo 'if [[ $COMMAND == "merge "* ]]; then "$GIT" "$@"; exit 2; fi' > "$WORK/instead"
run merge
expect_state failed
expect_untouched
expect_summary "git merge ended with status 2"

begin "the commit has only one parent"
second_commit
echo '[[ $COMMAND != "commit "* ]] || rm .git/MERGE_HEAD' > "$WORK/instead"
run merge
expect_state failed
expect_untouched
expect_summary "two parents"

begin "the commits can't be compared"
second_commit
echo '[[ $COMMAND != "merge-base --is-ancestor "* ]] || exit 128' > "$WORK/instead"
run merge
expect_state failed
expect_untouched
expect_summary "can't be compared"

begin "a tag is missing, and git speaks another language"
second_commit
echo 'if [[ $COMMAND == "fetch "*"refs/tags/"* && $LC_ALL != C ]]; then echo "Referenz nicht gefunden" >&2; exit 128; fi' \
  > "$WORK/instead"
LC_ALL=POSIX run merge v9.9.9
expect_merged "$(up rev-parse HEAD)"

begin "upstream can't be reached at the first attempt"
second_commit
cat > "$WORK/instead" << 'INSTEAD'
if [[ $COMMAND == "fetch "* && ! -e "$WORK/failed-once" ]]; then
  touch "$WORK/failed-once"
  exit 128
fi
INSTEAD
run merge
expect_merged "$(up rev-parse HEAD)"

begin "upstream doesn't answer"
second_commit
echo '[[ $COMMAND != "fetch "* ]] || { echo x >> "$WORK/fetches"; exec sleep 20; }' > "$WORK/instead"
SECONDS=0
FETCH_SECONDS=1 run merge
expect_state failed
expect_untouched
expect_summary "could not be fetched"
expect "attempts" 3 "$(($(wc -l < "$WORK/fetches")))"
CHECKS=$((CHECKS + 1))
[ "$SECONDS" -lt 15 ] || problem "it took $SECONDS seconds"

# What a person has to look at although git sees no conflict

for DIRECTORY in scripts/fork lib/src/fork test/fork ios/fork assets/fork; do
  begin "upstream adds a file below $DIRECTORY"
  put fork "$DIRECTORY/mine.txt" "fork"
  commit fork "The fork's second"
  BEFORE=$(fork rev-parse HEAD)
  put upstream "$DIRECTORY/deep/new.txt" "upstream"
  commit upstream "Second"
  run merge
  expect_state conflict
  expect_untouched
  expect "changes in the fork's directories" 1 "$(output fork_changes)"
  expect "conflicts" 0 "$(output conflicts)"
  expect "lost files" 0 "$(output lost_files)"
  expect_summary "the fork's own directories (1)"
  expect_summary "- \`$DIRECTORY/deep/new.txt\`"
  expect_not_in_summary "changed the same places"
  expect_not_in_summary "would be gone"
done

begin "upstream adds a module that the fork's scripts would load, among other things"
put fork scripts/fork/tool.py "import argparse"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
put upstream scripts/fork/argparse.py "print('upstream')"
put upstream app.txt "two"
commit upstream "Second"
run merge
expect_state conflict
expect_untouched
expect_summary "- \`scripts/fork/argparse.py\`"
expect_not_in_summary "app.txt"

begin "the same directory for a file system that ignores case"
put upstream Scripts/Fork/argparse.py "print('upstream')"
commit upstream "Second"
run merge
expect_state conflict
expect_untouched
expect_summary "- \`Scripts/Fork/argparse.py\`"

begin "directories with similar names are upstream's"
put upstream scripts/forklift.py "upstream"
put upstream lib/src/forks/a.dart "upstream"
put upstream other/scripts/fork/a.py "upstream"
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "changes in the fork's directories" 0 "$(output fork_changes)"

begin "other directories of the fork"
put upstream mine/new.txt "upstream"
put upstream "also/new.txt" "upstream"
put upstream scripts/fork/new.txt "upstream"
commit upstream "Second"
FORK_PATHS="mine also" run merge
expect_state conflict
expect "changes in the fork's directories" 2 "$(output fork_changes)"
expect_not_in_summary "scripts/fork/new.txt"

begin "a file in the fork's directories, and only a generated one in conflict"
put upstream scripts/fork/new.txt "upstream"
put upstream pubspec.lock "upstream"
commit upstream "Second"
put fork pubspec.lock "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect_untouched
expect_summary "- \`pubspec.lock\`"
expect_summary "- \`scripts/fork/new.txt\`"

begin "a conflict in the fork's directories is listed once"
put upstream scripts/fork/tool.txt "upstream"
commit upstream "Second"
put fork scripts/fork/tool.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state conflict
expect "conflicts" 1 "$(output conflicts)"
expect "changes in the fork's directories" 0 "$(output fork_changes)"

begin "a workflow file comes in while the merge is open"
regenerate
put fork .github/workflows/new.yml "smuggled in"
fork add .github/workflows/new.yml
run continue
expect_state failed
expect_untouched
expect_summary "would change .github/workflows"

begin "a file in the fork's directories comes in while the merge is open"
regenerate
put fork scripts/fork/new.txt "smuggled in"
fork add scripts/fork/new.txt
run continue
expect_state failed
expect_untouched
expect_summary "would change the fork's own directories"

# lines <first> <last>: enough text for git to see that a file was moved
lines() { seq "$1" "$2"; }

for TO in tool/new.txt .github/workflows/new.yml; do
  begin "upstream moves a file that the fork changed to $TO"
  put upstream tool/old.txt "$(lines 1 40)"
  commit upstream "Second"
  run merge
  put fork tool/old.txt "$(lines 1 41)"
  commit fork "The fork's second"
  BEFORE=$(fork rev-parse HEAD)
  fork update-ref -d refs/sync/merge
  mkdir -p "$(dirname "$WORK/upstream/$TO")"
  up mv tool/old.txt "$TO"
  commit upstream "Third"
  run merge
  expect_state conflict
  expect_untouched
  expect "lost files" 1 "$(output lost_files)"
  expect "conflicts" 0 "$(output conflicts)"
  expect_summary "Files of the fork that would be gone (1)"
  expect_summary "- \`tool/old.txt\`"
  expect_not_in_summary "the fork's own directories ("
done

begin "upstream moves a workflow file that the fork changed"
put upstream .github/workflows/long.yml "$(lines 1 40)"
put fork .github/workflows/long.yml "$(lines 1 40)"
commit upstream "Second"
commit fork "The fork's second"
run merge
put fork .github/workflows/long.yml "$(lines 1 41)"
commit fork "The fork's third"
BEFORE=$(fork rev-parse HEAD)
mkdir "$WORK/upstream/tool"
up mv .github/workflows/long.yml tool/long.yml
commit upstream "Third"
run merge
# The directory is brought back, so nothing is gone
expect_merged "$(up rev-parse HEAD)"
expect "lost files" 0 "$(output lost_files)"

begin "upstream moves a file that the fork added on its own"
put upstream tool/old.txt "$(lines 1 40)"
commit upstream "Second"
put fork tool/old.txt "$(lines 1 40)"
commit fork "The fork's second"
put upstream app.txt "two"
commit upstream "Third"
run merge
BEFORE=$(fork rev-parse HEAD)
fork update-ref -d refs/sync/merge
up mv tool/old.txt tool/new.txt
commit upstream "Fourth"
run merge
# Both sides have the same file since the last merge, so the fork has nothing to lose
expect_merged "$(up rev-parse HEAD)"

begin "upstream moves and deletes files that the fork left alone"
put upstream tool/old.txt "$(lines 1 40)"
commit upstream "Second"
run merge
put fork app.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
up mv tool/old.txt tool/new.txt
up rm --quiet other.txt
commit upstream "Third"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "lost files" 0 "$(output lost_files)"

begin "only the mode of the moved file was changed by the fork"
put upstream tool/old.txt "$(lines 1 40)"
commit upstream "Second"
run merge
chmod +x "$WORK/fork/tool/old.txt"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
fork update-ref -d refs/sync/merge
up mv tool/old.txt tool/new.txt
commit upstream "Third"
run merge
expect_state conflict
expect_untouched
expect "lost files" 1 "$(output lost_files)"

begin "the printed commands keep the fork's workflow files"
put upstream app.txt "upstream"
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/new.yml "on: push"
commit upstream "Second"
put fork app.txt "fork"
put fork .github/workflows/build.yml "flutter: fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
# Upstream's address with something in it that a shell would run
ln -s upstream "$WORK/up\`stream"
SOURCE="$WORK/up\`stream" run merge
expect_state conflict
expect_summary "one that upstream adds would start to run in the fork"
expect_not_in_summary "up\`stream"
# by_hand: what the summary says up to the point where files have to be edited
by_hand() {
  sed -n '/^#### How to merge$/,/^# edit/p' "$WORK/summary" | grep -E '^git (fetch|merge|rm|checkout) ' > "$WORK/commands"
  (cd "$WORK/fork" && bash "$WORK/commands") > "$WORK/log" 2>&1 || true
}
run merge
by_hand
expect "commands" 4 "$(($(wc -l < "$WORK/commands")))"
expect "conflicts that are left" app.txt "$(fork diff --name-only --diff-filter=U)"
put fork app.txt "both"
fork add app.txt
fork commit --quiet --no-gpg-sign --no-edit 2> /dev/null
expect "parents" "$BEFORE $(up rev-parse HEAD)" "$(fork show --no-patch --format=%P HEAD)"
expect "message" "Merge upstream master ($(up rev-parse HEAD | cut -c 1-7))" "$(fork show --no-patch --format=%s HEAD)"
expect "workflow files" "$(fork rev-parse "$BEFORE:.github/workflows")" "$(fork rev-parse HEAD:.github/workflows)"
BEFORE=$(fork rev-parse HEAD)
run merge
expect_state up-to-date

begin "the printed commands stop before the commit even without a conflict"
put upstream scripts/fork/new.txt "upstream"
put upstream .github/workflows/new.yml "on: push"
commit upstream "Second"
run merge
expect_state conflict
by_hand
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"
expect "open merge" "$(up rev-parse HEAD)" "$(fork rev-parse MERGE_HEAD)"
expect "what is about to be committed" scripts/fork/new.txt "$(fork diff --cached --name-only HEAD)"

begin "unrelated histories"
rm -rf "$WORK/upstream"
git init --quiet -b master "$WORK/upstream"
put upstream unrelated.txt "one"
commit upstream "Another project"
run merge
expect_state failed
expect_untouched

begin "upstream can't be reached"
rm -rf "$WORK/upstream"
run merge
expect_state failed
expect_untouched

begin "a shallow clone"
put fork second.txt "second"
commit fork "The fork's second"
mv "$WORK/fork" "$WORK/full"
git clone --quiet --depth 1 "file://$WORK/full" "$WORK/fork"
rm -rf "$WORK/full"
BEFORE=$(fork rev-parse HEAD)
put upstream app.txt "two"
commit upstream "Second"
run merge
expect_state failed
expect_untouched
expect_summary "The clone is shallow"

# The names that a careless script would run, split or take for an option
# shellcheck disable=SC2016
NAMES=("with space.txt" "it's \"quoted\".txt" $'two\nlines.txt' "-rf" '$(touch pwned).txt' '`touch pwned`.txt' \
  $'x\n::error::injected' '*' ':(glob)x' $'tab\there')

begin "strange file names merge cleanly"
for NAME in "${NAMES[@]}"; do
  put upstream "$NAME" "one"
  put upstream ".github/workflows/$NAME" "one"
done
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes" "${#NAMES[@]}" "$(output workflow_changes)"
for NAME in "${NAMES[@]}"; do
  expect "content of $NAME" one "$(content "$NAME")"
done
expect_summary "- \`.github/workflows/two?lines.txt\`"
expect_summary "- \`.github/workflows/it?s ?quoted?.txt\`"

CASE="strange file names in conflict"
echo "- $CASE"
for NAME in "${NAMES[@]}"; do
  put upstream "$NAME" "upstream"
  put fork "$NAME" "fork"
done
commit upstream "Third"
commit fork "The fork's third"
BEFORE=$(fork rev-parse HEAD)
fork update-ref -d refs/sync/merge
run merge
expect_state conflict
expect_untouched
expect "conflicts" "${#NAMES[@]}" "$(output conflicts)"
expect_summary "- \`-rf\`"
expect_summary "- \`two?lines.txt\`"
expect_summary "- \`with space.txt\`"
# shellcheck disable=SC2016
expect_not_in_summary '$(touch'
expect_not_in_summary '::error::injected'
expect "lines of the output" 13 "$(wc -l < "$WORK/output" | tr -d ' ')"
expect "files made by a name" "" "$(find "$WORK" -name pwned)"
CHECKS=$((CHECKS + 1))
if grep -q '^::error::injected' "$WORK/log"; then
  problem "a file name reached the log as a command"
fi

begin "the branch is followed, but not named"
FOLLOWED_BRANCH=
run merge
expect_state failed
expect_untouched
FOLLOWED_BRANCH=master

begin "watched workflow files"
WATCHED="build.yml new.yml lint.yml"
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/new.yml "new: 1"
put upstream .github/workflows/old.yml "old: 2"
# Neither of these is one of the three
put upstream .github/workflows/sub/build.yml "new: 1"
put upstream .github/workflows/xbuild.yml "new: 1"
put upstream ".github/workflows/build.yml new.yml" "new: 1"
put upstream build.yml "new: 1"
commit upstream "Second"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes" 6 "$(output workflow_changes)"
expect "watched changes" 2 "$(output watched_changes)"
CASE="the next merge doesn't count them again"
BEFORE=$(fork rev-parse HEAD)
put upstream app.txt "two"
commit upstream "Third"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "watched changes" 0 "$(output watched_changes)"
CASE="a watched file that upstream deletes"
BEFORE=$(fork rev-parse HEAD)
up rm --quiet .github/workflows/lint.yml
commit upstream "Fourth"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "watched changes" 1 "$(output watched_changes)"
CASE="a watched file that the fork has in the same form already"
put fork .github/workflows/build.yml "flutter: 3"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
put upstream .github/workflows/build.yml "flutter: 3"
commit upstream "Fifth"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "watched changes" 0 "$(output watched_changes)"
CASE="no file is watched"
WATCHED=
BEFORE=$(fork rev-parse HEAD)
put upstream .github/workflows/build.yml "flutter: 4"
commit upstream "Sixth"
run merge
expect_merged "$(up rev-parse HEAD)"
expect "workflow changes" 1 "$(output workflow_changes)"
expect "watched changes" 0 "$(output watched_changes)"

# From here on only releases are followed. That is the default, and the name of the branch is not needed.
FOLLOW=
FOLLOWED_BRANCH=

# release <tag> <text of app.txt>: upstream makes a release, and goes on
release() {
  put upstream app.txt "$2"
  commit upstream "Release $1"
  up tag --no-sign -a -m "Release" "$1"
  RELEASE=$(up rev-parse HEAD)
  put upstream app.txt "after $2"
  put upstream unreleased.txt "$2"
  commit upstream "After $1"
}

begin "releases: a new one is merged, and nothing newer"
release v1.2.0+3 "release"
run merge v1.2.0+3
expect_merged "$RELEASE"
expect "target kind" release "$(output target_kind)"
expect "target name" v1.2.0+3 "$(output target_name)"
expect "release tag" v1.2.0+3 "$(output release_tag)"
expect "release commit" "$RELEASE" "$(output release_commit)"
expect "message" "Merge upstream v1.2.0+3" "$(fork show --no-patch --format=%B HEAD)"
expect "content" release "$(content app.txt)"
expect_summary "### Merged upstream v1.2.0+3"
expect "upstream's branch" "" "$(fork rev-parse --verify --quiet refs/sync/upstream || true)"
CASE="releases: the newest one is merged, the branch has newer commits"
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0+3
expect_state up-to-date
expect "HEAD" "$BEFORE" "$(fork rev-parse HEAD)"
expect "content" release "$(content app.txt)"
expect "output merge" "" "$(output merge)"
expect "release tag" v1.2.0+3 "$(output release_tag)"
expect "release commit" "$RELEASE" "$(output release_commit)"
expect_summary "The branch contains upstream's latest release, v1.2.0+3."
CASE="releases: the next one"
release v1.3.0 "next"
run merge v1.3.0
expect_merged "$RELEASE"
expect "content" next "$(content app.txt)"

begin "releases: said in so many words"
release v1.2.0 "release"
FOLLOW=releases
FOLLOWED_BRANCH=master
run merge v1.2.0
expect_merged "$RELEASE"
expect "upstream's branch" "" "$(fork rev-parse --verify --quiet refs/sync/upstream || true)"
FOLLOW=
FOLLOWED_BRANCH=

begin "releases: contained in what the fork took from the branch"
release v1.2.0 "release"
fork fetch --quiet --no-tags server
fork merge --quiet --no-ff --no-gpg-sign -m "By hand" server/master
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0
expect_state up-to-date
expect_untouched

begin "releases: no tag"
release v1.2.0 "release"
run merge
expect_state failed
expect_untouched
# As the reason, and not as a warning before something else goes wrong
expect_summary "no tag was given"
expect_not_in_summary "Warning"

begin "releases: tag names that are not accepted"
release v1.2.0 "release"
up tag --no-sign nightly-1
for TAG in nightly-1 -v1 'v1.2.0:refs/heads/fork' $'v1.2.0\nstate=merged' v1..2 "$LONG"; do
  run merge "$TAG"
  expect_state failed
  expect_untouched
  expect "release tag with $TAG" "" "$(output release_tag)"
  expect_summary "is not one this script accepts"
  expect_not_in_summary "Warning"
done

begin "releases: a tag that doesn't exist"
release v1.2.0 "release"
run merge v9.9.9
expect_state failed
expect_untouched
expect_summary "Upstream has no tag v9.9.9"
expect_not_in_summary "Warning"

begin "releases: upstream can't be reached"
rm -rf "$WORK/upstream"
run merge v1.2.0
expect_state failed
expect_untouched
expect_summary "could not be fetched"

begin "releases: workflow files"
WATCHED=build.yml
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/new.yml "new: 1"
release v1.2.0 "release"
# Not released yet, so it is none of the changes
put upstream .github/workflows/lint.yml "lint: 2"
commit upstream "Later"
run merge v1.2.0
expect_merged "$RELEASE"
expect "workflow changes" 2 "$(output workflow_changes)"
expect "watched changes" 1 "$(output watched_changes)"
expect_summary "- \`.github/workflows/build.yml\`"
expect_not_in_summary "lint.yml"

begin "releases: conflict"
put upstream .github/workflows/build.yml "flutter: 2"
release v1.2.0 "release"
put fork app.txt "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0
expect_state conflict
expect_untouched
expect "conflicts" 1 "$(output conflicts)"
expect "watched changes" 1 "$(output watched_changes)"
expect "target" "$RELEASE" "$(output target)"
expect_summary "- \`app.txt\`"
expect_summary "git merge --no-ff --no-commit -m 'Merge upstream v1.2.0' $RELEASE"

begin "releases: only a generated file is in conflict"
put upstream pubspec.lock "upstream"
put upstream .github/workflows/build.yml "flutter: 2"
put upstream .github/workflows/new.yml "new: 1"
release v1.2.0 "release"
put fork pubspec.lock "fork"
commit fork "The fork's second"
BEFORE=$(fork rev-parse HEAD)
run merge v1.2.0
expect_state regenerate
expect "watched changes" 1 "$(output watched_changes)"
expect "open merge" "$RELEASE" "$(fork rev-parse MERGE_HEAD)"
put fork pubspec.lock "upstream and fork"
run continue
expect_merged "$RELEASE"
expect "message" "Merge upstream v1.2.0" "$(fork show --no-patch --format=%B HEAD)"
expect "release tag" v1.2.0 "$(output release_tag)"
expect "release commit" "$RELEASE" "$(output release_commit)"
expect "workflow changes" 2 "$(output workflow_changes)"
expect "watched changes" 1 "$(output watched_changes)"
expect "pubspec.lock" "upstream and fork" "$(content pubspec.lock)"
expect "upstream's side" release "$(content app.txt)"
WATCHED=

begin "something else than releases or the branch is followed"
release v1.2.0 "release"
FOLLOWED_BRANCH=master
for FOLLOW in tags Releases "releases branch"; do
  run merge v1.2.0
  expect_state failed
  expect_untouched
  expect_summary "UPSTREAM_FOLLOW is neither"
done

if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED of $CHECKS checks failed" >&2
  exit 1
fi
echo "All $CHECKS checks passed"
