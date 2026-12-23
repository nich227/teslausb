#!/bin/bash
#
# power-log.sh: record the Pi's power and temperature state once a minute, in a
# file that survives power loss.
#
# WHY: the Pi has gone dark for hours with the car awake, and the last thing its
# journal shows is the wifi chip starting to transmit. A voltage sag on a car's
# USB port would explain that, but the firmware's under-voltage flags only count
# since the current boot, so by the time anyone looks the evidence is gone. This
# keeps them, along with the temperature and core voltage, one line a minute,
# fsynced so the last line before a power cut is on the card.
#
# The throttled word decoded by describe_throttled is the firmware's own:
#   bit  0 under-voltage now          bit 16 under-voltage since boot
#   bit  1 ARM frequency capped now   bit 17 ... since boot
#   bit  2 throttled now              bit 18 ... since boot
#   bit  3 soft temperature limit now bit 19 ... since boot
#
# Every path and command is overridable from the environment so the tests can
# drive it against fixtures; the defaults are the real ones.
set -uo pipefail

readonly LOG="${LOG:-/mutable/power.log}"
readonly INTERVAL_SECS="${INTERVAL_SECS:-60}"
readonly MAX_BYTES="${MAX_BYTES:-1048576}"   # then rotated to LOG.1, about two weeks each
readonly VCGENCMD="${VCGENCMD:-vcgencmd}"
readonly TEMP_FILE="${TEMP_FILE:-/sys/class/thermal/thermal_zone0/temp}"
readonly UPTIME_FILE="${UPTIME_FILE:-/proc/uptime}"
readonly MAX_CYCLES="${MAX_CYCLES:-0}"       # 0 runs forever; the tests set a limit

describe_throttled () {
  local value=$(( $1 )) out=() bit
  local -A names=([0]="under-voltage" [1]="frequency capped" [2]="throttled" [3]="soft temperature limit")
  for bit in 0 1 2 3
  do
    (( value & (1 << bit) )) && out+=("${names[$bit]} now")
  done
  for bit in 0 1 2 3
  do
    (( value & (1 << (bit + 16)) )) && out+=("${names[$bit]} since boot")
  done
  local IFS=,
  echo "${out[*]}"
}

record () {
  local throttled temp volts up flags line
  throttled=$("$VCGENCMD" get_throttled 2> /dev/null | sed -n 's/^throttled=//p')
  volts=$("$VCGENCMD" measure_volts core 2> /dev/null | sed -n 's/^volt=//p')
  temp=$(awk '{printf "%.1fC", $1 / 1000}' "$TEMP_FILE" 2> /dev/null)
  up=$(awk '{printf "%ds", $1}' "$UPTIME_FILE" 2> /dev/null)
  line="$(date '+%Y-%m-%d %H:%M:%S %Z') up=${up:-?} throttled=${throttled:-?} temp=${temp:-?} core=${volts:-?}"
  if [[ "${throttled:-}" =~ ^0x[0-9a-fA-F]+$ ]]
  then
    flags=$(describe_throttled "$throttled")
    [ -n "$flags" ] && line+=" [$flags]"
  fi
  if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -ge "$MAX_BYTES" ]
  then
    mv -f "$LOG" "$LOG.1"
  fi
  echo "$line" >> "$LOG" && sync "$LOG"
}

echo "$(date '+%Y-%m-%d %H:%M:%S %Z') boot" >> "$LOG"
cycle=0
while true
do
  record
  cycle=$(( cycle + 1 ))
  if (( MAX_CYCLES > 0 && cycle >= MAX_CYCLES ))
  then
    exit 0
  fi
  sleep "$INTERVAL_SECS"
done
