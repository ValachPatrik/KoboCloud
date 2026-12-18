#!/bin/sh
# Starts the sync on Wi-Fi up. udev kills slow scripts, so re-exec with setsid.
if [ "$SETSID" != "1" ]
then
    SETSID=1 setsid "$0" "$@" </dev/null >/dev/null 2>&1 &
    exit
fi

exec /usr/local/tesseract/sync.sh </dev/null >/dev/null 2>&1
