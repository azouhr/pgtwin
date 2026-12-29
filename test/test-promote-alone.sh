#!/bin/bash
# Unit test for promotion_alone_blocked() and note_streamed_as_member(): a node whose peer is not a
# cluster member may be promoted only if it was primary/async when it went down, or if it has been a
# healthy, unrecorded standby of the peer as a cluster member since it booted (no Pacemaker needed).
# Usage: bash test/test-promote-alone.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
for f in streamed_this_run promotion_alone_blocked note_streamed_as_member; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
grep -q '^alone_ok_file() { echo "$(dirname "${PGDATA}")/.pgtwin_last_primary_async"; }' "$AGENT" || { echo "FAIL: alone_ok_file changed"; exit 1; }

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
PGDATA="$STORE/data"; mkdir -p "$PGDATA"
HA_RSCTMP="$STORE/run"
OCF_RESOURCE_INSTANCE="postgres-db:0"
alone_ok_file() { echo "$(dirname "${PGDATA}")/.pgtwin_last_primary_async"; }
streamed_flag() { echo "${HA_RSCTMP}/pgtwin-${OCF_RESOURCE_INSTANCE%%:*}.streamed"; }
alone_override_attr() { echo "pgtwin-promote-alone-${OCF_RESOURCE_INSTANCE%%:*}"; }
get_cluster_node_name() { echo pg-a; }
cluster_run_id() { echo "$FAKE_RUN"; }
resolve_cluster_node_to_hostname() { echo "$1"; }
query_data_state() { [ -z "$FAKE_SILENT" ] && echo "5 0/3000000"; }
pgtwin_peer_member() { [ -n "$FAKE_PEER" ] && echo "$FAKE_PEER"; }
node_unsynced_since() { if [ "$1" = pg-a ]; then echo "$FAKE_UNSYNCED"; else echo "$FAKE_PEER_UNSYNCED"; fi; }
crm_attribute() { echo "$FAKE_OVERRIDE"; }
ocf_log() { :; }

fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
reset() { rm -rf "$HA_RSCTMP" "$(alone_ok_file)"; FAKE_PEER=; FAKE_UNSYNCED=; FAKE_PEER_UNSYNCED=; FAKE_SILENT=; FAKE_OVERRIDE=; FAKE_RUN=100-5000; OCF_RESKEY_rep_mode=sync; }

reset; promotion_alone_blocked; check "alone, standby at boot -> blocked" 0 $?
reset; FAKE_PEER=pg-b; promotion_alone_blocked; check "peer is a member -> data-state comparison decides" 1 $?
reset; FAKE_PEER=pg-b; FAKE_SILENT=1; promotion_alone_blocked; check "peer is a member but gives no data state -> blocked" 0 $?
FAKE_SILENT=; promotion_alone_blocked; check "the peer answers now -> data-state comparison decides" 1 $?
reset; FAKE_PEER=pg-b; FAKE_SILENT=1; date +%s > "$(alone_ok_file)"; promotion_alone_blocked; check "silent member peer, demoted as primary/async -> eligible" 1 $?
reset; FAKE_PEER=pg-b; FAKE_SILENT=1; FAKE_OVERRIDE=true; promotion_alone_blocked; check "silent member peer, operator override -> eligible" 1 $?
reset; FAKE_PEER=pg-b; note_streamed_as_member; FAKE_SILENT=1; promotion_alone_blocked; check "silent member peer, streamed in this run -> eligible" 1 $?
reset; FAKE_PEER=pg-b; FAKE_SILENT=1; FAKE_PEER_UNSYNCED=1794470000; promotion_alone_blocked; check "silent member peer, recorded as not in sync -> eligible" 1 $?
FAKE_UNSYNCED=1794470000; promotion_alone_blocked; check "silent member peer, both recorded -> blocked" 0 $?
reset; FAKE_PEER_UNSYNCED=1794470000; promotion_alone_blocked; check "recorded peer is no member (this CIB may be old) -> blocked" 0 $?
reset; OCF_RESKEY_rep_mode=async; promotion_alone_blocked; check "rep_mode=async -> rule not applied" 1 $?
reset; date +%s > "$(alone_ok_file)"; promotion_alone_blocked; check "demoted as primary/async -> eligible alone" 1 $?
reset; FAKE_OVERRIDE=true; promotion_alone_blocked; check "operator override -> eligible" 1 $?
reset; FAKE_OVERRIDE=false; promotion_alone_blocked; check "override not true -> blocked" 0 $?

# Streamed as a cluster member: an ordinary failover later
reset; FAKE_PEER=pg-b; note_streamed_as_member; FAKE_PEER=; promotion_alone_blocked
check "streamed as member, peer lost later -> eligible (record rules apply)" 1 $?
# Streamed without the peer being a member (corosync partition, PostgreSQL reachable: dmkif finding E)
reset; note_streamed_as_member; promotion_alone_blocked; check "streamed, peer not a member -> blocked" 0 $?
# Streamed while recorded as not in sync
reset; FAKE_PEER=pg-b; FAKE_UNSYNCED=1794470000; note_streamed_as_member; FAKE_PEER=; FAKE_UNSYNCED=; promotion_alone_blocked
check "streamed while recorded -> blocked" 0 $?
# Following a primary supersedes an older primary/async state
reset; date +%s > "$(alone_ok_file)"; FAKE_PEER=pg-b; note_streamed_as_member
[ -f "$(alone_ok_file)" ]; check "streaming as member removes the primary/async marker" 1 $?
# Reboot: HA_RSCTMP is empty again
reset; FAKE_PEER=pg-b; note_streamed_as_member; rm -rf "$HA_RSCTMP"; FAKE_PEER=; promotion_alone_blocked
check "streamed before a reboot -> blocked after it" 0 $?
# Only the cluster was restarted on this node: the flag is still there, but from an earlier run
reset; FAKE_PEER=pg-b; note_streamed_as_member; FAKE_RUN=200-9000; FAKE_PEER=; promotion_alone_blocked
check "streamed before a restart of the cluster -> blocked after it" 0 $?
FAKE_PEER=pg-b; note_streamed_as_member; FAKE_PEER=; promotion_alone_blocked
check "streamed again in the new run -> eligible" 1 $?
# Flag of an older version (empty file)
reset; mkdir -p "$HA_RSCTMP"; : > "$(streamed_flag)"; promotion_alone_blocked; check "empty flag of an older version -> blocked" 0 $?
FAKE_PEER=pg-b; note_streamed_as_member; FAKE_PEER=; promotion_alone_blocked; check "written again by the next monitor -> eligible" 1 $?
# The real cluster_run_id: stable for one process, "unknown" without pacemakerd
eval "$(extract cluster_run_id)"
pgrep() { echo $$; }; a=$(cluster_run_id); check "run id is PID and start time" "$$-$(awk '{print $22}' /proc/$$/stat)" "$a"
pgrep() { return 1; }; check "no pacemakerd -> unknown" unknown "$(cluster_run_id)"

# --- Log: the administrator learns why there is no primary ---
for f in log_alone_blocked is_uint; do code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found"; exit 1; }; eval "$code"; done
ocf_log() { echo "$*" >> "$LOG"; }
pgtwin_write() { cat > "$1"; }
peer_probe() { echo unreachable; }
no_promoted_instance_in_cib() { [ -z "$FAKE_PRIMARY" ]; }
date() { [ "$1" = "+%s" ] && { echo "$NOW"; return; }; command date "$@"; }
LOG="$(dirname "${PGDATA}")/log"; MARK="$(dirname "${PGDATA}")/.pgtwin_alone_logged"
run() { : > "$LOG"; NOW=$1; promotion_alone_blocked log; grep -c "NO PRIMARY" "$LOG"; }
reset; rm -f "$MARK"; FAKE_SILENT=1
check "alone -> error at once" 3 "$(run 1000)"
check "alone, 10 s later -> not repeated" 0 "$(run 1010)"
FAKE_PEER=pg-b
check "peer back but silent: quiet at first (normal start)" 0 "$(run 1020)"
check "silent for 70 s -> error, although 'alone' was logged 90 s ago" 3 "$(run 1090)"
check "names the peer" 1 "$(grep -c 'PostgreSQL on pg-b running' "$LOG")"
check "again after 100 s -> not repeated" 0 "$(run 1190)"
check "again after 5 minutes -> repeated" 3 "$(run 1390)"
touch -d '10 minutes ago' "$MARK"
check "new incident later: quiet at first" 0 "$(run 9000)"
FAKE_PRIMARY=1; check "a primary exists -> no such error" 0 "$(run 9100)"
unset -f date

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
