#!/bin/bash
# Unit test for check_synchronous_commit(): only values that wait for the standby's disk pass without a warning.
# Usage: bash test/test-synchronous-commit.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
code=$(awk '/^check_synchronous_commit\(\) \{/ { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT")
[ -n "$code" ] || { echo "FAIL: check_synchronous_commit not found in agent"; exit 1; }
eval "$code"
fail=0; LOG=
ocf_log() { LOG="$LOG$1: $2
"; }
t() { # t <value> <expected return code> <warnings yes|no>
    local rc w=no
    LOG=; check_synchronous_commit "$1"; rc=$?
    case "$LOG" in *"warn: "*) w=yes ;; esac
    if [ "$rc" = "$2" ] && [ "$w" = "$3" ]; then echo "PASS: '$1'"; else echo "FAIL: '$1' (rc=$rc warning=$w)"; fail=$((fail + 1)); fi
}
t on 0 no
t remote_apply 0 no
t remote_write 1 yes
t local 1 yes
t off 1 yes
t "" 1 yes
case "$LOG" in *"RECOMMENDED: synchronous_commit = on"*) echo "PASS: recommends on" ;; *) echo "FAIL: recommendation missing"; fail=$((fail + 1)) ;; esac

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
