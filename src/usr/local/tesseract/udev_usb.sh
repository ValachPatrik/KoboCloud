#!/bin/sh
# Runs on each power supply change, also a USB plug: write cached data to storage
# before Nickel gives the volume to the computer, and stop a running sync.
# It must not wait: udev stops long commands.
ROOT=${TESSERACT_ROOT:-}
LOCK=$ROOT/tmp/tesseract.lock

sync </dev/null >/dev/null 2>&1 &

# Only a supply that came online is a plug; battery level changes have no POWER_SUPPLY_ONLINE.
[ "$POWER_SUPPLY_ONLINE" = 1 ] || exit 0
pid=$(cat "$LOCK/pid" 2>/dev/null)
case $pid in ''|*[!0-9]*) exit 0 ;; esac
# The lock can be stale: signal the PID only when it is still the sync script.
tr '\0' ' ' < "$ROOT/proc/$pid/cmdline" 2>/dev/null | grep -q 'tesseract/sync.sh' || exit 0
kill -TERM "$pid" 2>/dev/null
exit 0
