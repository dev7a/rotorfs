#!/bin/bash
# Runs one native test binary under a time limit, so a hung test fails the
# run instead of holding it. At the limit a watchdog prints the binary's
# stacks, then stops it with SIGABRT, and with SIGKILL 30 seconds later.
# ROTORFS_NATIVE_TEST_TIMEOUT sets the limit in seconds; 0 removes it.
#
# ROTORFS_NATIVE_TEST_GROUP=1, which the gate sets for the Rust test
# binaries cargo runs through this script, starts the binary as the leader
# of a process group of its own, with the children it forks in it. This
# script then waits for it, passes an INT, TERM, HUP, QUIT or CONT it gets on
# to that group, and exits with the binary's status. A TSTP it gets, as
# Control-Z sends the terminal's foreground group, stops that group and then
# this script, which continues the group once it is continued itself. Once
# the binary ends, whatever is left in its group is stopped with SIGKILL, so
# no child it forked outlives it; at the limit, SIGKILL stops the whole group
# if SIGABRT did not stop the binary within 30 seconds. The group is not the
# terminal's foreground group: the binary reads nothing from the terminal,
# but under `stty tostop` its first write to the terminal stops it, and the
# watchdog ends it at the limit. The watchdog is in the gate's group, so
# Control-Z stops its count with the gate, and a TSTP sent to this script
# alone leaves it counting. A SIGKILL sent to the gate's process group
# leaves the binary running.
set -euo pipefail

limit="${ROTORFS_NATIVE_TEST_TIMEOUT:-600}"
if [[ ! $limit =~ ^[0-9]+$ ]]; then
  echo "ROTORFS_NATIVE_TEST_TIMEOUT must be a whole number of seconds, not '$limit'" >&2
  exit 2
fi
limit=$((10#$limit))
group="${ROTORFS_NATIVE_TEST_GROUP:-0}"
if [[ $group != 0 && $group != 1 ]]; then
  echo "ROTORFS_NATIVE_TEST_GROUP must be 0 or 1, not '$group'" >&2
  exit 2
fi
binary=$1
name="${binary##*/}"

if [[ $group == 1 ]]; then
  # The traps come first, so an INT, TERM, HUP or QUIT that arrives while
  # the binary starts is passed on once it has a group.
  pid=
  stop=
  pass() {
    stop=$1
    if [[ -n $pid ]]; then
      kill -"$1" -- "-$pid" 2>/dev/null || true
    fi
  }
  # Control-Z stops the binary's group, then this script; whatever
  # continues this script continues the group. When another trapped signal
  # arrives during this trap, as the CONT that continues this script does,
  # bash 3.2 runs this trap again inside it, and that run returns at once.
  # Two narrow windows remain. A TSTP that arrives before the binary has a
  # PID stops only this script, and the binary runs on. A CONT that arrives
  # before this script has stopped itself, as an fg typed at once after
  # Control-Z could send, leaves this script stopped, and perhaps the
  # binary's group too, until another Control-Z and fg. A TSTP that arrives
  # while the watchdog is forked, below, stops the group once the fork ends,
  # about a millisecond later; the watchdog may not see that TSTP and so
  # counts on while the gate is stopped, and a long stop ends the binary
  # at the limit.
  suspending=
  suspend_group() {
    [[ -z $suspending ]] || return 0
    suspending=1
    if [[ -n $pid ]]; then
      kill -TSTP -- "-$pid" 2>/dev/null || true
    fi
    kill -STOP $$
    suspending=
    continue_group
  }
  continue_group() {
    if [[ -n $pid ]]; then
      kill -CONT -- "-$pid" 2>/dev/null || true
    fi
  }
  trap 'pass INT' INT
  trap 'pass TERM' TERM
  trap 'pass HUP' HUP
  trap 'pass QUIT' QUIT
  trap suspend_group TSTP
  trap continue_group CONT
  # With job control on, a background job leads a process group of its own.
  # It reads nothing, so the terminal never stops it for reading.
  set -m
  "$@" </dev/null &
  pid=$!
  set +m
  if [[ -n $stop ]]; then
    kill -"$stop" -- "-$pid" 2>/dev/null || true
  fi
else
  # The binary replaces this shell below, so it keeps this PID, the
  # terminal's process group (Control-C) and its own exit status.
  pid=$$
fi

if [[ $limit -gt 0 ]]; then
  # The watchdog is detached rather than the binary's child, stays out of a
  # group the binary leads, and leaves within a second of the binary's exit.
  (
    # The fork's own shell ignores Control-Z, so it ends at once and this
    # script's TSTP trap runs; the watchdog stops with the gate as before.
    trap '' TSTP
    (
      trap - TSTP
      # Checked before every signal: a recycled PID is not the binary.
      binary_running() { [[ "$(ps -o comm= -p "$pid" 2>/dev/null)" == "$binary" ]]; }
      waited=0
      while kill -0 "$pid" 2>/dev/null; do
        if [[ $waited -ge $limit ]]; then
          binary_running || exit 0
          if [[ $group == 1 ]]; then
            echo "$name did not finish within $limit seconds; its stacks follow," \
              "then it is stopped with SIGABRT and its process group with SIGKILL" >&2
          else
            echo "$name did not finish within $limit seconds; its stacks follow," \
              "then it is stopped with SIGABRT" >&2
          fi
          if [[ -x /usr/bin/sample ]]; then
            /usr/bin/sample "$pid" 1 -file /dev/stderr >/dev/null || true
          fi
          binary_running || exit 0
          kill -ABRT "$pid" 2>/dev/null || exit 0
          for ((grace = 0; grace < 30; grace++)); do
            sleep 1
            kill -0 "$pid" 2>/dev/null || exit 0
          done
          binary_running || exit 0
          if [[ $group == 1 ]]; then
            kill -KILL -- "-$pid" 2>/dev/null || true
          else
            kill -KILL "$pid" 2>/dev/null || true
          fi
          exit 0
        fi
        sleep 1
        waited=$((waited + 1))
      done
    ) >/dev/null &
  )
fi

if [[ $group == 1 ]]; then
  # A trapped signal ends a wait early, with a status above 128: 146 for
  # TSTP, once this script is continued, and 147 for CONT. While the binary
  # lives, stopped or not, another wait follows. Once it has ended, a wait
  # returns its own status however often it is asked, so the last wait's
  # status is the binary's, even when a signal passed on ended it.
  status=0
  wait "$pid" || status=$?
  while [[ $status -gt 128 ]]; do
    running=1
    kill -0 "$pid" 2>/dev/null || running=0
    status=0
    wait "$pid" || status=$?
    [[ $running == 1 ]] || break
  done
  # The group outlives its leader while a child it forked runs, and keeps
  # its ID from any other process until then.
  if kill -0 -- "-$pid" 2>/dev/null; then
    echo "$name left processes in its group; they are stopped with SIGKILL" >&2
    kill -KILL -- "-$pid" 2>/dev/null || true
  fi
  exit "$status"
fi
exec "$@"
