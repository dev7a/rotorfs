#!/bin/bash
# Runs one native test binary under a time limit, so a hung test fails the
# run instead of holding it. At the limit a watchdog prints the binary's
# stacks, then stops it with SIGABRT, and with SIGKILL 30 seconds later.
# ROTORFS_NATIVE_TEST_TIMEOUT sets the limit in seconds; 0 removes it.
set -euo pipefail

limit="${ROTORFS_NATIVE_TEST_TIMEOUT:-600}"
if [[ ! $limit =~ ^[0-9]+$ ]]; then
  echo "ROTORFS_NATIVE_TEST_TIMEOUT must be a whole number of seconds, not '$limit'" >&2
  exit 2
fi
limit=$((10#$limit))
if [[ $limit -gt 0 ]]; then
  pid=$$
  binary=$1
  name="${binary##*/}"
  # The binary replaces this shell below, so it keeps this PID, the
  # terminal's process group (Control-C) and its own exit status. The
  # watchdog is detached rather than the binary's child, and it leaves
  # within a second of the binary's exit.
  (
    (
      # Checked before every signal: a recycled PID is not the binary.
      binary_running() { [[ "$(ps -o comm= -p "$pid" 2>/dev/null)" == "$binary" ]]; }
      waited=0
      while kill -0 "$pid" 2>/dev/null; do
        if [[ $waited -ge $limit ]]; then
          binary_running || exit 0
          echo "$name did not finish within $limit seconds; its stacks follow," \
            "then it is stopped with SIGABRT" >&2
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
          kill -KILL "$pid" 2>/dev/null || true
          exit 0
        fi
        sleep 1
        waited=$((waited + 1))
      done
    ) >/dev/null &
  )
fi
exec "$@"
