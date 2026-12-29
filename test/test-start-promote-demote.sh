#!/bin/bash
# Unit test for the start, promote and demote paths: postmaster.pid with a foreign PID, waiting for a long crash
# recovery, a promotion that fails, a demote
# and a monitor without an answer (no PostgreSQL needed).
# Usage: bash test/test-start-promote-demote.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT=${AGENT:-$HERE/../pgtwin}
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
for f in pid_works_in_pgdata pgsql_is_running op_seconds_left start_wait_first wait_for_recovery pgsql_promote pgsql_demote pgsql_monitor; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
STORE=$(mktemp -d); trap 'rm -rf "$STORE"; kill $BG 2>/dev/null' EXIT
PGDATA="$STORE/data"; mkdir -p "$PGDATA"
OCF_SUCCESS=0 OCF_ERR_GENERIC=1 PGCTL=pg_ctl
ocf_log() { LOG="$LOG$*"$'\n'; }
ocf_exit_reason() { :; }
container_mode_on() { return 1; }
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
rc_of() { "$@" >/dev/null 2>&1; echo $?; }

# postmaster.pid
check "no postmaster.pid -> not running" 1 "$(rc_of pgsql_is_running)"
(cd / && exec sleep 60) & BG=$!
(cd "$PGDATA" && exec sleep 60) & BG="$BG $!"; own=$!
sleep 0.3
echo "${BG%% *}" > "$PGDATA/postmaster.pid"
check "PID belongs to a foreign process -> not running" 1 "$(rc_of pgsql_is_running)"
echo "$own" > "$PGDATA/postmaster.pid"
check "PID works in PGDATA -> running" 0 "$(rc_of pgsql_is_running)"
ln -s "$PGDATA" "$STORE/link"; PGDATA="$STORE/link"
check "PGDATA is a link -> running" 0 "$(rc_of pgsql_is_running)"
PGDATA="$STORE/data"; rm -f "$PGDATA/postmaster.pid"

# time left of the operation
OCF_RESKEY_CRM_meta_timeout=300000; SECONDS=0
check "300 s, nothing used -> 275 s left" 275 "$(op_seconds_left)"
SECONDS=46; check "46 s used by pg_rewind -> 229 s left" 229 "$(op_seconds_left)"
SECONDS=0; check "first wait at most 60 s" 60 "$(start_wait_first)"
SECONDS=250; check "first wait not longer than the operation" 25 "$(start_wait_first)"
SECONDS=0

# waiting for recovery
sleep() { SECONDS=$((SECONDS + $1)); }
pgsql_is_running() { return $RUNNING; }
sql_local() { [ "$SECONDS" -ge "$READY" ] && echo 1; }
standby_wal_missing_on_primary() { [ "$MISSING" = yes ]; }
standby_start_failed_for_missing_wal() { return 1; }
standby_start_stuck_at_invalid_wal() { return 1; }
RUNNING=0 READY=200 MISSING=no
wait_for_recovery a b; check "ready after 200 s -> started" 0 $?
SECONDS=0 READY=9999; wait_for_recovery a b; check "never ready -> gives up" 1 $?
check "... before the timeout of the operation" yes "$([ "$SECONDS" -lt 290 ] && echo yes)"
SECONDS=0 RUNNING=1; wait_for_recovery a b; check "postmaster gone -> gives up at once" "1 0" "$? $SECONDS"
SECONDS=0 RUNNING=0 MISSING=yes; touch "$PGDATA/standby.signal"
wait_for_recovery a b; check "standby, WAL removed on the primary -> gives up at once" "1 0" "$? $SECONDS"
unset -f sleep

# a promotion that fails keeps standby.signal
for f in pgtwin_need prepare_standby_slot check_promotion_safety node_unsynced_since get_cluster_node_name; do eval "$f() { :; }"; done
for f in pgsql_is_promoted promotion_alone_blocked isolated_without_gateway handover_complete; do eval "$f() { return 1; }"; done
run_as_pguser() { return 1; }
SECONDS=0; pgsql_promote; check "pg_ctl promote fails -> error" 1 $?
check "... and standby.signal is kept" yes "$([ -f "$PGDATA/standby.signal" ] && echo yes)"

# demote
set_promotion_eligibility() { :; }
get_replication_user() { :; }
pgtwin_peer() { REACHED=yes; echo reached >> "$STORE/reached"; }
node_app_name() { :; }; rm -f "$STORE/reached"
sql_local() { echo "$ANSWER"; }
controldata_field() { echo "$STATE"; }
goes_on() { rm -f "$STORE/reached"; (pgsql_demote >/dev/null 2>&1); [ -f "$STORE/reached" ] && echo demotes || echo done; }
RUNNING=0 ANSWER=t STATE="in archive recovery"; check "standby -> already demoted" done "$(goes_on)"
RUNNING=1 ANSWER=""; check "not running -> already demoted" done "$(goes_on)"
RUNNING=0 ANSWER=f STATE="in production"; check "primary -> demotes" demotes "$(goes_on)"
RUNNING=0 ANSWER="" STATE="in production"; check "primary without an answer -> demotes" demotes "$(goes_on)"
RUNNING=0 ANSWER="" STATE="in archive recovery"; check "standby without an answer -> already demoted" done "$(goes_on)"

# monitor
ocf_is_probe() { return 0; }
pgtwin_read_local() { return 1; }
stale_primary_check() { echo "1 2"; } # reached only in the promoted branch, which then steps down
check_replication_health() { :; }
pgsql_stop() { :; }
OCF_RUNNING_PROMOTED=8 OCF_NOT_RUNNING=7 OCF_FAILED_PROMOTED=9
sql_local() { case "$1" in "SELECT 1") echo 1 ;; *) echo "$ANSWER" ;; esac; }
mon() { (unset PGLOCAL_AT PGLOCAL_RECOVERY; pgsql_monitor >/dev/null 2>&1); echo $?; }
ANSWER="" STATE="in production"; check "primary, role query without an answer -> still promoted" 8 "$(mon)"
ANSWER=f; check "combined query failed, primary -> promoted branch" 9 "$(mon)"
ANSWER=t STATE="in archive recovery"; check "combined query failed, standby -> not promoted" no "$(r=$(mon); [ "$r" = 8 ] || [ "$r" = 9 ] && echo yes || echo no)"

# free space for a rebuild
eval "$(extract check_disk_space_for_basebackup)"
du() { echo "$((USED * 1024 * 1024)) $PGDATA"; }
df() { printf 'Filesystem 1M-blocks Used Available Use%% Mounted\n/dev/x 80000M 1M %sM 1%% /\n' "$FREE"; }
OCF_RESKEY_backup_before_basebackup=true
USED=27000 FREE=49600; check "27 GB of data, 49 GB free -> rebuild" 0 "$(rc_of check_disk_space_for_basebackup peer)"
USED=27000 FREE=29000; check "27 GB of data, 29 GB free (less than size + 10%) -> refused" 1 "$(rc_of check_disk_space_for_basebackup peer)"
unset -f du df

# the WAL a standby has in its own pg_wal
eval "$(extract local_wal_end)"; eval "$(extract standby_next_wal_lsn)"; eval "$(extract standby_replays_local_wal)"
controldata_field() { echo 16777216; }
mkdir -p "$PGDATA/pg_wal"
seg() { { head -c 8 /dev/zero; perl -e 'print pack("Q<", $ARGV[0])' "$2"; head -c 100 /dev/zero; } > "$PGDATA/pg_wal/$1"; } # seg <name> <address in the first page>
base=$(( 0x7E * 4294967296 ))
for n in 53 54 55; do seg "0000037B0000007E000000$n" $(( base + 0x$n * 16777216 )); done
seg 0000037B0000007E00000056 $(( base + 0x20 * 16777216 )) # recycled: future name, old content
check "local WAL up to segment 55, 56 is recycled -> 7E/56000000" 7E/56000000 "$(local_wal_end 7E/53A30CF0)"
check "segment of the position is not there -> the position" 7E/60000010 "$(local_wal_end 7E/60000010)"
seg 0000037B0000007F00000000 $(( (base / 4294967296 + 1) * 4294967296 )); seg 0000037B0000007E000000FF $(( base + 0xFF * 16777216 ))
check "across the end of a WAL file number" 7F/1000000 "$(local_wal_end 7E/FF000100)"
sql_local() { echo "7E/53A30CF0 local"; }
check "no walreceiver since the start -> end of the local WAL" 7E/56000000 "$(standby_next_wal_lsn)"
sql_local() { echo "7E/53A30CF0"; }
check "walreceiver was running -> its position" 7E/53A30CF0 "$(standby_next_wal_lsn)"

# replay of local WAL is no replication failure
get_cluster_node_name() { echo a; }; unsynced_attr() { echo u; }; node_attr() { echo "$UNSYNCED"; }; pgtwin_write() { cat > "$1"; }
sql_local() { case "$1" in *pg_stat_wal_receiver*) echo "$RECEIVER" ;; *) echo "$POS" ;; esac; }
UNSYNCED=1 RECEIVER="" POS=1/10; standby_replays_local_wal
POS=1/20; check "replay moves, not in sync -> no failure" 0 "$(rc_of standby_replays_local_wal)"
check "replay stands still -> failure" 1 "$(rc_of standby_replays_local_wal)"
POS=1/30 UNSYNCED=""; check "the primary still waits for this node -> failure" 1 "$(rc_of standby_replays_local_wal)"
UNSYNCED=1 RECEIVER=stopping; check "walreceiver in another state -> failure" 1 "$(rc_of standby_replays_local_wal)"

# server log text of this start only
eval "$(extract snapshot_pg_logs)"; eval "$(extract new_pg_log_text)"
get_pg_log_directory() { echo "$STORE/log dir"; }; get_pg_config_value() { :; }
mkdir -p "$STORE/log dir"; for i in $(seq 2000); do echo old > "$STORE/log dir/p$i.log"; done
snapshot_pg_logs "$STORE/snap"; echo "new line" >> "$STORE/log dir/p7.log"; echo "new file" > "$STORE/log dir/q 1.log"
t0=$(date +%s%N); out=$(new_pg_log_text "$STORE/snap" /dev/null | sort | tr '\n' ','); t1=$(date +%s%N)
check "only the new text of 2001 files" "new file,new line," "$out"
check "... in less than 2 s" yes "$([ $(( (t1 - t0) / 1000000 )) -lt 2000 ] && echo yes)"
rm -f "$STORE/snap"; check "no snapshot -> all text" 2002 "$(new_pg_log_text "$STORE/snap" /dev/null | wc -l)"

# container mode: the container runs until the handover record is written
eval "$(extract pgsql_stop)"; eval "$(extract stop_container)"; eval "$(extract pgsql_demote)"
container_mode_on() { return 0; }
pgtwin_container_stop() { echo container-stopped >> "$STORE/order"; }
run_as_pguser() { RUNNING=1; }
pgtwin_peer() { echo b; }; pgtwin_peer_member() { echo b; }; resolve_cluster_node_to_hostname() { echo b; }
node_app_name() { echo b; }; tickle_record() { :; }; clear_peer_unsynced_after_clean_stop() { :; }
handover_publish() { echo handover >> "$STORE/order"; }
write_standby_conf() { echo standby-conf >> "$STORE/order"; }
stop_after_demote_file() { echo "$STORE/stop_file"; }
sql_local() { case "$1" in *pg_is_in_recovery*) echo f ;; *pg_stat_replication*) echo 1 ;; esac; }
order() { rm -f "$STORE/order"; (RUNNING=0; pgsql_demote; [ -n "${1:-}" ] && pgsql_stop) >/dev/null 2>&1; tr '\n' ' ' < "$STORE/order"; }
touch "$STORE/stop_file"
check "demote and stop: container is stopped last, once" "handover standby-conf container-stopped " "$(order stop)"
check_timeline_divergence() { exit; } # the rest of the demote is not under test
check "demote only: container is stopped after the record" "handover container-stopped " "$(rm -f "$STORE/stop_file"; order)"

stops() { rm -f "$STORE/order"; (RUNNING=1; pgsql_stop) >/dev/null 2>&1; [ -f "$STORE/order" ] && echo stopped || echo runs; }
check "stop without PostgreSQL: container is stopped" stopped "$(stops)"
touch "$STORE/.pgtwin_basebackup_in_progress"
check "stop during a base backup in the background: container goes on" runs "$(stops)"
rm -f "$STORE/.pgtwin_basebackup_in_progress"

[ $fail -eq 0 ] && echo "All tests passed" || { echo "$fail test(s) failed"; exit 1; }
