#!/bin/bash
# Values from outside must not become code of root, and a failing ping must not
# count as a dead node. No cluster needed: functions are taken from the agents.
cd "$(dirname "$0")/.." || exit 1
fail=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; fail=1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; export T
fn() { sed -n "/^$1() {/,/^}/p" "${2:-pgtwin}"; }
ocf_log() { echo "$*" >> "$T/log"; }; log() { ocf_log "$@"; }

eval "$(sed -n '/^is_uint() {/p' pgtwin)"; eval "$(fn peer_gone_mark)"; eval "$(fn peer_gone_long_enough)"
is_uint 12 && ! is_uint "" && ! is_uint -1 && ! is_uint 'a[1]' && ok "is_uint" || bad "is_uint"
pgtwin_write() { cat > "$1"; }; PGDATA=$T/data; PEER_GONE_STALE=60; PEER_GONE_WINDOW=5
evil='a[$(touch${IFS}$T/pwned)]'
for rec in "$evil 1 1" "1 $evil 1" "1 1 $evil"; do echo "$rec" > "$(peer_gone_mark)"; peer_gone_long_enough; done 2>/dev/null
[ ! -e "$T/pwned" ] && ok "peer_gone mark: no code run" || bad "peer_gone mark: code run"
now=$(date +%s); echo "$((now-9)) $((now-3)) 1" > "$(peer_gone_mark)"
peer_gone_long_enough && ok "peer_gone mark: valid record counts" || bad "peer_gone mark: valid record ignored"

# The background shell of pg_basebackup, with a crafted .pgpass user and host
mkdir "$T/bin"; printf '#!/bin/sh\nfor a; do echo "[$a]"; done > "$T/args"\n' > "$T/bin/pg_basebackup"
printf '#!/bin/sh\necho "$@" > "$T/cleanup"\n' > "$T/bin/crm_resource"; chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH"
primary_host='h;touch $T/pwned;' rep_user='x;touch $T/pwned; $(touch $T/pwned) `touch $T/pwned`' as_pguser="" REMOTE_PGENV="A=b"
rc_file=$T/rc node_name=n1 trace_enabled=false PG_BASEBACKUP=pg_basebackup
OCF_RESKEY_pgport=5432 OCF_RESKEY_slot_name=s OCF_RESOURCE_INSTANCE=db; : > "$rc_file"
exec {bb_log_fd}>"$T/bb.log"
eval "$(sed -n '/^    BB_HOST=/,/^    " >&/p' pgtwin)"; wait
[ ! -e "$T/pwned" ] && ok "pg_basebackup shell: no code run" || bad "pg_basebackup shell: code run as root"
grep -qxF "[$rep_user]" "$T/args" && grep -qxF "[$primary_host]" "$T/args" && ok "pg_basebackup shell: arguments complete" || bad "pg_basebackup shell: arguments changed"
[ "$(cat "$rc_file")" = 0 ] && grep -q -- '--resource db --node n1 --cleanup' "$T/cleanup" && ok "pg_basebackup shell: result and cleanup" || bad "pg_basebackup shell: result or cleanup missing"

# No tool of PostgreSQL by bare name; queries only through sql_local and sql_remote
! grep -nE '(run_as_pguser|pg_tool_available) (env .* )?(psql|pg_[a-z]+)' pgtwin && ok "PostgreSQL tools from pg_bindir" || bad "PostgreSQL tool by bare name"
[ "$(grep -c '"${PSQL}" -X ' pgtwin)" = 2 ] && [ "$(grep -v '^ *#' pgtwin | grep -c 'PSQL}')" = 4 ] && ok "queries only in sql_local and sql_remote" || bad "psql called outside of sql_local and sql_remote"
[ "$(grep -v '^ *#' pgtwin | grep -cF '${OCF_RESKEY_container_mode}"')" = 1 ] && ok "container mode decided in one place" || bad "container_mode compared outside of container_mode_on"

# The shared functions: a query arrives as one argument whatever it contains
for f in container_mode_on sql_local sql_remote node_app_name controldata controldata_field standby_conninfo write_standby_conf; do eval "$(fn $f)"; done
eval "$(fn is_container_mode pgtwin-container-lib.sh)"
printf '#!/bin/sh\necho "T=$PGCONNECT_TIMEOUT A=$A" > "$T/args"; for a; do echo "[$a]"; done >> "$T/args"\n' > "$T/bin/psql"
printf '#!/bin/sh\necho "Database cluster state:               shut down"\necho "Latest checkpoint'"'"'s TimeLineID:       7"\n' > "$T/bin/pg_controldata"; chmod +x "$T"/bin/*
run_as_pguser() { "$@"; }; PSQL=$T/bin/psql PG_CONTROLDATA=$T/bin/pg_controldata PGCONNECT_TIMEOUT=5; export PGCONNECT_TIMEOUT
q='SELECT '"'"'$(touch $T/pwned)`touch $T/pwned`"\$'"'"
sql_local "$q" -F x; grep -qxF "[$q]" "$T/args" && grep -qxF "[-F]" "$T/args" && [ ! -e "$T/pwned" ] && ok "sql_local: query unchanged" || bad "sql_local: query changed"
sql_remote h1 rep "$q" 2; grep -qxF "[$q]" "$T/args" && grep -qx "T=2 A=b" "$T/args" && grep -qxF "[rep]" "$T/args" && ok "sql_remote: query, user, timeout, authentication" || bad "sql_remote: wrong call"
sql_remote h1 "" "$q"; grep -qx "T=5 A=b" "$T/args" && ! grep -qxF "[-U]" "$T/args" && ok "sql_remote: without user, default timeout" || bad "sql_remote: wrong defaults"
for v in true yes 1 on false no 0 "" x; do OCF_RESKEY_container_mode=$v; container_mode_on; a=$?; is_container_mode; [ $a = $? ] || bad "container_mode=$v: agent and library disagree"; done
[ "$(node_app_name pg-b.example.com)" = pg_b ] && ok "node_app_name" || bad "node_app_name"
[ "$(controldata_field "Database cluster state")" = "shut down" ] && [ "$(controldata_field "Latest checkpoint's TimeLineID" "$(controldata)")" = 7 ] && ok "controldata_field" || bad "controldata_field"
ensure_pgpass() { PGPASS_FILE=/h/.pgpass; }; get_application_name() { APPLICATION_NAME=pg_a; }; pgtwin_pguser_chmod() { chmod "$@"; }
REMOTE_CONNINFO=" require_auth=scram-sha-256"; mkdir "$PGDATA"; write_standby_conf 10.0.0.2 rep
grep -qxF "primary_conninfo = 'host=10.0.0.2 port=5432 user=rep application_name=pg_a sslmode=prefer passfile=/h/.pgpass require_auth=scram-sha-256'" "$PGDATA/postgresql.auto.conf" && grep -qx "primary_slot_name = 's'" "$PGDATA/postgresql.auto.conf" && [ -e "$PGDATA/standby.signal" ] && [ "$(stat -c %a "$PGDATA/postgresql.auto.conf")" = 600 ] && ok "write_standby_conf" || bad "write_standby_conf"
ensure_pgpass() { return 1; }; standby_conninfo h rep | grep -q passfile && bad "passfile without a file" || ok "standby_conninfo without .pgpass"

# fence_pgtwin: nothing is confirmed that could not be asked
printf '#!/bin/sh\necho "<resources/>"\n' > "$T/bin/cibadmin"
for t in crm_node corosync-cmapctl logger sleep; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$t"; done
printf '#!/bin/sh\ncase "$*" in *127.0.0.1) exit ${LO:-0} ;; *) exit 1 ;; esac\n' > "$T/bin/ping"
printf '#!/bin/sh\n[ "$2" = known ]\n' > "$T/bin/getent"; chmod +x "$T"/bin/*
f() { printf '%s\n' action=off port=p1 "extra_addresses=p1:$1" delay=0 | ./fence_pgtwin >/dev/null 2>&1; }
f 10.0.0.9 && ok "fence: silent address confirmed" || bad "fence: silent address refused"
f fd00::9 && ok "fence: silent IPv6 address confirmed" || bad "fence: silent IPv6 address refused"
f known && ok "fence: silent known name confirmed" || bad "fence: silent known name refused"
f unknown && bad "fence: unresolvable name confirmed" || ok "fence: unresolvable name refused"
LO=2; export LO; f 10.0.0.9 && bad "fence: confirmed although ping does not work" || ok "fence: ping does not work: refused"
unset LO

# with stallguard: wait until a stalled node has cut itself off
printf '#!/bin/sh\n[ -n "$CIB" ] || exit 105\necho "$CIB"\n' > "$T/bin/cibadmin"
printf '#!/bin/sh\n[ -n "$SGT" ] && echo "$SGT"; exit ${SGRC:-0}\n' > "$T/bin/crm_resource"
printf '#!/bin/sh\necho "$1" >> "$T/sleeps"\n' > "$T/bin/sleep"; chmod +x "$T"/bin/*
export CIB SGT SGRC
waited() { sed -n '$p' "$T/sleeps"; }   # the last sleep; the first one is delay=0
CIB='<resources><primitive id="x" class="ocf" type="pgtwin"/></resources>'; : > "$T/sleeps"
f 10.0.0.9 && [ "$(waited)" = 0 ] && ok "fence: no stallguard, no wait" || bad "fence: waited or refused without stallguard"
CIB='<resources><primitive id="sg" class="ocf" provider="heartbeat" type="stallguard"/></resources>'
SGT=20; f 10.0.0.9 && [ "$(waited)" -ge 20 ] && ok "fence: waits for the timeout of stallguard" || bad "fence: does not wait for stallguard"
SGT=; f 10.0.0.9 && [ "$(waited)" -ge 10 ] && ok "fence: default timeout of stallguard" || bad "fence: default timeout of stallguard ignored"
SGRC=1; f 10.0.0.9 && bad "fence: confirmed without the timeout of stallguard" || ok "fence: timeout not readable: refused"; SGRC=0
CIB=; f 10.0.0.9 && bad "fence: confirmed without the cluster configuration" || ok "fence: configuration not readable: refused"
exit $fail
