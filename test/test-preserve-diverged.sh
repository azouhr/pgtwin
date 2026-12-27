#!/bin/bash
# Unit test for preserve_diverged: a former primary keeps a copy of its data
# directory before pg_rewind only if it acknowledged commits without its
# standby (local record) and committed after the split and after that record.
# pg_rewind, pg_waldump and pg_controldata are faked; no PostgreSQL needed.
# Usage: bash test/test-preserve-diverged.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
# shared functions of the agent, not faked
for f in container_mode_on sql_local sql_remote sync_standby_streams node_app_name controldata controldata_field clear_unsynced; do
    eval "$(extract $f)"
done
for f in lsn_num preserve_diverged clear_alone_record; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
OCF_RESKEY_pg_bindir="$STORE/bin"; OCF_RESKEY_pgport=5432; REMOTE_CONNINFO=
PG_REWIND="$OCF_RESKEY_pg_bindir/pg_rewind"
PG_CONTROLDATA=pg_controldata; PG_WALDUMP="$OCF_RESKEY_pg_bindir/pg_waldump"
mkdir -p "$OCF_RESKEY_pg_bindir"
: > "$OCF_RESKEY_pg_bindir/pg_waldump"; chmod +x "$OCF_RESKEY_pg_bindir/pg_waldump"
pg_tool_available() { [ -x "$1" ]; }
get_cluster_node_name() { echo node-a; }
alone_record_file() { echo "$STORE/rec.alone"; }
pgtwin_read() { cat "$1" 2>/dev/null; }
ocf_log() { echo "$1: $2" >> "$STORE/log"; }
crm_attribute() { echo "crm_attribute $*" >> "$STORE/attr"; }
# run_as_pguser <cmd...>: answer for the faked tools, run everything else
run_as_pguser() {
    case "$*" in
        *pg_rewind*) printf '%s\n' "$FAKE_REWIND" ;;
        *pg_waldump*) echo "$*" >> "$STORE/waldump.args"; [ -n "$FAKE_WALDUMP" ] && printf '%s\n' "$FAKE_WALDUMP"; return 1 ;;
        pg_controldata*) echo "Bytes per WAL segment:                16777216" ;;
        *) "$@" ;;
    esac
}

fresh() { # fresh [record]
    rm -rf "$STORE/data" "$STORE"/data.diverged.* "$STORE/log" "$STORE/attr" "$STORE/rec.alone" "$STORE/waldump.args"
    PGDATA="$STORE/data"; mkdir -p "$PGDATA/pg_wal" "$PGDATA/global"; echo 18 > "$PGDATA/PG_VERSION"
    echo "control $RANDOM" > "$PGDATA/global/pg_control"
    for seg in 000000010000000000000002 000000010000000000000003 000000010000000000000004 00000002.history; do
        echo seg > "$PGDATA/pg_wal/$seg"; done
    [ -n "$1" ] && echo "$1" > "$STORE/rec.alone"
    OCF_RESKEY_preserve_diverged_limit_mb=4096
}
copies() { find "$STORE" -maxdepth 1 -name 'data.diverged.*' ! -name '*.pg_wal' ! -name '*.partial' | wc -l; }
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; sed 's/^/     /' "$STORE/log" 2>/dev/null; fail=1; }
check() { # check <name> <expect copies> <expect attr value or ""> <record kept yes|no>
    local attr rec=no
    attr=$(sed -n 's/.*pgtwin-diverged-commits -l forever -v \(.*\)/\1/p' "$STORE/attr" 2>/dev/null | tail -1)
    [ -e "$STORE/rec.alone" ] && rec=yes
    if [ "$(copies)" = "$2" ] && [ "$attr" = "$3" ] && [ "$rec" = "$4" ]; then ok "$1"
    else bad "$1 (copies=$(copies) attr='$attr' record=$rec)"; fi
}
SPLIT1='pg_rewind: servers diverged at WAL location 0/3000148 on timeline 1
pg_rewind: rewinding from last common checkpoint at 0/30000A0 on timeline 1'
TWO='rmgr: Transaction len (rec/tot):     34/    34, tx:        771, lsn: 0/03000188, prev 0/03000148, desc: COMMIT 2026-12-19 18:00:01.000001 CET
rmgr: Transaction len (rec/tot):     34/    34, tx:        772, lsn: 0/030001F0, prev 0/030001B0, desc: COMMIT 2026-12-19 18:00:01.000002 CET'
OCF_RESKEY_preserve_diverged=true

fresh; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "no record (crash under load, autovacuum): nothing kept" 0 "" no
[ -e "$STORE/waldump.args" ] && bad "no record: pg_waldump must not run" || ok "no record: no pg_waldump"

fresh "1797683000 1 0/3000100"; FAKE_REWIND='pg_rewind: no rewind required'; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "record, no rewind required: nothing kept, record removed" 0 "" no

fresh "1797683000 1 0/3000100"; FAKE_REWIND=$SPLIT1
FAKE_WALDUMP='rmgr: XLOG        len (rec/tot):    114/   114, tx:          0, lsn: 0/03000148, prev 0/03000110, desc: CHECKPOINT_SHUTDOWN redo 0/3000148'
preserve_diverged host rep /pgpass; check "record, only a shutdown checkpoint after the split: nothing kept" 0 "" no
grep -q -- '-t 1 -s 0/3000148' "$STORE/waldump.args" && ok "counts from the split point (record before it)" || bad "start point: $(cat "$STORE/waldump.args")"

fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "record, 2 commits: copy kept, attribute 2" 1 2 no
grep -q -- '-t 1 -s 0/3000148' "$STORE/waldump.args" && ok "counts from the split point, not from the later record (waiting commits acknowledged by the switch)" || bad "start point: $(cat "$STORE/waldump.args")"
[ -z "$(find "$STORE" -maxdepth 1 -name '*.partial')" ] && ok "no .partial left" || bad "a .partial is left"

echo "1797683000 1 0/3000200" > "$STORE/rec.alone"
preserve_diverged host rep /pgpass; check "retry with the same data state: still one copy" 1 2 no

fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
cp -a "$PGDATA" "$STORE/data.diverged.20261219-000000.partial"
rm -f "$STORE/data.diverged.20261219-000000.partial/PG_VERSION"
preserve_diverged host rep /pgpass; check "cut-off copy (.partial, same pg_control): removed, full copy made" 1 2 no

fresh "1797683000 2 0/3000400"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "standby promoted to timeline 2 in the split, lost: kept" 1 2 no
grep -q -- '-t 2 -s 0/3000148' "$STORE/waldump.args" && ok "reads the record's timeline 2 from the split point" || bad "timeline: $(cat "$STORE/waldump.args")"

fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO; OCF_RESKEY_preserve_diverged_limit_mb=0
preserve_diverged host rep /pgpass; check "above the size limit: no full copy" 0 2 no
w=$(find "$STORE" -maxdepth 1 -name 'data.diverged.*.pg_wal' | head -1)
if [ -n "$w" ] && [ "$(LC_ALL=C ls "$w" | xargs)" = "000000010000000000000003 000000010000000000000004 00000002.history" ]; then
    ok "WAL from the start segment on kept"; else bad "WAL kept: $(ls "$w" 2>/dev/null | xargs)"; fi

fresh "1797683000 1 0/3000200"; FAKE_REWIND='pg_rewind: fatal: could not connect to server'; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "record, split point unknown: counts from the record, kept" 1 2 no
grep -q -- '-t 1 -s 0/3000200' "$STORE/waldump.args" && ok "split point unknown: counts from the record" || bad "start point: $(cat "$STORE/waldump.args")"

CKPT='rmgr: XLOG        len (rec/tot):    114/   114, tx:          0, lsn: 0/03000248, prev 0/03000210, desc: CHECKPOINT_ONLINE redo 0/3000210'

fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=
preserve_diverged host rep /pgpass; check "split point known, WAL there recycled (pg_waldump reads nothing): kept, count unknown" 1 unknown no

fresh "1797683000 1 0/3000200"; FAKE_WALDUMP=$CKPT
FAKE_REWIND='pg_rewind: fatal: target server must be shut down cleanly'
preserve_diverged host rep /pgpass; check "crashed after turning async (no split point), no commit after the record: kept, count unknown" 1 unknown no

# Links out of the data directory: a started copy would write to the files of the live database
fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
mkdir -p "$PGDATA/pg_tblspc" "$STORE/ts"; ln -s "$STORE/ts" "$PGDATA/pg_tblspc/16384"
preserve_diverged host rep /pgpass; check "tablespace: no copy" 0 2 no
[ -n "$(find "$STORE" -maxdepth 1 -name 'data.diverged.*.pg_wal')" ] && ok "tablespace: WAL kept" || bad "tablespace: WAL not kept"

fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
rm -rf "$STORE/wal"; mv "$PGDATA/pg_wal" "$STORE/wal"; ln -s "$STORE/wal" "$PGDATA/pg_wal"
preserve_diverged host rep /pgpass; check "pg_wal is a link: no copy" 0 2 no
w=$(find "$STORE" -maxdepth 1 -name 'data.diverged.*.pg_wal' | head -1)
[ -n "$w" ] && [ -f "$w/000000010000000000000003" ] && ok "pg_wal is a link: WAL kept" || bad "pg_wal is a link: WAL not kept"

# A copy that takes too long must not use up the timeout of the start operation
fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
printf '#!/bin/sh\ncase "$*" in *--reflink*) exec sleep 20 ;; esac\nexec /usr/bin/cp "$@"\n' > "$OCF_RESKEY_pg_bindir/cp"; chmod +x "$OCF_RESKEY_pg_bindir/cp"
OCF_RESKEY_CRM_meta_timeout=3000; t0=$SECONDS; OLDPATH=$PATH; PATH="$OCF_RESKEY_pg_bindir:$PATH"
preserve_diverged host rep /pgpass; PATH=$OLDPATH; unset OCF_RESKEY_CRM_meta_timeout
check "copy too slow: given up" 0 2 no
[ $((SECONDS - t0)) -lt 10 ] && ok "copy too slow: stopped in time" || bad "copy too slow: took $((SECONDS - t0)) s"
[ -n "$(find "$STORE" -maxdepth 1 -name 'data.diverged.*.pg_wal')" ] && ok "copy too slow: WAL kept" || bad "copy too slow: WAL not kept"

OCF_RESKEY_preserve_diverged=false
fresh "1797683000 1 0/3000200"; FAKE_REWIND=$SPLIT1; FAKE_WALDUMP=$TWO
preserve_diverged host rep /pgpass; check "parameter false: nothing kept, record untouched" 0 "" yes

exit $fail
