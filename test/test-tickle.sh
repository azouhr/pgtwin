#!/bin/bash
# Unit test for the tickle ACKs after a planned switchover: tickle_connections() takes the client addresses
# of the VIP from ss, tickle_record() stores them as "<time>,<ip:port>,..." and tickle_list_from_record()
# accepts only a recent, well-formed record. tickle_usable() needs an IPv4 VIP.
# Usage: bash test/test-tickle.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
for f in tickle_attr tickle_usable tickle_connections tickle_record tickle_list_from_record tickle_after_promote; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
eval "$(grep -E '^(HANDOVER_MAX_AGE|TICKLE_MAX)=' "$AGENT")"
grep -q '\[ "$peer_streaming" = "true" \] && tickle_record' "$AGENT" || { echo "FAIL: demote does not record"; exit 1; }
grep -q '^            tickle_after_promote$' "$AGENT" || { echo "FAIL: promote does not tickle"; exit 1; }

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
OCF_RESKEY_pgport=5432; OCF_RESOURCE_INSTANCE="pgtwin-pg:1"; OCF_RESKEY_vip=10.99.0.5
ocf_log() { :; }
tickle_tcp_bin() { echo /fake/tickle_tcp; }
# fake ss: established connections as "ss -Htn state established src VIP:5432" prints them
ss() {
    printf '0      0          10.99.0.5:5432        10.99.0.1:51234\n'
    printf '0      0          10.99.0.5:5432        10.99.0.7:40122\n'
    printf '0      0          10.99.0.5:5432        garbage\n'
}
attrd_updater() {
    local d=false u=""
    while [ $# -gt 0 ]; do case "$1" in -D) d=true ;; -U) u="$2"; shift ;; esac; shift; done
    if $d; then rm -f "$STORE/rec"; else echo "$u" > "$STORE/rec"; fi
}
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
ok() { "$@" >/dev/null 2>&1 && echo yes || echo no; }
now=$(date +%s)

check "attribute name" "pgtwin-tickle-pgtwin-pg" "$(tickle_attr)"
check "client addresses from ss" "10.99.0.1:51234 10.99.0.7:40122" "$(tickle_connections | tr '\n' ' ' | sed 's/ $//')"
check "usable with IPv4 VIP" yes "$(ok tickle_usable)"
OCF_RESKEY_vip=""; check "not usable without VIP" no "$(ok tickle_usable)"
OCF_RESKEY_vip="fd00::5"; check "not usable with IPv6 VIP" no "$(ok tickle_usable)"
OCF_RESKEY_vip="pg-vip.example"; check "not usable with VIP host name" no "$(ok tickle_usable)"
OCF_RESKEY_vip=10.99.0.5

tickle_record
rec=$(cat "$STORE/rec")
check "record holds time and clients" "10.99.0.1:51234,10.99.0.7:40122" "${rec#*,}"
at=${rec%%,*}; check "record time is now" yes "$([ $((now - at)) -le 2 ] && [ $((at - now)) -le 2 ] && echo yes || echo no)"
ss() { :; }
tickle_record; check "no client -> record removed" no "$([ -e "$STORE/rec" ] && echo yes || echo no)"

check "fresh record -> list" "10.99.0.1:51234 10.99.0.7:40122" "$(tickle_list_from_record "$now,10.99.0.1:51234,10.99.0.7:40122" | tr '\n' ' ' | sed 's/ $//')"
check "fresh record drops malformed entries" "10.99.0.1:51234" "$(tickle_list_from_record "$now,10.99.0.1:51234,x;rm -rf /,[::1]:5" | tr '\n' ' ' | sed 's/ $//')"
check "old record -> nothing" no "$(ok tickle_list_from_record "$((now - HANDOVER_MAX_AGE - 5)),10.99.0.1:51234")"
check "record far in the future -> nothing" no "$(ok tickle_list_from_record "$((now + 300)),10.99.0.1:51234")"
check "record without time -> nothing" no "$(ok tickle_list_from_record "10.99.0.1:51234")"
check "record without clients -> nothing" no "$(ok tickle_list_from_record "$now")"

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
