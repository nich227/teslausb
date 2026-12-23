#!/bin/bash
#
# wifi-recovery.sh: reset the wifi chip when its driver hangs.
#
# WHY: the Pi's wifi chip sits on its own SDIO bus. When that bus stops
# answering ("mmc1: Timeout waiting for hardware interrupt"), the brcmfmac
# worker waits for a reply that never comes and stays stuck in uninterruptible
# sleep. The Pi keeps recording, but it has no network until it loses power,
# and it once went on to stay dark for hours after an attempted reboot.
#
# DETECTION: every POLL_SECS this looks for tasks in state D whose kernel stack
# runs through brcmfmac. A healthy driver passes through that state for a few
# milliseconds; finding it on CONFIRM_POLLS polls in a row means it is stuck.
# Nothing here talks to the chip, so a check cannot itself hang.
#
# RECOVERY: unbinding the SDIO host from its driver removes the chip and drops
# its enable line; binding it again powers it up and probes it from scratch,
# after which the network services are restarted. The unbind can itself block
# behind the stuck worker, so it runs in the background and is abandoned after
# UNBIND_WAIT_SECS. This never reboots: a hung wifi chip does not stop
# recording, and a reboot into a wedged chip is what preceded the longest
# outage on record. A second hang within COOLDOWN_SECS is logged and left alone.
#
# Every path and command is overridable from the environment so the tests can
# drive it against fixtures; the defaults are the real ones.
set -uo pipefail

readonly PROC_DIR="${PROC_DIR:-/proc}"
readonly POLL_SECS="${POLL_SECS:-30}"
readonly CONFIRM_POLLS="${CONFIRM_POLLS:-3}"
readonly SDIO_HOST="${SDIO_HOST:-3f300000.mmcnr}"
readonly DRIVER_DIR="${DRIVER_DIR:-/sys/bus/platform/drivers/mmc-bcm2835}"
readonly NET_DIR="${NET_DIR:-/sys/class/net}"
readonly WLAN="${WLAN:-wlan0}"
readonly UNBIND_WAIT_SECS="${UNBIND_WAIT_SECS:-60}"
readonly WLAN_WAIT_SECS="${WLAN_WAIT_SECS:-60}"
readonly COOLDOWN_SECS="${COOLDOWN_SECS:-900}"
readonly SERVICES="${SERVICES:-ifup@wlan0.service teslausb-ap.service}"
readonly SYSTEMCTL="${SYSTEMCTL:-systemctl}"
readonly LOG="${LOG:-/mutable/wifi-recovery.log}"
readonly STATE="${STATE:-/mutable/wifi-recovery.last}"
readonly MAX_CYCLES="${MAX_CYCLES:-0}"      # 0 runs forever; the tests set a limit

log () {
  echo "$*"
  echo "$(date '+%Y-%m-%d %H:%M:%S %Z')  $*" >> "$LOG"
}

# PIDs of tasks stuck in the wifi driver. The state is the third field of
# /proc/PID/stat, counted after the command name, which may contain spaces.
stuck_tasks () {
  local dir stat state
  for dir in "$PROC_DIR"/[0-9]*
  do
    stat=$(cat "$dir/stat" 2> /dev/null) || continue
    state=${stat##*) }
    state=${state%% *}
    [ "$state" = D ] || continue
    grep -q 'brcmf' "$dir/stack" 2> /dev/null && echo "${dir##*/}"
  done
}

# Runs "echo HOST > FILE" in the background and gives it SECS to finish, since a
# write to a driver's unbind file can block for good. Returns 1 if it did not.
write_with_deadline () {
  local file="$1" secs="$2" pid waited=0
  ( echo -n "$SDIO_HOST" > "$file" ) 2> /dev/null &
  pid=$!
  while kill -0 "$pid" 2> /dev/null
  do
    if (( waited >= secs ))
    then
      return 1
    fi
    sleep 1
    waited=$(( waited + 1 ))
  done
  wait "$pid"
}

reset_chip () {
  local tasks="$1" now last=0 waited=0
  now=$(date +%s)
  [ -r "$STATE" ] && last=$(cat "$STATE" 2> /dev/null)
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last < COOLDOWN_SECS ))
  then
    log "wifi driver hung again (tasks $tasks) within $(( COOLDOWN_SECS / 60 ))m of the last reset; leaving it, recording is unaffected"
    return 1
  fi
  echo "$now" > "$STATE"

  log "wifi driver hung (tasks $tasks stuck in brcmfmac); resetting the wifi chip"
  if ! write_with_deadline "$DRIVER_DIR/unbind" "$UNBIND_WAIT_SECS"
  then
    log "unbinding $SDIO_HOST did not finish in ${UNBIND_WAIT_SECS}s; leaving wifi down, recording is unaffected"
    return 1
  fi
  sleep 2
  if ! write_with_deadline "$DRIVER_DIR/bind" "$UNBIND_WAIT_SECS"
  then
    log "binding $SDIO_HOST again did not finish; leaving wifi down"
    return 1
  fi
  while [ ! -e "$NET_DIR/$WLAN" ]
  do
    if (( waited >= WLAN_WAIT_SECS ))
    then
      log "$WLAN did not come back within ${WLAN_WAIT_SECS}s of the reset"
      return 1
    fi
    sleep 1
    waited=$(( waited + 1 ))
  done
  # shellcheck disable=SC2086  # SERVICES is a list of unit names
  if "$SYSTEMCTL" restart $SERVICES
  then
    log "wifi chip reset; $WLAN is back and the network services restarted"
  else
    log "wifi chip reset, but restarting $SERVICES failed"
  fi
}

echo "watching for a hung wifi driver every ${POLL_SECS}s"
seen=0
cycle=0
while true
do
  tasks=$(stuck_tasks | tr '\n' ' ')
  tasks=${tasks% }
  if [ -n "$tasks" ]
  then
    seen=$(( seen + 1 ))
    if (( seen == CONFIRM_POLLS ))
    then
      reset_chip "$tasks"
    fi
  else
    seen=0
  fi
  cycle=$(( cycle + 1 ))
  if (( MAX_CYCLES > 0 && cycle >= MAX_CYCLES ))
  then
    exit 0
  fi
  sleep "$POLL_SECS"
done
