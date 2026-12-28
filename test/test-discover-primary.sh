#!/bin/bash
# Unit test for discover_promoted_node of pgtwin: the primary behind the VIP
# counts only if it belongs to this cluster (after a cutover of pgtwin-migrate
# the address leads to the other pair).
# No Pacemaker or PostgreSQL needed. Usage: bash test/test-discover-primary.sh
AGENT="$(cd "$(dirname "$0")" && pwd)/../pgtwin"
code=$(awk '/^discover_promoted_node\(\) \{/ { p=1 } p { print } p && /^}/ { exit }' "$AGENT")
[ -n "$code" ] || { echo "FAIL: discover_promoted_node not found"; exit 1; }
eval "$code"
ocf_log() { [ "$1" = warn ] && echo "$2" >> "$S/warn"; :; }
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
OCF_RESKEY_vip=VIP; OCF_RESKEY_node_list="n1 n2"; OCF_RESOURCE_INSTANCE=db
get_replication_user() { echo repl; }
get_cluster_node_name() { echo n1; }
crm_mon() { :; }
# started.<host>: start time of a primary there; id.<host>: system identifier
sql_remote() {
    [ -e "$S/started.$1" ] || return 1
    case "$3" in
        *system_identifier*) cat "$S/id.$1" ;;
        *pg_is_in_recovery\(\),*) echo "t|$(cat "$S/started.$1")" ;;
        *pg_postmaster_start_time*) cat "$S/started.$1" ;;
        *) echo t ;;
    esac
}
sql_local() { cat "$S/started.local" 2>/dev/null; }
controldata() { [ -e "$S/id.local" ] && echo "Database system identifier:           $(cat "$S/id.local")"; }
pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1: got '$2', expected '$3'"; fi; }
reset() { rm -f "$S"/*; }
reset; echo 10 > "$S/started.VIP"; echo 10 > "$S/started.n2"; is "VIP on the peer: its node name" "$(discover_promoted_node)" n2
reset; echo 10 > "$S/started.VIP"; echo 10 > "$S/started.local"; is "VIP on this node" "$(discover_promoted_node)" VIP
reset; echo 99 > "$S/started.VIP"; is "VIP leads to another cluster, own primary down" "$(discover_promoted_node)" ""
is "and says so" "$(grep -c 'not a node of this cluster' "$S/warn")" 1
reset; echo 99 > "$S/started.VIP"; echo 10 > "$S/started.n2"; is "VIP leads to another cluster, primary is the peer" "$(discover_promoted_node)" n2
OCF_RESKEY_node_list=""
reset; echo 10 > "$S/started.VIP"; echo A > "$S/id.VIP"; echo A > "$S/id.local"; is "no node_list, same system identifier" "$(discover_promoted_node)" VIP
echo B > "$S/id.VIP"; is "no node_list, other system identifier" "$(discover_promoted_node)" ""
rm "$S/id.local"; is "no node_list, no data directory: as before" "$(discover_promoted_node)" VIP
echo "passed: $pass, failed: $fail"; [ $fail -eq 0 ]
