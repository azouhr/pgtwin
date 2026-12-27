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

# No tool of PostgreSQL by bare name, no psql that reads start-up files
! grep -nE 'run_as_pguser (env .* )?(psql|pg_[a-z]+) ' pgtwin && ok "PostgreSQL tools from pg_bindir" || bad "PostgreSQL tool by bare name"
! grep -nE '\$\{PSQL\} ([^-]|-[^X])' pgtwin && ok "psql always with -X" || bad "psql without -X"

# fence_pgtwin: nothing is confirmed that could not be asked
for t in crm_node corosync-cmapctl logger sleep; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$t"; done
printf '#!/bin/sh\ncase "$*" in *127.0.0.1) exit ${LO:-0} ;; *) exit 1 ;; esac\n' > "$T/bin/ping"
printf '#!/bin/sh\n[ "$2" = known ]\n' > "$T/bin/getent"; chmod +x "$T"/bin/*
f() { printf '%s\n' action=off port=p1 "extra_addresses=p1:$1" delay=0 | ./fence_pgtwin >/dev/null 2>&1; }
f 10.0.0.9 && ok "fence: silent address confirmed" || bad "fence: silent address refused"
f fd00::9 && ok "fence: silent IPv6 address confirmed" || bad "fence: silent IPv6 address refused"
f known && ok "fence: silent known name confirmed" || bad "fence: silent known name refused"
f unknown && bad "fence: unresolvable name confirmed" || ok "fence: unresolvable name refused"
LO=2; export LO; f 10.0.0.9 && bad "fence: confirmed although ping does not work" || ok "fence: ping does not work: refused"
exit $fail
