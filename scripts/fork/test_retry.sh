#!/usr/bin/env bash
# Tests of retry.sh. They take some seconds, because a part of them waits for a time limit. What "hangs" here does so for
# 30 seconds: long enough to be told from what is ended, and the tests come to an end even if retry.sh ends nothing.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/retry.sh"
WORK=$(mktemp -d)

# Whatever a failed test left behind
clean_up() {
  local pid
  while read -r pid; do
    kill -KILL "$pid" 2> /dev/null || true
  done < <(cat "$WORK"/pids.* 2> /dev/null)
  rm -rf "$WORK"
}
trap clean_up EXIT

export WORK RETRY_PAUSE=0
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

expect_in_log() {
  CHECKS=$((CHECKS + 1))
  grep -qF -- "$1" "$WORK/log" || problem "the output doesn't contain \"$1\""
}

begin() {
  CASE=$1
  echo "- $CASE"
  rm -f "$WORK/count" "$WORK/lock" "$WORK/asked" "$WORK/pids.all"
}

# Takes the script that is run as the command from the standard input. In each, $N is the number of the attempt.
command_is() {
  {
    # shellcheck disable=SC2016
    echo 'echo x >> "$WORK/count"; N=$(($(wc -l < "$WORK/count")))'
    cat
  } > "$WORK/command"
}

# run <arguments of retry.sh...>
run() {
  STATUS=0
  SECONDS=0
  bash "$SCRIPT" "$@" > "$WORK/log" 2>&1 || STATUS=$?
  TOOK=$SECONDS
}

attempts() {
  if [ -f "$WORK/count" ]; then
    echo $(($(wc -l < "$WORK/count")))
  else
    echo 0
  fi
}

# running <file with process ids>: those that still run. One that ended and was not asked for its status yet is a "Z".
running() {
  local pid state
  while read -r pid; do
    state=$(ps -o stat= -p "$pid" || true)
    case "$state" in
      '' | Z*) ;;
      *) echo "$pid" ;;
    esac
  done < "$1"
}

# expect_nothing_left <how many processes there were>
expect_nothing_left() {
  expect "processes that were started" "$1" "$(($(wc -l < "$WORK/pids.all")))"
  expect "processes that still run" "" "$(running "$WORK/pids.all")"
}

begin "succeeds at once"
command_is << 'COMMAND'
echo "from the command"
COMMAND
run 3 20 bash "$WORK/command"
expect "status" 0 "$STATUS"
expect "attempts" 1 "$(attempts)"
expect "output" "from the command" "$(cat "$WORK/log")"

begin "fails twice, then succeeds"
command_is << 'COMMAND'
[ "$N" -eq 3 ] || exit 7
COMMAND
# With pauses that are longer than the time limit, which must not cut them short
RETRY_PAUSE=3 run 5 2 bash "$WORK/command"
expect "status" 0 "$STATUS"
expect "attempts" 3 "$(attempts)"
expect_in_log "attempt 1 of 5 failed with status 7"
expect_in_log "attempt 2 of 5 failed with status 7"
CHECKS=$((CHECKS + 1))
[ "$TOOK" -ge 5 ] || problem "two pauses of 3 seconds took $TOOK"

begin "the pause if nobody says how long, and none after the last attempt"
command_is << 'COMMAND'
exit 7
COMMAND
(unset RETRY_PAUSE; run 2 20 bash "$WORK/command"; echo "$STATUS $TOOK" > "$WORK/took")
read -r STATUS TOOK < "$WORK/took"
expect "status" 7 "$STATUS"
expect "attempts" 2 "$(attempts)"
CHECKS=$((CHECKS + 1))
[[ $TOOK -ge 9 && $TOOK -le 16 ]] || problem "one pause of 10 seconds took $TOOK"

begin "never succeeds"
command_is << 'COMMAND'
exit $((10 + N))
COMMAND
run 3 20 bash "$WORK/command"
expect "status, of the last attempt" 13 "$STATUS"
expect "attempts" 3 "$(attempts)"

begin "is ended by a signal of its own"
command_is << 'COMMAND'
kill -KILL $$
COMMAND
run 2 20 bash "$WORK/command"
expect "status" 137 "$STATUS"
expect "attempts" 2 "$(attempts)"

begin "a command that doesn't exist"
run 2 20 "$WORK/no such command"
expect "status" 127 "$STATUS"

begin "a file that is not a program"
echo "text" > "$WORK/no program"
run 1 20 "$WORK/no program"
expect "status" 126 "$STATUS"

begin "a slow command is not disturbed"
command_is << 'COMMAND'
sleep 2
COMMAND
run 2 20 bash "$WORK/command"
expect "status" 0 "$STATUS"
expect "attempts" 1 "$(attempts)"

# The lock is held by a child: only when that is gone as well can the second attempt take it. Perl, because "flock" and
# "setsid" are not on macOS.
cat > "$WORK/hold_lock.pl" << 'PERL'
use Fcntl ':flock';
open(my $lock, '>', "$ENV{WORK}/lock") or die;
flock($lock, LOCK_EX | LOCK_NB) or exit 1;
open(my $pids, '>>', "$ENV{WORK}/pids.all") or die;
print $pids "$$\n";
close $pids;
sleep 30;
PERL

begin "hangs, with a child that holds a lock"
command_is << 'COMMAND'
echo $$ >> "$WORK/pids.all"
trap 'echo x >> "$WORK/asked"; exit 1' TERM
perl "$WORK/hold_lock.pl" || echo "the lock is taken"
COMMAND
run 2 2 bash "$WORK/command"
expect "status" 124 "$STATUS"
expect "attempts" 2 "$(attempts)"
expect_nothing_left 4
expect "times it was asked before it was forced" 2 "$(($(wc -l < "$WORK/asked")))"
expect_in_log "attempt 2 of 2 was not done after 2 seconds"
CHECKS=$((CHECKS + 1))
[ "$TOOK" -lt 12 ] || problem "it took $TOOK seconds"

begin "hangs once, then succeeds"
command_is << 'COMMAND'
[ "$N" -eq 1 ] || exit 0
echo $$ >> "$WORK/pids.all"
sleep 30
COMMAND
run 2 1 bash "$WORK/command"
expect "status" 0 "$STATUS"
expect "attempts" 2 "$(attempts)"
expect_nothing_left 1

begin "hangs and doesn't want to end"
command_is << 'COMMAND'
trap '' TERM
echo $$ >> "$WORK/pids.all"
bash -c 'echo $$ >> "$WORK/pids.all"; for _ in $(seq 30); do sleep 1; done' &
for _ in $(seq 30); do sleep 1; done
COMMAND
run 1 2 bash "$WORK/command"
expect "status" 124 "$STATUS"
expect_nothing_left 2

begin "hangs, with a child in a process group of its own"
command_is << 'COMMAND'
echo $$ >> "$WORK/pids.all"
perl -e 'setpgrp(0, 0); exec @ARGV' bash -c 'echo $$ >> "$WORK/pids.all"; sleep 30; :'
COMMAND
run 1 2 bash "$WORK/command"
expect "status" 124 "$STATUS"
expect_nothing_left 2

begin "hangs, with a grandchild in a process group of its own"
# The way from the command to the last one leads over another process, as from Xcode over git to its helper
command_is << 'COMMAND'
echo $$ >> "$WORK/pids.all"
bash -c 'echo $$ >> "$WORK/pids.all"
  perl -e "setpgrp(0, 0); exec @ARGV" bash -c "echo \$\$ >> \"\$WORK/pids.all\"; sleep 30; :"; :'
:
COMMAND
run 1 2 bash "$WORK/command"
expect "status" 124 "$STATUS"
expect_nothing_left 3

begin "starts something new, in a process group of its own, when it is asked to end"
command_is << 'COMMAND'
echo $$ >> "$WORK/pids.all"
late() {
  # It is asked twice, as a member of the group and by its own number
  [ -z "${STARTED:-}" ] || return 0
  STARTED=1
  perl -e 'setpgrp(0, 0); $SIG{TERM} = "IGNORE"; exec @ARGV' bash -c 'echo $$ >> "$WORK/pids.all"; exec sleep 30' &
}
trap late TERM
for _ in $(seq 30); do sleep 1; done
COMMAND
run 1 2 bash "$WORK/command"
expect "status" 124 "$STATUS"
expect_nothing_left 2

begin "fails and leaves a child behind that doesn't want to end"
command_is << 'COMMAND'
bash -c 'trap "" TERM; echo $$ >> "$WORK/pids.all"; for _ in $(seq 30); do sleep 1; done' &
until [ -s "$WORK/pids.all" ]; do sleep 0.1; done
exit 3
COMMAND
run 1 20 bash "$WORK/command"
expect "status" 3 "$STATUS"
expect_nothing_left 1

begin "fails and leaves a child behind"
command_is << 'COMMAND'
bash -c 'echo $$ >> "$WORK/pids.all"; sleep 30; :' &
until [ -s "$WORK/pids.all" ]; do sleep 0.1; done
exit 3
COMMAND
run 1 20 bash "$WORK/command"
expect "status" 3 "$STATUS"
expect_nothing_left 1

begin "succeeds and leaves a child behind"
command_is << 'COMMAND'
bash -c 'echo $$ >> "$WORK/pids.all"; sleep 30; :' > /dev/null 2>&1 &
until [ -s "$WORK/pids.all" ]; do sleep 0.1; done
COMMAND
run 1 20 bash "$WORK/command"
expect "status" 0 "$STATUS"
expect "the child" "$(cat "$WORK/pids.all")" "$(running "$WORK/pids.all")"
mv "$WORK/pids.all" "$WORK/pids.left"

# GitHub sends an INT when somebody cancels a run
for ENDED in "INT 130" "HUP 129" "TERM 143"; do
  begin "is ended itself, with ${ENDED% *}"
  command_is << 'COMMAND'
echo $$ >> "$WORK/pids.all"
sleep 30
COMMAND
  bash "$SCRIPT" 3 60 bash "$WORK/command" > "$WORK/log" 2>&1 &
  RETRY=$!
  for _ in $(seq 100); do
    [ ! -s "$WORK/pids.all" ] || break
    sleep 0.1
  done
  STATUS=0
  kill "-${ENDED% *}" "$RETRY"
  wait "$RETRY" || STATUS=$?
  expect "status" "${ENDED#* }" "$STATUS"
  expect "attempts" 1 "$(attempts)"
  expect_nothing_left 1
  # It didn't run out of time, so it must not say so
  expect "output" "" "$(cat "$WORK/log")"
done

begin "whoever starts it ignores the end of children"
command_is << 'COMMAND'
exit 3
COMMAND
STATUS=0
perl -e '$SIG{CHLD} = "IGNORE"; exec @ARGV' bash "$SCRIPT" 1 3 bash "$WORK/command" > "$WORK/log" 2>&1 || STATUS=$?
expect "status" 3 "$STATUS"

begin "arguments"
# shellcheck disable=SC2016
ARGUMENTS=(-n -- "two words" "" "it's \"quoted\"" '$HOME `id` \n' '*' $'two\nlines' ' ; exit 1' --help)
printf '<%s>\n' "${ARGUMENTS[@]}" > "$WORK/expected"
command_is << 'COMMAND'
printf '<%s>\n' "$@"
COMMAND
run 1 20 bash "$WORK/command" "${ARGUMENTS[@]}"
expect "status" 0 "$STATUS"
expect "arguments" "$(cat "$WORK/expected")" "$(cat "$WORK/log")"

begin "a command is not read by a shell"
run 1 20 "touch $WORK/touched; true"
expect "status" 127 "$STATUS"
expect "the file" "" "$(find "$WORK" -name touched)"

begin "wrong usage"
for ARGUMENTS in "" "3" "3 20" "0 20 true" "3 0 true" "x 20 true" "1234567 20 true" "3 20s true" "-1 20 true"; do
  # Split on purpose
  # shellcheck disable=SC2086
  run $ARGUMENTS
  expect "status of \"$ARGUMENTS\"" 2 "$STATUS"
  expect_in_log "Usage: retry.sh"
done

if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED of $CHECKS checks failed" >&2
  exit 1
fi
echo "All $CHECKS checks passed"
