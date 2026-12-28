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
         mig_mirror_state mig_mirror_left mig_tables_ready; do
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

echo "passed: $pass, failed: $fail"; [ $fail -eq 0 ]
