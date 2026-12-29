#!/bin/bash
# Unit test for mode=checkpoint: state only from its own marker, checkpoint in the stop, never an error from the stop
# (no PostgreSQL needed).
# Usage: bash test/test-checkpoint-mode.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT=${AGENT:-$HERE/../pgtwin}
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /\}$/ && (/^}/ || $0 ~ "^"name) { p=0 }' "$AGENT"; }
for f in checkpoint_marker checkpoint_sql checkpoint_standby_streams checkpoint_stop checkpoint_main node_app_name container_mode_on sql_local; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
HA_RSCTMP=$(mktemp -d); trap 'rm -rf "$HA_RSCTMP"' EXIT
OCF_RESOURCE_INSTANCE=ckpt OCF_RESKEY_pgport=5432 PSQL=psql STANDBYS_ONLY=true
OCF_SUCCESS=0 OCF_ERR_GENERIC=1 OCF_ERR_UNIMPLEMENTED=3 OCF_ERR_CONFIGURED=6 OCF_NOT_RUNNING=7
CALLS="$HA_RSCTMP/calls"
ocf_log() { echo "$*" >> "$CALLS"; }
crm_node() { printf '1 pg1 member\n2 pg-2 %s\n' "$PEER_STATE"; }
run_as_pguser() { # timeout -k 1 <secs> psql ... <query>
    local secs="$4" query="${*: -1}"
    [ "$DB" = up ] || return 2
    if [ "$query" = CHECKPOINT ]; then echo "checkpoint limit=$secs" >> "$CALLS"; return "$CKPT_RC"; fi
    printf '%b' "$ANSWER"
}
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
run() { SECONDS=0; checkpoint_main "$1" >/dev/null 2>&1; echo $?; }
stop() { : > "$CALLS"; SECONDS=0; checkpoint_main start; checkpoint_main stop >/dev/null 2>&1; echo "$? $(grep -c '^checkpoint' "$CALLS")"; }
PRIMARY='primary\napp pg_2\n' PEER_STATE=member DB=up CKPT_RC=0 ANSWER=$PRIMARY OCF_RESKEY_CRM_meta_timeout=60000

check "never started, PostgreSQL runs -> not running" 7 "$(run monitor)"
check "start" 0 "$(run start)"
check "started -> running" 0 "$(run monitor)"
DB=down; check "PostgreSQL down -> still running (own state only)" 0 "$(run monitor)"; DB=up
check "stop" 0 "$(run stop)"
check "stopped, PostgreSQL still runs -> not running" 7 "$(run monitor)"
check "stop runs one checkpoint" "0 1" "$(stop)"
check "... limited to 10 s less than the operation" 1 "$(grep -cx 'checkpoint limit=50' "$CALLS")"
: > "$CALLS"; check "stop without start: success" 0 "$(run stop)"; check "... and no checkpoint" 0 "$(grep -c '^checkpoint' "$CALLS")"
CKPT_RC=124; check "checkpoint over the limit -> success" "0 1" "$(stop)"; CKPT_RC=0
OCF_RESKEY_CRM_meta_timeout=5000; stop >/dev/null; check "very short operation timeout -> at least 1 s" 1 "$(grep -cx 'checkpoint limit=1' "$CALLS")"; OCF_RESKEY_CRM_meta_timeout=60000
DB=down; check "no answer -> success, no checkpoint" "0 0" "$(stop)"; DB=up
ANSWER=''; check "standby -> no checkpoint" "0 0" "$(stop)"
ANSWER='primary\n'; check "primary without standby -> no checkpoint" "0 0" "$(stop)"
ANSWER=$PRIMARY PEER_STATE=lost; check "walsender left over from a node outside of the cluster -> no checkpoint" "0 0" "$(stop)"
ANSWER='primary\napp my_name\n'; check "other application_name -> checkpoint" "0 1" "$(stop)"
PEER_STATE=member ANSWER=$PRIMARY
check "as a clone -> configuration error" 6 "$(run promote)"

# a container that does not run is not started for this
OCF_RESKEY_container_mode=true
pgtwin_container_is_running() { return 1; }
check "container not running -> no checkpoint, success" "0 0" "$(stop)"
pgtwin_container_is_running() { return 0; }
check "container running -> checkpoint" "0 1" "$(stop)"

# the whole agent: a typing error in mode
if [ -r "${OCF_ROOT:=/usr/lib/ocf}/lib/heartbeat/ocf-shellfuncs" ]; then
    export OCF_ROOT
    agent() { OCF_RESOURCE_INSTANCE=ckpt OCF_RESKEY_mode=$1 bash "$AGENT" "$2" >/dev/null 2>&1; echo $?; }
    check "unknown mode -> not configured" 6 "$(agent chekpoint monitor)"
    check "unknown mode, stop -> success" 0 "$(agent chekpoint stop)"
else
    echo "SKIP: whole agent (no ocf-shellfuncs here)"
fi
echo; [ $fail -eq 0 ] && echo "All tests passed" || { echo "$fail test(s) failed"; exit 1; }
