#!/bin/sh
# Runs on each power supply change, also a USB plug: write cached data to storage
# before Nickel gives the volume to the computer, and stop a running sync.
# It must not wait: udev stops long commands.
ROOT=${TESSERACT_ROOT:-}
LOCK=$ROOT/tmp/tesseract.lock
UDEVLOG=$ROOT/tmp/tesseract-udev.log

sync </dev/null >/dev/null 2>&1 &

v() { v=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9._/-' | cut -c 1-80); printf '%s' "${v:--}"; }
# one line per event on tmpfs, for the stop log of sync.sh; the last 50 lines are kept
ev="$(date -u +%Y-%m-%dT%H:%M:%SZ) udev: devpath=$(v "$DEVPATH") name=$(v "$POWER_SUPPLY_NAME") online=$(v "$POWER_SUPPLY_ONLINE") status=$(v "$POWER_SUPPLY_STATUS") type=$(v "$POWER_SUPPLY_TYPE")"
if [ -f "$UDEVLOG" ] && [ "$(wc -l < "$UDEVLOG")" -ge 50 ]; then
    tail -n 40 "$UDEVLOG" > "$UDEVLOG.$$" 2>/dev/null && mv "$UDEVLOG.$$" "$UDEVLOG"
fi

# Only a supply that came online is a plug. While the Kobo charges, the battery and the charger
# send change events with POWER_SUPPLY_ONLINE=1 about every 30 s (bd71827_bat, bd71827_ac).
pid=
is_battery=
case $POWER_SUPPLY_TYPE:$POWER_SUPPLY_NAME in Battery:*|*_bat|*battery*) is_battery=1 ;; esac
# the last online value of each supply, on tmpfs; no file counts as offline, so the sync stops
ONLINE=$ROOT/tmp/tesseract-online.$(printf '%s' "$POWER_SUPPLY_NAME" | tr -cd 'A-Za-z0-9_-' | cut -c 1-80)
was_online=$(cat "$ONLINE" 2>/dev/null)
case $POWER_SUPPLY_ONLINE in 0|1) echo "$POWER_SUPPLY_ONLINE" > "$ONLINE" ;; esac
if [ "$POWER_SUPPLY_ONLINE" = 1 ] && [ "$was_online" != 1 ] && [ -z "$is_battery" ]; then
    pid=$(cat "$LOCK/pid" 2>/dev/null)
    case $pid in ''|*[!0-9]*) pid= ;; esac
    # The lock can be stale: signal the PID only when it is still the sync script.
    [ -n "$pid" ] && ! tr '\0' ' ' < "$ROOT/proc/$pid/cmdline" 2>/dev/null | grep -q 'tesseract/sync.sh' && pid=
fi
if [ -n "$pid" ]; then
    echo "$ev term $pid" >> "$UDEVLOG"
    kill -TERM "$pid" 2>/dev/null
else
    echo "$ev" >> "$UDEVLOG"
fi
exit 0
