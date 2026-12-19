#!/bin/bash
# Unit test for preserve_diverged: a former primary keeps a copy of its data
# directory before pg_rewind only if it committed transactions after the
# timelines split. pg_rewind and pg_waldump are faked; no PostgreSQL needed.
# Usage: bash test/test-preserve-diverged.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
code=$(extract preserve_diverged); [ -n "$code" ] || { echo "FAIL: preserve_diverged not found in agent"; exit 1; }
eval "$code"

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
OCF_RESKEY_pg_bindir="$STORE/bin"; OCF_RESKEY_pgport=5432; REMOTE_CONNINFO=
PG_REWIND="$OCF_RESKEY_pg_bindir/pg_rewind"
mkdir -p "$OCF_RESKEY_pg_bindir"
: > "$OCF_RESKEY_pg_bindir/pg_waldump"; chmod +x "$OCF_RESKEY_pg_bindir/pg_waldump"
pg_tool_available() { [ -x "$1" ]; }
get_cluster_node_name() { echo node-a; }
pgtwin_chown_pguser() { :; }
ocf_log() { echo "$1: $2" >> "$STORE/log"; }
crm_attribute() { echo "crm_attribute $*" >> "$STORE/attr"; }
# run_as_pguser <cmd...>: answer for the faked tools, run everything else
run_as_pguser() {
    case "$*" in
        *pg_rewind*) printf '%s\n' "$FAKE_REWIND" ;;
        *pg_waldump*) [ -n "$FAKE_WALDUMP" ] && printf '%s\n' "$FAKE_WALDUMP"; return 1 ;;
        *) "$@" ;;
    esac
}

fresh() {
    rm -rf "$STORE/data" "$STORE"/data.diverged.* "$STORE/log" "$STORE/attr"
    PGDATA="$STORE/data"; mkdir -p "$PGDATA/pg_wal"; echo 18 > "$PGDATA/PG_VERSION"
    echo seg > "$PGDATA/pg_wal/000000010000000000000003"
    mkdir -p "$PGDATA/global"; echo "control $RANDOM" > "$PGDATA/global/pg_control"
}
fail=0
check() { # check <name> <expect copy yes|no> <expect attr value or "">
    local copies attr
    copies=$(find "$STORE" -maxdepth 1 -name 'data.diverged.*' ! -name '*.pg_wal' | wc -l)
    attr=$(sed -n 's/.*pgtwin-diverged-commits -l forever -v \(.*\)/\1/p' "$STORE/attr" 2>/dev/null | tail -1)
    if { [ "$2" = yes ] && [ "$copies" = 1 ]; } || { [ "$2" = no ] && [ "$copies" = 0 ]; }; then
        if [ "$attr" = "$3" ]; then echo "ok   $1"; return; fi
    fi
    echo "FAIL $1 (copies=$copies attr='$attr')"; sed 's/^/     /' "$STORE/log" 2>/dev/null; fail=1
}

OCF_RESKEY_preserve_diverged=true

fresh; FAKE_REWIND='pg_rewind: source and target cluster are on the same timeline
pg_rewind: no rewind required'; FAKE_WALDUMP=
preserve_diverged host rep /pgpass; check "no rewind required: nothing kept" no ""

fresh; FAKE_REWIND='pg_rewind: servers diverged at WAL location 0/3000148 on timeline 1
pg_rewind: rewinding from last common checkpoint at 0/30000A0 on timeline 1'
FAKE_WALDUMP='rmgr: XLOG        len (rec/tot):    114/   114, tx:          0, lsn: 0/03000148, prev 0/03000110, desc: CHECKPOINT_SHUTDOWN redo 0/3000148'
preserve_diverged host rep /pgpass; check "split, only a shutdown checkpoint: nothing kept" no ""

fresh; FAKE_WALDUMP='rmgr: Heap        len (rec/tot):     59/    59, tx:        771, lsn: 0/03000148, prev 0/03000110, desc: INSERT off: 3, flags: 0x00
rmgr: Transaction len (rec/tot):     34/    34, tx:        771, lsn: 0/03000188, prev 0/03000148, desc: COMMIT 2026-12-19 18:00:01.000001 CET
rmgr: Heap        len (rec/tot):     59/    59, tx:        772, lsn: 0/030001B0, prev 0/03000188, desc: INSERT off: 4, flags: 0x00
rmgr: Transaction len (rec/tot):     34/    34, tx:        772, lsn: 0/030001F0, prev 0/030001B0, desc: COMMIT 2026-12-19 18:00:01.000002 CET'
preserve_diverged host rep /pgpass; check "split with 2 commits: copy kept, attribute 2" yes 2
[ -f "$(find "$STORE" -maxdepth 1 -name 'data.diverged.*' | head -1)/pg_wal/000000010000000000000003" ] \
    && echo "ok   copy holds the WAL" || { echo "FAIL copy holds no WAL"; fail=1; }

fresh; FAKE_REWIND='pg_rewind: fatal: could not connect to server'; FAKE_WALDUMP=
preserve_diverged host rep /pgpass; check "pg_rewind gives no answer: copy kept, attribute unknown" yes unknown

preserve_diverged host rep /pgpass; check "retry with the same data state: still one copy" yes unknown

OCF_RESKEY_preserve_diverged=false
fresh; FAKE_REWIND='pg_rewind: servers diverged at WAL location 0/3000148 on timeline 1'
preserve_diverged host rep /pgpass; check "parameter false: nothing kept" no ""

exit $fail
