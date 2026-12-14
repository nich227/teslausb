#!/bin/bash
#
# storage-watchdog.sh: reboot the Pi when its storage stops completing writes.
#
# WHY: the Pi has gone dark for hours at a time while the car sat awake with
# Sentry on, and came back only when the car was next driven. The journal of
# those boots simply stops, with no kernel error, so either the car cut USB
# power or the Pi hung with its storage stuck. The hardware watchdog does not
# catch the second case: PID 1 keeps feeding it as long as PID 1 itself runs,
# and PID 1 runs from memory while every process that touches the SD card is
# blocked.
#
# HOW: every INTERVAL_SECS this writes a timestamp to a small file on each of
# PROBE_DIRS and fsyncs it, then tells systemd it is alive. The service runs
# with WatchdogSec, so if a write or fsync blocks, the ping never comes and
# systemd reboots the Pi. If the outages are hangs, the Pi now recovers within
# minutes and the journal shows a reboot while the car was away. If they keep
# looking the same, it was the car cutting power.
#
# Only a write that blocks trips it. A write that fails (a directory missing,
# a filesystem that went read-only) is reported in the journal and the ping is
# still sent, because a reboot does not fix those and would only loop.
#
# Every path and command is overridable from the environment so the tests can
# drive it against a fixture directory; the defaults are the real ones.
set -uo pipefail

readonly PROBE_DIRS="${PROBE_DIRS:-/mutable /backingfiles}"
readonly INTERVAL_SECS="${INTERVAL_SECS:-60}"
readonly NOTIFY_CMD="${NOTIFY_CMD:-systemd-notify}"
readonly MAX_CYCLES="${MAX_CYCLES:-0}"      # 0 runs forever; the tests set a limit
readonly HEARTBEAT=.storage-heartbeat

# systemd-notify exits before systemd reads its message, and systemd then
# cannot tell which unit sent it. --pid names this long-lived shell instead.
alive () {
  "$NOTIFY_CMD" --pid=$$ WATCHDOG=1 || echo "could not reach systemd with the watchdog ping"
}

write_heartbeat () {
  local file="$1/$HEARTBEAT"
  date +%s 2> /dev/null > "$file" && sync "$file"
}

declare -A failing=()
cycle=0
echo "probing $PROBE_DIRS every ${INTERVAL_SECS}s"
while true
do
  for dir in $PROBE_DIRS
  do
    if write_heartbeat "$dir"
    then
      if [ -n "${failing[$dir]:-}" ]
      then
        echo "$dir accepts writes again"
        unset "failing[$dir]"
      fi
    elif [ -z "${failing[$dir]:-}" ]
    then
      echo "could not write a heartbeat to $dir; a failed write is not a hang, so not rebooting"
      failing[$dir]=1
    fi
  done
  alive
  cycle=$(( cycle + 1 ))
  if (( MAX_CYCLES > 0 && cycle >= MAX_CYCLES ))
  then
    exit 0
  fi
  sleep "$INTERVAL_SECS"
done
