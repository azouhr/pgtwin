#!/bin/bash
# Unit test for pgtwin-container-lib.sh (no Podman, no PostgreSQL, no Pacemaker needed).
# Usage: bash test/test-container-lib.sh [library file]
#
# podman, nsenter, id and getent are stubs; the checks cover what the lab found broken in 1.8.5:
# - sourcing the library in bare-metal mode must not replace runuser/pg_ctl/psql/... (it is installed by the
#   package, so every bare-metal node sources it);
# - the bare-metal version check uses pg_bindir, not the first postgres in PATH;
# - the container runs as the host's PostgreSQL user, without relabelling (:Z) and without --privileged;
# - the parent directory of PGDATA is mounted (a rebuild moves PGDATA aside);
# - the spec label changes with the image ID and stays the same otherwise;
# - commands enter the container as the PostgreSQL user with a clean environment and LC_MESSAGES=C;
# - a stopped container is started once and the command runs again.
HERE=$(cd "$(dirname "$0")" && pwd)
LIB="${1:-$HERE/../pgtwin-container-lib.sh}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "PASS: $1"; }
bad()  { fail=$((fail+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---- stubs ----
ocf_log() { echo "$*" >> "$TMP/log"; }
id() { case "$1" in -u) echo 477;; -g) echo 477;; esac; }
getent() { echo "postgres:x:477:477::/var/lib/pgsql:/bin/bash"; }
IMAGE_ID=sha256:aaaa
RUNNING=true
podman() {
    echo "podman $*" >> "$TMP/podman"
    case "$1 $2" in
        "image inspect") echo "$IMAGE_ID" ;;
        "inspect --format")
            case "$3" in
                *State.Pid*) [ "$RUNNING" = true ] && echo $$ ;;
                *State.Running*) echo "$RUNNING" ;;
                "{{.Id}}") echo abc ;;
            esac ;;
    esac
    return 0
}
# the library runs nsenter with exec (no shell function), so the stub is a file in PATH
mkdir -p "$TMP/stub"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/nsenter"\n' "$TMP" > "$TMP/stub/nsenter"
chmod +x "$TMP/stub/nsenter"
PATH="$TMP/stub:$PATH"

# ---- bare metal ----
PATH_BEFORE=$(declare -F | sort)
OCF_RESKEY_container_mode=false
# shellcheck source=/dev/null
. "$LIB"
added=$(comm -13 <(echo "$PATH_BEFORE") <(declare -F | sort) | awk '{print $3}')
overrides=$(echo "$added" | grep -xE 'runuser|pg_ctl|psql|pg_basebackup|pg_rewind|pg_controldata|pg_isready|initdb|postgres|pg_waldump' | tr '\n' ' ')
check "bare metal: sourcing defines no command wrappers ${overrides}" '[ -z "$overrides" ]'
check "bare metal: nothing runs while sourcing" '[ ! -s "$TMP/podman" ]'

mkdir -p "$TMP/bin17" "$TMP/path"
printf '#!/bin/sh\necho "postgres (PostgreSQL) 17.7"\n' > "$TMP/bin17/postgres"
printf '#!/bin/sh\necho "postgres (PostgreSQL) 18.1"\n' > "$TMP/path/postgres"
chmod +x "$TMP/bin17/postgres" "$TMP/path/postgres"
v=$(PATH="$TMP/path:$PATH" OCF_RESKEY_pg_bindir="$TMP/bin17" pgtwin_get_pg_major_version)
check "bare metal: version from pg_bindir (17), not PATH (18): got '$v'" '[ "$v" = 17 ]'

# ---- container mode ----
OCF_RESKEY_container_mode=true
OCF_RESKEY_pg_major_version=18
OCF_RESKEY_container_image=""
PGDATA=/var/lib/pgsql/data
check "container: version from pg_major_version" '[ "$(pgtwin_get_pg_major_version)" = 18 ]'
get_postgres_container_image
check "container: default image registry.opensuse.org/opensuse/postgres:18" \
    '[ "$PGTWIN_CONTAINER_IMAGE" = registry.opensuse.org/opensuse/postgres:18 ]'
pgtwin_container_ids
args=$(pgtwin_container_create_args)
check "container: shared memory of the host, no process limit" 'grep -qx -- "--ipc=host" <<<"$args" && grep -qx -- "--pids-limit=-1" <<<"$args"'
check "container: runs as host UID/GID" 'grep -qx -- "--user=477:477" <<<"$args"'
check "container: passwd entry with the host home" 'grep -qx -- "--passwd-entry=postgres:\*:477:477::/var/lib/pgsql:/bin/sh" <<<"$args"'
check "container: parent of PGDATA mounted, not PGDATA" \
    'grep -qx -- "--mount=type=bind,source=/var/lib/pgsql,destination=/var/lib/pgsql" <<<"$args" && ! grep -q "source=/var/lib/pgsql/data" <<<"$args"'
check "container: image VOLUME ignored, entrypoint replaced" \
    'grep -qx -- "--image-volume=ignore" <<<"$args" && grep -qx -- "--entrypoint=tail" <<<"$args"'
check "container: no relabelling, no --privileged" \
    '! grep -qE -- ":Z|:z|relabel|--privileged" <<<"$args" && grep -qx -- "--security-opt=label=disable" <<<"$args"'
s1=$(pgtwin_container_spec); s2=$(pgtwin_container_spec)
IMAGE_ID=sha256:bbbb; s3=$(pgtwin_container_spec); IMAGE_ID=sha256:aaaa
check "container: spec stable ($s1)" '[ "$s1" = "$s2" ]'
check "container: spec changes with the image ID ($s3)" '[ "$s1" != "$s3" ]'

PGCONNECT_TIMEOUT=5
pgtwin_container_exec_as_pguser psql -Atc "select 1" >/dev/null
n=$(tr '\n' ' ' < "$TMP/nsenter")
check "exec: enters as 477:477" 'grep -q -- "--setuid 477 --setgid 477" <<<"$n"'
check "exec: clean environment with LC_MESSAGES=C, PGDATA, PGCONNECT_TIMEOUT" \
    'grep -q "env -i .*LC_MESSAGES=C .*PGDATA=/var/lib/pgsql/data .*PGCONNECT_TIMEOUT=5 psql -Atc select 1" <<<"$n"'
check "exec: no network namespace (host network)" '! grep -q -- "--net" <<<"$n"'
: > "$TMP/podman"; PGTWIN_CTR_PID=""; pgtwin_container_exec_as_pguser true
pgtwin_container_exec_as_pguser true
c=$(grep -c "State.Pid" "$TMP/podman")
check "exec: one podman inspect for several commands (got $c)" '[ "$c" = 1 ]'

# stopped container: exec returns 125, the library starts it and runs the command again
RUNNING=false; PGTWIN_CTR_PID=""; rm -f "$TMP/nsenter"
pgtwin_container_up() { echo up >> "$TMP/up"; RUNNING=true; }
pgtwin_container_exec_as_pguser true
check "exec: stopped container started once, command ran" '[ "$(wc -l < "$TMP/up")" = 1 ] && [ -s "$TMP/nsenter" ]'

# ---- container_mounts ----
mkdir "$TMP/archive"; OCF_RESKEY_container_mounts="$TMP/archive $TMP/bin17:ro"
args=$(pgtwin_container_create_args)
check "container_mounts: same path, :ro read-only" 'grep -qx -- "--mount=type=bind,source=$TMP/archive,destination=$TMP/archive" <<<"$args" && grep -qx -- "--mount=type=bind,source=$TMP/bin17,destination=$TMP/bin17,readonly" <<<"$args"'
for m in "$TMP/none" "relative" "$TMP/archive,readonly" "/*"; do OCF_RESKEY_container_mounts="$m"
check "container_mounts: refused: $m" '! pgtwin_container_mounts >/dev/null'; done
OCF_RESKEY_container_mounts=""

# ---- stopped after Pacemaker at a shutdown of the node ----
mkdir "$TMP/transient"; PGTWIN_SYSTEMD_TRANSIENT="$TMP/transient"; D="$TMP/transient/libpod-abc.scope.d/50-pgtwin.conf"
systemctl() { echo "systemctl $*" >> "$TMP/systemctl"; [ "$1" = show ] && echo "Before=$BEFORE"; return 0; }
BEFORE=""; pgtwin_container_stop_order pg write
check "stop order: written before the start, without a reload" 'grep -qx "Before=pacemaker.service" "$D" && [ ! -e "$TMP/systemctl" ]'
BEFORE="shutdown.target pacemaker.service"; rm "$D"; pgtwin_container_stop_order pg check
check "stop order: in effect, nothing to do" '[ ! -e "$D" ] && ! grep -q daemon-reload "$TMP/systemctl"'
BEFORE="shutdown.target"; pgtwin_container_stop_order pg check
check "stop order: not in effect: written and reloaded" '[ -e "$D" ] && grep -q daemon-reload "$TMP/systemctl"'

echo "passed=$pass failed=$fail"
[ $fail -eq 0 ]
