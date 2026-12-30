#!/usr/bin/env bash
# Runs a command that may stall, like a download without a time limit of its own, and tries it again.
#
#   retry.sh <attempts> <seconds> <command> [arguments...]
#
# An attempt that fails or is not done after <seconds> is ended together with everything it started: what is left of it
# could still hold the lock that the next attempt waits for. The status is 0 as soon as an attempt succeeds, otherwise
# the one of the last attempt, 124 if that ran out of time. What a successful command leaves running is left alone.
#
# Environment:
#   RETRY_PAUSE  seconds between two attempts, 10 if it is not set
#
# In Perl because macOS has neither "timeout" nor "setsid". Runs on Linux and on macOS, whose bash is version 3.
set -euo pipefail

NUMBER='^[1-9][0-9]{0,5}$'
if [ $# -lt 3 ] || ! [[ $1 =~ $NUMBER && $2 =~ $NUMBER ]]; then
  echo "Usage: $(basename "$0") <attempts> <seconds> <command> [arguments...]" >&2
  exit 2
fi

IFS= read -r -d '' PROGRAM << 'PERL' || true
use strict;
use warnings;
use POSIX ();

my ($attempts, $seconds, @command) = @ARGV;
my $pause = $ENV{RETRY_PAUSE} // 10;
my %numbers = (HUP => 1, INT => 2, TERM => 15);
my ($timed_out, $signal);
# Processes to end that are not found by the process group alone
my %known;

# The handlers only take notes, so none of them can get in the way of a command that ends at the same moment
$SIG{ALRM} = sub { $timed_out = 1 };
for my $name (keys %numbers) {
  $SIG{$name} = sub { $signal = $name };
}

sub nap {
  select(undef, undef, undef, $_[0]);
}

# Adds the children of the known processes, and theirs. Some have a process group of their own: Xcode starts git like
# that when it fetches Swift packages.
sub find_children {
  open(my $ps, '-|', 'ps', '-A', '-o', 'pid=', '-o', 'ppid=') or return;
  my %children;
  while (<$ps>) {
    push @{$children{$2}}, $1 if /^\s*(\d+)\s+(\d+)\s*$/;
  }
  close $ps;
  my @open = keys %known;
  while (defined(my $parent = shift @open)) {
    for my $child (grep { !$known{$_} } @{$children{$parent} || []}) {
      $known{$child} = 1;
      push @open, $child;
    }
  }
}

# First as a request, so that temporary files can be removed, then by force. Returns when nothing is left.
sub end_all {
  my ($group) = @_;
  for my $name ('TERM', 'KILL') {
    find_children();
    kill "-$name", $group;
    kill $name, keys %known;
    for (1 .. 50) {
      # The command itself stays in the list of processes until it is asked for its status
      waitpid($group, POSIX::WNOHANG());
      return unless grep { kill 0, $_ } -$group, keys %known;
      nap(0.1);
    }
  }
}

my $result;
for my $attempt (1 .. $attempts) {
  %known = ();
  $timed_out = 0;
  my $pid = fork;
  die "fork: $!\n" unless defined $pid;
  if ($pid == 0) {
    setpgrp(0, 0);
    $SIG{$_} = 'DEFAULT' for keys %numbers, 'ALRM';
    # In this form it never goes through a shell, not even without arguments
    no warnings 'exec';
    exec { $command[0] } @command;
    my $missing = $!{ENOENT};
    print STDERR "$command[0]: $!\n";
    POSIX::_exit($missing ? 127 : 126);
  }
  # Here as well, because nobody knows which of the two gets there first. It is an error if the command runs already.
  setpgrp($pid, $pid);

  my $status;
  alarm $seconds;
  until (defined $status || $timed_out || $signal) {
    if (waitpid($pid, POSIX::WNOHANG()) == $pid) {
      $status = $?;
    } else {
      nap(0.1);
    }
  }
  alarm 0;

  my $problem;
  if (defined $status) {
    exit 0 if $status == 0;
    $result = $status & 127 ? 128 + ($status & 127) : $status >> 8;
    $problem = "failed with status $result";
  } else {
    $known{$pid} = 1;
    $result = 124;
    $problem = "was not done after $seconds seconds";
  }
  end_all($pid);
  unless ($signal) {
    print STDERR "$command[0]: attempt $attempt of $attempts $problem\n";
    nap($pause) if $attempt < $attempts;
  }
  # Somebody wants this to end, the command is gone already
  exit 128 + $numbers{$signal} if $signal;
}
exit $result;
PERL

exec perl -e "$PROGRAM" -- "$@"
