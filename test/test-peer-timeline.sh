#!/bin/bash
# Unit test: the timeline of a primary is the one it writes on, not the one of its last checkpoint. Right after a
# promotion they differ until the first checkpoint is done (minutes); a former primary then saw "same timeline" and
# skipped pg_rewind. A fake psql answers both queries differently; the queries run through the agent's own quoting
# (no PostgreSQL needed). Usage: bash test/test-peer-timeline.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
# shared functions of the agent, not faked
for f in container_mode_on sql_local sql_remote sync_standby_streams node_app_name controldata controldata_field clear_unsynced; do
    eval "$(extract $f)"
done
for f in check_timeline_divergence query_data_state; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
eval "$(grep '^PRIMARY_TIMELINE_SQL=' "$AGENT")"
STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
export STORE
PGDATA="$STORE/data"; mkdir -p "$PGDATA"
OCF_RESKEY_pgport=5432; REMOTE_PGENV="A=b"; PSQL="$STORE/psql"
# new primary: last checkpoint on 145, writing on 146; without the history file list (pg_ls_dir not granted)
cat > "$PSQL" <<'X'
#!/bin/bash
q="${*: -1}"; echo "$q" >> "$STORE/queries"
case "$q" in
    *pg_ls_dir*) exit 1 ;;
    *pg_wal_lsn_diff*) echo -100 ;;
    *pg_walfile_name*"|| ' ' ||"*) echo "146 0/F5000000" ;;
    *pg_walfile_name*) echo 146 ;;
    *"|| ' ' ||"*) echo "145 0/F5000000" ;;
    *pg_control_checkpoint*) echo 145 ;;
    *pg_current_wal_lsn*) echo 0/F5000000 ;;
esac
X
chmod +x "$PSQL"
run_as_pguser() { "$@"; }
PG_CONTROLDATA=pg_controldata
ocf_log() { :; }
get_replication_user() { echo rep; }
pg_tool_available() { true; }
pg_controldata() { printf "Latest checkpoint location:           0/F4000000\nLatest checkpoint's TimeLineID:       %s\n" "$LOCAL_TLI"; }
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }

LOCAL_TLI=145; check_timeline_divergence peer; check "former primary on 145, new primary writes on 146 -> diverged" 0 $?
LOCAL_TLI=146; check_timeline_divergence peer; check "same timeline 146 -> not diverged" 1 $?
check "data state of a new primary names the timeline it writes on" "146 0/F5000000" "$(query_data_state peer)"
grep -q "('x'||substr(pg_walfile_name(pg_current_wal_lsn()),1,8))::bit(32)::int" "$STORE/queries"
check "the query survives the shell quoting" 0 $?
check "no timeline of a primary from its last checkpoint" "" \
    "$(grep -n 'timeline_id FROM pg_control_checkpoint()' "$AGENT" | grep -v PRIMARY_TIMELINE_SQL)"

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
