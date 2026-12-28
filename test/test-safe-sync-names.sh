#!/bin/bash
# Unit test for get_safe_synchronous_standby_names() with hyphenated node names (no PostgreSQL, no Pacemaker needed).
# Usage: bash test/test-safe-sync-names.sh
#
# The cluster reports the node "pg-b"; the standby connects with application_name "pg_b" (get_application_name()
# maps '-' to '_'). The function has to match the two and return the application_name, otherwise it logs a mismatch
# warning on every monitor. '*' is never used: a logical subscriber could then confirm commits.
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"

code=$(awk '/^get_safe_synchronous_standby_names\(\) \{/ { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"); code="$code"$'\n'"$(awk '/^cluster_xml\(\) \{/ { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT")"
[ -n "$code" ] || { echo "FAIL: get_safe_synchronous_standby_names not found in agent"; exit 1; }
eval "$code"

# ---- stubs ----
LOG=$(mktemp); trap 'rm -f "$LOG"' EXIT
ocf_log() { echo "$1 $2" >> "$LOG"; }
crm_mon() { echo "<xml/>"; }
xmllint() {   # first call asks for the clone id, second for the Unpromoted node names
    case "$*" in *"string("*) echo "pgtwin-ms";; *) echo "name=\"$EXPECTED\"";; esac
}
run_as_pguser() { printf '%s' "$CONNECTED"; }
PSQL=psql
for f in sql_local node_app_name; do eval "$(sed -n "/^$f() {/,/^}/p" "$AGENT")"; done
OCF_RESOURCE_INSTANCE="pgtwin-pg:0"; OCF_RESKEY_pgport=5432

pass=0; fail=0
check() {   # description expected-output expected-warning(0|1)
    : > "$LOG"
    got=$(get_safe_synchronous_standby_names)
    warned=0; grep -q "mismatch" "$LOG" && warned=1
    if [ "$got" = "$2" ] && [ "$warned" = "$3" ]; then pass=$((pass+1)); echo "PASS: $1"
    else fail=$((fail+1)); echo "FAIL: $1 (got '$got', mismatch warning=$warned; wanted '$2', $3)"; fi
}

EXPECTED="pg-b";            CONNECTED="pg_b";       check "hyphenated node, underscore application_name" "pg_b" 0
EXPECTED="pg-b.example.org"; CONNECTED="pg_b";      check "FQDN node name" "pg_b" 0
EXPECTED="psql1";           CONNECTED="psql1";      check "plain node name unchanged" "psql1" 0
EXPECTED="pg-b";            CONNECTED="other_host"; check "streaming standby with an unrelated name: that name, not '*'" "other_host" 1
EXPECTED="pg-b";            CONNECTED="other-host"; check "a name that needs quotes" '"other-host"' 1
EXPECTED="pg-b";            CONNECTED=$'pg_receivewal\nx\x27; DROP'; check "tools and unsafe names are not listed" "" 1
EXPECTED="pg-b";            CONNECTED="";           check "no standby connected: async" "" 0

# ---- enable_sync_replication (post-start notification) ----
for f in enable_sync_replication; do eval "$(sed -n "/^$f() {/,/^}/p" "$AGENT")"; done
sql_local() { echo "$CURRENT"; }
pgtwin_peer() { [ -n "$PEER" ] && echo "$PEER"; }
set_sync_names() { SET="$1"; }
standby_streams() { [ "${STREAMS:-yes}" = yes ]; }
enable() { SET=unchanged; enable_sync_replication; if [ "$SET" = "$2" ]; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1 (set '$SET', wanted '$2')"; fi; }
STREAMS=no; enable "standby started but does not stream yet (pg_basebackup) -> unchanged, no commit waits" unchanged; STREAMS=yes
CURRENT="";                    PEER="pg-b"; enable "standby started: the peer's application_name" "pg_b"
CURRENT="FIRST 1 (pg_b, pgx)"; PEER="pg-b"; enable "setting of the administrator is kept" unchanged
CURRENT="";                    PEER="";     enable "peer unknown: left to the monitor, no '*'" unchanged
if grep -v '^ *#' "$AGENT" | grep -E "sync_names|standby_names" | grep -q "'\*'"; then fail=$((fail+1)); echo "FAIL: '*' for synchronous_standby_names in the agent"; else pass=$((pass+1)); echo "PASS: no '*' for synchronous_standby_names in the agent"; fi

echo "passed=$pass failed=$fail"
[ $fail -eq 0 ]
