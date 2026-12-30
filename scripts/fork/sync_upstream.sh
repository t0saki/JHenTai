#!/usr/bin/env bash
# Merges upstream into the checked out branch, see .github/workflows/fork_sync.yml.
#
#   sync_upstream.sh merge   merge what upstream released, or say why that can't be done without a person
#
# Environment:
#   UPSTREAM_URL       repository to merge from
#   UPSTREAM_FOLLOW    "releases" (also if it is empty): only its latest release is merged, nothing that isn't released.
#                      "branch": its latest release, and once that is merged what its branch has
#   UPSTREAM_TAG       tag of its latest release. Only with "branch" may it be empty
#   UPSTREAM_BRANCH    its branch, only needed with "branch"
#   WATCHED_WORKFLOWS  names of workflow files, separated by spaces. Changes to them are counted as "watched_changes"
#   FORK_PATHS         the fork's own directories, separated by spaces, see below
#   FETCH_SECONDS      time limit of each of the three attempts to fetch something, 90 if it is not set
#   SYNC_OUTPUT        file that key=value lines are appended to
#   SYNC_SUMMARY       file that a report in Markdown is appended to
#
# Every outcome that was thought of ends with status 0 and is told apart by "state": up-to-date, merged or conflict, which
# stands for everything that a person has to merge. state=failed comes with status 1.
#
# It needs no GitHub, see test_sync_upstream.sh, and nothing but git works with the merged files: none of them is run, and
# no other tool reads them. Run it from a copy outside of the repository, where the merge can't change it meanwhile.
set -euo pipefail

# Messages of git are compared below, and character ranges must not depend on the language
export LC_ALL=C

: "${UPSTREAM_URL:?}" "${SYNC_OUTPUT:?}" "${SYNC_SUMMARY:?}"
UPSTREAM_FOLLOW=${UPSTREAM_FOLLOW:-releases}
UPSTREAM_TAG=${UPSTREAM_TAG:-}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-}
read -r -a WATCHED <<< "${WATCHED_WORKFLOWS:-}"
FETCH_SECONDS=${FETCH_SECONDS:-90}
SCRIPTS=$(cd "$(dirname "$0")" && pwd)

# Upstream has no business in these. A new file there causes no conflict, but the fork's scripts could load it (Python
# looks for modules next to the script) or the app could contain it, without anybody having looked at it.
FORK_PATHS=${FORK_PATHS:-scripts/fork lib/src/fork test/fork ios/fork assets/fork}
read -r -a FORK_PATHSPECS <<< "$FORK_PATHS"
# In any spelling: for the Mac that builds for iOS, Scripts/Fork is the same directory
FORK_PATHSPECS=("${FORK_PATHSPECS[@]/#/:(icase,literal)}")

WORKFLOWS=.github/workflows
TAG_PATTERN='^v[0-9][0-9A-Za-z.+_-]{0,60}$'
NAME='github-actions[bot]'
EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
export GIT_AUTHOR_NAME=$NAME GIT_AUTHOR_EMAIL=$EMAIL GIT_COMMITTER_NAME=$NAME GIT_COMMITTER_EMAIL=$EMAIL
export GIT_TERMINAL_PROMPT=0

HEAD_BEFORE=
BASE=
TARGET=
TARGET_KIND=
TARGET_NAME=
MERGE=
RELEASE_TAG=
RELEASE_COMMIT=
WORKFLOW_CHANGES=0
WATCHED_CHANGES=0
CONFLICTS=0
FORK_CHANGES=0
LOST_FILES=0
REPORTED=
MERGING=
ATTRIBUTES=

# The result must not depend on the configuration of whoever runs this. Directory renames are off because a file that the
# fork added would silently follow a directory that upstream renamed. Git LFS is off because a .gitattributes of upstream
# could start it, on a machine where it is set up, and it would download from wherever upstream says.
GIT_OPTIONS=(-c core.hooksPath=/dev/null -c commit.gpgSign=false -c rerere.enabled=false -c merge.renames=true
  -c merge.directoryRenames=false -c merge.autoStash=false -c merge.verifySignatures=false -c merge.default=text
  -c filter.lfs.smudge= -c filter.lfs.clean= -c filter.lfs.process= -c filter.lfs.required=false)
git() {
  command git "${GIT_OPTIONS[@]}" "$@"
}

# fetch <refspec>: with a limit, a connection that stalls would keep it waiting for ever
fetch() {
  bash "$SCRIPTS/retry.sh" 3 "$FETCH_SECONDS" git "${GIT_OPTIONS[@]}" \
    fetch --quiet --no-tags --no-recurse-submodules -- "$UPSTREAM_URL" "$1"
}

warn() {
  echo "::warning::$1"
  printf '> **Warning:** %s\n\n' "$1" >> "$SYNC_SUMMARY"
}

# File names come from upstream and end up in a rendered page
printable() {
  printf '%s' "${1//[^A-Za-z0-9._\/@+ -]/?}"
}

# Reads names that end in NUL
list_files() {
  local file
  while IFS= read -r -d '' file; do
    echo "- \`$(printable "$file")\`"
  done
  echo
}

report() {
  REPORTED=1
  echo "state=$1"
  {
    echo "state=$1"
    echo "head=$HEAD_BEFORE"
    echo "target=$TARGET"
    echo "target_kind=$TARGET_KIND"
    echo "target_name=$TARGET_NAME"
    echo "merge=$MERGE"
    echo "release_tag=$RELEASE_TAG"
    echo "release_commit=$RELEASE_COMMIT"
    echo "workflow_changes=$WORKFLOW_CHANGES"
    echo "watched_changes=$WATCHED_CHANGES"
    echo "conflicts=$CONFLICTS"
    echo "fork_changes=$FORK_CHANGES"
    echo "lost_files=$LOST_FILES"
  } >> "$SYNC_OUTPUT"
}

# The tree was clean before the merge, so this brings back exactly what was there
undo_merge() {
  if [ -n "$MERGING" ]; then
    MERGING=
    git reset --quiet --hard "$HEAD_BEFORE"
  fi
}

# A .gitattributes of upstream could say that there are no conflicts in some files (merge=union keeps the lines of both
# sides), from the next release on without a word. This file goes before all those in the tree, and in it the last line
# counts. It belongs to whoever has the repository, so it only has that line during the merge.
override_attributes() {
  ATTRIBUTES=$(git rev-parse --git-path info/attributes)
  mkdir -p "$(dirname "$ATTRIBUTES")"
  if [ -e "$ATTRIBUTES" ]; then
    cp -p "$ATTRIBUTES" "$ATTRIBUTES.fork-sync"
  fi
  printf '\n* !merge\n' >> "$ATTRIBUTES"
}

restore_attributes() {
  [ -n "$ATTRIBUTES" ] || return 0
  if [ -e "$ATTRIBUTES.fork-sync" ]; then
    mv -f "$ATTRIBUTES.fork-sync" "$ATTRIBUTES"
  else
    rm -f "$ATTRIBUTES"
  fi
  ATTRIBUTES=
}

fail() {
  undo_merge
  MERGE=
  echo "::error::$1"
  printf '### Merging upstream failed\n\n%s\n\nNothing was changed.\n\n' "$1" >> "$SYNC_SUMMARY"
  report failed
  exit 1
}

# A command that nobody expected to fail must not look like "nothing to do"
on_exit() {
  local status=$?
  restore_attributes
  if [ "$status" -ne 0 ] && [ -z "$REPORTED" ]; then
    trap - EXIT
    fail "A command failed unexpectedly, see the log."
  fi
}
trap on_exit EXIT

is_ancestor() {
  local status=0
  git merge-base --is-ancestor "$1" "$2" || status=$?
  # 1 is "no", anything else is an error
  [ "$status" -le 1 ] || fail "The history of the two commits can't be compared."
  return "$status"
}

# With "releases" there is nothing else to merge. If that passed for "nothing new", the fork would stand still for ever
# and nobody would learn of it.
unknown_release() {
  [ "$UPSTREAM_FOLLOW" = branch ] || fail "$1 Only releases are followed, so there is nothing to merge."
  warn "$1 The release is ignored."
}

fetch_upstream() {
  git for-each-ref --format='delete %(refname)' refs/sync | git update-ref --stdin
  if [ "$UPSTREAM_FOLLOW" = branch ]; then
    fetch_branch
  fi
  fetch_release
}

fetch_branch() {
  git check-ref-format "refs/heads/$UPSTREAM_BRANCH" || fail "The name of the upstream branch is not valid."
  fetch "+refs/heads/$UPSTREAM_BRANCH:refs/sync/upstream" || fail "The upstream branch could not be fetched."
}

fetch_release() {
  if [ -z "$UPSTREAM_TAG" ]; then
    # Whoever follows the branch may leave it out
    [ "$UPSTREAM_FOLLOW" = branch ] || unknown_release "Upstream's latest release is not known, no tag was given."
    return 0
  fi
  # Without the tag itself in the message: whatever it is, it isn't what it should be
  if ! [[ $UPSTREAM_TAG =~ $TAG_PATTERN ]] || ! git check-ref-format "refs/tags/$UPSTREAM_TAG"; then
    unknown_release "The name of upstream's release tag is not one this script accepts."
    return 0
  fi
  local errors
  if ! errors=$(fetch "+refs/tags/$UPSTREAM_TAG:refs/sync/tag" 2>&1); then
    printf '%s\n' "$errors" >&2
    [[ $errors == *"couldn't find remote ref"* ]] || fail "Upstream's release tag could not be fetched."
    unknown_release "Upstream has no tag $UPSTREAM_TAG."
    return 0
  fi
  RELEASE_TAG=$UPSTREAM_TAG
  RELEASE_COMMIT=$(git rev-parse --verify 'refs/sync/tag^{commit}')
}

choose_target() {
  # A release of the fork is meant to contain what upstream released and nothing newer, so the release goes first
  if [ "$UPSTREAM_FOLLOW" = releases ] || { [ -n "$RELEASE_COMMIT" ] && ! is_ancestor "$RELEASE_COMMIT" HEAD; }; then
    TARGET=$RELEASE_COMMIT
    TARGET_KIND=release
    TARGET_NAME=$RELEASE_TAG
  else
    TARGET=$(git rev-parse --verify 'refs/sync/upstream^{commit}')
    TARGET_KIND=branch
    TARGET_NAME=$UPSTREAM_BRANCH
  fi
}

target_text() {
  if [ "$TARGET_KIND" = release ]; then
    echo "$TARGET_NAME"
  else
    echo "$TARGET_NAME (${TARGET:0:7})"
  fi
}

object_at() {
  git rev-parse --verify --quiet "$1:$2" || true
}

is_watched() {
  local name
  for name in "${WATCHED[@]}"; do
    [ "$1" != "$WORKFLOWS/$name" ] || return 0
  done
  return 1
}

# What upstream changed since it was merged last, except for what the fork has in the same form already
find_workflow_changes() {
  local file
  while IFS= read -r -d '' file; do
    if [ "$(object_at HEAD "$file")" != "$(object_at "$TARGET" "$file")" ]; then
      printf '%s\0' "$file" >> "$STATE/workflow-changes"
      WORKFLOW_CHANGES=$((WORKFLOW_CHANGES + 1))
      if is_watched "$file"; then
        WATCHED_CHANGES=$((WATCHED_CHANGES + 1))
      fi
    fi
  done < <(git diff --ignore-submodules=none --name-only --no-renames -z "$BASE" "$TARGET" -- "$WORKFLOWS")
}

# The token of a workflow may not push a commit that changes a workflow, and a workflow that upstream adds would start to
# run in the fork. So the directory stays as it is, whatever upstream did there.
restore_workflows() {
  git rm -r -f --quiet --ignore-unmatch -- "$WORKFLOWS"
  if [ -n "$(object_at HEAD "$WORKFLOWS")" ]; then
    git checkout --quiet HEAD -- "$WORKFLOWS"
  fi
}

# "git diff" gets --ignore-submodules=none everywhere: a .gitmodules of upstream could hide a submodule from it otherwise.

# What the merge would do in the fork's own directories, except for conflicts, which are listed anyway
find_fork_changes() {
  local file
  git diff --ignore-submodules=none --cached --name-only --no-renames --diff-filter=u -z HEAD -- "${FORK_PATHSPECS[@]}" > "$STATE/fork-changes"
  while IFS= read -r -d '' file; do
    FORK_CHANGES=$((FORK_CHANGES + 1))
  done < "$STATE/fork-changes"
}

# What the fork added or changed and the merge would take away. That is no conflict for git if upstream moved the file: it
# puts the fork's change into the new one. Whether it does any good there is for a person to say, and if the new place is
# among the workflow files, it is not even kept.
find_lost_files() {
  local file
  git diff --ignore-submodules=none --cached --name-only --no-renames --diff-filter=D -z HEAD > "$STATE/deleted"
  while IFS= read -r -d '' file; do
    # An error counts as a change
    if ! git --literal-pathspecs diff --ignore-submodules=none --quiet --no-ext-diff "$BASE" HEAD -- "$file"; then
      printf '%s\0' "$file" >> "$STATE/lost-files"
      LOST_FILES=$((LOST_FILES + 1))
    fi
  done < "$STATE/deleted"
}

# The names of the files with conflicts, each followed by NUL
unmerged_files() {
  local entry file last=
  while IFS= read -r -d '' entry; do
    # "mode object stage<tab>name", with a line for each side that has the file
    file=${entry#*$'\t'}
    if [ "$file" != "$last" ]; then
      printf '%s\0' "$file"
      last=$file
    fi
  done < <(git ls-files --unmerged --full-name -z)
}

# What "flutter pub get" writes. A conflict there needs no person: upstream's version is taken, and what the fork needs
# beyond that is added by the same command, which every build and every test runs anyway, in its own working tree. It isn't
# run here to commit the result: upstream's files can make it write what they like to wherever they like.
#
# The lock files of CocoaPods and of the Swift packages are missing on purpose, nothing makes up for those.
is_generated() {
  case "$1" in
    pubspec.lock) ;;
    */flutter/generated_plugins.cmake | */flutter/generated_plugin_registrant.*) ;;
    macos/Flutter/GeneratedPluginRegistrant.swift) ;;
    *) return 1 ;;
  esac
  # Upstream must have it, as an ordinary file
  [[ "$(git --literal-pathspecs ls-tree "$TARGET" -- "$1")" == 100644\ blob\ * ]]
}

report_workflow_changes() {
  [ "$WORKFLOW_CHANGES" -gt 0 ] || return 0
  {
    echo "#### Not taken: upstream's changes to workflow files ($WORKFLOW_CHANGES)"
    echo
    echo "The fork's workflow files stay as they are. Look at these by hand, a new Flutter version in" \
      "\`build_publish.yml\` for example has to go into \`fork_android.yml\` as well. They are listed only this once."
    echo
    list_files < "$STATE/workflow-changes"
    echo '```sh'
    echo "git fetch --no-tags $(printable_url) $TARGET"
    echo "git diff HEAD $TARGET -- $WORKFLOWS"
    echo '```'
    echo
  } >> "$SYNC_SUMMARY"
}

printable_url() {
  printf '%s' "${UPSTREAM_URL//[^A-Za-z0-9._:\/@+-]/?}"
}

report_by_hand() {
  local branch
  branch=$(git symbolic-ref --quiet --short HEAD || echo HEAD)
  {
    echo "### Upstream has to be merged by hand"
    echo
    echo "Upstream's $(target_text) was not merged. The fork was left as it is and stays there until somebody merges."
    echo
    if [ "$CONFLICTS" -gt 0 ]; then
      echo "#### Upstream and the fork changed the same places ($CONFLICTS)"
      echo
      list_files < "$STATE/conflicts"
    fi
    if [ "$FORK_CHANGES" -gt 0 ]; then
      echo "#### Upstream has changes in the fork's own directories ($FORK_CHANGES)"
      echo
      echo "The fork's scripts could load such a file, or the app could contain it. Look at each of them before you commit" \
        "the merge, \`git diff HEAD -- <file>\` shows it:"
      echo
      list_files < "$STATE/fork-changes"
    fi
    if [ "$LOST_FILES" -gt 0 ]; then
      echo "#### Files of the fork that would be gone ($LOST_FILES)"
      echo
      echo "The fork added or changed them, and upstream deleted or moved them. Look whether the fork's change is still" \
        "needed and where it belongs now, \`git show HEAD:<file>\` has the fork's version:"
      echo
      list_files < "$STATE/lost-files"
    fi
    echo "#### How to merge"
    echo
    echo '```sh'
    echo "git switch $(printable "$branch") && git pull"
    echo "git fetch --no-tags $(printable_url) $TARGET"
    echo "git merge --no-ff --no-commit -m 'Merge upstream $(target_text)' $TARGET"
    echo "# the fork keeps its own workflow files: one that upstream adds would start to run in the fork"
    echo "git rm -r -f -q --ignore-unmatch $WORKFLOWS"
    echo "git checkout HEAD -- $WORKFLOWS"
    echo "# edit the files until \"git status\" lists no more conflicts, \"git add\" each of them"
    echo "# in case of pubspec.lock: git checkout --theirs pubspec.lock && flutter pub get"
    echo "git commit"
    echo "flutter test"
    echo "git push"
    echo '```'
    echo
    echo "The next run goes on from there."
    echo
  } >> "$SYNC_SUMMARY"
  report_workflow_changes
  report conflict
}

commit_merge() {
  git diff --ignore-submodules=none --cached --quiet HEAD -- "$WORKFLOWS" || fail "The merge would change $WORKFLOWS."
  git diff --ignore-submodules=none --cached --quiet HEAD -- "${FORK_PATHSPECS[@]}" || fail "The merge would change the fork's own directories."
  git commit --quiet --no-verify -m "Merge upstream $(target_text)"
  MERGE=$(git rev-parse --verify HEAD)
  if [ "$(git rev-list --parents -n 1 "$MERGE")" != "$MERGE $HEAD_BEFORE $TARGET" ]; then
    fail "The merge doesn't have the two parents it should have."
  fi
  git update-ref refs/sync/merge "$MERGE"
  # From here on there is nothing left to undo
  MERGING=
  {
    echo "### Merged upstream $(target_text)"
    echo
    echo "$(git rev-list --count --no-merges "$HEAD_BEFORE..$MERGE") new commit(s) of upstream, without conflicts that need a person."
    echo
    if [ -s "$STATE/generated" ]; then
      echo "#### Generated files that are upstream's now"
      echo
      echo "The fork had changes in the same places. They are not in the branch any more, and don't have to be: every build and" \
        "every test runs \`flutter pub get\`, which adds what the fork needs in its own working tree."
      echo
      list_files < "$STATE/generated"
    fi
  } >> "$SYNC_SUMMARY"
  report_workflow_changes
  report merged
}

merge() {
  case "$UPSTREAM_FOLLOW" in
    releases | branch) ;;
    *) fail "UPSTREAM_FOLLOW is neither \"releases\" nor \"branch\"." ;;
  esac
  [ "$(git rev-parse --is-shallow-repository)" = false ] || fail "The clone is shallow, a merge needs the full history."
  # Everything is undone with a hard reset if need be, which would take somebody's work with it
  [ -z "$(git status --porcelain --untracked-files=no)" ] || fail "The working tree has changes."
  HEAD_BEFORE=$(git rev-parse --verify HEAD)

  fetch_upstream
  choose_target
  if is_ancestor "$TARGET" HEAD; then
    if [ "$UPSTREAM_FOLLOW" = releases ]; then
      printf '%s\n\n' "### Up to date" "The branch contains upstream's latest release, $(target_text)." >> "$SYNC_SUMMARY"
    else
      printf '### Up to date\n\nThe branch contains everything of upstream %s.\n\n' "$(target_text)" >> "$SYNC_SUMMARY"
    fi
    report up-to-date
    return
  fi
  BASE=$(git merge-base HEAD "$TARGET") || fail "The branch and upstream have no history in common."

  rm -rf "$STATE"
  mkdir "$STATE"
  : > "$STATE/workflow-changes"
  : > "$STATE/conflicts"
  : > "$STATE/generated"
  : > "$STATE/lost-files"
  find_workflow_changes

  MERGING=1
  local status=0
  override_attributes
  git merge --no-ff --no-commit --no-edit "$TARGET" > "$STATE/log" 2>&1 || status=$?
  restore_attributes
  # Without the characters that the runner takes for commands: there are file names in it
  tr -c 'A-Za-z0-9._/@+ ()\n-' '?' < "$STATE/log"
  # A merge that could not even begin ends with an error as well, but isn't a conflict
  if [ "$(git rev-parse --verify --quiet MERGE_HEAD)" != "$TARGET" ] || [ "$status" -gt 1 ]; then
    fail "git merge ended with status $status, see the log."
  fi
  restore_workflows

  local file others=0
  while IFS= read -r -d '' file; do
    CONFLICTS=$((CONFLICTS + 1))
    printf '%s\0' "$file" >> "$STATE/conflicts"
    is_generated "$file" || others=$((others + 1))
  done < <(unmerged_files)
  # In the fork's own directories there is nothing to take from upstream, whatever its name is
  if [ -n "$(git ls-files --unmerged -- "${FORK_PATHSPECS[@]}")" ]; then
    others=$((others + 1))
  fi
  find_fork_changes
  find_lost_files

  if [ $((others + FORK_CHANGES + LOST_FILES)) -gt 0 ]; then
    undo_merge
    report_by_hand
  else
    while IFS= read -r -d '' file; do
      git --literal-pathspecs checkout --quiet "$TARGET" -- "$file"
    done < "$STATE/conflicts"
    mv "$STATE/conflicts" "$STATE/generated"
    CONFLICTS=0
    commit_merge
  fi
}

cd "$(git rev-parse --show-toplevel)"
STATE=$(git rev-parse --absolute-git-dir)/fork-sync

case "${1:-}" in
  merge) merge ;;
  *)
    REPORTED=1
    echo "Usage: $(basename "$0") merge" >&2
    exit 2
    ;;
esac
