#!/bin/sh
# Tesseract sync: follow the book manifest in the Dropbox app folder,
# upload a copy of the reading database and a status file.
# Busybox sh. Every path comes from ROOT, so the tests can use a fake root.

ROOT=${TESSERACT_ROOT:-}
ONBOARD=$ROOT/mnt/onboard
BOOKS=$ONBOARD/tesseract
HOME_DIR=$ONBOARD/.adds/tesseract
CONFIG=$HOME_DIR/config
STATE=$HOME_DIR/state
RELOAD_PENDING=$HOME_DIR/rescan.pending
DBHASH=$HOME_DIR/db_hash
DROPS=$HOME_DIR/drops
DLTMP=$HOME_DIR/tmp
LOGDIR=$HOME_DIR/logs
DB=$ONBOARD/.kobo/KoboReader.sqlite
PKG=$ROOT/usr/local/tesseract
SQLITE=$PKG/sqlite3
CURL_BIN=$ROOT/usr/local/kobocloud/curl
CURL_FAIL=--fail
CA=$ROOT/usr/local/kobocloud/ca-bundle.crt
QNDB=$ROOT/usr/bin/qndb
MOUNTS=$ROOT/proc/mounts
TMP=$ROOT/tmp
LOCK=$TMP/tesseract.lock
WORK=$TMP/tesseract.work.$$
LOG=$TMP/tesseract-sync.$$.log
UDEVLOG=$TMP/tesseract-udev.log

# Nickel stores the book path without our fake root.
DEVICE_BOOKS=/mnt/onboard/tesseract
TOKEN_URL=https://api.dropbox.com/oauth2/token
CONTENT_URL=https://content.dropboxapi.com/2/files
SHELF_NAME="Up next"
SHELF_ID=5e5ea7c7-7e55-4ac7-9c0b-0b0c0b0c0001
BLOCK=4194304
MAX_DROPS=3

TAB=$(printf '\t')
ID_RE='id:[A-Za-z0-9_-]+'
NAME_RE='[a-z0-9][a-z0-9._-]{0,120}\.(epub|kepub\.epub|pdf)'
HASH_RE='[0-9a-f]{64}'
TIME_RE='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
COUNT_RE='(0|[1-9][0-9]{0,5})'
SIZE_RE='(0|[1-9][0-9]{0,9})'
COLL_RE='[A-Za-z][A-Za-z &-]{0,40}'
CID_RE='[1-9][0-9]{0,11}'
LAST_READ_RE='[0-9TZ:.+-]{1,40}'
PERCENT_RE='([1-9][0-9]?|100)'
# hex of UTF-8 text without the control characters 00 to 1f and 7f
HEX_RE='([2-689a-f][0-9a-f]|7[0-9a-e])+'
# hex of <chapter path without #>#point(/1(/<n>)+:<offset>)
POSITION_RE='([3-689a-f][0-9a-f]|2[0-24-9a-f]|7[0-9a-e])+23706f696e74282f31(2f3[1-9](3[0-9])*)+3a(3[0-9])+29'
POSITION_MAX=500
TITLE_MAX=800
# the answers of ndbCurrentView that show that no book is open; the sleep view (FramedDragonPowerView) can hide one
CLOSED_VIEW_RE='(HomePageView|DragonLibraryView)'

RESULT=ok
DOWNLOADED=0
DELETED=0
KEPT=0
DB_SHA=
COPY_OK=0
MANIFEST_OK=0
UPNEXT_OK=0
COLLECTIONS_OK=0
WRITES_OK=0
COLL_LAST=0
COLL_NEW_LAST=
WRITES_LAST=0
WRITES_NEW_LAST=
DROP_ALLOWED=0
MANIFEST_TIME=
HAVE_TOKEN=0
CURL_PID=
WATCHER=
OWN_LOCK=0

umask 077

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$LOG"; }

fail() { # fail <result code> <log text>: the first failure sets the result
    [ "$RESULT" = ok ] && RESULT=$1
    log "result $1: $2"
}

matches() { # matches <value> <ERE without anchors>
    case $1 in *"
"*) return 1 ;; esac
    printf '%s\n' "$1" | grep -Eqx "$2"
}

printable() { # true when the file holds only TAB, LF and 0x20-0x7E; NUL-safe, fails closed
    tr -d '\t\n\040-\176' < "$1" > "$WORK/printable.out" || return 1
    n=$(wc -c < "$WORK/printable.out") || return 1
    [ "$(echo $n)" = 0 ]
}

sqlq() { printf '%s' "$1" | sed "s/'/''/g"; }

onboard_rw() {
    opts=$(awk '$2 == "/mnt/onboard" { o = $4 } END { print o }' "$MOUNTS" 2>/dev/null)
    case ",$opts," in *,rw,*) return 0 ;; esac
    return 1
}

guard() { # call before each write to /mnt/onboard
    onboard_rw || on_stop "guard: /mnt/onboard opts=${opts:--}"
}

flush() { sync; }

# --- lock, stop and cleanup ----------------------------------------------------

is_sync_pid() { # true when the PID is a live run of this script
    matches "$1" '[0-9]+' && kill -0 "$1" 2>/dev/null \
        && tr '\0' ' ' < "$ROOT/proc/$1/cmdline" 2>/dev/null | grep -q 'tesseract/sync.sh'
}

take_lock() { # a lock is stale only when its PID is not a live run of this script
    if ! mkdir "$LOCK" 2>/dev/null; then
        pid=$(cat "$LOCK/pid" 2>/dev/null)
        if [ -z "$pid" ]; then
            # the other run can be between its mkdir and its PID write
            sleep 1
            pid=$(cat "$LOCK/pid" 2>/dev/null)
        fi
        is_sync_pid "$pid" && return 1
        log "stale lock removed"
        rm -rf "$LOCK"
        mkdir "$LOCK" 2>/dev/null || return 1
    fi
    OWN_LOCK=1
    echo $$ > "$LOCK/pid"
}

cleanup() {
    [ -n "$WATCHER" ] && kill "$WATCHER" 2>/dev/null
    if [ "$TOASTED" = 1 ]; then
        if [ "$RESULT" = ok ]; then toast 5000 "sync done: ok"; else toast 5000 "sync failed: $RESULT"; fi
    fi
    rm -rf "$WORK"
    [ "$OWN_LOCK" = 1 ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = $$ ] && rm -rf "$LOCK"
}

on_stop() { # on_stop <reason>: USB storage became active, or a stop signal came
    trap '' TERM INT
    [ -n "$CURL_PID" ] && kill "$CURL_PID" 2>/dev/null
    CURL_PID=
    RESULT=usb_stopped
    log "stopped: $1"
    [ -f "$LOCK/stopreason" ] && log "stop reason: $(cat "$LOCK/stopreason")"
    onboard_rw
    log "mount at stop: ${opts:--}"
    tail -n 20 "$UDEVLOG" >> "$LOG" 2>/dev/null
    # network only: no write to /mnt/onboard from here
    if [ "$HAVE_TOKEN" = 1 ]; then
        upload_status
        dbx_upload /sync/stop.log "$LOG" overwrite || log "stop log upload failed"
    fi
    exit 1
}

stop_traps() {
    trap 'on_stop "signal TERM"' TERM
    trap 'on_stop "signal INT"' INT
}

start_watcher() {
    main=$$
    (
        while sleep 1; do
            kill -0 "$main" 2>/dev/null || exit 0
            onboard_rw || { echo "watcher: /mnt/onboard opts=${opts:--}" > "$LOCK/stopreason"; kill -TERM "$main"; exit 0; }
        done
    ) </dev/null >/dev/null 2>&1 &
    WATCHER=$!
}

# --- Dropbox -------------------------------------------------------------------

run_curl() { # runs in the background, so a stop signal can end it at once; CURL_FAIL= keeps HTTP error bodies
    "$CURL_BIN" --silent --show-error $CURL_FAIL --max-time 600 --cacert "$CA" "$@" </dev/null 2>>"$LOG" &
    CURL_PID=$!
    wait "$CURL_PID"
    rc=$?
    CURL_PID=
    return $rc
}

conf() { sed -n "s/^$1=//p" "$CONFIG" 2>/dev/null | tr -d '\r' | head -n 1; }

get_token() {
    key=$(conf DROPBOX_APP_KEY)
    refresh=$(conf DROPBOX_REFRESH_TOKEN)
    if ! matches "$key" '[A-Za-z0-9]+' || ! matches "$refresh" '[A-Za-z0-9._-]+'; then
        log "config has no valid DROPBOX_APP_KEY or DROPBOX_REFRESH_TOKEN"
        return 1
    fi
    # the refresh token goes in a file, never in argv
    printf 'grant_type=refresh_token&refresh_token=%s&client_id=%s' "$refresh" "$key" > "$WORK/tokenreq"
    refresh=
    run_curl -d "@$WORK/tokenreq" -o "$WORK/tokenresp" "$TOKEN_URL"
    rc=$?
    rm -f "$WORK/tokenreq"
    if [ $rc != 0 ]; then
        log "token refresh failed (curl $rc)"
        rm -f "$WORK/tokenresp"
        return 1
    fi
    tok=$(sed -n 's/.*"access_token": *"\([^"]*\)".*/\1/p' "$WORK/tokenresp" | head -n 1)
    rm -f "$WORK/tokenresp"
    if ! matches "$tok" '[A-Za-z0-9._-]+'; then
        log "token response has no valid access token"
        return 1
    fi
    printf 'Authorization: Bearer %s\n' "$tok" > "$WORK/auth"
    tok=
    HAVE_TOKEN=1
}

dbx_download() { # dbx_download <file id or path> <output file>
    run_curl -X POST -H "@$WORK/auth" -H "Dropbox-API-Arg: {\"path\": \"$1\"}" -o "$2" "$CONTENT_URL/download"
}

dbx_try_download() { # dbx_try_download <path> <output file> <label>: 0 done, 2 path/not_found, 1 other failure (logged)
    CURL_FAIL=
    run_curl -X POST -H "@$WORK/auth" -H "Dropbox-API-Arg: {\"path\": \"$1\"}" -o "$2" -w '%{http_code}' \
        "$CONTENT_URL/download" > "$WORK/http_code"
    rc=$?
    CURL_FAIL=--fail
    code=$(tr -cd '0-9' < "$WORK/http_code" 2>/dev/null)
    [ "$rc" = 0 ] && [ "$code" = 200 ] && return 0
    summary=$(sed -n 's/.*"error_summary": *"\([a-z_/.]*\)".*/\1/p' "$2" 2>/dev/null | head -n 1)
    rm -f "$2"
    [ "$rc" = 0 ] && [ "$code" = 409 ] && [ "$summary" = path/not_found/ ] && return 2
    log "$3 download failed: HTTP ${code:-none} ${summary:--}"
    return 1
}

dbx_upload() { # dbx_upload <path> <file> <add|overwrite>
    run_curl -X POST -H "@$WORK/auth" \
        -H "Dropbox-API-Arg: {\"path\": \"$1\", \"mode\": \"$3\", \"autorename\": false, \"mute\": true}" \
        -H "Content-Type: application/octet-stream" --data-binary "@$2" -o "$WORK/upload.json" "$CONTENT_URL/upload"
}

# --- content hash --------------------------------------------------------------

hex_to_octal() { # 64 hex digits -> printf octal escapes of the 32 bytes
    h=$1
    o=
    while [ -n "$h" ]; do
        p=${h%"${h#??}"}
        h=${h#??}
        o="$o\\$(printf '%03o' $((0x$p)))"
    done
    printf '%s' "$o"
}

content_hash() { # Dropbox content_hash: sha256 of the joined sha256 digests of 4 MiB blocks
    size=$(wc -c < "$1")
    blocks=$(( (size + BLOCK - 1) / BLOCK ))
    i=0
    esc=
    while [ $i -lt $blocks ]; do
        h=$(dd if="$1" bs=$BLOCK skip=$i count=1 2>/dev/null | sha256sum | cut -c1-64)
        esc="$esc$(hex_to_octal "$h")"
        i=$((i + 1))
    done
    printf "$esc" | sha256sum | cut -c1-64
}

file_size() { s=$(wc -c < "$1"); echo $((s)); }

# --- manifest and up next ------------------------------------------------------

check_manifest() { # sets MANIFEST_OK and DROP_ALLOWED; body lines go to $WORK/manifest.body
    f=$WORK/manifest.txt
    if ! printable "$f"; then
        fail manifest_refused "manifest has a byte outside printable ASCII"
        return
    fi
    header=$(head -n 1 "$f")
    if ! matches "$header" "tesseract-manifest 1 $COUNT_RE [01] $TIME_RE"; then
        fail manifest_refused "manifest header"
        return
    fi
    set -- $header
    count=$3
    sed 1d "$f" > "$WORK/manifest.body"
    body=$WORK/manifest.body
    if [ "$(grep -c '' "$body")" != "$count" ]; then
        fail manifest_refused "manifest line count"
        return
    fi
    if [ "$(grep -Evxc "$ID_RE$TAB$SIZE_RE$TAB$HASH_RE$TAB$NAME_RE" "$body")" != 0 ]; then
        fail manifest_refused "manifest line format"
        return
    fi
    if [ -n "$(cut -f1 "$body" | sort | uniq -d)" ] || [ -n "$(cut -f4 "$body" | sort | uniq -d)" ]; then
        fail manifest_refused "manifest duplicate id or name"
        return
    fi
    DROP_ALLOWED=$4
    MANIFEST_TIME=$5
    MANIFEST_OK=1
}

check_upnext() { # needs a checked manifest; names go to $WORK/upnext.body
    f=$WORK/upnext.txt
    if ! printable "$f"; then
        fail upnext_refused "up next has a byte outside printable ASCII"
        return
    fi
    header=$(head -n 1 "$f")
    if ! matches "$header" "tesseract-upnext 1 $COUNT_RE $TIME_RE"; then
        fail upnext_refused "up next header"
        return
    fi
    set -- $header
    sed 1d "$f" > "$WORK/upnext.body"
    body=$WORK/upnext.body
    if [ "$(grep -c '' "$body")" != "$3" ] \
        || [ "$(grep -Evxc "$NAME_RE" "$body")" != 0 ] \
        || [ -n "$(sort "$body" | uniq -d)" ]; then
        fail upnext_refused "up next lines"
        return
    fi
    missing=$(awk -F"$TAB" 'NR == FNR { if (FNR > 1) m[$4] = 1; next } !($1 in m) { n++ } END { print n + 0 }' "$WORK/manifest.txt" "$body")
    if [ "$missing" != 0 ]; then
        fail upnext_refused "up next name not in the manifest"
        return
    fi
    UPNEXT_OK=1
}

check_collections() { # needs a checked manifest; lines go to $WORK/collections.body
    f=$WORK/collections.txt
    if ! printable "$f"; then
        fail collections_refused "collections has a byte outside printable ASCII"
        return
    fi
    header=$(head -n 1 "$f")
    if ! matches "$header" "tesseract-collections 2 $COUNT_RE $TIME_RE"; then
        fail collections_refused "collections header"
        return
    fi
    set -- $header
    sed 1d "$f" > "$WORK/collections.body"
    body=$WORK/collections.body
    if [ "$(grep -c '' "$body")" != "$3" ] \
        || [ "$(grep -Evxc "$CID_RE$TAB(add$TAB$COLL_RE$TAB$NAME_RE|remove$TAB$COLL_RE$TAB$NAME_RE|rename$TAB$COLL_RE$TAB$COLL_RE|delete$TAB$COLL_RE$TAB-)" "$body")" != 0 ] \
        || ! awk -F"$TAB" 'NR > 1 && $1 + 0 <= p { bad = 1 } { p = $1 + 0 } END { exit bad }' "$body"; then
        fail collections_refused "collections lines"
        return
    fi
    if awk -F"$TAB" '{ print $3 } $2 == "rename" { print $4 }' "$body" | grep -iqxF "$SHELF_NAME"; then
        fail collections_refused "collections name Up next"
        return
    fi
    COLLECTIONS_OK=1
}

check_writes() { # lines go to $WORK/writes.body, the ones above the last id to $WORK/writes.todo
    f=$WORK/writes.txt
    if ! printable "$f" || [ -n "$(tail -c 1 "$f")" ]; then
        fail writes_refused "writes has a byte outside printable ASCII, or no line end"
        return
    fi
    header=$(head -n 1 "$f")
    if ! matches "$header" "tesseract-writes 1 $COUNT_RE $TIME_RE"; then
        fail writes_refused "writes header"
        return
    fi
    set -- $header
    sed 1d "$f" > "$WORK/writes.body"
    body=$WORK/writes.body
    book="$TAB$NAME_RE$TAB$LAST_READ_RE$TAB"
    # the saved positions are all of plain .epub books
    if [ "$(grep -c '' "$body")" != "$3" ] \
        || [ "$(grep -Evxc "$CID_RE$TAB(position$book$POSITION_RE$TAB$PERCENT_RE|status$book[012]$TAB-|title$book$HEX_RE$TAB(-|$HEX_RE))" "$body")" != 0 ] \
        || ! awk -F"$TAB" -v p="$POSITION_MAX" -v t="$TITLE_MAX" '
            $1 + 0 <= last { bad = 1 } { last = $1 + 0 }
            $2 == "position" && ($3 !~ /\.epub$/ || $3 ~ /\.kepub\.epub$/ || length($5) > 2 * p) { bad = 1 }
            $2 == "title" && (length($5) > 2 * t || length($6) > 2 * t) { bad = 1 }
            END { exit bad }' "$body"; then
        fail writes_refused "writes lines"
        return
    fi
    awk -F"$TAB" -v last="$WRITES_LAST" '$1 + 0 > last + 0' "$body" > "$WORK/writes.todo"
    WRITES_OK=1
}

# --- state ---------------------------------------------------------------------

load_state() { # keeps only valid lines: the state file is on FAT and can be edited
    if [ -f "$STATE" ] && ! printable "$STATE"; then
        log "state file refused: a byte outside printable ASCII; local books are hashed"
        : > "$WORK/state"
    elif [ -f "$STATE" ]; then
        grep -Ex "$ID_RE$TAB$HASH_RE$TAB$NAME_RE" "$STATE" > "$WORK/state"
    else
        log "no state file: local books are hashed"
        : > "$WORK/state"
    fi
}

state_hash() { awk -F"$TAB" -v n="$1" '$3 == n { h = $2 } END { print h }' "$WORK/state"; }

state_set() { # state_set <id> <hash> <name>
    awk -F"$TAB" -v n="$3" '$3 != n' "$WORK/state" > "$WORK/state.new"
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$WORK/state.new"
    mv -f "$WORK/state.new" "$WORK/state"
}

state_drop() { # state_drop <name>
    awk -F"$TAB" -v n="$1" '$3 != n' "$WORK/state" > "$WORK/state.new"
    mv -f "$WORK/state.new" "$WORK/state"
}

save_state() {
    [ -f "$STATE" ] && cmp -s "$WORK/state" "$STATE" && return
    guard
    cp "$WORK/state" "$HOME_DIR/state.tmp" && mv -f "$HOME_DIR/state.tmp" "$STATE"
    flush
}

shelf_id() { # UUID-shaped id derived from the shelf name
    printf 'tesseract-shelf %s' "$1" | sha256sum | cut -c1-32 \
        | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)/\1-\2-\3-\4-/'
}

load_ids() { # load_ids <collections|writes>: sets LAST_ID. The files are on FAT and can be edited: a bad last id counts as 0, bad skip lines are dropped
    LAST_ID=0
    if [ -f "$HOME_DIR/$1.last" ] && printable "$HOME_DIR/$1.last"; then
        v=$(head -n 1 "$HOME_DIR/$1.last")
        matches "$v" "$CID_RE" && LAST_ID=$v
    fi
    : > "$WORK/$1.skipped"
    if [ -f "$HOME_DIR/$1.skipped" ] && printable "$HOME_DIR/$1.skipped"; then
        grep -Ex "$CID_RE" "$HOME_DIR/$1.skipped" | sort -nu | tail -n 50 > "$WORK/$1.skipped"
    fi
}

save_ids() { # save_ids <collections|writes> <file of new skipped ids> <last id>: skips first, so a stop between the two loses no skip
    if [ -s "$2" ]; then
        cat "$WORK/$1.skipped" "$2" | sort -nu | tail -n 50 > "$WORK/$1.skipped.new"
        guard
        cp "$WORK/$1.skipped.new" "$HOME_DIR/$1.skipped.tmp" \
            && mv -f "$HOME_DIR/$1.skipped.tmp" "$HOME_DIR/$1.skipped"
        flush
        mv -f "$WORK/$1.skipped.new" "$WORK/$1.skipped"
    fi
    guard
    echo "$3" > "$HOME_DIR/$1.last.tmp" && mv -f "$HOME_DIR/$1.last.tmp" "$HOME_DIR/$1.last"
    flush
    case $1 in collections) COLL_LAST=$3 ;; writes) WRITES_LAST=$3 ;; esac
}

note_reload() { # call before each change that Nickel must read, and make no change when it is false: then a stop or an open book delays the reload and does not lose it
    [ -e "$RELOAD_PENDING" ] && return
    guard
    # not ":": a failed redirection of a special builtin ends the shell
    if ! true > "$RELOAD_PENDING"; then
        fail reload_note_failed "note of the reload"
        return 1
    fi
    flush
}

# --- steps ---------------------------------------------------------------------

starts_soon() { # true when a change that waits gives the book progress
    [ "$WRITES_OK" = 1 ] && awk -F"$TAB" -v n="$1" '
        $3 == n && ($2 == "position" || $2 == "status" && $5 != "0") { f = 1 } END { exit !f }' "$WORK/writes.todo"
}

has_progress() { # true when the database shows progress, or when the query fails
    n=$("$SQLITE" -safe -readonly "$DB" ".timeout 5000" \
        "select count(*) from content where ContentID = 'file://$DEVICE_BOOKS/$(sqlq "$1")' and ContentType = 6 and (ReadStatus > 0 or ___PercentRead > 0);" \
        </dev/null 2>>"$LOG") || return 0
    [ "$n" != 0 ]
}

copy_database() {
    copy=$WORK/kobo.sqlite
    if ! "$SQLITE" "$DB" ".timeout 5000" ".backup \"$copy\"" </dev/null >>"$LOG" 2>&1; then
        fail copy_failed "database backup"
        return
    fi
    # The reduced copy has the same shape as the copy that the Pi writes (reduce_copy in bot/kobo.py).
    # pragma_table_info as a table function needs SQLite 3.16; the package sqlite3 is 3.50.4.
    if ! reduce=$("$SQLITE" -safe "$copy" "
select 'drop view \"'||replace(name,'\"','\"\"')||'\";' from sqlite_schema where type='view';
select 'drop trigger \"'||replace(name,'\"','\"\"')||'\";' from sqlite_schema where type='trigger';
select 'drop table \"'||replace(name,'\"','\"\"')||'\";' from sqlite_schema where type='table'
    and lower(name) not in ('content','bookmark','shelf','shelfcontent','dbversion') and name not like 'sqlite\_%' escape '\';
select 'update content set \"'||replace(name,'\"','\"\"')||'\"='||case when \"notnull\" then '''''' else 'null' end||';'
    from pragma_table_info('content') where name in ('___UserID','AnnotationsSyncToken','DownloadUrl');
select 'update Bookmark set \"'||replace(name,'\"','\"\"')||'\"='||case when \"notnull\" then '''''' else 'null' end||';'
    from pragma_table_info('Bookmark') where name='UserID';" </dev/null 2>>"$LOG"); then
        fail copy_failed "account data list"
        return
    fi
    if ! "$SQLITE" "$copy" "$reduce
vacuum;" </dev/null >>"$LOG" 2>&1; then
        fail copy_failed "account data removal"
        return
    fi
    raw=$(sha256sum < "$copy" | cut -c1-64)
    last_raw=
    last_gz=
    [ -f "$DBHASH" ] && read -r last_raw last_gz < "$DBHASH"
    if [ "$raw" = "$last_raw" ] && matches "$last_gz" "$HASH_RE"; then
        log "database copy unchanged"
        DB_SHA=$last_gz
        COPY_OK=1
        return
    fi
    gzip -c "$copy" > "$copy.gz"
    gz=$(sha256sum < "$copy.gz" | cut -c1-64)
    if ! dbx_upload "/sync/db/$(date -u +%Y%m%dT%H%M%SZ).sqlite.gz" "$copy.gz" add; then
        fail upload_failed "database copy upload"
        return
    fi
    log "database copy uploaded"
    DB_SHA=$gz
    COPY_OK=1
    guard
    echo "$raw $gz" > "$DBHASH.tmp" && mv -f "$DBHASH.tmp" "$DBHASH"
    flush
}

network_lost() { # network_lost <curl exit code>: true for no DNS or no connection, or when the ping fails too
    [ "$1" = 6 ] || [ "$1" = 7 ] || ! ping -c 1 -w 3 aws.amazon.com >/dev/null 2>&1
}

download_book() { # download_book <id> <size> <hash> <name>: 0 done, 2 network lost, 1 other failure
    part=$DLTMP/$4.part
    guard
    dbx_download "$1" "$part"
    rc=$?
    if [ $rc != 0 ]; then
        rm -f "$part"
        if network_lost $rc; then
            fail download_failed "book download, network lost (curl $rc): downloads stopped"
            return 2
        fi
        fail download_failed "book download"
        return 1
    fi
    if [ "$(file_size "$part")" != "$2" ] || [ "$(content_hash "$part")" != "$3" ]; then
        rm -f "$part"
        fail hash_mismatch "book size or content hash"
        return 1
    fi
    if ! note_reload; then
        rm -f "$part"
        return 1
    fi
    guard
    mv -f "$part" "$BOOKS/$4"
    flush
    DOWNLOADED=$((DOWNLOADED + 1))
}

sync_books() {
    while IFS="$TAB" read -r id size hash name; do
        if ! matches "$id" "$ID_RE" || ! matches "$size" "$SIZE_RE" \
            || ! matches "$hash" "$HASH_RE" || ! matches "$name" "$NAME_RE"; then
            fail manifest_refused "manifest line after read"
            continue
        fi
        local_file=$BOOKS/$name
        cur=$(state_hash "$name")
        if [ -z "$cur" ] && [ -f "$local_file" ]; then
            cur=$(content_hash "$local_file")
            state_set "$id" "$cur" "$name"
        fi
        if [ -f "$local_file" ]; then
            if [ "$cur" = "$hash" ]; then
                state_set "$id" "$hash" "$name"
                continue
            fi
            if has_progress "$name" || starts_soon "$name"; then
                log "started book kept: content changed in Dropbox"
                KEPT=$((KEPT + 1))
                continue
            fi
        fi
        download_book "$id" "$size" "$hash" "$name"
        case $? in
            0) state_set "$id" "$hash" "$name" ;;
            2) break ;;
        esac
    done < "$WORK/manifest.body"
    save_state
}

delete_dropped() {
    awk -F"$TAB" 'NR == FNR { if (FNR > 1) m[$4] = 1; next } !($3 in m) { print $3 }' \
        "$WORK/manifest.txt" "$WORK/state" > "$WORK/dropped"
    used=0
    if [ -f "$DROPS" ]; then
        read -r drop_time drop_count < "$DROPS"
        [ "$drop_time" = "$MANIFEST_TIME" ] && matches "$drop_count" '[0-9]+' && used=$drop_count
    fi
    while read -r name; do
        matches "$name" "$NAME_RE" || continue
        if [ -f "$BOOKS/$name" ]; then
            if [ "$DROP_ALLOWED" != 1 ] && [ $((used + DELETED)) -ge $MAX_DROPS ]; then
                fail drop_capped "more than $MAX_DROPS drops for this manifest without drop-allowed"
                break
            fi
            note_reload || break
            guard
            rm -f "$BOOKS/$name"
            DELETED=$((DELETED + 1))
            # the count is on storage before the next delete, so a stop keeps it
            echo "$MANIFEST_TIME $((used + DELETED))" > "$DROPS.tmp" && mv -f "$DROPS.tmp" "$DROPS"
            flush
        fi
        state_drop "$name"
    done < "$WORK/dropped"
    save_state
}

shelf_plan() { # shelf_plan <name> <id> <file of local names>: adds SQL to $WORK/shelves.sql when the shelf differs
    awk -F"$TAB" 'NR == FNR { s[$3] = 1; next } ($1 in s) { print }' "$WORK/state" "$3" \
        | while read -r bk; do
            matches "$bk" "$NAME_RE" && [ -f "$BOOKS/$bk" ] && echo "file://$DEVICE_BOOKS/$bk"
        done \
        | LC_ALL=C sort > "$WORK/want"
    sn=$(sqlq "$1")
    si=$(sqlq "$2")
    if ! "$SQLITE" -safe -readonly "$DB" ".timeout 5000" \
        "select ContentId from ShelfContent where ShelfName = '$sn' and _IsDeleted = 'false';" \
        </dev/null > "$WORK/have.raw" 2>>"$LOG" \
        || ! shelf=$("$SQLITE" -safe -readonly "$DB" ".timeout 5000" \
        "select count(*) from Shelf where Id = '$si' and _IsDeleted = 'false';" </dev/null 2>>"$LOG"); then
        fail collection_failed "collection read"
        return 1
    fi
    LC_ALL=C sort "$WORK/have.raw" > "$WORK/have"
    [ "$shelf" = 1 ] && cmp -s "$WORK/want" "$WORK/have" && return 0
    list=$(sed "s/'/''/g; s/.*/'&'/" "$WORK/want" | tr '\n' ',' | sed 's/,$//')
    {
        echo "update Shelf set Name = '$sn', InternalName = '$sn', LastModified = '$t', _IsDeleted = 'false', _IsVisible = 'true' where Id = '$si';
insert into Shelf(CreationDate, Id, InternalName, LastModified, Name, Type, _IsDeleted, _IsVisible, _IsSynced)
  select '$t', '$si', '$sn', '$t', '$sn', 'UserTag', 'false', 'true', 'false'
  where not exists (select 1 from Shelf where Id = '$si');
update ShelfContent set _IsDeleted = 'true', DateModified = '$t'
  where ShelfName = '$sn' and _IsDeleted = 'false' and ContentId not in ($list);"
        while read -r cid; do
            cid=$(sqlq "$cid")
            echo "update ShelfContent set _IsDeleted = 'false', DateModified = '$t' where ShelfName = '$sn' and ContentId = '$cid';
insert into ShelfContent(ShelfName, ContentId, DateModified, _IsDeleted, _IsSynced)
  select '$sn', '$cid', '$t', 'false', 'false'
  where not exists (select 1 from ShelfContent where ShelfName = '$sn' and ContentId = '$cid');"
        done < "$WORK/want"
    } >> "$WORK/shelves.sql"
}

collections_plan() { # SQL of each change above the last id goes to $WORK/collections.sql; sets COLL_NEW_LAST
    : > "$WORK/collections.sql"
    awk -F"$TAB" -v last="$COLL_LAST" '$1 + 0 > last + 0' "$WORK/collections.body" > "$WORK/collections.todo"
    [ -s "$WORK/collections.todo" ] || return 0
    while IFS="$TAB" read -r id op name arg; do
        case $op in add|remove) re=$NAME_RE ;; rename) re=$COLL_RE ;; delete) re=- ;; *) re= ;; esac
        if ! matches "$id" "$CID_RE" || ! matches "$name" "$COLL_RE" || [ -z "$re" ] || ! matches "$arg" "$re" \
            || printf '%s\n%s\n' "$name" "$arg" | grep -iqxF "$SHELF_NAME"; then
            fail collections_refused "collections line after read"
            : > "$WORK/collections.sql"
            return 0
        fi
        qi=$(sqlq "$id")
        sn=$(sqlq "$name")
        qa=$(sqlq "$arg")
        # the live user shelf of the name in any case, as Nickel shows it; the exact name first
        # a shelf made on the Kobo has Type NULL; `other` does not match it, because NULL <> 'UserTag' is not true
        sid="(select Id from Shelf where lower(Name) = lower('$sn') and _IsDeleted = 'false' and coalesce(Type, 'UserTag') = 'UserTag' order by Name = '$sn' desc, Id limit 1)"
        sname="(select Name from Shelf where Id = $sid)"
        go="not exists (select 1 from temp.skip where id = '$qi')"
        other="exists (select 1 from Shelf where lower(Name) = lower('$sn') and _IsDeleted = 'false' and Type <> 'UserTag')"
        case $op in
            add)
                if ! awk -F"$TAB" -v n="$arg" '$3 == n { f = 1 } END { exit !f }' "$WORK/state" || [ ! -f "$BOOKS/$arg" ]; then
                    log "collections change $id skipped: book not on the Kobo"
                    echo "insert or ignore into temp.skip values('$qi');"
                    continue
                fi
                cid=$(sqlq "file://$DEVICE_BOOKS/$arg")
                echo "insert or ignore into temp.skip select '$qi' where $other;"
                # a renamed shelf can hold the derived id: then derive it from the name and the change id
                for si in "$(shelf_id "$name")" "$(shelf_id "$name $id")"; do
                    si=$(sqlq "$si")
                    echo "update Shelf set Name = '$sn', InternalName = '$sn', LastModified = '$t', _IsDeleted = 'false', _IsVisible = 'true'
  where Id = '$si' and _IsDeleted <> 'false' and $sid is null and $go;
insert into Shelf(CreationDate, Id, InternalName, LastModified, Name, Type, _IsDeleted, _IsVisible, _IsSynced)
  select '$t', '$si', '$sn', '$t', '$sn', 'UserTag', 'false', 'true', 'false'
  where not exists (select 1 from Shelf where Id = '$si') and $sid is null and $go;"
                done
                echo "insert or ignore into temp.skip select '$qi' where $sid is null;
update Shelf set LastModified = '$t' where Id = $sid and $go
  and not exists (select 1 from ShelfContent where ShelfName = $sname and ContentId = '$cid' and _IsDeleted = 'false');
update ShelfContent set _IsDeleted = 'false', DateModified = '$t'
  where ShelfName = $sname and ContentId = '$cid' and _IsDeleted <> 'false' and $go;
insert into ShelfContent(ShelfName, ContentId, DateModified, _IsDeleted, _IsSynced)
  select $sname, '$cid', '$t', 'false', 'false'
  where $sid is not null and not exists (select 1 from ShelfContent where ShelfName = $sname and ContentId = '$cid') and $go;" ;;
            remove)
                cid=$(sqlq "file://$DEVICE_BOOKS/$arg")
                echo "insert or ignore into temp.skip select '$qi' where $sid is null and $other;
update Shelf set LastModified = '$t' where Id = $sid
  and exists (select 1 from ShelfContent where ShelfName = $sname and ContentId = '$cid' and _IsDeleted = 'false');
update ShelfContent set _IsDeleted = 'true', DateModified = '$t'
  where ShelfName = $sname and ContentId = '$cid' and _IsDeleted = 'false';" ;;
            rename)
                # two live shelves of one exact name share their rows: a rename of one would empty the other
                # a shelf made on the Kobo also takes the new name as its Id, but not an Id that a row has
                # rows of a deleted shelf of the new name can hold a ContentId: reuse them, the key is (ShelfName, ContentId)
                moved="ShelfName = $sname and ShelfName <> '$qa'"
                echo "insert or ignore into temp.skip select '$qi' where $sid is null and $other;
insert or ignore into temp.skip select '$qi' where $sid is not null
  and exists (select 1 from Shelf where lower(Name) = lower('$qa') and lower(Name) <> lower('$sn') and _IsDeleted = 'false');
insert or ignore into temp.skip select '$qi' where $sname <> '$qa'
  and exists (select 1 from Shelf where Name = $sname and Id <> $sid and _IsDeleted = 'false');
update ShelfContent set _IsDeleted = 'false', DateModified = '$t' where ShelfName = '$qa' and _IsDeleted <> 'false'
  and ContentId in (select ContentId from ShelfContent where $moved and _IsDeleted = 'false') and $go;
update ShelfContent set _IsDeleted = 'true', DateModified = '$t' where $moved and _IsDeleted = 'false'
  and ContentId in (select ContentId from ShelfContent where ShelfName = '$qa') and $go;
update ShelfContent set ShelfName = '$qa', DateModified = '$t' where $moved
  and ContentId not in (select ContentId from ShelfContent where ShelfName = '$qa') and $go;
update Shelf set Name = '$qa', InternalName = '$qa', LastModified = '$t',
  Id = case when Id = Name and not exists (select 1 from Shelf where Id = '$qa') then '$qa' else Id end
  where Id = $sid and Name <> '$qa' and $go;" ;;
            delete)
                # rows stay when another live shelf has the exact name
                echo "insert or ignore into temp.skip select '$qi' where $sid is null and $other;
update ShelfContent set _IsDeleted = 'true', DateModified = '$t' where ShelfName = $sname and _IsDeleted = 'false'
  and not exists (select 1 from Shelf where Name = $sname and Id <> $sid and _IsDeleted = 'false');
update Shelf set _IsDeleted = 'true', LastModified = '$t' where Id = $sid;" ;;
        esac
    done < "$WORK/collections.todo" > "$WORK/collections.sql"
    COLL_NEW_LAST=$(tail -n 1 "$WORK/collections.todo" | cut -f1)
}

write_shelves() { # Up next and the collection changes, in one transaction, only when there is something to write
    t=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    : > "$WORK/shelves.sql"
    if [ "$UPNEXT_OK" = 1 ]; then
        shelf_plan "$SHELF_NAME" "$SHELF_ID" "$WORK/upnext.body" || return
    fi
    if [ "$COLLECTIONS_OK" = 1 ]; then
        collections_plan
        cat "$WORK/collections.sql" >> "$WORK/shelves.sql"
    fi
    if [ ! -s "$WORK/shelves.sql" ]; then
        log "collection unchanged"
        return
    fi
    apply_changes collection collections "$WORK/shelves.sql" "$COLL_NEW_LAST"
}

writes_plan() { # SQL of each change above the last id goes to $WORK/writes.sql; sets WRITES_NEW_LAST
    while IFS="$TAB" read -r id op name last_read a b; do
        if ! matches "$id" "$CID_RE" || ! matches "$name" "$NAME_RE" || ! matches "$last_read" "$LAST_READ_RE" \
            || ! matches "$a" "([012]|$HEX_RE)" || ! matches "$b" "(-|$PERCENT_RE|$HEX_RE)"; then
            fail writes_refused "writes line after read"
            return 1
        fi
        if ! awk -F"$TAB" -v n="$name" '$3 == n { f = 1 } END { exit !f }' "$WORK/state" || [ ! -f "$BOOKS/$name" ]; then
            log "writes change $id skipped: book not on the Kobo"
            echo "insert or ignore into temp.skip values($id);"
            continue
        fi
        [ "$last_read" = - ] && last_read=
        # another read time means that the user opened the book after the copy that the change comes from
        row="ContentID = 'file://$DEVICE_BOOKS/$(sqlq "$name")' and ContentType = 6 and coalesce(DateLastRead, '') = '$last_read'"
        case $op in
            position) set="ChapterIDBookmarked = cast(x'$a' as text), ___PercentRead = $b, ReadStatus = 1" ;;
            status)
                set="ReadStatus = $a"
                [ "$a" = 0 ] && set="$set, ___PercentRead = 0, ChapterIDBookmarked = null" ;;
            title)
                author=null
                [ "$b" = - ] || author="cast(x'$b' as text)"
                set="Title = cast(x'$a' as text), Attribution = $author" ;;
        esac
        echo "insert or ignore into temp.skip select $id where not exists (select 1 from content where $row);
update content set $set where $row;"
    done < "$WORK/writes.todo" > "$WORK/writes.sql"
    WRITES_NEW_LAST=$(tail -n 1 "$WORK/writes.todo" | cut -f1)
}

write_books() { # the position, status and title changes, in one transaction
    [ -s "$WORK/writes.todo" ] || return
    writes_plan && apply_changes writes writes "$WORK/writes.sql" "$WRITES_NEW_LAST"
}

apply_changes() { # apply_changes <result prefix> <collections|writes> <SQL file> <last id, or empty>
    {
        echo ".timeout 5000"
        echo "begin immediate;"
        echo "create temp table skip(id integer primary key);"
        cat "$3"
        echo "commit;"
        echo "select 'skip ' || id from temp.skip order by id;"
        echo "select 'changes ' || (total_changes() - (select count(*) from temp.skip));"
    } > "$WORK/changes.run"
    noted=0
    [ -e "$RELOAD_PENDING" ] && noted=1
    note_reload || return
    # after the flush of the note, which can take long
    if ! no_open_book "$1 write"; then
        [ $noted = 0 ] && guard && rm -f "$RELOAD_PENDING"
        return
    fi
    # a stop between the commit and the saved ids would apply the changes again, and a sequence of
    # changes that match shelves by name is not idempotent: hold the stop signal until the ids are saved
    STOP_PENDING=
    trap 'STOP_PENDING=TERM' TERM
    trap 'STOP_PENDING=INT' INT
    guard
    # the SQL goes on stdin: a run with many rows is longer than one argv string may be
    if ! "$SQLITE" -safe -bail "$DB" < "$WORK/changes.run" > "$WORK/changes.out" 2>>"$LOG"; then
        # the note stays: the error can come after the commit
        flush
        fail "$1_failed" "$1 write"
        stop_traps
        [ -n "$STOP_PENDING" ] && on_stop "signal $STOP_PENDING"
        return
    fi
    flush
    if [ -n "$4" ]; then
        sed -n 's/^skip //p' "$WORK/changes.out" > "$WORK/skipped.ids"
        save_ids "$2" "$WORK/skipped.ids" "$4"
    fi
    if [ $noted = 0 ] && ! grep -q '^changes [1-9]' "$WORK/changes.out"; then
        guard
        rm -f "$RELOAD_PENDING"
    fi
    stop_traps
    [ -n "$STOP_PENDING" ] && on_stop "signal $STOP_PENDING"
    check=$("$SQLITE" -safe -readonly "$DB" ".timeout 5000" "pragma integrity_check;" </dev/null 2>>"$LOG")
    if [ "$check" != ok ]; then
        fail "$1_failed" "integrity check after the $1 write"
        return
    fi
    log "$1 written"
}

no_open_book() { # no_open_book <step>. Nickel keeps its own values of an open book, and a reload closes the book: an unknown answer counts as open
    view=$("$QNDB" -m ndbCurrentView </dev/null 2>>"$LOG") || view=
    matches "$view" "$CLOSED_VIEW_RE" && return 0
    log "$1 waits: a book can be open (view ${view:--})"
    return 1
}

rescan() {
    if [ -x "$QNDB" ]; then
        no_open_book "reload" || return
        if "$QNDB" -m pfmRescanBooksFull </dev/null >>"$LOG" 2>&1; then
            guard
            rm -f "$RELOAD_PENDING"
            flush
        else
            log "qndb rescan failed"
        fi
    else
        log "qndb not found: no rescan"
    fi
}

toast() { # toast <ms> <text>; the log may be gone at exit, so the output goes nowhere
    [ -x "$QNDB" ] && "$QNDB" -m mwcToast "$1" "$2" </dev/null >/dev/null 2>&1
}

upload_status() {
    {
        echo "tesseract-status 2"
        echo "time=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "result=$RESULT"
        echo "downloaded=$DOWNLOADED"
        echo "deleted=$DELETED"
        echo "kept_started=$KEPT"
        echo "db_sha256=$DB_SHA"
        echo "collections_last=$COLL_LAST"
        skipped=$(tr '\n' ',' < "$WORK/collections.skipped" 2>/dev/null | sed 's/,$//')
        echo "collections_skipped=${skipped:--}"
        echo "writes_last=$WRITES_LAST"
        skipped=$(tr '\n' ',' < "$WORK/writes.skipped" 2>/dev/null | sed 's/,$//')
        echo "writes_skipped=${skipped:--}"
    } > "$WORK/status.txt"
    dbx_upload /sync/status.txt "$WORK/status.txt" overwrite || log "status upload failed"
}

keep_log() {
    guard
    mkdir -p "$LOGDIR"
    cp "$LOG" "$LOGDIR/$(date -u +%Y%m%dT%H%M%SZ).log"
    ls -1 "$LOGDIR" | grep -E '^[0-9]{8}T[0-9]{6}Z\.log$' | sort -r | tail -n +6 | while read -r f; do
        rm -f "$LOGDIR/$f"
    done
    flush
    rm -f "$LOG"
}

# --- main ----------------------------------------------------------------------

mkdir -p "$TMP"
trap cleanup EXIT
stop_traps

# 1. lock
if ! take_lock; then
    rm -f "$LOG"
    exit 0
fi
log "start"

# 2. USB guard
if ! onboard_rw; then
    log "/mnt/onboard is not mounted read-write: exit"
    exit 0
fi
if [ -x "$QNDB" ]; then
    toast 3000 "sync started"
    TOASTED=1
else
    log "qndb not found: no toast"
fi
start_watcher
mkdir "$WORK" || { RESULT=work_dir_failed; exit 1; }
load_ids collections
COLL_LAST=$LAST_ID
load_ids writes
WRITES_LAST=$LAST_ID

# 3. network
i=0
until ping -c 1 -w 3 aws.amazon.com >/dev/null 2>&1; do
    i=$((i + 1))
    if [ $i -gt 60 ]; then
        log "no network: exit"
        RESULT=no_network
        exit 1
    fi
    sleep 1
done

# 4. token
if [ ! -f "$CONFIG" ]; then
    guard
    mkdir -p "$HOME_DIR"
    cp "$PKG/config.tmpl" "$CONFIG"
    flush
    log "config template written: fill in the Dropbox keys"
    RESULT=config_missing
    exit 0
fi
get_token || { RESULT=token_failed; exit 1; }

# 5. manifest and up next
if dbx_download /sync/manifest.txt "$WORK/manifest.txt"; then
    check_manifest
else
    fail manifest_missing "manifest download"
fi
if [ "$MANIFEST_OK" = 1 ]; then
    if dbx_download /sync/upnext.txt "$WORK/upnext.txt"; then
        check_upnext
    else
        fail upnext_missing "up next download"
    fi
    # the Pi writes this file only once it knows the categories: no file is no failure
    dbx_try_download /sync/collections.txt "$WORK/collections.txt" collections
    case $? in
        0) check_collections ;;
        2) log "no collections file: category shelves skipped" ;;
        *) log "category shelves skipped" ;;
    esac
    # the bot writes this file only once it has a change for a book: no file is no failure
    dbx_try_download /sync/kobo-writes.txt "$WORK/writes.txt" writes && check_writes
fi

# 6. database copy
copy_database

if [ "$MANIFEST_OK" = 1 ]; then
    guard
    mkdir -p "$BOOKS" "$DLTMP"
    rm -f "$DLTMP"/*.part
    load_state
    # 7. downloads
    sync_books
    # 8. deletes
    if [ "$COPY_OK" = 1 ]; then
        delete_dropped
    else
        log "no delete: the database copy is not saved"
    fi
    # 9. Up next, the category shelves and the changes of the books
    if [ "$UPNEXT_OK" = 1 ] || [ "$COLLECTIONS_OK" = 1 ]; then
        write_shelves
    fi
    # last, so that little time is left to open a book before the reload
    [ "$WRITES_OK" = 1 ] && write_books
fi

# 10. rescan, also the one that an earlier run left
[ -e "$RELOAD_PENDING" ] && rescan

# 11. status and log
upload_status
log "done: $RESULT"
keep_log
exit 0
