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
create table content(ContentID TEXT NOT NULL, ContentType TEXT NOT NULL, Title TEXT, ReadStatus INT, ___PercentRead INTEGER, PRIMARY KEY(ContentID, ContentType));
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
collections() { # collections <"collection<TAB>local name"...>
    { echo "tesseract-collections 1 $# $(now_iso)"; for n in "$@"; do echo "$n"; done; } > "$D/files/sync/collections.txt"
}
shelf_uuid() { # independent shelf id: the first 32 hex digits of sha256("tesseract-shelf " + name), UUID-shaped
    python3 -c '
import hashlib, sys
h = hashlib.sha256(("tesseract-shelf " + sys.argv[1]).encode()).hexdigest()[:32]
print("-".join((h[:8], h[8:12], h[12:16], h[16:20], h[20:])))' "$1"
}
live_books() { # live_books <shelf name>: live ContentIds of the shelf, space-separated
    sql "select ContentId from ShelfContent where ShelfName='$1' and _IsDeleted='false' order by 1" | tr '\n' ' '
}
SHELVES_FILE=mnt/onboard/.adds/tesseract/shelves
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
    check "status header" [ "$(head -n 1 "$D/files/sync/status.txt")" = "tesseract-status 1" ]
    check "status keys in order" [ "$(sed 1d "$D/files/sync/status.txt" | cut -d= -f1 | tr '\n' ' ')" = "time result downloaded deleted kept_started db_sha256 " ]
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

manifest_refused_case() { # <description> : the manifest in place must be refused
    local_book id:old1 old-book.epub
    sql "insert into content values('file:///mnt/onboard/tesseract/x.epub','6','x',0,0)"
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
    sleep 1
    check "sync ran on each event" [ "$(grep -c sync "$D/sync.log")" = 3 ]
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
    sql "insert into content values('file:///mnt/onboard/tesseract/started-book.epub','6','s',1,12)"
    sql "insert into content values('file:///mnt/onboard/tesseract/fresh-book.epub','6','f',0,0)"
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
    sql "insert into content values('file:///mnt/onboard/tesseract/z.epub','6','z',2,100)"
    run_sync
    check "one copy uploaded" [ "$(db_uploads)" = 1 ]
    f=$(ls "$D"/files/sync/db/*)
    check "copy path" sh -c "basename '$f' | grep -Eq '^[0-9]{8}T[0-9]{6}Z\.sqlite\.gz$'"
    gunzip -c "$f" > "$T/copy.sqlite"
    check "user table cleared" [ "$(sqlite3 "$T/copy.sqlite" 'select count(*) from user')" = 0 ]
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
    check "NickelMenu items" [ "$(cat "$REPO/src/mnt/onboard/.adds/nm/tesseract")" = "menu_item:main:Tesseract: sync now:cmd_spawn:quiet:/bin/sh /usr/local/tesseract/sync.sh
menu_item:main:Tesseract: flush:cmd_spawn:quiet:sync" ]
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
    collections "Business${TAB}first-book.epub"
    rm "$R/usr/local/tesseract/sqlite3"
    {
        echo '#!/bin/sh'
        echo 'case " $* " in *" -safe "*|*".backup "*|*"delete from user; vacuum;"*) ;; *) echo "sqlite3 call without -safe: $*" >> "$UNSAFE_LOG"; exit 1 ;; esac'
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
    check "no shelf list" [ ! -e "$R/$SHELVES_FILE" ]
}

test_collections_written() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    book id:ccc3 third-book.pdf 100
    manifest; upnext third-book.pdf
    collections "Business${TAB}first-book.epub" "Self Help & Mind-set${TAB}second-book.epub" \
        "Business${TAB}third-book.pdf" "Self Help & Mind-set${TAB}first-book.epub"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    b=$(shelf_uuid Business); s=$(shelf_uuid "Self Help & Mind-set")
    check "Business shelf with the derived id" [ "$(sql "select Id || ' ' || InternalName || ' ' || Type || ' ' || _IsDeleted || ' ' || _IsVisible from Shelf where Name='Business'")" = "$b Business UserTag false true" ]
    check "second shelf with the derived id" [ "$(sql "select Id from Shelf where Name='Self Help & Mind-set'")" = "$s" ]
    check "Business books" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/third-book.pdf " ]
    check "second shelf books" [ "$(live_books 'Self Help & Mind-set')" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/third-book.pdf " ]
    check "user shelf untouched" [ "$(sql "select count(*) from ShelfContent where ShelfName='Other' and _IsDeleted='false'")" = 1 ]
    check "shelf list: name TAB id" [ "$(sort "$R/$SHELVES_FILE")" = "$(printf 'Business\t%s\nSelf Help & Mind-set\t%s' "$b" "$s")" ]
    check "no temp shelf list left" [ ! -e "$R/$SHELVES_FILE.tmp" ]
}

test_collections_unchanged() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub" "Fiction${TAB}second-book.epub"
    run_sync
    up=$(sql "select LastModified from Shelf where Name='Up next'")
    biz=$(sql "select LastModified from Shelf where Name='Business'")
    sleep 1
    run_sync
    check "same rows: Business not written" [ "$(sql "select LastModified from Shelf where Name='Business'")" = "$biz" ]
    check "same rows: Up next not written" [ "$(sql "select LastModified from Shelf where Name='Up next'")" = "$up" ]
    check "same rows: no rescan on the second run" [ "$(grep -c '' "$D/qndb.log")" = 1 ]
    collections "Business${TAB}first-book.epub" "Business${TAB}second-book.epub" "Fiction${TAB}second-book.epub"
    sleep 1
    run_sync
    check "category changed: Business has 2 books" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub file:///mnt/onboard/tesseract/second-book.epub " ]
    check "category changed: Up next not written" [ "$(sql "select LastModified from Shelf where Name='Up next'")" = "$up" ]
}

collections_refused_case() { # <description>: the collections file in place must be refused
    run_sync
    check "$1: result collections_refused" [ "$(status result)" = collections_refused ]
    check "$1: no category shelf" [ "$(sql "select Name from Shelf order by 1" | tr '\n' ' ')" = "Other Up next " ]
    check "$1: Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "$1: books downloaded" [ "$(status downloaded)" = 2 ]
}

test_collections_refused() {
    for c in nonprintable version count name upnext localname notinmanifest dupline dupcase cr notab long long42 digit; do
        setup "collections_refused_$c"
        book id:aaa1 first-book.epub 100
        book id:bbb2 second-book.epub 100
        manifest; upnext first-book.epub
        collections "Business${TAB}first-book.epub" "Fiction${TAB}second-book.epub"
        f=$D/files/sync/collections.txt
        edit() { sed "$1" "$f" > "$f.new" && mv "$f.new" "$f"; }
        case $c in
            nonprintable) put_byte "$f" second-book.epub 'b"\x00"' ;;
            version) edit '1s/^tesseract-collections 1 /tesseract-collections 2 /' ;;
            count) edit '1s/^tesseract-collections 1 2 /tesseract-collections 1 3 /' ;;
            name) edit '2s/^Business/Business\/Work/' ;;
            upnext) edit '2s/^Business/up NEXT/' ;;
            localname) edit '3s/second-book\.epub$/Second Book.epub/' ;;
            notinmanifest) edit '3s/second-book\.epub$/other-book.epub/' ;;
            dupline) collections "Business${TAB}first-book.epub" "Business${TAB}first-book.epub" ;;
            dupcase) collections "Business${TAB}first-book.epub" "business${TAB}second-book.epub" ;;
            cr) edit "2s/\$/$(printf '\r')/" ;;
            notab) edit "2s/$TAB/ /" ;;
            long) edit '2s/^Business/Abcdefghijklmnopqrstuvwxyz abcdefghijklmnop/' ;;
            long42) edit '2s/^Business/Abcdefghijklmnopqrstuvwxyz abcdefghijklmno/' ;;
            digit) edit '2s/^Business/9 Business/' ;;
        esac
        collections_refused_case "$c"
    done
}

test_collections_name_41_characters() {
    name41="Abcdefghijklmnopqrstuvwxyz abcdefghijklmn"
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "$name41${TAB}first-book.epub"
    run_sync
    check "41 characters: result ok" [ "$(status result)" = ok ]
    check "41 characters: shelf written" [ "$(live_books "$name41")" = "file:///mnt/onboard/tesseract/first-book.epub " ]
}

test_collections_name_collision() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    sql "insert into Shelf values('2026-01-01T00:00:00Z','user-business','business','2026-01-01T00:00:00Z','business','UserTag','false','true','true')"
    sql "insert into ShelfContent values('business','file:///mnt/onboard/tesseract/keep-me.epub','2026-01-01T00:00:00Z','false','true')"
    sql "insert into Shelf values('2026-01-01T00:00:00Z','user-fiction-old','Fiction','2026-01-01T00:00:00Z','Fiction','UserTag','true','true','true')"
    collections "Business${TAB}first-book.epub" "Fiction${TAB}second-book.epub"
    run_sync
    check "result collections_refused" [ "$(status result)" = collections_refused ]
    check "collision logged" grep -q 'collection name refused: Business' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
    check "user shelf untouched" [ "$(sql "select Id || ' ' || Name || ' ' || LastModified || ' ' || _IsDeleted from Shelf where Id='user-business'")" = "user-business business 2026-01-01T00:00:00Z false" ]
    check "user shelf books untouched" [ "$(live_books business)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
    check "no Business shelf" [ "$(sql "select count(*) from Shelf where Name='Business'")" = 0 ]
    check "no Business rows" [ "$(sql "select count(*) from ShelfContent where ShelfName='Business'")" = 0 ]
    check "a deleted user shelf is no collision: Fiction written" [ "$(live_books Fiction)" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "Up next written" [ "$(live_books 'Up next')" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "shelf list has Fiction only" [ "$(cut -f1 "$R/$SHELVES_FILE")" = Fiction ]
}

test_collections_removed() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub" "Fiction${TAB}second-book.epub"
    run_sync
    rm "$D/files/sync/collections.txt"
    sleep 1; run_sync
    check "missing file: nothing deleted" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    collections "Fiction${TAB}second-book.epub" "Bad/Name${TAB}first-book.epub"
    sleep 1; run_sync
    check "refused file: nothing deleted" [ "$(sql "select _IsDeleted from Shelf where Name='Business'")" = false ]
    check "refused file: shelf list kept" [ "$(cut -f1 "$R/$SHELVES_FILE" | sort | tr '\n' ' ')" = "Business Fiction " ]
    collections "Fiction${TAB}second-book.epub"
    sleep 1; run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "removed category: shelf marked deleted" [ "$(sql "select _IsDeleted from Shelf where Id='$(shelf_uuid Business)'")" = true ]
    check "removed category: no live rows" [ -z "$(live_books Business)" ]
    check "removed category: rows marked deleted" [ "$(sql "select count(*) from ShelfContent where ShelfName='Business' and _IsDeleted='true'")" = 1 ]
    check "Fiction kept" [ "$(live_books Fiction)" = "file:///mnt/onboard/tesseract/second-book.epub " ]
    check "shelf list has Fiction only" [ "$(cut -f1 "$R/$SHELVES_FILE")" = Fiction ]
    check "user shelf untouched" [ "$(live_books Other)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
}

test_collections_removed_name_shared() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub"
    run_sync
    sql "insert into Shelf values('2026-01-01T00:00:00Z','user-business','Business','2026-01-01T00:00:00Z','Business','UserTag','false','true','true')"
    collections
    sleep 1; run_sync
    check "header-only file accepted" [ "$(status result)" = ok ]
    check "owned shelf marked deleted" [ "$(sql "select _IsDeleted from Shelf where Id='$(shelf_uuid Business)'")" = true ]
    check "rows that a live user shelf of the same name shows stay live" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "user shelf untouched" [ "$(sql "select _IsDeleted || LastModified from Shelf where Id='user-business'")" = "false2026-01-01T00:00:00Z" ]
    check "shelf list empty" [ ! -s "$R/$SHELVES_FILE" ]
}

test_collections_renamed_case() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub"
    run_sync
    collections "BUSINESS${TAB}first-book.epub"
    sleep 1; run_sync
    check "an owned shelf with the old case is no collision" [ "$(status result)" = ok ]
    check "new shelf written" [ "$(live_books BUSINESS)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "old shelf marked deleted" [ "$(sql "select _IsDeleted from Shelf where Name='Business'")" = true ]
    check "shelf list has the new name" [ "$(cut -f1 "$R/$SHELVES_FILE")" = BUSINESS ]
}

test_collections_list_nonprintable() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub"
    run_sync
    put_byte "$R/$SHELVES_FILE" "$(shelf_uuid Business)" 'b"\x00"'
    collections
    cp "$R/$SHELVES_FILE" "$T/list.refused"
    sleep 1; run_sync
    check "list with NUL: logged" grep -q 'shelf list refused' "$R"/mnt/onboard/.adds/tesseract/logs/*.log
    check "list with NUL: nothing deleted" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "list with NUL: list not overwritten" cmp -s "$R/$SHELVES_FILE" "$T/list.refused"
}

test_collections_stop_after_commit() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub"
    rm "$R/usr/local/tesseract/sqlite3"
    {
        echo '#!/bin/sh'
        echo "$(command -v sqlite3) \"\$@\" || exit \$?"
        echo 'case " $* " in *" -bail "*) kill -TERM $PPID ;; esac'
    } > "$R/usr/local/tesseract/sqlite3"
    chmod 755 "$R/usr/local/tesseract/sqlite3"
    run_sync
    check "stopped after the commit: shelf written" [ "$(live_books Business)" = "file:///mnt/onboard/tesseract/first-book.epub " ]
    check "stopped after the commit: shelf on the list" grep -q "^Business$TAB" "$R/$SHELVES_FILE"
}

test_collections_list_line_refused() {
    book id:aaa1 first-book.epub 100; manifest; upnext first-book.epub
    collections "Fiction${TAB}first-book.epub"
    printf 'Other\tother-shelf\nOther\t%s\n' "$(shelf_uuid Business)" > "$R/$SHELVES_FILE"
    run_sync
    check "result ok" [ "$(status result)" = ok ]
    check "a list line with an id that is not derived from its name: user shelf untouched" [ "$(sql "select _IsDeleted from Shelf where Id='other-shelf'")" = false ]
    check "user shelf books untouched" [ "$(live_books Other)" = "file:///mnt/onboard/tesseract/keep-me.epub " ]
    check "refused lines dropped from the list" [ "$(cut -f1 "$R/$SHELVES_FILE")" = Fiction ]
}

test_collections_write_failed() {
    book id:aaa1 first-book.epub 100
    book id:bbb2 second-book.epub 100
    manifest; upnext first-book.epub
    collections "Business${TAB}first-book.epub" "Fiction${TAB}second-book.epub"
    sql "create trigger stop_fiction before insert on ShelfContent when new.ShelfName = 'Fiction' begin select raise(abort, 'stop'); end;"
    run_sync
    check "result collection_failed" [ "$(status result)" = collection_failed ]
    check "one transaction: no Business shelf" [ "$(sql "select count(*) from Shelf where Name='Business'")" = 0 ]
    check "one transaction: no Up next shelf" [ "$(sql "select count(*) from Shelf where Name='Up next'")" = 0 ]
    check "failed write: the list keeps the names for the next run" [ "$(cut -f1 "$R/$SHELVES_FILE" | sort | tr '\n' ' ')" = "Business Fiction " ]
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

# --- runner ------------------------------------------------------------------

ALL=$(sed -n 's/^\(test_[a-z_0-9]*\)() {$/\1/p' "$0")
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
