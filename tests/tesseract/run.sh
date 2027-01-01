#!/bin/sh
# Tests of the Tesseract sync on a fake root. No network, no Dropbox, no Kobo.
# Usage: sh tests/tesseract/run.sh [test name ...]
# TEST_SH is the shell that runs the scripts under test (CI: "busybox sh").
# SYNC_SH and USB_SH override the scripts under test (used to break them on purpose).
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TEST_SH=${TEST_SH:-sh}
SYNC_SH=${SYNC_SH:-$REPO/src/usr/local/tesseract/sync.sh}
USB_SH=${USB_SH:-$REPO/src/usr/local/tesseract/udev_usb.sh}
BASE=$(mktemp -d "${TMPDIR:-/tmp}/tesseract-test.XXXXXX")
TAB=$(printf '\t')
REFRESH=FAKErefreshTOKEN0123456789abcdefXYZ
APPKEY=fakeappkey42
ACCESS=sl.FAKEaccessTOKEN-9876543210_zyx
KOBO_TOKEN=FAKEkoboAUTHtoken5555
PASS=0
FAIL=0
FAILED=

# --- helpers -----------------------------------------------------------------

ok() {
    if [ "$1" = 0 ]; then return 0; fi
    echo "    FAIL: $2"
    CASE_FAIL=1
}
check() { # check <description> <command...>
    d=$1; shift
    "$@"; ok $? "$d"
}
dropbox_hash() { # independent content_hash: sha256 of joined sha256 of 4 MiB blocks
    python3 -c '
import hashlib, sys
d = open(sys.argv[1], "rb").read()
b = b"".join(hashlib.sha256(d[i:i + 4194304]).digest() for i in range(0, len(d), 4194304))
print(hashlib.sha256(b).hexdigest())' "$1"
}
fsize() { wc -c < "$1" | tr -d ' '; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

setup() {
    T=$BASE/$1
    R=$T/root
    D=$T/dbx
    mkdir -p "$R/proc" "$R/tmp" "$R/usr/bin" "$R/usr/local/tesseract" "$R/usr/local/kobocloud" \
        "$R/mnt/onboard/.adds/tesseract" "$R/mnt/onboard/.kobo" "$R/mnt/onboard/tesseract" \
        "$D/files/sync" "$D/ids" "$T/bin" "$T/books"
    echo "/dev/mmcblk0p3 /mnt/onboard vfat rw,noatime,nodiratime 0 0" > "$R/proc/mounts"
    ln -s "$(command -v sqlite3)" "$R/usr/local/tesseract/sqlite3"
    cp "$REPO/src/usr/local/tesseract/config.tmpl" "$R/usr/local/tesseract/config.tmpl" 2>/dev/null
    cp "$HERE/fakes/curl" "$R/usr/local/kobocloud/curl"
    ln -s "$HERE/fixtures" "$D/fixtures"
    : > "$R/usr/local/kobocloud/ca-bundle.crt"
    cp "$HERE/fakes/qndb" "$R/usr/bin/qndb"
    ln -s "$HERE/fakes/ping" "$T/bin/ping"
    ln -s "$HERE/fakes/sync" "$T/bin/sync"
    mkdir -p "$T/bbgrep"
    ln -s "$HERE/fakes/grep-cstring" "$T/bbgrep/grep"
    printf 'DROPBOX_APP_KEY=%s\nDROPBOX_REFRESH_TOKEN=%s\n' "$APPKEY" "$REFRESH" > "$R/mnt/onboard/.adds/tesseract/config"
    echo "$REFRESH" > "$D/refresh"
    echo "$APPKEY" > "$D/appkey"
    echo "$ACCESS" > "$D/token"
    make_db
    MANIFEST_LINES=
}

make_db() {
    sqlite3 "$R/mnt/onboard/.kobo/KoboReader.sqlite" "
create table content(ContentID TEXT NOT NULL, ContentType TEXT NOT NULL, Title TEXT, ReadStatus INT, ___PercentRead INTEGER, Attribution TEXT, ChapterIDBookmarked TEXT, DateLastRead TEXT, PRIMARY KEY(ContentID, ContentType));
create table user(UserID TEXT NOT NULL, UserKey TEXT NOT NULL, UserDisplayName TEXT, UserEmail TEXT, AuthToken TEXT, RefreshToken TEXT, PRIMARY KEY(UserID));
create table Shelf(CreationDate TEXT, Id TEXT, InternalName TEXT, LastModified TEXT, Name TEXT, Type TEXT, _IsDeleted BOOL, _IsVisible BOOL, _IsSynced BOOL, PRIMARY KEY(Id));
create table ShelfContent(ShelfName TEXT, ContentId TEXT, DateModified TEXT, _IsDeleted BOOL, _IsSynced BOOL, PRIMARY KEY(ShelfName, ContentId));
insert into user values('u1','k1','reader','reader@example.invalid','$KOBO_TOKEN','$KOBO_TOKEN');
insert into Shelf values('2026-01-01T00:00:00Z','other-shelf','Other','2026-01-01T00:00:00Z','Other','UserTag','false','true','true');
insert into ShelfContent values('Other','file:///mnt/onboard/tesseract/keep-me.epub','2026-01-01T00:00:00Z','false','true');"
}

sql() { sqlite3 "$R/mnt/onboard/.kobo/KoboReader.sqlite" "$1"; }

book() { # book <id> <name> <size> : a remote book; prints nothing, adds a manifest line
    if [ "$3" = 0 ]; then : > "$T/books/$2"; else head -c "$3" /dev/urandom > "$T/books/$2"; fi
    cp "$T/books/$2" "$D/ids/${1#id:}"
    MANIFEST_LINES="$MANIFEST_LINES$1$TAB$3$TAB$(dropbox_hash "$T/books/$2")$TAB$2
"
}
manifest() { # manifest [drop-allowed]: writes the manifest from the book lines
    n=$(printf '%s' "$MANIFEST_LINES" | grep -c '')
    { echo "tesseract-manifest 1 $n ${1:-0} $(now_iso)"; printf '%s' "$MANIFEST_LINES"; } > "$D/files/sync/manifest.txt"
}
upnext() { # upnext <name...>
    { echo "tesseract-upnext 1 $# $(now_iso)"; for n in "$@"; do echo "$n"; done; } > "$D/files/sync/upnext.txt"
}
collections() { # collections <"id<TAB>op<TAB>shelf<TAB>arg"...>
    { echo "tesseract-collections 2 $# $(now_iso)"; for n in "$@"; do echo "$n"; done; } > "$D/files/sync/collections.txt"
}
ch() { printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4"; } # ch <id> <op> <shelf> <arg>: one change line
shelf_uuid() { # independent shelf id: the first 32 hex digits of sha256("tesseract-shelf " + name), UUID-shaped
    python3 -c '
import hashlib, sys
h = hashlib.sha256(("tesseract-shelf " + sys.argv[1]).encode()).hexdigest()[:32]
print("-".join((h[:8], h[8:12], h[12:16], h[16:20], h[20:])))' "$1"
}
live_books() { # live_books <shelf name>: live ContentIds of the shelf, space-separated
    sql "select ContentId from ShelfContent where ShelfName='$1' and _IsDeleted='false' order by 1" | tr '\n' ' '
}
LAST_FILE=mnt/onboard/.adds/tesseract/collections.last
SKIP_FILE=mnt/onboard/.adds/tesseract/collections.skipped
modified() { sql "select LastModified from Shelf where Name='$1'"; } # modified <shelf name>
local_book() { # local_book <id> <name>: the Kobo already has the remote book, and the state lists it
    cp "$T/books/$2" "$R/mnt/onboard/tesseract/$2"
    printf '%s\t%s\t%s\n' "$1" "$(dropbox_hash "$T/books/$2")" "$2" >> "$R/mnt/onboard/.adds/tesseract/state"
}

run_sync() {
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bin:$PATH $TEST_SH "$SYNC_SH" > "$T/stdout" 2>&1
}
status() { # status <key>: value from the uploaded status.txt
    sed -n "s/^$1=//p" "$D/files/sync/status.txt" 2>/dev/null
}
downloads() { grep -c '"path": "id:' "$D/argv.log" 2>/dev/null; }
db_uploads() { ls "$D/files/sync/db" 2>/dev/null | grep -c ''; }

# --- tests -------------------------------------------------------------------

test_status_format() {
    book id:aaa1 first-book.epub 1000; manifest; upnext
    run_sync
    check "status header" [ "$(head -n 1 "$D/files/sync/status.txt")" = "tesseract-status 2" ]
    check "status keys in order" [ "$(sed 1d "$D/files/sync/status.txt" | cut -d= -f1 | tr '\n' ' ')" = "time result downloaded deleted kept_started db_sha256 collections_last collections_skipped writes_last writes_skipped " ]
    check "status content" [ "$(sed '/^time=/d; /^db_sha256=/d' "$D/files/sync/status.txt")" = "tesseract-status 2
result=ok
downloaded=1
deleted=0
kept_started=0
collections_last=0
collections_skipped=-
writes_last=0
writes_skipped=-" ]
    check "db_sha256 format" sh -c "echo '$(status db_sha256)' | grep -Eq '^[0-9a-f]{64}$'"
    check "result ok" [ "$(status result)" = ok ]
    check "downloaded 1" [ "$(status downloaded)" = 1 ]
    check "time format" sh -c "echo '$(status time)' | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'"
}

test_download_allowed() {
    book id:aaa1 first-book.epub 1000
    book id:bbb2 big-book.kepub.epub 9437185
    book id:ccc3 paper.pdf 0
    manifest; upnext
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "downloaded 3" [ "$(status downloaded)" = 3 ]
    check "small book in place" cmp -s "$T/books/first-book.epub" "$R/mnt/onboard/tesseract/first-book.epub"
    check "book over 8 MiB in place" cmp -s "$T/books/big-book.kepub.epub" "$R/mnt/onboard/tesseract/big-book.kepub.epub"
    check "empty book in place" [ -f "$R/mnt/onboard/tesseract/paper.pdf" ]
    check "tmp folder empty" [ -z "$(ls -A "$R/mnt/onboard/.adds/tesseract/tmp" 2>/dev/null)" ]
    check "books downloaded into the tmp folder" [ "$(grep '"path": "id:' "$D/argv.log" | grep -c -- "-o $R/mnt/onboard/.adds/tesseract/tmp/")" = 3 ]
    check "state line for the big book" grep -qx "id:bbb2$TAB$(dropbox_hash "$T/books/big-book.kepub.epub")${TAB}big-book.kepub.epub" "$R/mnt/onboard/.adds/tesseract/state"
    check "state has 3 lines" [ "$(grep -c '' "$R/mnt/onboard/.adds/tesseract/state")" = 3 ]
    run_sync
    check "second run downloads nothing" [ "$(downloads)" = 3 ]
}

# hash of the probe file of the recorded Dropbox run (fixtures/README)
test_content_hash_recorded() {
    printf 'tesseract probe\n' > "$D/ids/probe1"
    MANIFEST_LINES="id:probe1${TAB}16${TAB}2ced6199cfda5ae851d6a283efd4a3c2e74b3fab075cdc815ec1deaea0b2e3f1${TAB}probe.pdf
"
    manifest; upnext
    run_sync
    check "recorded content_hash accepted" [ "$(status result)" = ok ]
    check "probe in place" [ -f "$R/mnt/onboard/tesseract/probe.pdf" ]
}

test_download_hash_refused() {
    book id:aaa1 first-book.epub 1000
    book id:bbb2 big-book.epub 9437185
    head -c 9437185 /dev/urandom > "$D/ids/bbb2"
    manifest; upnext
    run_sync
    check "result hash_mismatch" [ "$(status result)" = hash_mismatch ]
    check "bad book not in place" [ ! -e "$R/mnt/onboard/tesseract/big-book.epub" ]
    check "good book in place" [ -f "$R/mnt/onboard/tesseract/first-book.epub" ]
    check "tmp folder empty" [ -z "$(ls -A "$R/mnt/onboard/.adds/tesseract/tmp" 2>/dev/null)" ]
    check "bad book not in state" sh -c "! grep -q big-book '$R/mnt/onboard/.adds/tesseract/state'"
}

test_download_size_refused() {
    book id:aaa1 first-book.epub 1000
    head -c 999 "$T/books/first-book.epub" > "$D/ids/aaa1"
    manifest; upnext
    run_sync
    check "result hash_mismatch" [ "$(status result)" = hash_mismatch ]
    check "short book not in place" [ ! -e "$R/mnt/onboard/tesseract/first-book.epub" ]
}

test_network_lost_stops_downloads() {
    for c in 6 7 28; do
        setup "network_lost_$c"
        book id:aaa1 first-book.epub 100
        book id:bbb2 second-book.epub 100
        book id:ccc3 third-book.epub 100
        book id:ddd4 fourth-book.epub 100
        manifest; upnext
        echo $c > "$D/drop_at_bbb2"
        run_sync
        log=$(cat "$R"/mnt/onboard/.adds/tesseract/logs/*.log)
        check "curl $c: no download after the first failure" [ "$(downloads)" = 2 ]
        check "curl $c: one log line" [ "$(echo "$log" | grep -c 'result download_failed: book download, network lost (curl '$c'): downloads stopped$')" = 1 ]
        check "curl $c: one result line" [ "$(echo "$log" | grep -c 'result download_failed')" = 1 ]
        check "curl $c: run ended with its result" sh -c "echo '$log' | grep -q 'done: download_failed$'"
        check "curl $c: first book in the state" grep -q first-book.epub "$R/mnt/onboard/.adds/tesseract/state"
        check "curl $c: tmp folder empty" [ -z "$(ls -A "$R/mnt/onboard/.adds/tesseract/tmp")" ]
        check "curl $c: lock released" [ ! -e "$R/tmp/tesseract.lock" ]
        rm "$D/drop_at_bbb2" "$D/net_down"
        sleep 1; run_sync
        check "curl $c: next run downloads the rest" [ "$(status result) $(status downloaded)" = "ok 3" ]
    done
}

test_one_bad_download_goes_on() {
    for c in 22 28; do
        setup "one_bad_download_$c"
        book id:aaa1 first-book.epub 100
        book id:bbb2 second-book.epub 100
        manifest; upnext
        echo $c > "$D/curl_rc_aaa1"
        run_sync
        check "curl $c with a network: result download_failed" [ "$(status result)" = download_failed ]
        check "curl $c with a network: the next book is downloaded" [ -f "$R/mnt/onboard/tesseract/second-book.epub" ]
    done
}

manifest_refused_case() { # <description> : the manifest in place must be refused
    local_book id:old1 old-book.epub
    sql "insert into content(ContentID,ContentType,Title,ReadStatus,___PercentRead) values('file:///mnt/onboard/tesseract/x.epub','6','x',0,0)"
    run_sync
    check "$1: result manifest_refused" [ "$(status result)" = manifest_refused ]
    check "$1: no book download" [ "$(downloads)" = 0 ]
    check "$1: no delete" [ -f "$R/mnt/onboard/tesseract/old-book.epub" ]
    check "$1: no collection" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 0 ]
    check "$1: copy uploaded" [ "$(db_uploads)" = 1 ]
    check "$1: status uploaded" [ -f "$D/files/sync/status.txt" ]
}

test_manifest_refused() {
    for c in version count id name dupid dupname cr header traversal; do
        setup "manifest_refused_$c"
        book id:old1 old-book.epub 100
        MANIFEST_LINES=
        book id:aaa1 first-book.epub 100
        book id:bbb2 second-book.epub 100
        manifest; upnext first-book.epub
        m=$D/files/sync/manifest.txt
        edit() { sed "$1" "$m" > "$m.new" && mv "$m.new" "$m"; }
        case $c in
            version) edit '1s/^tesseract-manifest 1 /tesseract-manifest 2 /' ;;
            count) edit '1s/^tesseract-manifest 1 2 /tesseract-manifest 1 3 /' ;;
            id) edit '2s/^id:aaa1/id:aa.a1/' ;;
            name) edit '2s/first-book\.epub$/First Book.epub/' ;;
            dupid) edit '3s/^id:bbb2/id:aaa1/' ;;
            dupname) edit '3s/second-book\.epub$/first-book.epub/' ;;
            cr) edit "2s/\$/$(printf '\r')/" ;;
            header) edit '1s/$/ extra/' ;;
            traversal) edit '2s/first-book\.epub$/..\/x.epub/' ;;
        esac
        manifest_refused_case "$c"
    done
}

test_manifest_allowed_empty() {
    manifest; upnext
    run_sync
    check "empty manifest accepted" [ "$(status result)" = ok ]
}

test_upnext_refused() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub not-in-manifest.epub
    run_sync
    check "result upnext_refused" [ "$(status result)" = upnext_refused ]
    check "books still downloaded" [ -f "$R/mnt/onboard/tesseract/first-book.epub" ]
    check "no collection" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 0 ]
}

fake_cmdline() { # fake_cmdline <pid> <argv...>: a NUL-separated /proc/<pid>/cmdline in the fake root
    fc_pid=$1; shift
    mkdir -p "$R/proc/$fc_pid"
    : > "$R/proc/$fc_pid/cmdline"
    for fc_arg in "$@"; do printf '%s\000' "$fc_arg" >> "$R/proc/$fc_pid/cmdline"; done
}

test_lock() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    sleep 30 &
    live=$!
    mkdir "$R/tmp/tesseract.lock"; echo $live > "$R/tmp/tesseract.lock/pid"
    echo $(( $(date +%s) - 86400 )) > "$R/tmp/tesseract.lock/time"
    fake_cmdline $live /bin/sh /usr/local/tesseract/sync.sh
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH $TEST_SH "$SYNC_SH" > "$T/stdout" 2>&1
    check "live sync run holds the lock, also when old: no run" [ ! -e "$D/argv.log" ]
    check "live lock kept" [ "$(cat "$R/tmp/tesseract.lock/pid")" = $live ]
    fake_cmdline $live sleep 30
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH $TEST_SH "$SYNC_SH" > "$T/stdout" 2>&1
    check "lock PID is another program: run" [ "$(status result)" = ok ]
    check "lock released" [ ! -e "$R/tmp/tesseract.lock" ]
    kill $live 2>/dev/null
    rm -f "$D/files/sync/status.txt"
    mkdir "$R/tmp/tesseract.lock"; echo 99999 > "$R/tmp/tesseract.lock/pid"
    sleep 1; run_sync
    check "lock PID not alive: run" [ "$(status result)" = ok ]
    rm -f "$D/files/sync/status.txt"
    mkdir "$R/tmp/tesseract.lock"
    sleep 1; run_sync
    check "lock without a PID: run" [ "$(status result)" = ok ]
}

test_lock_running_never_stale() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    : > "$D/hang_download"
    run_sync &
    a=$!
    sleep 2
    first=$(cat "$R/tmp/tesseract.lock/pid")
    fake_cmdline "$first" /bin/sh /usr/local/tesseract/sync.sh
    echo $(( $(date +%s) - 86400 )) > "$R/tmp/tesseract.lock/time"
    rm "$D/hang_download"
    run_sync
    check "second run blocked while the first runs: no status" [ ! -e "$D/files/sync/status.txt" ]
    check "lock still held by the first run" [ "$(cat "$R/tmp/tesseract.lock/pid" 2>/dev/null)" = "$first" ]
    kill $a 2>/dev/null; wait $a 2>/dev/null
}

test_mount() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    echo "/dev/mmcblk0p3 /mnt/onboard vfat ro,noatime 0 0" > "$R/proc/mounts"
    run_sync
    check "read-only: no run" [ ! -e "$D/argv.log" ]
    check "read-only: no book" [ ! -e "$R/mnt/onboard/tesseract/first-book.epub" ]
    check "read-only: lock released" [ ! -e "$R/tmp/tesseract.lock" ]
    echo "/dev/mmcblk0p3 /mnt/sd vfat rw 0 0" > "$R/proc/mounts"
    run_sync
    check "not mounted: no run" [ ! -e "$D/argv.log" ]
    echo "/dev/mmcblk0p3 /mnt/onboard vfat rw,noatime 0 0" > "$R/proc/mounts"
    run_sync
    check "read-write: run" [ "$(status result)" = ok ]
}

test_watcher_stops_run() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    : > "$D/hang_download"
    run_sync &
    pid=$!
    sleep 2
    echo "/dev/mmcblk0p3 /mnt/onboard vfat ro 0 0" > "$R/proc/mounts"
    i=0; while kill -0 $pid 2>/dev/null && [ $i -lt 8 ]; do sleep 1; i=$((i + 1)); done
    check "run ended soon after the USB state" [ $i -lt 8 ]
    check "curl stopped" sh -c "! kill -0 $(cat "$D/curl.pid") 2>/dev/null"
    check "result usb_stopped" [ "$(status result)" = usb_stopped ]
    check "no book" [ ! -e "$R/mnt/onboard/tesseract/first-book.epub" ]
    check "no log copy on onboard" [ -z "$(ls -A "$R/mnt/onboard/.adds/tesseract/logs" 2>/dev/null)" ]
    check "lock released" [ ! -e "$R/tmp/tesseract.lock" ]
    check "stop log: the watcher saw the mount options" grep -q 'stop reason: watcher: /mnt/onboard opts=ro$' "$D/files/sync/stop.log"
    check "stop log: the TERM of the watcher" grep -q 'stopped: signal TERM$' "$D/files/sync/stop.log"
    kill $pid 2>/dev/null
}

test_usb_rule_stops_run() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    : > "$D/hang_download"
    run_sync &
    pid=$!
    sleep 2
    lp=$(cat "$R/tmp/tesseract.lock/pid")
    mkdir -p "$R/proc/$lp"; printf 'sh\000/usr/local/tesseract/sync.sh\000' > "$R/proc/$lp/cmdline"
    start=$(date +%s)
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_ONLINE=1 $TEST_SH "$USB_SH"
    check "USB script does not wait" [ $(( $(date +%s) - start )) -le 1 ]
    i=0; while kill -0 $pid 2>/dev/null && [ $i -lt 8 ]; do sleep 1; i=$((i + 1)); done
    check "run ended" [ $i -lt 8 ]
    check "result usb_stopped" [ "$(status result)" = usb_stopped ]
    sleep 1
    check "USB script ran sync" grep -q sync "$D/sync.log"
    check "stop log: signal TERM" grep -q 'stopped: signal TERM$' "$D/files/sync/stop.log"
    check "stop log: the udev event that sent it" grep -q "udev: .* online=1 .* term $lp\$" "$D/files/sync/stop.log"
    check "stop log: the mount options at the stop" grep -q 'mount at stop: rw,noatime,nodiratime$' "$D/files/sync/stop.log"
    kill $pid 2>/dev/null
}

test_usb_rule_harmless() {
    sleep 30 &
    other=$!
    mkdir -p "$R/tmp/tesseract.lock" "$R/proc/$other"
    echo $other > "$R/tmp/tesseract.lock/pid"; date +%s > "$R/tmp/tesseract.lock/time"
    printf 'sleep\00030\000' > "$R/proc/$other/cmdline"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_ONLINE=1 $TEST_SH "$USB_SH"
    check "other process with the lock PID not signalled" kill -0 $other
    printf 'sh\000/usr/local/tesseract/sync.sh\000' > "$R/proc/$other/cmdline"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH $TEST_SH "$USB_SH"
    check "event without a supply online: no signal" kill -0 $other
    rm -rf "$R/tmp/tesseract.lock"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_ONLINE=1 $TEST_SH "$USB_SH"
    check "no lock: exit 0" [ $? = 0 ]
    kill $other 2>/dev/null
    # busybox sh: a child that ends cuts the sleep builtin short, so wait for the lines
    i=0; while [ "$(grep -c sync "$D/sync.log" 2>/dev/null)" != 3 ] && [ $i -lt 5 ]; do sleep 1; i=$((i + 1)); done
    check "sync ran on each event" [ "$(grep -c sync "$D/sync.log")" = 3 ]
    check "udev log: one line per event" [ "$(grep -c ' udev: ' "$R/tmp/tesseract-udev.log")" = 3 ]
    check "udev log: event without a supply online" grep -q ' online=- ' "$R/tmp/tesseract-udev.log"
    check "udev log: no signal to another process" sh -c "! grep -q ' term ' '$R/tmp/tesseract-udev.log'"
}

test_battery_event_no_signal() { # PAT-274: a charging Kobo sends these about every 30 s
    sleep 30 &
    other=$!
    mkdir -p "$R/tmp/tesseract.lock" "$R/proc/$other"
    echo $other > "$R/tmp/tesseract.lock/pid"; date +%s > "$R/tmp/tesseract.lock/time"
    printf 'sh\000/usr/local/tesseract/sync.sh\000' > "$R/proc/$other/cmdline"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=bd71827_bat POWER_SUPPLY_ONLINE=1 \
        POWER_SUPPLY_STATUS=Charging POWER_SUPPLY_TYPE=Battery $TEST_SH "$USB_SH"
    check "battery event: no signal" kill -0 $other
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=bd71827_bat POWER_SUPPLY_ONLINE=1 \
        POWER_SUPPLY_STATUS=Charging $TEST_SH "$USB_SH"
    check "battery event without a type: no signal" kill -0 $other
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=bd71827_ac POWER_SUPPLY_ONLINE=2 \
        POWER_SUPPLY_TYPE=Mains $TEST_SH "$USB_SH"
    check "charger event with online=2: no signal" kill -0 $other
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=bd71827_ac POWER_SUPPLY_ONLINE=1 \
        POWER_SUPPLY_TYPE=Mains $TEST_SH "$USB_SH"
    # the log line, not kill -0: the killed child can stay a zombie until this shell reaps it
    check "a supply that came online still stops the sync" grep -q " name=bd71827_ac online=1 .* term $other\$" "$R/tmp/tesseract-udev.log"
    check "udev log: no signal on the other events" [ "$(grep -c ' term ' "$R/tmp/tesseract-udev.log")" = 1 ]
    kill $other 2>/dev/null
}

test_charger_repeat_event_no_signal() { # PAT-302: a charging Kobo repeats online=1 of the charger about every 30 s
    ac() { # ac <online> [supply name]
        TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=${2:-bd71827_ac} POWER_SUPPLY_ONLINE=$1 \
            $TEST_SH "$USB_SH"
    }
    terms() { grep -c ' term ' "$R/tmp/tesseract-udev.log"; }
    run_as_sync() {
        sleep 30 &
        other=$!
        mkdir -p "$R/tmp/tesseract.lock" "$R/proc/$other"
        echo $other > "$R/tmp/tesseract.lock/pid"
        printf 'sh\000/usr/local/tesseract/sync.sh\000' > "$R/proc/$other/cmdline"
    }
    ac 0; ac 1
    run_as_sync
    ac 1; ac ''; ac 1
    check "charger that stays online: no signal" [ "$(terms)" = 0 ]
    check "the sync goes on" kill -0 $other
    ac 0
    check "unplug: no signal" [ "$(terms)" = 0 ]
    ac 1
    check "a new plug stops the sync" [ "$(terms)" = 1 ]
    run_as_sync
    ac 1 usb
    check "the first event of another supply stops the sync" [ "$(terms)" = 2 ]
    run_as_sync
    ac 0; ac 2
    check "online=2: no signal" [ "$(terms)" = 2 ]
    ac 1
    check "online=2 does not hide the plug after it" [ "$(terms)" = 3 ]
    kill $other 2>/dev/null
}

test_udev_log_fields() {
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME='mc13892_bat' POWER_SUPPLY_ONLINE=1 \
        POWER_SUPPLY_STATUS='Not charging' POWER_SUPPLY_TYPE='Battery;x' DEVPATH=/devices/platform/bat $TEST_SH "$USB_SH"
    line=$(grep ' udev: ' "$R/tmp/tesseract-udev.log")
    check "udev log: fields, unsafe characters removed: $line" sh -c "printf '%s' '$line' | grep -Eq ' udev: devpath=/devices/platform/bat name=mc13892_bat online=1 status=Notcharging type=Batteryx\$'"
}

test_udev_log_bounded() {
    i=0; while [ $i -lt 120 ]; do
        TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/bbgrep:$T/bin:$PATH POWER_SUPPLY_NAME=b$i $TEST_SH "$USB_SH"
        i=$((i + 1))
    done
    n=$(grep -c '' "$R/tmp/tesseract-udev.log")
    check "udev log bounded: $n lines" [ "$n" -le 60 ]
    check "udev log keeps the newest event" grep -q ' name=b119 ' "$R/tmp/tesseract-udev.log"
}

test_no_secret_in_output() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    run_sync
    sleep 1
    run_sync
    check "run ok" [ "$(status result)" = ok ]
    for s in "$REFRESH" "$ACCESS" "Authorization" "Bearer" "$KOBO_TOKEN"; do
        hits=$(grep -rlF -e "$s" "$R/tmp" "$R/mnt/onboard/.adds/tesseract" "$D/files" "$T/stdout" 2>/dev/null | grep -v '/.adds/tesseract/config$')
        check "no '$s' in logs or outputs: $hits" [ -z "$hits" ]
    done
    for f in "$D"/files/sync/db/*.gz; do
        gunzip -c "$f" > "$T/copy.sqlite"
        check "no Kobo token in the copy" sh -c "! grep -qF '$KOBO_TOKEN' '$T/copy.sqlite'"
    done
    check "no refresh token in curl argv" sh -c "! grep -qF '$REFRESH' '$D/argv.log'"
    check "no access token in curl argv" sh -c "! grep -qF '$ACCESS' '$D/argv.log'"
    check "no /tmp work files left" [ -z "$(ls "$R/tmp" | grep -v '^tesseract-sync\.[0-9]*\.log$')" ]
}

test_started_book_kept() {
    book id:aaa1 started-book.epub 500
    book id:bbb2 fresh-book.epub 500
    local_book id:aaa1 started-book.epub
    local_book id:bbb2 fresh-book.epub
    cp "$R/mnt/onboard/tesseract/started-book.epub" "$T/started.orig"
    cp "$R/mnt/onboard/.adds/tesseract/state" "$T/state.orig"
    MANIFEST_LINES=
    book id:aaa1 started-book.epub 600
    book id:bbb2 fresh-book.epub 600
    manifest; upnext
    sql "insert into content(ContentID,ContentType,Title,ReadStatus,___PercentRead) values('file:///mnt/onboard/tesseract/started-book.epub','6','s',1,12)"
    sql "insert into content(ContentID,ContentType,Title,ReadStatus,___PercentRead) values('file:///mnt/onboard/tesseract/fresh-book.epub','6','f',0,0)"
    run_sync
    check "started book kept" cmp -s "$T/started.orig" "$R/mnt/onboard/tesseract/started-book.epub"
    check "kept_started 1" [ "$(status kept_started)" = 1 ]
    check "fresh book replaced" cmp -s "$T/books/fresh-book.epub" "$R/mnt/onboard/tesseract/fresh-book.epub"
    check "downloaded 1" [ "$(status downloaded)" = 1 ]
    grep "${TAB}started-book.epub$" "$T/state.orig" > "$T/state.line"
    check "state line of the started book unchanged" sh -c "grep '${TAB}started-book.epub\$' '$R/mnt/onboard/.adds/tesseract/state' | cmp -s - '$T/state.line'"
}

test_lost_state() {
    book id:aaa1 first-book.epub 500
    book id:bbb2 second-book.epub 500
    manifest; upnext
    cp "$T/books/first-book.epub" "$R/mnt/onboard/tesseract/"
    cp "$T/books/second-book.epub" "$R/mnt/onboard/tesseract/"
    echo "user file" > "$R/mnt/onboard/tesseract/own-note.pdf"
    run_sync
    check "no download" [ "$(downloads)" = 0 ]
    check "state rebuilt" [ "$(sort "$R/mnt/onboard/.adds/tesseract/state")" = "$(printf '%s' "$MANIFEST_LINES" | cut -f1,3,4 | sort)" ]
    check "user file kept" [ -f "$R/mnt/onboard/tesseract/own-note.pdf" ]
}

test_db_copy() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    sql "insert into content(ContentID,ContentType,Title,ReadStatus,___PercentRead) values('file:///mnt/onboard/tesseract/z.epub','6','z',2,100)"
    run_sync
    check "one copy uploaded" [ "$(db_uploads)" = 1 ]
    f=$(ls "$D"/files/sync/db/*)
    check "copy path" sh -c "basename '$f' | grep -Eq '^[0-9]{8}T[0-9]{6}Z\.sqlite\.gz$'"
    gunzip -c "$f" > "$T/copy.sqlite"
    check "user table gone" [ "$(sqlite3 "$T/copy.sqlite" "select count(*) from sqlite_master where name='user'")" = 0 ]
    check "content kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from content')" = 1 ]
    check "db_sha256 is the hash of the uploaded file" [ "$(status db_sha256)" = "$(sha256sum < "$f" | cut -c1-64)" ]
    sleep 1
    run_sync
    check "second run: the copy has the Up next shelf of the first run" [ "$(db_uploads)" = 2 ]
    sha1=$(status db_sha256)
    sleep 1
    run_sync
    check "unchanged copy: no upload" [ "$(db_uploads)" = 2 ]
    check "unchanged copy: same db_sha256" [ "$(status db_sha256)" = "$sha1" ]
    sql "update content set ___PercentRead=50"
    sleep 1
    run_sync
    check "changed copy: upload" [ "$(db_uploads)" = 3 ]
    check "live database user table untouched" [ "$(sql 'select count(*) from user')" = 1 ]
}

test_db_copy_reduced() {
    rm -f "$R/mnt/onboard/.kobo/KoboReader.sqlite"
    sqlite3 "$R/mnt/onboard/.kobo/KoboReader.sqlite" "pragma journal_mode=wal" > /dev/null
    sqlite3 "$R/mnt/onboard/.kobo/KoboReader.sqlite" < "$HERE/fixtures/koboreader_schema.sql"
    sql "
create table content_keys(x TEXT); insert into content_keys values('MARK-keys');
create table OverDriveCards(x TEXT); insert into OverDriveCards values('MARK-card');
create table Wishlist(x TEXT); insert into Wishlist values('MARK-wish');
create view V as select ContentID from content;
create trigger Tr after insert on Shelf begin select 1; end;
insert into user(UserID,UserKey) values('MARK-user','k');
insert into DbVersion values(170);
insert into content(ContentID,ContentType,MimeType,___UserID,AnnotationsSyncToken,DownloadUrl) values('c1','6','application/epub+zip','MARK-owner','MARK-token','https://MARK-url');
insert into Bookmark(BookmarkID,VolumeID,ContentID,StartContainerPath,StartContainerChildIndex,StartOffset,EndContainerPath,EndContainerChildIndex,EndOffset,UserID) values('b1','v1','c1','s',0,0,'e',0,0,'MARK-bookmark-user');
insert into Shelf(Id,Name) values('s1','Mine');
insert into ShelfContent(ShelfName,ContentId) values('Mine','c1');"
    book id:aaa1 first-book.epub 100; manifest; upnext
    run_sync
    f=$(ls "$D"/files/sync/db/*)
    gunzip -c "$f" > "$T/copy.sqlite"
    tables=$(sqlite3 "$T/copy.sqlite" "select lower(name) from sqlite_master where type='table' order by 1" | tr '\n' ' ')
    check "copy holds only the kept tables: $tables" [ "$tables" = "bookmark content dbversion shelf shelfcontent " ]
    check "copy holds no view and no trigger" [ "$(sqlite3 "$T/copy.sqlite" "select count(*) from sqlite_master where type in ('view','trigger')")" = 0 ]
    check "copy holds no marker value" [ "$(gunzip -c "$f" | grep -c MARK)" = 0 ]
    check "content kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from content')" = 1 ]
    check "Bookmark kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from Bookmark')" = 1 ]
    check "Shelf kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from Shelf')" = 1 ]
    check "ShelfContent kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from ShelfContent')" = 1 ]
    check "DbVersion kept" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from DbVersion')" = 1 ]
    check "NOT NULL account column is empty" [ "$(sqlite3 "$T/copy.sqlite" "select quote(___UserID) from content")" = "''" ]
    check "nullable content account columns are NULL" [ "$(sqlite3 "$T/copy.sqlite" "select quote(AnnotationsSyncToken)||quote(DownloadUrl) from content")" = NULLNULL ]
    check "nullable Bookmark account column is NULL" [ "$(sqlite3 "$T/copy.sqlite" "select quote(UserID) from Bookmark")" = NULL ]
    check "live database keeps the user row" [ "$(sql 'select count(*) from user')" = 1 ]
    check "live database keeps the account tables" [ "$(sql 'select count(*) from content_keys') $(sql 'select count(*) from OverDriveCards')" = "1 1" ]
    check "live database keeps the view and the trigger" [ "$(sql "select count(*) from sqlite_master where name in ('V','Tr')")" = 2 ]
}

fake_sqlite() { # fake_sqlite <case pattern>: the package sqlite3 fails on a call whose arguments match
    rm "$R/usr/local/tesseract/sqlite3"
    printf '#!/bin/sh\ncase "$*" in %s) echo "disk full" >&2; exit 1;; esac\nexec %s "$@"\n' "$1" "$(command -v sqlite3)" > "$R/usr/local/tesseract/sqlite3"
    chmod +x "$R/usr/local/tesseract/sqlite3"
}

copy_failed_checks() { # copy_failed_checks <log text>
    book id:aaa1 first-book.epub 100; manifest; upnext
    run_sync
    check "no copy uploaded" [ "$(db_uploads)" = 0 ]
    check "result is copy_failed" [ "$(status result)" = copy_failed ]
    check "log names the step: $1" grep -q "result copy_failed: $1" "$R"/mnt/onboard/.adds/tesseract/logs/*.log
}

test_db_copy_list_fails() {
    fake_sqlite '*sqlite_schema*'
    copy_failed_checks "account data list"
}

test_db_copy_removal_fails() {
    fake_sqlite '*vacuum\;*'
    copy_failed_checks "account data removal"
}

test_delete_allowed() {
    book id:old1 old-one.epub 100
    book id:old2 old-two.epub 100
    local_book id:old1 old-one.epub
    local_book id:old2 old-two.epub
    MANIFEST_LINES=
    book id:aaa1 first-book.epub 100
    manifest; upnext
    echo "user file" > "$R/mnt/onboard/tesseract/own-note.pdf"
    run_sync
    check "dropped books deleted" [ ! -e "$R/mnt/onboard/tesseract/old-one.epub" ] && [ ! -e "$R/mnt/onboard/tesseract/old-two.epub" ]
    check "deleted 2" [ "$(status deleted)" = 2 ]
    check "file not in state kept" [ -f "$R/mnt/onboard/tesseract/own-note.pdf" ]
    check "state lists only the manifest book" [ "$(cut -f3 "$R/mnt/onboard/.adds/tesseract/state")" = first-book.epub ]
}

test_delete_refused_upload_failed() {
    book id:old1 old-one.epub 100
    local_book id:old1 old-one.epub
    MANIFEST_LINES=
    manifest; upnext
    : > "$D/fail_upload"
    run_sync
    check "result upload_failed" [ "$(sed -n 's/^.*result \(upload_failed\).*$/\1/p' "$R"/mnt/onboard/.adds/tesseract/logs/*.log | head -n 1)" = upload_failed ]
    check "no delete without an uploaded copy" [ -f "$R/mnt/onboard/tesseract/old-one.epub" ]
    rm "$D/fail_upload"
    run_sync
    check "delete after the upload works" [ ! -e "$R/mnt/onboard/tesseract/old-one.epub" ]
}

test_delete_cap() {
    for f in 0 1; do
        setup "delete_cap_$f"
        for i in 1 2 3 4 5; do book id:old$i old-$i.epub 100; local_book id:old$i old-$i.epub; done
        MANIFEST_LINES=
        manifest $f; upnext
        run_sync
        left=$(ls "$R/mnt/onboard/tesseract" | grep -c '')
        if [ $f = 0 ]; then
            check "flag 0: 3 deleted" [ "$(status deleted)" = 3 ]
            check "flag 0: 2 kept" [ "$left" = 2 ]
            check "flag 0: result drop_capped" [ "$(status result)" = drop_capped ]
        else
            check "flag 1: 5 deleted" [ "$(status deleted)" = 5 ]
            check "flag 1: result ok" [ "$(status result)" = ok ]
        fi
    done
}

test_delete_state_name_refused() {
    echo "keep" > "$R/mnt/onboard/.adds/tesseract/precious.epub"
    printf 'id:x1\t%s\t../.adds/tesseract/precious.epub\n' "$(printf '%064d' 0)" > "$R/mnt/onboard/.adds/tesseract/state"
    manifest; upnext
    run_sync
    check "state name outside the pattern never deleted" [ -f "$R/mnt/onboard/.adds/tesseract/precious.epub" ]
    check "deleted 0" [ "$(status deleted)" = 0 ]
}

test_collection() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    book id:ccc3 third-book.epub 100
    manifest; upnext first-book.epub second-book.epub
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "one Up next shelf with the fixed id" [ "$(sql "select Id from Shelf where Name='Up next'")" = 5e5ea7c7-7e55-4ac7-9c0b-0b0c0b0c0001 ]
    check "two books in Up next" [ "$(sql "select ContentId from ShelfContent where ShelfName='Up next' and _IsDeleted='false' order by 1" | tr '\n' ' ')" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "other shelf untouched" [ "$(sql "select count(*) from ShelfContent where ShelfName='Other' and _IsDeleted='false'")" = 1 ]
    stamp=$(sql "select LastModified from Shelf where Name='Up next'")
    sleep 1
    run_sync
    check "same rows: no write" [ "$(sql "select LastModified from Shelf where Name='Up next'")" = "$stamp" ]
    upnext third-book.epub
    run_sync
    check "changed list: one book left" [ "$(sql "select ContentId from ShelfContent where ShelfName='Up next' and _IsDeleted='false'")" = file:///mnt/onboard/tesseract/third-book.epub ]
    check "one shelf only" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 1 ]
}

test_collection_integrity_failed() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    rm "$R/usr/local/tesseract/sqlite3"
    cat > "$R/usr/local/tesseract/sqlite3" <<EOF
#!/bin/sh
for a in "\$@"; do case \$a in *integrity_check*) echo "*** in database main ***"; exit 0 ;; esac; done
exec $(command -v sqlite3) "\$@"
EOF
    chmod 755 "$R/usr/local/tesseract/sqlite3"
    run_sync
    check "result collection_failed" [ "$(status result)" = collection_failed ]
}

test_sync_after_write() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    run_sync
    check "sync ran after the book was in place" grep -q 'books=1' "$D/sync.log"
}

test_rescan() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    run_sync
    check "qndb rescan" [ "$(cat "$D/qndb.log")" = "-m pfmRescanBooksFull" ]
    rm "$R/usr/bin/qndb"
    MANIFEST_LINES=; book id:bbb2 second-book.epub 100; manifest
    sleep 1
    run_sync
    check "no qndb: run goes on" [ "$(status result)" = ok ]
    check "no qndb: logged" grep -q 'qndb not found' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
}

test_toast_done() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    run_sync
    check "start and result toast" [ "$(cat "$D/toast.log" 2>/dev/null)" = "-m mwcToast 3000 sync started
-m mwcToast 5000 sync done: ok" ]
}

test_toast_failed() {
    upnext
    run_sync
    check "result is manifest_missing" [ "$(status result)" = manifest_missing ]
    check "failed toast" [ "$(sed -n 2p "$D/toast.log" 2>/dev/null)" = "-m mwcToast 5000 sync failed: manifest_missing" ]
}

test_toast_early_exit() {
    printf 'DROPBOX_APP_KEY=\n' > "$R/mnt/onboard/.adds/tesseract/config"
    manifest; upnext
    run_sync
    check "failed toast after an exit before the status" [ "$(sed -n 2p "$D/toast.log" 2>/dev/null)" = "-m mwcToast 5000 sync failed: token_failed" ]
}

test_toast_usb() {
    echo "/dev/mmcblk0p3 /mnt/onboard vfat ro 0 0" > "$R/proc/mounts"
    run_sync
    check "no toast while USB storage is active" [ ! -e "$D/toast.log" ]
}

test_toast_no_qndb() {
    rm "$R/usr/bin/qndb"
    manifest; upnext
    run_sync
    check "no qndb: run goes on" [ "$(status result)" = ok ]
    check "no qndb: logged" grep -q 'qndb not found: no toast' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
}

test_logs_kept() {
    manifest; upnext
    for i in 1 2 3 4 5 6 7; do run_sync; sleep 1; done
    check "5 logs kept" [ "$(ls "$R/mnt/onboard/.adds/tesseract/logs" | grep -c '')" = 5 ]
}

test_config_template() {
    rm "$R/mnt/onboard/.adds/tesseract/config"
    run_sync
    check "template copied" cmp -s "$REPO/src/usr/local/tesseract/config.tmpl" "$R/mnt/onboard/.adds/tesseract/config"
    check "no Dropbox call" [ ! -e "$D/argv.log" ]
    check "template has the key names and no values" [ "$(grep -v '^#' "$REPO/src/usr/local/tesseract/config.tmpl" | grep -v '^$')" = "DROPBOX_APP_KEY=
DROPBOX_REFRESH_TOKEN=" ]
}

test_udev_rules() {
    check "KoboCloud rule emptied" [ ! -s "$REPO/src/etc/udev/rules.d/97-kobocloud.rules" ]
    check "Wi-Fi rule" grep -q '^KERNEL=="wlan\*", ACTION=="add", RUN+="/usr/local/tesseract/udev_wifi.sh"$' "$REPO/src/etc/udev/rules.d/98-tesseract.rules"
    check "USB rule" grep -q 'RUN+="/usr/local/tesseract/udev_usb.sh"$' "$REPO/src/etc/udev/rules.d/98-tesseract.rules"
    # NickelMenu splits a line at each colon, so a colon in a label moves the action to the next field
    check "NickelMenu action in field 4 of each item" [ "$(cut -d: -f1,2,4 "$REPO/src/mnt/onboard/.adds/nm/tesseract" | sort -u)" = "menu_item:main:cmd_spawn" ]
    check "NickelMenu items" [ "$(cat "$REPO/src/mnt/onboard/.adds/nm/tesseract")" = "menu_item:main:Tesseract sync now:cmd_spawn:quiet:/bin/sh /usr/local/tesseract/sync.sh
menu_item:main:Tesseract flush:cmd_spawn:quiet:sync" ]
}

test_drop_cap_per_manifest() {
    for i in 1 2 3 4 5 6; do book id:old$i old-$i.epub 100; local_book id:old$i old-$i.epub; done
    MANIFEST_LINES=
    manifest 0; upnext
    run_sync
    check "run 1 deletes 3" [ "$(status deleted)" = 3 ]
    sleep 1; run_sync
    check "run 2, same manifest: deletes 0" [ "$(status deleted)" = 0 ]
    check "run 2: result drop_capped" [ "$(status result)" = drop_capped ]
    check "3 books left" [ "$(ls "$R/mnt/onboard/tesseract" | grep -c '')" = 3 ]
    sleep 1; manifest 0
    sleep 1; run_sync
    check "new manifest version: 3 more deleted" [ "$(status deleted)" = 3 ]
}

test_collection_read_failed() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    rm "$R/usr/local/tesseract/sqlite3"
    {
        echo '#!/bin/sh'
        echo 'for a in "$@"; do case $a in *"select ContentId from ShelfContent"*) echo "Error: database is locked" >&2; exit 5 ;; esac; done'
        echo "exec $(command -v sqlite3) \"\$@\""
    } > "$R/usr/local/tesseract/sqlite3"
    chmod 755 "$R/usr/local/tesseract/sqlite3"
    run_sync
    check "result collection_failed" [ "$(status result)" = collection_failed ]
    check "no collection write" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 0 ]
}

test_sql_safe_mode() {
    book id:bbb2 second-book.epub 100
    local_book id:bbb2 second-book.epub
    MANIFEST_LINES=
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 120
    manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)"
    rm "$R/usr/local/tesseract/sqlite3"
    {
        echo '#!/bin/sh'
        echo 'case " $* " in *" -safe "*|*".backup "*|*"vacuum;"*) ;; *) echo "sqlite3 call without -safe: $*" >> "$UNSAFE_LOG"; exit 1 ;; esac'
        echo "exec $(command -v sqlite3) \"\$@\""
    } > "$R/usr/local/tesseract/sqlite3"
    chmod 755 "$R/usr/local/tesseract/sqlite3"
    UNSAFE_LOG=$T/unsafe; export UNSAFE_LOG
    run_sync
    check "every query with Dropbox text runs with -safe" [ ! -e "$T/unsafe" ]
    check "result ok" [ "$(status result)" = ok ]
    check "category shelf written" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

test_collections_missing() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    run_sync
    check "no collections file: result ok" [ "$(status result)" = ok ]
    check "Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "only Up next and the user shelf" [ "$(sql "select Name from Shelf order by 1" | tr '\n' ' ')" = "Other Up next " ]
    check "no last id file" [ ! -e "$R/$LAST_FILE" ]
    check "collections_last 0" [ "$(status collections_last)" = 0 ]
    check "missing file logged as such" grep -q 'no collections file' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
    check "no curl error in the log (PAT-274)" sh -c "! grep -q 'curl:' $R/mnt/onboard/.adds/tesseract/logs/*.log"
}

# a 409 that is not path/not_found is an error, not a missing file
test_collections_other_409() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    mkdir "$D/files/sync/collections.txt"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "error logged with its summary" grep -q 'collections download failed: HTTP 409 path/not_file/' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
    check "not logged as missing" sh -c "! grep -q 'no collections file' $R/mnt/onboard/.adds/tesseract/logs/*.log"
    check "only Up next and the user shelf" [ "$(sql "select Name from Shelf order by 1" | tr '\n' ' ')" = "Other Up next " ]
}

test_collections_add() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    book id:ccc3 third-book.pdf 100
    manifest; upnext third-book.pdf
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add 'Self Help & Mind-set' second-book.epub)" \
        "$(ch 3 add Business third-book.pdf)" "$(ch 4 add 'Self Help & Mind-set' first-book.epub)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    b=$(shelf_uuid Business); s=$(shelf_uuid "Self Help & Mind-set")
    check "Business shelf with the derived id" [ "$(sql "select Id || ' ' || InternalName || ' ' || Type || ' ' || _IsDeleted || ' ' || _IsVisible from Shelf where Name='Business'")" = "$b Business UserTag false true" ]
    check "second shelf with the derived id" [ "$(sql "select Id from Shelf where Name='Self Help & Mind-set'")" = "$s" ]
    check "Business books" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/third-book.pdf " ]
    check "second shelf books" [ "$(live_books 'Self Help & Mind-set')" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/third-book.pdf " ]
    check "user shelf untouched" [ "$(live_books Other)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
    check "last id saved" [ "$(cat "$R/$LAST_FILE")" = 4 ]
    check "no temp files left" [ -z "$(ls "$R/mnt/onboard/.adds/tesseract" | grep '\.tmp$')" ]
    check "status collections_last 4" [ "$(status collections_last)" = 4 ]
    check "status collections_skipped -" [ "$(status collections_skipped)" = - ]
    up=$(modified 'Up next'); biz=$(modified Business)
    sleep 1; run_sync
    check "no new id: Business not written" [ "$(modified Business)" = "$biz" ]
    check "no new id: Up next not written" [ "$(modified 'Up next')" = "$up" ]
    check "no new id: no rescan" [ "$(grep -c '' "$D/qndb.log")" = 1 ]
    collections "$(ch 4 add 'Self Help & Mind-set' first-book.epub)" "$(ch 5 add bUSINESS second-book.epub)" "$(ch 6 add Business first-book.epub)"
    sleep 1; run_sync
    check "name matched in any case: one shelf" [ "$(sql "select count(*) from Shelf where lower(Name)='business'")" = 1 ]
    check "book added to the matched shelf" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub file:///mnt/onboard/tesseract/third-book.pdf " ]
    check "add of a present book: no duplicate row" [ "$(sql "select count(*) from ShelfContent where ShelfName='Business'")" = 3 ]
    check "last id 6" [ "$(cat "$R/$LAST_FILE")" = 6 ]
    check "add of a book: shelf LastModified set" [ "$(modified Business)" != "$biz" ]
}

test_collections_name_41_characters() {
    name41="Abcdefghijklmnopqrstuvwxyz abcdefghijklmn"
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$(ch 1 add "$name41" first-book.epub)"
    run_sync
    check "41 characters: result ok" [ "$(status result)" = ok ]
    check "41 characters: shelf written" [ "$(live_books "$name41")" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

test_collections_remove() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Business second-book.epub)"
    run_sync
    biz=$(modified Business)
    collections "$(ch 3 remove Business first-book.epub)" "$(ch 4 remove Business third-book.epub)"
    sleep 1; run_sync
    check "remove of a book: shelf LastModified set" [ "$(modified Business)" != "$biz" ]
    biz=$(modified Business)
    check "result ok" [ "$(status result)" = ok ]
    check "book taken off" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "row marked deleted" [ "$(sql "select _IsDeleted from ShelfContent where ShelfName='Business' and ContentId='file:///mnt/onboard/tesseract/first-book.epub'")" = true ]
    check "remove of a book not on the shelf: no skip" [ "$(status collections_skipped)" = - ]
    check "last id 4" [ "$(status collections_last)" = 4 ]
    stamp=$(sql "select DateModified from ShelfContent where ShelfName='Business' and ContentId='file:///mnt/onboard/tesseract/first-book.epub'")
    collections "$(ch 5 remove BUSINESS first-book.epub)"
    sleep 1; run_sync
    check "remove of an absent book: no write" [ "$(sql "select DateModified from ShelfContent where ShelfName='Business' and ContentId='file:///mnt/onboard/tesseract/first-book.epub'")" = "$stamp" ]
    check "remove of an absent book: shelf not written" [ "$(modified Business)" = "$biz" ]
    check "last id 5" [ "$(cat "$R/$LAST_FILE")" = 5 ]
}

test_collections_rename() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Business second-book.epub)"
    run_sync
    b=$(shelf_uuid Business)
    # a deleted shelf of the new name left a row behind
    sql "insert into ShelfContent values('Work','file:///mnt/onboard/tesseract/first-book.epub','2026-01-01T00:00:00Z','true','true')"
    collections "$(ch 3 rename business Work)"
    sleep 1; run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "shelf renamed, same id" [ "$(sql "select Name || ' ' || InternalName || ' ' || _IsDeleted from Shelf where Id='$b'")" = "Work Work false" ]
    check "rows moved to the new name" [ "$(live_books Work)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "no live rows under the old name" [ -z "$(live_books Business)" ]
    check "one Work row per book" [ "$(sql "select count(*) from ShelfContent where ShelfName='Work'")" = 2 ]
    stamp=$(modified Work)
    collections "$(ch 4 rename Work Work)" "$(ch 5 rename Business Fiction)"
    sleep 1; run_sync
    check "rename to the same name: no write" [ "$(modified Work)" = "$stamp" ]
    check "rename of a missing shelf: no shelf" [ "$(sql "select count(*) from Shelf where Name='Fiction'")" = 0 ]
    check "rename of a missing shelf: applied" [ "$(status collections_skipped)" = - ]
    collections "$(ch 6 rename Work WORK)"
    sleep 1; run_sync
    check "case change: renamed" [ "$(sql "select Name from Shelf where Id='$b'")" = WORK ]
    check "case change: rows moved" [ "$(live_books WORK)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
}

test_collections_delete() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)"
    run_sync
    b=$(shelf_uuid Business)
    collections "$(ch 2 delete Business -)"
    sleep 1; run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "shelf marked deleted" [ "$(sql "select _IsDeleted from Shelf where Id='$b'")" = true ]
    check "no live rows" [ -z "$(live_books Business)" ]
    check "rows marked deleted" [ "$(sql "select count(*) from ShelfContent where ShelfName='Business' and _IsDeleted='true'")" = 1 ]
    check "user shelf untouched" [ "$(live_books Other)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
    stamp=$(modified Business)
    collections "$(ch 3 delete Business -)"
    sleep 1; run_sync
    check "delete of a deleted shelf: no write" [ "$(modified Business)" = "$stamp" ]
    collections "$(ch 4 add Business first-book.epub)"
    sleep 1; run_sync
    check "add after delete: the shelf comes back" [ "$(sql "select Id || ' ' || _IsDeleted from Shelf where Name='Business'")" = "$b false" ]
    check "add after delete: book on it" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

user_shelf() { # user_shelf <name> <ContentId file name>: a shelf made on the Kobo, with the values of a real one
    sql "insert into Shelf values('2026-12-26T21:54:23Z','$1','$1','2026-12-26T21:54:23Z','$1',NULL,'false','true','false')"
    sql "insert into ShelfContent values('$1','file:///mnt/onboard/tesseract/$2','2026-12-26T21:54:23Z','false','false')"
}
user_row() { sql "select Id || '|' || InternalName || '|' || Name || '|' || quote(Type) || '|' || _IsDeleted from Shelf where Id <> 'other-shelf' and Name <> 'Up next' order by Id"; }

test_collections_user_shelf_add_remove() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    user_shelf 'Test shelf' first-book.epub
    collections "$(ch 1 add 'test shelf' second-book.epub)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "add: no second shelf, Type stays NULL" [ "$(user_row)" = "Test shelf|Test shelf|Test shelf|NULL|false" ]
    check "add: both books" [ "$(live_books 'Test shelf')" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "add: shelf LastModified set" [ "$(modified 'Test shelf')" != 2026-12-26T21:54:23Z ]
    collections "$(ch 2 remove 'Test shelf' first-book.epub)"
    sleep 1; run_sync
    check "remove: one book left" [ "$(live_books 'Test shelf')" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "no skip" [ "$(status collections_skipped)" = - ]
}

test_collections_user_shelf_rename() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    user_shelf 'Test shelf' first-book.epub
    collections "$(ch 1 rename 'Test shelf' 'Test shelf two')"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "renamed, the Id is the new name" [ "$(user_row)" = "Test shelf two|Test shelf two|Test shelf two|NULL|false" ]
    check "rows moved" [ "$(live_books 'Test shelf two')$(live_books 'Test shelf')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

deleted_user_shelf() { # the row that the Kobo keeps after a delete on the device; it removes the ShelfContent rows
    sql "insert into Shelf values('2026-12-26T21:54:23Z','Test shelf two','Test shelf two','2026-12-26T22:08:30.318','Test shelf two',NULL,'true','true','false')"
}

test_collections_user_shelf_rename_to_a_used_id() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    user_shelf Travel first-book.epub
    deleted_user_shelf
    collections "$(ch 1 rename Travel 'Test shelf two')"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "renamed with the old Id; the deleted row stays" [ "$(user_row)" = "Test shelf two|Test shelf two|Test shelf two|NULL|true
Travel|Test shelf two|Test shelf two|NULL|false" ]
    check "the book is on the shelf" [ "$(live_books 'Test shelf two')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "no skip" [ "$(status collections_skipped)" = - ]
}

test_collections_user_shelf_add_after_delete() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    deleted_user_shelf
    collections "$(ch 1 add 'Test shelf two' first-book.epub)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "one live shelf of the name" [ "$(sql "select Id || ' ' || Type from Shelf where Name='Test shelf two' and _IsDeleted='false'")" = "$(shelf_uuid 'Test shelf two') UserTag" ]
    check "the deleted row stays" [ "$(sql "select _IsDeleted from Shelf where Id='Test shelf two'")" = true ]
    check "the book is on the shelf" [ "$(live_books 'Test shelf two')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    collections "$(ch 2 rename 'Test shelf two' Work)"
    sleep 1; run_sync
    check "rename beside the deleted row: no skip" [ "$(status collections_skipped)" = - ]
    check "rename beside the deleted row: book moved" [ "$(live_books Work)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

test_collections_user_shelf_delete() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    user_shelf 'Test shelf' first-book.epub
    collections "$(ch 1 delete 'Test shelf' -)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "shelf marked deleted" [ "$(user_row)" = "Test shelf|Test shelf|Test shelf|NULL|true" ]
    check "no live rows" [ -z "$(live_books 'Test shelf')" ]
}

test_collections_two_shelves_of_one_name() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    user_shelf Travel first-book.epub
    sql "insert into Shelf values('2026-01-01T00:00:00Z','device-travel','Travel','2026-01-01T00:00:00Z','Travel','UserTag','false','true','false')"
    both="file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub "
    collections "$(ch 1 add Travel second-book.epub)" "$(ch 2 rename Travel Work)" "$(ch 3 rename Travel Travel)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "rename skipped, a rename to the same name is not" [ "$(status collections_skipped)" = 2 ]
    check "both shelves keep their name" [ "$(sql "select count(*) from Shelf where Name='Travel' and _IsDeleted='false'")" = 2 ]
    check "both books stay" [ "$(live_books Travel)" = "$both" ]
    collections "$(ch 4 delete Travel -)"
    sleep 1; run_sync
    check "delete: one shelf stays" [ "$(sql "select count(*) from Shelf where Name='Travel' and _IsDeleted='false'")" = 1 ]
    check "delete: its books stay" [ "$(live_books Travel)" = "$both" ]
}

test_collections_add_after_rename() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 rename Business Work)" "$(ch 3 add Business first-book.epub)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "renamed shelf keeps the derived id" [ "$(sql "select Id from Shelf where Name='Work'")" = "$(shelf_uuid Business)" ]
    check "new shelf with the id of name and change id" [ "$(sql "select Id from Shelf where Name='Business'")" = "$(shelf_uuid 'Business 3')" ]
    check "both shelves have the book" [ "$(live_books Business)$(live_books Work)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/first-book.epub " ]
}

collections_refused_case() { # <description>: the collections file in place must be refused
    run_sync
    check "$1: result collections_refused" [ "$(status result)" = collections_refused ]
    check "$1: no category shelf" [ "$(sql "select Name from Shelf order by 1" | tr '\n' ' ')" = "Other Up next " ]
    check "$1: Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "$1: books downloaded" [ "$(status downloaded)" = 2 ]
    check "$1: last id unchanged" [ "$(cat "$R/$LAST_FILE")" = 0 ]
    check "$1: status collections_last 0" [ "$(status collections_last)" = 0 ]
}

test_collections_refused() {
    for c in nonprintable version count op id0 idlead id13 name digit long42 upnext upnexttarget localname \
        renamearg deletearg addarg order dupid cr notab extra; do
        setup "collections_refused_$c"
        book id:aaa1 first-book.epub 100
        book id:bbb2 second-book.epub 100
        manifest; upnext first-book.epub
        echo 0 > "$R/$LAST_FILE"
        collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Fiction second-book.epub)" \
            "$(ch 3 rename Fiction Novels)" "$(ch 4 delete Business -)"
        f=$D/files/sync/collections.txt
        edit() { sed "$1" "$f" > "$f.new" && mv "$f.new" "$f"; }
        case $c in
            nonprintable) put_byte "$f" second-book.epub 'b"\x00"' ;;
            version) edit '1s/^tesseract-collections 2 /tesseract-collections 1 /' ;;
            count) edit '1s/^tesseract-collections 2 4 /tesseract-collections 2 5 /' ;;
            op) edit "2s/${TAB}add${TAB}/${TAB}move${TAB}/" ;;
            id0) edit "2s/^1${TAB}/0${TAB}/" ;;
            idlead) edit "3s/^2${TAB}/02${TAB}/" ;;
            id13) edit "5s/^4${TAB}/1234567890123${TAB}/" ;;
            name) edit '2s/Business/Business\/Work/' ;;
            digit) edit '2s/Business/9 Business/' ;;
            long42) edit '2s/Business/Abcdefghijklmnopqrstuvwxyz abcdefghijklmno/' ;;
            upnext) edit '2s/Business/up NEXT/' ;;
            upnexttarget) edit '4s/Novels$/Up Next/' ;;
            localname) edit '3s/second-book\.epub$/Second Book.epub/' ;;
            renamearg) edit '4s/Novels$/Bad\/Name/' ;;
            deletearg) edit '5s/-$/x/' ;;
            addarg) edit '2s/first-book\.epub$/-/' ;;
            order) edit "3s/^2${TAB}/5${TAB}/" ;;
            dupid) edit "3s/^2${TAB}/1${TAB}/" ;;
            cr) edit "2s/\$/$(printf '\r')/" ;;
            notab) edit "2s/$TAB/ /" ;;
            extra) edit "2s/\$/${TAB}x/" ;;
        esac
        collections_refused_case "$c"
    done
}

test_collections_change_skipped() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    sql "insert into Shelf values('2026-01-01T00:00:00Z','system-shelf','Kobo Plus','2026-01-01T00:00:00Z','Kobo Plus','SystemTag','false','true','true')"
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Business not-here.epub)" \
        "$(ch 3 add 'kobo plus' second-book.epub)" "$(ch 4 add Fiction second-book.epub)" \
        "$(ch 5 rename Fiction other)" "$(ch 6 rename Business Novels)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "other changes applied: Novels" [ "$(live_books Novels)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "other changes applied: Fiction kept its name" [ "$(live_books Fiction)" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "user shelf untouched" [ "$(sql "select Name || ' ' || LastModified || ' ' || _IsDeleted from Shelf where Id='other-shelf'")" = "Other 2026-01-01T00:00:00Z false" ]
    check "user shelf books untouched" [ "$(live_books Other)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
    check "shelf of another type untouched" [ "$(sql "select count(*) from ShelfContent where lower(ShelfName)='kobo plus'")" = 0 ]
    check "no row for the missing book" [ "$(sql "select count(*) from ShelfContent where ContentId like '%not-here.epub'")" = 0 ]
    check "skipped ids saved" [ "$(cat "$R/$SKIP_FILE" | tr '\n' ' ')" = "2 3 5 " ]
    check "status collections_skipped" [ "$(status collections_skipped)" = 2,3,5 ]
    check "status collections_last" [ "$(status collections_last)" = 6 ]
}

test_collections_old_ids_skipped() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    echo 5 > "$R/$LAST_FILE"
    collections "$(ch 4 add Business first-book.epub)" "$(ch 5 add Fiction first-book.epub)" "$(ch 6 add Novels first-book.epub)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "ids at or below the last id not applied" [ "$(sql "select count(*) from Shelf where Name in ('Business','Fiction')")" = 0 ]
    check "larger id applied" [ "$(live_books Novels)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "last id 6" [ "$(status collections_last)" = 6 ]
    check "old ids not listed as skipped" [ "$(status collections_skipped)" = - ]
}

test_collections_user_edit_kept() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    book id:ccc3 third-book.epub 100
    manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Business second-book.epub)"
    run_sync
    sql "update ShelfContent set _IsDeleted='true' where ShelfName='Business' and ContentId='file:///mnt/onboard/tesseract/first-book.epub'"
    sql "insert into ShelfContent values('Business','file:///mnt/onboard/tesseract/third-book.epub','2026-01-01T00:00:00Z','false','false')"
    sql "insert into Shelf values('2026-01-01T00:00:00Z','device-travel','Travel','2026-01-01T00:00:00Z','Travel','UserTag','false','true','false')"
    sql "insert into ShelfContent values('Travel','file:///mnt/onboard/tesseract/first-book.epub','2026-01-01T00:00:00Z','false','false')"
    up=$(modified 'Up next'); biz=$(modified Business)
    sleep 1; run_sync
    sleep 1; run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "device edit kept" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/second-book.epub file:///mnt/onboard/tesseract/third-book.epub " ]
    check "Business not written" [ "$(modified Business)" = "$biz" ]
    check "Up next not written" [ "$(modified 'Up next')" = "$up" ]
    check "device shelf untouched" [ "$(live_books Travel)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "device shelf row untouched" [ "$(modified Travel)" = 2026-01-01T00:00:00Z ]
}

stop_fake_sqlite() { # stop_fake_sqlite <shell line>: a sqlite3 that runs the line after the -bail write
    rm "$R/usr/local/tesseract/sqlite3"
    {
        echo '#!/bin/sh'
        echo "$(command -v sqlite3) \"\$@\" || exit \$?"
        echo "case \" \$* \" in *\" -bail \"*) $1 ;; esac"
    } > "$R/usr/local/tesseract/sqlite3"
    chmod 755 "$R/usr/local/tesseract/sqlite3"
}

test_collections_stop_signal_during_write() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "$(ch 1 add Fiction first-book.epub)" "$(ch 2 rename Fiction Novels)" "$(ch 3 add Fiction second-book.epub)"
    stop_fake_sqlite 'kill -TERM $PPID'
    run_sync
    check "stop signal held: result usb_stopped" [ "$(status result)" = usb_stopped ]
    check "stop signal held: last id saved first" [ "$(cat "$R/$LAST_FILE")" = 3 ]
    check "stop signal held: status has the last id" [ "$(status collections_last)" = 3 ]
    rm "$R/usr/local/tesseract/sqlite3"
    ln -s "$(command -v sqlite3)" "$R/usr/local/tesseract/sqlite3"
    sleep 1; run_sync
    check "next run: result ok" [ "$(status result)" = ok ]
    check "next run: no replay, Fiction has the second book only" [ "$(live_books Fiction)" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "next run: Novels has the first book" [ "$(live_books Novels)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "next run: no skip" [ "$(status collections_skipped)" = - ]
}

test_collections_stop_before_save() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Business not-here.epub)"
    stop_fake_sqlite "echo '/dev/mmcblk0p3 /mnt/onboard vfat ro 0 0' > '$R/proc/mounts'"
    run_sync
    check "stopped after the commit: shelf written" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "stopped after the commit: result usb_stopped" [ "$(status result)" = usb_stopped ]
    check "stop log: the guard saw the mount options" grep -q 'stopped: guard: /mnt/onboard opts=ro$' "$D/files/sync/stop.log"
    check "stopped after the commit: last id not saved" [ ! -e "$R/$LAST_FILE" ]
    check "stopped after the commit: skips not saved" [ ! -e "$R/$SKIP_FILE" ]
    rm "$R/usr/local/tesseract/sqlite3"
    ln -s "$(command -v sqlite3)" "$R/usr/local/tesseract/sqlite3"
    echo "/dev/mmcblk0p3 /mnt/onboard vfat rw,noatime 0 0" > "$R/proc/mounts"
    sleep 1; run_sync
    check "next run: result ok" [ "$(status result)" = ok ]
    check "next run: same ids again, no duplicate row" [ "$(sql "select count(*) from ShelfContent where ShelfName='Business'")" = 1 ]
    check "next run: one shelf" [ "$(sql "select count(*) from Shelf where Name='Business'")" = 1 ]
    check "next run: last id saved" [ "$(cat "$R/$LAST_FILE")" = 2 ]
    check "next run: skip saved" [ "$(cat "$R/$SKIP_FILE")" = 2 ]
}

test_collections_skip_file_flushed_first() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$(ch 1 add Business not-here.epub)"
    rm "$T/bin/sync"
    {
        echo '#!/bin/sh'
        echo "[ -e '$R/$SKIP_FILE' ] && [ ! -e '$R/$LAST_FILE' ] && echo skip-only >> '$T/flushes'"
        echo 'exit 0'
    } > "$T/bin/sync"
    chmod 755 "$T/bin/sync"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "a flush with the skip file saved and the last id not yet" grep -q skip-only "$T/flushes"
}

test_collections_other_type_skipped() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    sql "insert into Shelf values('2026-01-01T00:00:00Z','system-shelf','Kobo Plus','2026-01-01T00:00:00Z','Kobo Plus','SystemTag','false','true','true')"
    sql "insert into ShelfContent values('Kobo Plus','file:///mnt/onboard/tesseract/first-book.epub','2026-01-01T00:00:00Z','false','true')"
    collections "$(ch 1 remove 'kobo plus' first-book.epub)" "$(ch 2 rename 'Kobo Plus' Store)" \
        "$(ch 3 delete 'Kobo Plus' -)" "$(ch 4 delete Nothing -)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "shelf of another type untouched" [ "$(sql "select Name || ' ' || LastModified || ' ' || _IsDeleted from Shelf where Id='system-shelf'")" = "Kobo Plus 2026-01-01T00:00:00Z false" ]
    check "its row untouched" [ "$(live_books 'Kobo Plus')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "changes to a shelf of another type skipped; a missing shelf is applied" [ "$(status collections_skipped)" = 1,2,3 ]
}

test_collections_write_failed() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "$(ch 1 add Business first-book.epub)" "$(ch 2 add Fiction second-book.epub)"
    sql "create trigger stop_fiction before insert on ShelfContent when new.ShelfName = 'Fiction' begin select raise(abort, 'stop'); end;"
    run_sync
    check "result collection_failed" [ "$(status result)" = collection_failed ]
    check "one transaction: no Business shelf" [ "$(sql "select count(*) from Shelf where Name='Business'")" = 0 ]
    check "one transaction: no Up next shelf" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 0 ]
    check "failed write: last id not saved" [ ! -e "$R/$LAST_FILE" ]
    check "failed write: status collections_last 0" [ "$(status collections_last)" = 0 ]
}

test_collections_skipped_cap() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    seq 1 45 > "$R/$SKIP_FILE"
    echo 45 > "$R/$LAST_FILE"
    set --
    for i in $(seq 46 55); do set -- "$@" "$(ch "$i" add Business gone.epub)"; done
    collections "$@"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "50 most recent skips, ascending" [ "$(cat "$R/$SKIP_FILE")" = "$(seq 6 55)" ]
    check "status lists the same" [ "$(status collections_skipped)" = "$(seq 6 55 | tr '\n' ',' | sed 's/,$//')" ]
}

put_byte() { # put_byte <file> <text> <python bytes literal to add after the text>
    python3 -c 'import sys; p = sys.argv[1]; d = open(p, "rb").read(); t = sys.argv[2].encode(); open(p, "wb").write(d.replace(t + b"\n", t + eval(sys.argv[3]) + b"\n"))' "$1" "$2" "$3"
}

test_nonprintable_refused() {
    book id:aaa1 first-book.epub 100
    manifest; upnext first-book.epub
    put_byte "$D/files/sync/manifest.txt" first-book.epub 'b"\x00x"'
    run_sync
    check "manifest with NUL: manifest_refused" [ "$(status result)" = manifest_refused ]
    check "manifest with NUL: no book" [ -z "$(ls "$R/mnt/onboard/tesseract")" ]
    setup nonprintable_upnext
    book id:aaa1 first-book.epub 100
    manifest; upnext first-book.epub
    put_byte "$D/files/sync/upnext.txt" first-book.epub 'b"\x01"'
    run_sync
    check "up next with a control byte: upnext_refused" [ "$(status result)" = upnext_refused ]
    setup nonprintable_state
    book id:old1 old-book.epub 100
    local_book id:old1 old-book.epub
    put_byte "$R/mnt/onboard/.adds/tesseract/state" old-book.epub 'b"\x00"'
    MANIFEST_LINES=
    book id:aaa1 first-book.epub 100
    manifest; upnext
    run_sync
    check "state with NUL: refused, so the dropped book is not deleted" [ -f "$R/mnt/onboard/tesseract/old-book.epub" ]
    check "state with NUL: logged" grep -q 'state file refused' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
}

test_printable_fails_closed() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    mkdir -p "$T/badtr"
    # tr fails on the printable check only; other calls go to the real tr
    {
        echo '#!/bin/sh'
        echo 'case "$*" in *040-*) exit 2 ;; esac'
        echo 'IFS=:; for d in $PATH; do [ -x "$d/tr" ] && ! [ "$d/tr" -ef "$0" ] && exec "$d/tr" "$@"; done; exit 2'
    } > "$T/badtr/tr"
    chmod 755 "$T/badtr/tr"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/badtr:$T/bin:$PATH $TEST_SH "$SYNC_SH" > "$T/stdout" 2>&1
    check "failed tr: manifest refused" [ "$(status result)" = manifest_refused ]
    check "failed tr: no book" [ -z "$(ls "$R/mnt/onboard/tesseract")" ]
}

test_drop_count_kept_after_stop() {
    for i in 1 2 3; do book id:old$i old-$i.epub 100; local_book id:old$i old-$i.epub; done
    MANIFEST_LINES=
    manifest 0; upnext
    mtime=$(head -n 1 "$D/files/sync/manifest.txt" | cut -d' ' -f5)
    rm "$T/bin/sync"
    {
        echo '#!/bin/sh'
        echo "n=\$(ls '$R/mnt/onboard/tesseract' | grep -c '')"
        echo "[ \$n -lt 3 ] && echo '/dev/mmcblk0p3 /mnt/onboard vfat ro 0 0' > '$R/proc/mounts'"
        echo 'exit 0'
    } > "$T/bin/sync"
    chmod 755 "$T/bin/sync"
    run_sync
    check "stopped after the first delete" [ "$(status result)" = usb_stopped ]
    check "2 books left" [ "$(ls "$R/mnt/onboard/tesseract" | grep -c '')" = 2 ]
    check "drop count 1 kept" [ "$(cat "$R/mnt/onboard/.adds/tesseract/drops" 2>/dev/null)" = "$mtime 1" ]
}

test_name_checked_after_read() {
    book id:aaa1 first-book.epub 100; manifest; upnext
    m=$D/files/sync/manifest.txt
    sed '2s/first-book\.epub$/..\/escape.epub/' "$m" > "$m.new" && mv "$m.new" "$m"
    mkdir -p "$T/lenient"
    # a grep whose line check lets every line pass, as busybox grep does for a line with a NUL
    {
        echo '#!/bin/sh'
        echo '[ "$1" = -Evxc ] && { echo 0; exit 1; }'
        echo 'IFS=:; for d in $PATH; do [ -x "$d/grep" ] && ! [ "$d/grep" -ef "$0" ] && exec "$d/grep" "$@"; done; exit 2'
    } > "$T/lenient/grep"
    chmod 755 "$T/lenient/grep"
    TESSERACT_ROOT=$R FAKE_DBX=$D PATH=$T/lenient:$T/bin:$PATH $TEST_SH "$SYNC_SH" > "$T/stdout" 2>&1
    check "name refused after read" [ "$(status result)" = manifest_refused ]
    check "no download" [ "$(downloads)" = 0 ]
    check "nothing outside the book folder" [ ! -e "$R/mnt/onboard/escape.epub" ]
}

WRITES_LAST=mnt/onboard/.adds/tesseract/writes.last
WRITES_SKIP=mnt/onboard/.adds/tesseract/writes.skipped
PENDING=mnt/onboard/.adds/tesseract/rescan.pending
READ_AT=2026-12-28T01:38:54Z
writes() { # writes <"id<TAB>op<TAB>name<TAB>last read<TAB>a<TAB>b"...>
    { echo "tesseract-writes 1 $# $(now_iso)"; for n in "$@"; do echo "$n"; done; } > "$D/files/sync/kobo-writes.txt"
}
wr() { printf '%s\t%s\t%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" "$5" "$6"; } # wr <id> <op> <name> <last read> <a> <b>: one change line
hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
POINT='OEBPS/ch2.xhtml#point(/1/2/20/1:0)'
read_book() { # read_book <id> <name>: a book on the Kobo that the user started
    book "$1" "$2" 100; local_book "$1" "$2"
    sql "insert into content values('file:///mnt/onboard/tesseract/$2','6','Old title',1,12,'Old author','OEBPS/ch1.xhtml#point(/1/2/2/1:0)','$READ_AT');
insert into content(ContentID,ContentType,Title) values('file:///mnt/onboard/tesseract/$2#(0)','9','Old title');"
}
row() { sql "select ReadStatus,___PercentRead,quote(ChapterIDBookmarked),Title,quote(Attribution),DateLastRead from content where ContentID='file:///mnt/onboard/tesseract/$1' and ContentType='6'"; }
OLD_ROW="1|12|'OEBPS/ch1.xhtml#point(/1/2/2/1:0)'|Old title|'Old author'|$READ_AT"
reloads() { grep -c pfmRescanBooksFull "$D/qndb.log" 2>/dev/null; }
synced_book() { # synced_book: one started book, and a first run, so the next run changes nothing by itself
    read_book id:aaa1 a-book.epub; manifest; upnext; run_sync
    rm -f "$D/qndb.log"; sleep 1
}

test_writes_position() {
    synced_book
    writes "$(wr 7 position a-book.epub $READ_AT "$(hex "$POINT")" 33)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "position, percent and status 1, the rest unchanged" [ "$(row a-book.epub)" = "1|33|'$POINT'|Old title|'Old author'|$READ_AT" ]
    check "percent is a number" [ "$(sql "select typeof(___PercentRead) || typeof(ReadStatus) from content where ___PercentRead=33")" = integerinteger ]
    check "one reload" [ "$(reloads)" = 1 ]
    check "last id" [ "$(status writes_last) $(cat "$R/$WRITES_LAST")" = "7 7" ]
    check "no skip" [ "$(status writes_skipped)" = - ]
    sql "update content set ___PercentRead=40"
    run_sync
    check "an id is applied once" [ "$(row a-book.epub | cut -d'|' -f2)" = 40 ]
    check "no second reload" [ "$(reloads)" = 1 ]
}

test_writes_status() {
    for s in 0 1 2; do
        setup "writes_status_$s"
        synced_book
        writes "$(wr 1 status a-book.epub $READ_AT $s -)"
        run_sync
        case $s in
            0) want="0|0|NULL" ;;
            *) want="$s|12|'OEBPS/ch1.xhtml#point(/1/2/2/1:0)'" ;;
        esac
        check "status $s" [ "$(row a-book.epub)" = "$want|Old title|'Old author'|$READ_AT" ]
    done
}

test_writes_title() {
    synced_book
    writes "$(wr 1 title a-book.epub $READ_AT "$(hex "Łem's \"Solaris\"; --")" "$(hex "O'Brien")")"
    run_sync
    check "title and author" [ "$(row a-book.epub | cut -d'|' -f4,5)" = "Łem's \"Solaris\"; --|'O''Brien'" ]
    check "values are text" [ "$(sql "select distinct typeof(Title) from content where ContentType='6'")" = text ]
    check "the chapter row keeps its title" [ "$(sql "select Title from content where ContentType='9'")" = "Old title" ]
    writes "$(wr 2 title a-book.epub $READ_AT "$(hex New)" -)"
    run_sync
    check "no author" [ "$(row a-book.epub | cut -d'|' -f4,5)" = "New|NULL" ]
}

test_writes_two_lines_of_one_book() {
    synced_book
    writes "$(wr 1 position a-book.epub $READ_AT "$(hex "$POINT")" 90)" "$(wr 2 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "both applied in order" [ "$(row a-book.epub | cut -d'|' -f1-3)" = "2|90|'$POINT'" ]
}

test_writes_skipped() {
    synced_book
    sql "insert into content(ContentID,ContentType,Title,DateLastRead) values('file:///mnt/onboard/tesseract/no-file.epub','6','Gone',null)"
    before=$(row a-book.epub)
    writes "$(wr 1 status a-book.epub 2026-12-28T01:00:00Z 2 -)" "$(wr 2 status a-book.epub - 2 -)" \
        "$(wr 3 status no-file.epub - 2 -)" "$(wr 4 title a-book.epub $READ_AT "$(hex New)" -)"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "another last read time, and a file that is not on the Kobo: skipped" [ "$(status writes_skipped)" = 1,2,3 ]
    check "the good line applied, the skipped ones not" [ "$(row a-book.epub | cut -d'|' -f1,4)" = "1|New" ]
    check "the row without a file is unchanged" [ "$(sql "select quote(ReadStatus) from content where Title='Gone'")" = NULL ]
    check "last id" [ "$(status writes_last)" = 4 ]
    check "skips saved" [ "$(tr '\n' ' ' < "$R/$WRITES_SKIP")" = "1 2 3 " ]
}

test_writes_never_read() { # DateLastRead NULL and '' are both "-"
    for v in null "''"; do
        setup "writes_never_read_${#v}"
        synced_book
        sql "update content set DateLastRead=$v"
        writes "$(wr 1 status a-book.epub - 2 -)"
        run_sync
        check "applied for DateLastRead $v" [ "$(status writes_skipped) $(row a-book.epub | cut -d'|' -f1)" = "- 2" ]
    done
}

test_writes_book_open() {
    for v in ReadingView FramedDragonPowerView ERROR '' SomeNewView HomePageViewOld; do
        setup "writes_book_open_$v"
        synced_book
        echo "$v" > "$D/view"
        writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
        upnext a-book.epub
        run_sync
        check "view '$v': result ok" [ "$(status result)" = ok ]
        check "view '$v': nothing written" [ "$(row a-book.epub)" = "$OLD_ROW" ]
        check "view '$v': no shelf change" [ -z "$(live_books 'Up next')" ]
        check "view '$v': the change is not confirmed" [ "$(status writes_last)" = 0 ]
        check "view '$v': no reload" [ "$(reloads)" = "" ]
        rm "$D/view"
        run_sync
        check "view '$v': the next run writes" [ "$(row a-book.epub | cut -d'|' -f1)$(status writes_last)" = 21 ]
        check "view '$v': the next run writes the shelf" [ -n "$(live_books 'Up next')" ]
        check "view '$v': one reload" [ "$(reloads)" = 1 ]
    done
}

test_writes_in_the_library() {
    synced_book
    echo DragonLibraryView > "$D/view"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "written" [ "$(row a-book.epub | cut -d'|' -f1)$(status writes_last)" = 21 ]
    check "one reload" [ "$(reloads)" = 1 ]
}

test_reload_waits_for_closed_book() {
    synced_book
    book id:bbb2 b-book.epub 100; manifest
    echo ReadingView > "$D/view"
    run_sync
    check "downloaded" [ "$(status downloaded)" = 1 ]
    check "no reload while a book is open" [ "$(reloads)" = "" ]
    check "the reload is noted" [ -e "$R/$PENDING" ]
    rm "$D/view"
    run_sync
    check "the next run reloads" [ "$(reloads)" = 1 ]
    check "the note is gone" [ ! -e "$R/$PENDING" ]
    run_sync
    check "then no reload" [ "$(reloads)" = 1 ]
}

test_reload_after_book_opened_during_write() {
    synced_book
    printf 'HomePageView\nReadingView\n' > "$D/view"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "written" [ "$(row a-book.epub | cut -d'|' -f1)" = 2 ]
    check "no reload into the open book" [ "$(reloads)" = "" ]
    check "the reload is noted" [ -e "$R/$PENDING" ]
}

test_writes_book_opened_during_plan() { # the plan of many lines takes seconds
    synced_book
    rm "$R/usr/bin/qndb"
    { echo '#!/bin/sh'; echo "[ \"\$2\" = ndbCurrentView ] && ls '$R'/tmp/tesseract.work.*/writes.sql >> '$T/planned' 2>/dev/null"
      echo "exec sh '$HERE/fakes/qndb' \"\$@\""; } > "$R/usr/bin/qndb"
    chmod 755 "$R/usr/bin/qndb"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "written" [ "$(status writes_last)" = 1 ]
    check "the first look at the view comes after the plan" [ "$(grep -c writes.sql "$T/planned")" = "2" ]
}

reload_noted_case() { # <description>: a stop at the first flush after the change; then the next run reloads
    check "$1: result usb_stopped" [ "$(status result)" = usb_stopped ]
    check "$1: the reload is noted" [ -e "$R/$PENDING" ]
}

stop_at_flush() { # stop_at_flush <shell condition>: the mount goes read-only at the first flush at which the condition is true
    rm "$T/bin/sync"
    printf '#!/bin/sh\nif %s; then echo "/dev/mmcblk0p3 /mnt/onboard vfat ro 0 0" > "%s/proc/mounts"; fi\nexit 0\n' "$1" "$R" > "$T/bin/sync"
    chmod 755 "$T/bin/sync"
}

test_reload_noted_before_the_change() {
    synced_book
    book id:bbb2 b-book.epub 100; manifest
    stop_at_flush "[ -e '$R/mnt/onboard/tesseract/b-book.epub' ]"
    run_sync
    reload_noted_case "download"
    setup reload_noted_delete
    synced_book
    MANIFEST_LINES=; manifest 1
    stop_at_flush "[ ! -e '$R/mnt/onboard/tesseract/a-book.epub' ]"
    run_sync
    reload_noted_case "delete"
    setup reload_noted_write
    synced_book
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    stop_at_flush "[ -e '$R/$WRITES_LAST' ]"
    run_sync
    check "write: written" [ "$(row a-book.epub | cut -d'|' -f1)" = 2 ]
    reload_noted_case "write"
}

test_no_reload_note_without_a_change() {
    synced_book
    writes "$(wr 1 status a-book.epub 2020-01-01T00:00:00Z 2 -)"
    run_sync
    check "only a skip: no reload and no note" [ "$(reloads)$(ls "$R/$PENDING" 2>/dev/null)" = "" ]
}

test_writes_only_the_book_row() {
    synced_book
    sql "insert into content(ContentID,ContentType,Title,ReadStatus,DateLastRead) values('file:///mnt/onboard/tesseract/a-book.epub','9','Other row',0,'$READ_AT')"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "the row of another type is unchanged" [ "$(sql "select ReadStatus from content where Title='Other row'")" = 0 ]
}

test_writes_bad_last_id() {
    synced_book
    echo "9x" > "$R/$WRITES_LAST"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "a bad last id counts as 0" [ "$(status writes_last)$(row a-book.epub | cut -d'|' -f1)" = 12 ]
}

test_writes_user_file() { # a file that the sync did not put there
    synced_book
    echo x > "$R/mnt/onboard/tesseract/own.epub"
    sql "insert into content(ContentID,ContentType,Title,ReadStatus) values('file:///mnt/onboard/tesseract/own.epub','6','Own',0)"
    writes "$(wr 1 status own.epub - 2 -)"
    run_sync
    check "skipped and unchanged" [ "$(status writes_skipped)$(sql "select ReadStatus from content where Title='Own'")" = 10 ]
}

test_reload_noted_when_stopped() {
    book id:aaa1 a-book.epub 100; book id:bbb2 b-book.epub 100; manifest; upnext
    echo 28 > "$D/drop_at_bbb2"
    printf 'ReadingView\n' > "$D/view"
    run_sync
    rm "$D/net_down" "$D/drop_at_bbb2" "$D/view"
    check "noted after the first download" [ -e "$R/$PENDING" ]
}

test_reload_failed_stays_noted() {
    book id:aaa1 a-book.epub 100; manifest; upnext
    sed 's/^echo.*qndb.log"$/exit 1/' "$HERE/fakes/qndb" > "$R/usr/bin/qndb"
    run_sync
    check "the reload is noted" [ -e "$R/$PENDING" ]
}

test_writes_keep_the_file() { # a position or a start that waits counts as started: the download must not replace the file
    for c in "position $(hex "$POINT") 33 kept" "status 1 - kept" "status 2 - kept" "status 0 - replaced"; do
        set -- $c
        setup "writes_keep_$1_$2"
        book id:aaa1 a-book.epub 100; local_book id:aaa1 a-book.epub
        sql "insert into content(ContentID,ContentType,Title,ReadStatus,___PercentRead) values('file:///mnt/onboard/tesseract/a-book.epub','6','t',0,0)"
        cp "$T/books/a-book.epub" "$T/old"
        MANIFEST_LINES=; book id:aaa1 a-book.epub 200; manifest; upnext
        writes "$(wr 1 "$1" a-book.epub - "$2" "$3")"
        run_sync
        if cmp -s "$T/old" "$R/mnt/onboard/tesseract/a-book.epub"; then got=kept; else got=replaced; fi
        check "$1 $3: $4" [ "$got" = "$4" ]
        check "$1 $3: applied" [ "$(status writes_last)$(status writes_skipped)" = 1- ]
    done
}

test_writes_missing() {
    synced_book
    run_sync
    check "no file is no failure" [ "$(status result) $(status writes_last)" = "ok 0" ]
}

test_writes_switch() {
    synced_book
    mkdir "$D/files/sync/kobo-writes.txt"
    run_sync
    check "another 409 is no failure, and logged" grep -q 'writes download failed: HTTP 409' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
}

writes_refused_case() { # <description>
    rm -f "$D/files/sync/status.txt"
    run_sync
    check "$1: refused" [ "$(status result)" = writes_refused ]
    check "$1: nothing written" [ "$(row a-book.epub)" = "$OLD_ROW" ]
    check "$1: last id 0" [ "$(status writes_last)" = 0 ]
}

test_writes_refused() {
    synced_book
    good=$(wr 1 status a-book.epub $READ_AT 2 -)
    p=$(hex "$POINT")
    long=$(printf 'a%.0s' $(seq 1 801)); far=$(printf 'a%.0s' $(seq 1 480))
    writes "$good"; sed -i.b 's/^tesseract-writes 1 /tesseract-writes 2 /' "$D/files/sync/kobo-writes.txt"; writes_refused_case "another version"
    writes "$good"; sed -i.b 's/^tesseract-writes 1 1/tesseract-writes 1 2/' "$D/files/sync/kobo-writes.txt"; writes_refused_case "line count"
    writes "$good" "$good"; writes_refused_case "an id two times"
    writes "$good"; printf '%s' "$(cat "$D/files/sync/kobo-writes.txt")" > "$T/cut"; cp "$T/cut" "$D/files/sync/kobo-writes.txt"; writes_refused_case "no line end"
    for l in "$(wr 2 erase a-book.epub $READ_AT 2 -)" "$(wr 2 status ../a.epub $READ_AT 2 -)" "$(wr 2 status a-book.epub '' 2 -)" \
        "$(wr 2 status a-book.epub "x'y" 2 -)" "$(wr 2 status a-book.epub $READ_AT 3 -)" "$(wr 2 status a-book.epub $READ_AT 2 1)" \
        "$(wr 2 position a-book.epub $READ_AT "$p" 0)" "$(wr 2 position a-book.epub $READ_AT "$p" 101)" \
        "$(wr 2 position a-book.pdf $READ_AT "$p" 5)" "$(wr 2 position a-book.kepub.epub $READ_AT "$p" 5)" \
        "$(wr 2 position a-book.epub $READ_AT "$(hex 'ch1.xhtml')" 5)" "$(wr 2 position a-book.epub $READ_AT "$(hex 'c#d#point(/1/2:0)')" 5)" \
        "$(wr 2 position a-book.epub $READ_AT "$(hex "$far$POINT")" 5)" \
        "$(wr 2 title a-book.epub $READ_AT abc -)" "$(wr 2 title a-book.epub $READ_AT ZZ -)" "$(wr 2 title a-book.epub $READ_AT - -)" \
        "$(wr 2 title a-book.epub $READ_AT 410a42 -)" "$(wr 2 title a-book.epub $READ_AT 41 7f)" "$(wr 2 title a-book.epub $READ_AT "$(hex "$long")" -)" \
        "$(wr 2 title a-book.epub $READ_AT 41 "$(hex "$long")")"; do
        writes "$good" "$l"; writes_refused_case "line $(printf '%.60s' "$l" | tr '\t' ' ')"
    done
}

test_writes_limits_allowed() { # the longest values of check_writes in bot/kobo.py
    synced_book
    top=$(printf 'a%.0s' $(seq 1 800)); far=$(printf 'a%.0s' $(seq 1 466))
    writes "$(wr 1 position a-book.epub $READ_AT "$(hex "$far$POINT")" 100)" "$(wr 2 title a-book.epub $READ_AT "$(hex "$top")" "$(hex "$top")")"
    run_sync
    check "position of 500 bytes, title and author of 800" [ "$(sql "select length(ChapterIDBookmarked) || ' ' || length(Title) || ' ' || length(Attribution) from content where ContentType='6'")" = "500 800 800" ]
}

test_writes_failed() {
    synced_book
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)" "$(wr 2 title a-book.epub $READ_AT "$(hex New)" -)"
    sql "create trigger stop_title before update of Title on content begin select raise(abort, 'stop'); end;"
    run_sync
    check "result writes_failed" [ "$(status result)" = writes_failed ]
    check "one transaction: nothing written" [ "$(row a-book.epub)" = "$OLD_ROW" ]
    check "not confirmed" [ "$(status writes_last)" = 0 ]
    check "the error can come after the commit, so a reload" [ "$(reloads)" = 1 ]
}

test_writes_error_after_commit() {
    synced_book
    stop_fake_sqlite 'exit 1'
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "written, with an error" [ "$(row a-book.epub | cut -d'|' -f1) $(status result)" = "2 writes_failed" ]
    check "the reload is done" [ "$(reloads)" = 1 ]
}

test_writes_book_opened_during_flush() {
    synced_book
    rm "$T/bin/sync"
    printf '#!/bin/sh\nls "%s"/tmp/tesseract.work.*/writes.sql >/dev/null 2>&1 && echo ReadingView > "%s/view"\nexit 0\n' "$R" "$D" > "$T/bin/sync"
    chmod 755 "$T/bin/sync"
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "nothing written to the open book" [ "$(row a-book.epub)$(status writes_last)" = "${OLD_ROW}0" ]
    check "no note without a change" [ ! -e "$R/$PENDING" ]
}

test_old_reload_note_kept_by_a_skip() {
    synced_book
    : > "$R/$PENDING"
    writes "$(wr 1 status a-book.epub 2020-01-01T00:00:00Z 2 -)"
    run_sync
    check "the reload of an earlier run is done" [ "$(reloads)" = 1 ]
}

test_reload_note_not_writable() {
    synced_book
    ln -s "$T/missing/file" "$R/$PENDING"
    book id:bbb2 b-book.epub 100; manifest
    writes "$(wr 1 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "the run goes on and reports it" [ "$(status result)$(status writes_last)" = reload_note_failed0 ]
    check "no change that Nickel would not read" [ "$(row a-book.epub)$(status downloaded)" = "${OLD_ROW}0" ]
    MANIFEST_LINES=; manifest 1
    run_sync
    check "no delete" [ "$(status deleted)" = 0 ]
    rm "$R/$PENDING"
    book id:bbb2 b-book.epub 100; manifest 1
    run_sync
    check "the next good run does the changes" [ "$(status downloaded) $(status deleted) $(reloads)" = "1 1 1" ]
}

test_writes_stop_signal_during_write() {
    synced_book
    writes "$(wr 3 status a-book.epub $READ_AT 2 -)"
    stop_fake_sqlite 'kill -TERM $PPID'
    run_sync
    check "result usb_stopped" [ "$(status result)" = usb_stopped ]
    check "the id of the written line is saved and in the status" [ "$(cat "$R/$WRITES_LAST") $(status writes_last)" = "3 3" ]
    check "the reload is noted" [ -e "$R/$PENDING" ]
}

test_writes_ids_of_shelves_apart() {
    synced_book
    collections "$(ch 5 add Business a-book.epub)"
    writes "$(wr 2 status a-book.epub $READ_AT 2 -)"
    run_sync
    check "each file has its own last id" [ "$(status collections_last) $(status writes_last)" = "5 2" ]
    check "both written" [ "$(row a-book.epub | cut -d'|' -f1) $(live_books Business)" = "2 file:///mnt/onboard/tesseract/a-book.epub " ]
}

# --- runner ------------------------------------------------------------------

ALL=$(sed -n 's/^\(test_[a-z_0-9]*\)() {.*$/\1/p' "$0")
[ $# -gt 0 ] && ALL=$*
for t in $ALL; do
    CASE_FAIL=0
    setup "$t"
    $t
    if [ $CASE_FAIL = 0 ]; then PASS=$((PASS + 1)); echo "ok   $t"
    else FAIL=$((FAIL + 1)); FAILED="$FAILED $t"; echo "FAIL $t"; fi
done
if [ -n "$KEEP" ]; then echo "test files kept in $BASE"; else rm -rf "$BASE"; fi
echo "$PASS passed, $FAIL failed$FAILED"
[ $FAIL = 0 ]
