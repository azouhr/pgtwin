#!/bin/bash
# Unit test for the cutover state of pgtwin-migrate (record in the CIB, fixed
# addresses, no repetition of a failed cutover) and the amount left to
# synchronize, against a mocked CIB and mocked queries.
# No Pacemaker or PostgreSQL needed. Usage: bash test/test-migrate-cutover.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin-migrate"
command -v xmllint >/dev/null 2>&1 || { echo "SKIP: xmllint not installed"; exit 0; }
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /}$/ && (/^}/ || $0 ~ "^"name) { p=0 }' "$AGENT"; }
for f in mig_cib_attr mig_cib_set mig_side mig_vip_resource mig_other_cluster mig_production_ip_valid \
         mig_set_production_vip mig_cutover_check get_current_production_cluster \
         mig_mirror_state mig_mirror_left mig_tables_ready \
         mig_failover_check mig_failover_record mig_mirror_lost mig_publisher_safe mig_subscriber_safe; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
OCF_RESKEY_source_cluster=c17; OCF_RESKEY_target_cluster=c18; OCF_RESKEY_production_cluster=c17
OCF_RESKEY_production_vip_resource=vip; OCF_RESKEY_target_vip_resource=vip18; OCF_RESKEY_original_production_vip_ip=""
ocf_log() { :; }; ocf_exit_reason() { echo "$*" > "$S/reason"; }; sleep() { :; }
cibadmin() {
    [ -e "$S/cib_down" ] && return 1
    echo "<crm_config>"; local f
    for f in "$S"/a.*; do [ -e "$f" ] && echo "<nvpair id=\"${f##*/}\" name=\"${f##*/a.}\" value=\"$(cat "$f")\"/>"; done
    echo "</crm_config>"
}
crm_attribute() {
    [ -e "$S/cib_ro" ] && return 1
    local n v; while [ $# -gt 0 ]; do case "$1" in -n) n=$2; shift ;; -v) v=$2; shift ;; -D) v="" ;; esac; shift; done
    if [ -n "$v" ]; then echo "$v" > "$S/a.$n"; else rm -f "$S/a.$n"; fi
}
mig_primitive_param() { cat "$S/ip.$1"; }
crm() { local c r v; while read -r c r v; do [ "$c" = set ] && echo "$v" > "$S/ip.${r%.ip}"; done; echo x >> "$S/commits"; }
mig_job_pid() { [ -e "$S/job" ]; }
mig_start_job() { echo started > "$S/started"; }
reset() { rm -f "$S"/*; echo P > "$S/ip.vip"; echo O > "$S/ip.vip18"; }
get() { cat "$S/$1" 2>/dev/null; }
pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1: got '$2', expected '$3'"; fi; }

reset; is "no property: source" "$(get_current_production_cluster)" c17
touch "$S/cib_down"; get_current_production_cluster >/dev/null; is "unreadable CIB is an error, not source" $? 1
reset; touch "$S/cib_ro"; mig_cib_set x 1; is "a property that cannot be set is an error" $? 1

reset; mig_production_ip_valid c17; is "first start" "$?:$(get a.migration-production-ip):$(get a.migration-other-ip)" 0:P:O
mig_production_ip_valid c18; is "address at the other cluster is refused (#12)" $? 1
echo P > "$S/ip.vip18"; mig_production_ip_valid c17; is "same address twice is refused" $? 1
reset; OCF_RESKEY_original_production_vip_ip=O; mig_production_ip_valid c17; is "original_production_vip_ip elsewhere is refused" $? 1
OCF_RESKEY_original_production_vip_ip=""

reset; mig_production_ip_valid c17
mig_set_production_vip c18; is "address to the target" "$?:$(get ip.vip):$(get ip.vip18)" 0:O:P
mig_set_production_vip c18; is "repeated: not swapped back (#12)" "$?:$(get ip.vip):$(get ip.vip18):$(wc -l < "$S/commits")" 0:O:P:1
echo P > "$S/ip.vip"; mig_set_production_vip c18; is "half done: completed" "$?:$(get ip.vip):$(get ip.vip18)" 0:O:P
mig_set_production_vip c17; is "and back" "$?:$(get ip.vip):$(get ip.vip18)" 0:P:O

check() { rm -f "$S/started"; mig_cutover_check; echo "$?:$(get started)"; }
reset; is "nothing requested" "$(check)" 1:
OCF_RESKEY_production_cluster=c18; is "requested" "$(check)" 0:started
touch "$S/job"; is "job runs: no second one" "$(check)" 0:; rm "$S/job"
echo c18 > "$S/a.migration-cutover-failed"; is "failed: not repeated" "$(check)" 1:
OCF_RESKEY_production_cluster=c17; is "request withdrawn" "$(check):$(get a.migration-cutover-failed)" 1::
echo c17:c18:switch > "$S/a.migration-cutover"; is "interrupted: goes on without a request" "$(check)" 0:started
touch "$S/cib_down"; is "unreadable CIB: nothing started" "$(check)" 1:

# How much is left to synchronize: answers of subscriber and publisher mocked
mig_sql() { [ -e "$S/sub_down" ] && return 1; cat "$S/sub"; }
mig_sql_script() { cat > "$S/query"; [ -e "$S/pub_down" ] && return 1; cat "$S/pub.$2"; }
left() { mig_mirror_left c17; echo "rc$?"; }
reset; DB_LIST="d1 d2"
printf "n0\n'public.a'\n'public.a'\n" > "$S/sub"; echo "t|10|0|0" > "$S/pub.d1"; echo "t|5|0|0" > "$S/pub.d2"
is "all complete: only WAL" "$(left | tr '\n' ' ')" "15 rc0 "
echo "t|5|700|1" > "$S/pub.d2"; is "a new table counts with its size" "$(left | tr '\n' ' ')" "715 rc0 "
is "state of a database" "$(mig_mirror_state c17 c18 d2)" "t 5 0 700 1"
mig_tables_ready c17 c18 d2; is "not subscribed is not ready" $? 1
mig_tables_ready c17 c18 d1; is "ready" $? 0
printf "n1\n'public.a'\nNULL\n" > "$S/sub"; mig_tables_ready c17 c18 d1; is "copying is not ready" $? 1
is "publisher asked with the copied tables" "$(grep -c 'ARRAY\[NULL\]::text' "$S/query")" 1
echo "f|5|0|0" > "$S/pub.d2"; is "slot not in use: unknown" "$(left)" rc1
echo "" > "$S/pub.d2"; is "slot missing: unknown" "$(left)" rc1
touch "$S/pub_down"; is "publisher away: unknown" "$(left)" rc1; rm "$S/pub_down"
touch "$S/sub_down"; is "subscriber away: unknown" "$(left)" rc1

# Failover of either pair: c17 publishes (primary a, standby b), c18 receives (x, y)
discover_cluster_node() { cat "$S/node.$1.$2" 2>/dev/null; }
mig_slot_settings() { :; }; mig_standby_slot() { echo ha_slot; }; mig_slot_filter() { echo true; }
mig_standby_gate() { echo "gate=$3" >> "$S/did"; }; mig_apply_sync() { echo "sync=$2" >> "$S/did"; }
mig_node_sql() { cat > /dev/null; [ -e "$S/sql.$2" ] && cat "$S/sql.$2"; }
real_pub=$(declare -f mig_publisher_safe); real_sub=$(declare -f mig_subscriber_safe)
mig_publisher_safe() { cat "$S/psafe"; }; mig_subscriber_safe() { cat "$S/ssafe"; }
mig_sql() { echo "$3" >> "$S/did"; }
pair() { reset; echo "$1" > "$S/node.c17.Promoted"; echo "$2" > "$S/node.c18.Promoted"; echo yes > "$S/psafe"; echo yes > "$S/ssafe"; [ -z "$3" ] || echo "$3" > "$S/a.migration-failover"; }
rec() { mig_failover_check c17; echo "$?:$(get a.migration-failover):$(get a.migration-mirror-incomplete)"; }
pair a x ""; is "first check: recorded" "$(rec)" "0:c17 a yes x yes:"
echo unknown > "$S/psafe"; is "no answer: the last known state stays" "$(rec)" "0:c17 a yes x yes:"
echo "no standby" > "$S/psafe"; is "no standby: a failover would lose the mirror" "$(rec)" "0:c17 a no x yes:"
pair b x "c17 a yes x yes"; is "publisher failed over, was ready" "$(rec)" "0:c17 b yes x yes:"
pair b x "c17 a yes x yes"; echo unknown > "$S/psafe"; is "after a failover not ready until checked" "$(rec)" "0:c17 b no x yes:"
pair b x "c17 a no x yes"; is "publisher failed over, not ready: lost" "$(rec)" "1:c17 a no x yes:failover"
is "the mirror is stopped" "$(grep -c "forward_sub_.*DISABLE" "$S/did")" 2
is "and stays lost" "$(rec)" "1:c17 a no x yes:failover"
pair a y "c17 a yes x no"; is "receiver failed over while catching up: lost" "$(rec)" "1:c17 a yes x no:failover"
pair a y "c17 a yes x yes"; is "receiver failed over, was ready" "$(rec)" "0:c17 a yes y yes:"
pair "" x "c17 a yes x yes"; is "in the middle of a failover: nothing decided" "$(rec)" "0:c17 a yes x yes:"
pair a x "c18 x no a no"; is "record of the other direction does not count" "$(rec)" "0:c17 a yes x yes:"
eval "$real_pub"; eval "$real_sub"
pub() { mig_publisher_safe c17 a "$1"; echo "$(get did)"; }
pair a x "c17 a yes x yes"; echo "18|ha_slot|t|2|0" > "$S/sql.a"; echo 2 > "$S/sql.b"; is "publisher ready" "$(pub b)" yes
echo 1 > "$S/sql.b"; is "a slot is missing on the standby" "$(pub b)" "1 of 2 slots copied to the standby"
rm "$S/sql.b"; is "standby does not answer" "$(pub b)" unknown
echo "18|ha_slot|t|2|1" > "$S/sql.a"; is "subscriber ahead of the standby" "$(pub b)" "the subscriber is ahead of the standby"
echo "18||t|2|0" > "$S/sql.a"; is "gate is set first" "$(pub b | tr '\n' ' ')" "standby is being included gate=ha_slot "
rm "$S/did"; echo "18|ha_slot|f|2|0" > "$S/sql.a"; is "standby gone: gate lifted" "$(pub "" | tr '\n' ' ')" "no standby gate= "
is "and recorded as unsafe" "$(get a.migration-failover)" "c17 a no x yes"
echo "16||t|2|0" > "$S/sql.a"; is "PostgreSQL 16" "$(pub b | head -1)" "PostgreSQL 16 has no failover slots (17 or later)"
OCF_RESKEY_lag_threshold=1024; subs() { rm -f "$S/did"; mig_subscriber_safe c18 x c17 a; echo "$(get did)"; }
pair a x "c17 a yes x yes"; echo "t|0" > "$S/sql.x"; echo 10 > "$S/sql.a"; is "receiver ready" "$(subs)" yes
echo 5000 > "$S/sql.a"; is "much left: full speed" "$(subs | tr '\n' ' ')" "catching up at full speed, 5000 KB left sync=off "
is "and recorded as unsafe first" "$(get a.migration-failover)" "c17 a yes x no"
echo "t|2" > "$S/sql.x"; echo 10 > "$S/sql.a"; is "caught up: confirmed by the standby again" "$(subs | tail -1)" "sync=on"
echo "f|0" > "$S/sql.x"; is "no synchronous standby" "$(subs)" "no synchronous standby"

echo "passed: $pass, failed: $fail"; [ $fail -eq 0 ]
