#!/bin/bash
# Unit test for the planned-switchover handover: handover_complete() lets a standby skip the promotion checks
# only if the peer recorded a clean shutdown (timeline:checkpoint:time), the record is recent, this node is on
# the same timeline and has received WAL past that checkpoint. handover_clear_own() reports a record it could
# not remove.
# Usage: bash test/test-handover.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
# shared functions of the agent, not faked
for f in container_mode_on sql_local sql_remote sync_standby_streams node_app_name controldata controldata_field clear_unsynced; do
    eval "$(extract $f)"
done
for f in handover_complete handover_publish handover_clear_own handover_clear handover_get; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
eval "$(grep -E '^(HANDOVER_MAX_AGE=|handover_(copy_)?attr\(\))' "$AGENT")"
[ -n "$HANDOVER_MAX_AGE" ] || { echo "FAIL: HANDOVER_MAX_AGE not found"; exit 1; }
grep -q 'handover_complete; then' "$AGENT" || { echo "FAIL: handover_complete not used by the promote"; exit 1; }
grep -q '^    PGTWIN_DEMOTE_START=$peer_streaming$' "$AGENT" || { echo "FAIL: demote without a streaming peer skips the checks of the start"; exit 1; }
grep -q 'if ! handover_clear_own; then' "$AGENT" || { echo "FAIL: start as primary does not check handover_clear_own"; exit 1; }

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
OCF_RESKEY_pgport=5432; OCF_RESOURCE_INSTANCE="pgtwin-pg:1"
PSQL="$STORE/fake-psql"; printf '#!/bin/sh\necho "$FAKE_PAST"\n' > "$PSQL"; chmod +x "$PSQL"
run_as_pguser() { "$@"; }
ocf_log() { :; }
pgtwin_peer() { [ "$ME" = pg-a ] && echo pg-b || echo pg-a; }
get_cluster_node_name() { echo "$ME"; }
query_data_state() { echo "$FAKE_TLI 0/5000000"; }
# fake attrd: one file per node (a.<node>, the copy: c.<node>); FAKE_ATTRD=down makes every call fail, FAKE_STICKY=1 ignores deletes
attrd_updater() {
    local n="" d=false u="" q=false a=a
    [ "$FAKE_ATTRD" = down ] && { echo "attrd_updater: Could not connect" >&2; return 107; }
    while [ $# -gt 0 ]; do
        case "$1" in -N) n="$2"; shift ;; -n) [ "$2" = "$(handover_copy_attr)" ] && a=c; shift ;; -D) d=true ;; -U) u="$2"; shift ;; -Q) q=true ;; esac
        shift
    done
    [ -n "$n" ] || n="$ME"
    if $q; then
        [ -e "$STORE/$a.$n" ] || { echo "attrd_updater: Could not query value of x: attribute does not exist" >&2; return 78; }
        echo "name=\"$(handover_attr)\" host=\"$n\" value=\"$(cat "$STORE/$a.$n")\""
    elif $d; then [ "$FAKE_STICKY" = 1 ] || : > "$STORE/$a.$n"
    else echo "$u" > "$STORE/$a.$n"; fi
}
export FAKE_PAST
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
hc() { handover_complete && echo yes || echo no; }
now=$(date +%s)

ME=pg-b; FAKE_TLI=7; FAKE_PAST=t
check "no record -> full checks" no "$(hc)"
echo "7:0/4000028:$now" > "$STORE/a.pg-a"
check "clean shutdown, same timeline, received past it -> handover" yes "$(hc)"
FAKE_PAST=f; check "not received past the checkpoint -> full checks" no "$(hc)"
FAKE_PAST=; check "query fails -> full checks" no "$(hc)"
FAKE_PAST=t; FAKE_TLI=8; check "other timeline -> full checks" no "$(hc)"
FAKE_TLI=7
echo "7:0/4000028:$((now - HANDOVER_MAX_AGE - 5))" > "$STORE/a.pg-a"
check "record too old -> full checks" no "$(hc)"
echo "7:0/4000028:$((now + 300))" > "$STORE/a.pg-a"
check "record far in the future -> full checks" no "$(hc)"
echo "7:0/4000028" > "$STORE/a.pg-a"
check "record without time (old format) -> full checks" no "$(hc)"
echo "7:garbage:$now" > "$STORE/a.pg-a"
check "malformed checkpoint -> full checks" no "$(hc)"
: > "$STORE/a.pg-a"
check "deleted record (empty value) -> full checks" no "$(hc)"

ME=pg-a
rm -f "$STORE/a.pg-a"; handover_clear_own; check "clear: never set -> ok" 0 "$?"
echo "7:0/4000028:$now" > "$STORE/a.pg-a"; handover_clear_own; check "clear: record removed -> ok" 0 "$?"
check "clear: value now empty" "" "$(cat "$STORE/a.pg-a")"
echo "7:0/4000028:$now" > "$STORE/a.pg-a"; FAKE_STICKY=1 handover_clear_own; check "clear: record stays -> 1" 1 "$?"
FAKE_ATTRD=down handover_clear_own; check "clear: attrd does not answer -> 1" 1 "$?"


# The copy on the peer: Pacemaker on the old primary stopped, its attributes are gone
controldata() { printf "Database cluster state: %s\nLatest checkpoint location: 0/4000028\nLatest checkpoint's TimeLineID: 7\n" "$DBSTATE"; }
rm -f "$STORE"/[ac].*; ME=pg-a DBSTATE="shut down"; handover_publish; check "publish -> ok" 0 "$?"
check "publish: record and copy are the same" "$(cat "$STORE/a.pg-a")" "$(cat "$STORE/c.pg-b")"
rm -f "$STORE/a.pg-a"; ME=pg-b FAKE_TLI=7 FAKE_PAST=t; check "record gone, copy -> handover" yes "$(hc)"
FAKE_PAST=f; check "copy, not received past the checkpoint -> full checks" no "$(hc)"
FAKE_PAST=t FAKE_TLI=8; check "copy, other timeline -> full checks" no "$(hc)"; FAKE_TLI=7
echo "7:0/4000028:$((now - HANDOVER_MAX_AGE - 5))" > "$STORE/c.pg-b"; check "copy too old -> full checks" no "$(hc)"
echo "7:0/4000028:$(date +%s)" > "$STORE/c.pg-b"
ME=pg-a; handover_clear_own; check "clear without a record of its own, but with a copy -> ok" 0 "$?"
ME=pg-b; check "... and the copy no longer counts" no "$(hc)"
echo "7:0/4000028:$now" > "$STORE/c.pg-b"; ME=pg-a; FAKE_STICKY=1 handover_clear_own; check "clear: copy stays -> 1" 1 "$?"
rm -f "$STORE"/[ac].*; DBSTATE="in production"; handover_publish; check "no clean shutdown -> no record, no copy" "1 0" "$? $(ls "$STORE" | grep -c '^[ac]\.')"

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
