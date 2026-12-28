#!/bin/bash
#
# pgtwin Container Library (container_mode=true)
#
# PostgreSQL runs in a Podman container; Pacemaker, Corosync and the agent stay
# on the host. The agent sends every PostgreSQL command through run_as_pguser,
# which in container mode calls pgtwin_container_exec_as_pguser: the command
# enters the container's namespaces and cgroup as the host's PostgreSQL user
# (same UID/GID), like "podman exec --user", but with nsenter (see
# _pgtwin_exec). Nothing in the container runs as root.
#
# The container is a shell around the PostgreSQL binaries of the image:
# - PID 1 is catatonit (--init) running "tail -f /dev/null" (--entrypoint:
#   the image's entrypoint script would run first and initializes an empty
#   PGDATA in some images); the agent starts and stops PostgreSQL inside it
#   with pg_ctl, as on bare metal.
# - --user <uid>:<gid> plus --passwd-entry/--group-entry: the processes run as
#   the host's PostgreSQL user, so PGDATA keeps its host ownership. No change
#   to the image's /etc/passwd, no container restart.
# - The parent directory of PGDATA (the agent's state directory, usually
#   /var/lib/pgsql with .pgpass) is bind-mounted at the same path. A rebuild
#   moves PGDATA aside and creates a new one; a mount of PGDATA itself would
#   keep pointing at the moved directory. --image-volume ignore keeps the
#   image's VOLUME /var/lib/pgsql/data from being mounted over it.
# - The host's /run/postgresql is bind-mounted, so the socket is where local
#   clients on the host (exporters, admins) expect it.
# - --network host: PostgreSQL listens on the node addresses and the VIP.
# - --ipc=host: a container has 64 MB of /dev/shm by default, larger parallel
#   queries fail with "could not resize shared memory segment"; and PostgreSQL
#   recognizes a server still running on the same PGDATA only within one IPC
#   namespace. --pids-limit=-1: the default of 2048 processes would limit
#   max_connections.
# - The create arguments are hashed into the label pgtwin.spec. A container
#   with another hash (older pgtwin, changed parameters, new image) is removed
#   and created again while PostgreSQL is not running in it. The container
#   holds no state: data, configuration and logs are on the host.
#
# In bare-metal mode this library changes nothing: it defines no wrappers for
# PostgreSQL commands, and pgtwin_get_pg_major_version reads
# ${OCF_RESKEY_pg_bindir}/postgres like the agent's own fallback.

#######################################################################
# Configuration
#######################################################################

is_container_mode() {
    case "${OCF_RESKEY_container_mode}" in
        true|yes|1|on) return 0 ;;
    esac
    return 1
}

get_container_name() {
    echo "${OCF_RESKEY_container_name:-postgres-ha}"
}

# Container mode needs Podman (--passwd-entry, --group-entry, --image-volume,
# --init); Docker has no equivalent of the passwd entries.
get_container_cmd() {
    if command -v podman >/dev/null 2>&1; then
        echo podman
        return 0
    fi
    ocf_log err "Container mode needs podman, which is not installed" >&2
    return 1
}

# Image to create the container from. container_image wins; without it the
# openSUSE image for pg_major_version (a moving tag: the newest minor release
# at the time the container is created, multi-arch).
# Sets: PGTWIN_CONTAINER_IMAGE
get_postgres_container_image() {
    local major="${1:-${OCF_RESKEY_pg_major_version}}"
    if [ -n "${OCF_RESKEY_container_image}" ] && [ "${OCF_RESKEY_container_image}" != "auto" ]; then
        PGTWIN_CONTAINER_IMAGE="${OCF_RESKEY_container_image}"
        return 0
    fi
    if ! [[ "$major" =~ ^[0-9]+$ ]]; then
        ocf_log err "Container mode: set pg_major_version (or container_image)" >&2
        return 1
    fi
    PGTWIN_CONTAINER_IMAGE="registry.opensuse.org/opensuse/postgres:${major}"
    return 0
}

# Sets PGTWIN_PGUSER, PGTWIN_UID, PGTWIN_GID, PGTWIN_HOME, PGTWIN_STATE_DIR
# (once per agent call)
pgtwin_container_ids() {
    [ -n "${PGTWIN_UID:-}" ] && [ -n "${PGTWIN_GID:-}" ] && return 0
    PGTWIN_PGUSER="${OCF_RESKEY_pguser:-postgres}"
    PGTWIN_UID=$(id -u "$PGTWIN_PGUSER" 2>/dev/null)
    PGTWIN_GID=$(id -g "$PGTWIN_PGUSER" 2>/dev/null)
    PGTWIN_HOME=$(getent passwd "$PGTWIN_PGUSER" 2>/dev/null | cut -d: -f6)
    PGTWIN_STATE_DIR=$(dirname "${PGDATA:-/var/lib/pgsql/data}")
    if [ -z "$PGTWIN_UID" ] || [ -z "$PGTWIN_GID" ] || [ "$PGTWIN_UID" = 0 ]; then
        ocf_log err "Container mode: user '${PGTWIN_PGUSER}' does not exist on the host (or is root)" >&2
        return 1
    fi
    [ -n "$PGTWIN_HOME" ] || PGTWIN_HOME="$PGTWIN_STATE_DIR"
    return 0
}

# Mount arguments of container_mounts, one per line; 1 if an entry is not valid
pgtwin_container_mounts() {
    local -a entries
    local m opt
    read -r -a entries <<< "${OCF_RESKEY_container_mounts:-}"
    for m in "${entries[@]}"; do
        opt=""
        [[ "$m" != *:ro ]] || { opt=",readonly"; m="${m%:ro}"; }
        if ! [[ "$m" =~ ^/[A-Za-z0-9_./@+-]+$ ]] || [ ! -e "$m" ]; then
            ocf_log err "container_mounts: '${m}' is not an absolute path that exists on this node" >&2
            return 1
        fi
        echo "--mount=type=bind,source=${m},destination=${m}${opt}"
    done
}

# Arguments of "podman create" (one per line, without the image)
pgtwin_container_create_args() {
    local pgpass="${OCF_RESKEY_pgpassfile}"
    echo "--name"; get_container_name
    echo "--network=host"
    echo "--ipc=host"
    echo "--pids-limit=-1"
    echo "--init"
    echo "--entrypoint=tail"
    echo "--no-healthcheck"
    echo "--image-volume=ignore"
    echo "--security-opt=label=disable"
    echo "--user=${PGTWIN_UID}:${PGTWIN_GID}"
    echo "--passwd-entry=${PGTWIN_PGUSER}:*:${PGTWIN_UID}:${PGTWIN_GID}::${PGTWIN_HOME}:/bin/sh"
    echo "--group-entry=${PGTWIN_PGUSER}:x:${PGTWIN_GID}:"
    echo "--mount=type=bind,source=${PGTWIN_STATE_DIR},destination=${PGTWIN_STATE_DIR}"
    if [ "$PGTWIN_HOME" != "$PGTWIN_STATE_DIR" ] && [ -d "$PGTWIN_HOME" ]; then
        echo "--mount=type=bind,source=${PGTWIN_HOME},destination=${PGTWIN_HOME}"
    fi
    if [ -n "$pgpass" ] && [ -f "$pgpass" ]; then
        case "$pgpass" in
            "${PGTWIN_STATE_DIR}"/*|"${PGTWIN_HOME}"/*) ;;
            *) echo "--mount=type=bind,source=${pgpass},destination=${pgpass},readonly" ;;
        esac
    fi
    pgtwin_container_mounts
    echo "--mount=type=bind,source=/run/postgresql,destination=/run/postgresql"
    echo "--env=PGDATA=${PGDATA}"
    echo "--env=HOME=${PGTWIN_HOME}"
    echo "--label=pgtwin.managed=true"
}

pgtwin_container_spec() {
    # The image ID, not only its name: a tag pulled again with a newer build
    # (PostgreSQL minor update) also creates the container again.
    {
        pgtwin_container_create_args
        echo "$PGTWIN_CONTAINER_IMAGE"
        podman image inspect --format '{{.Id}}' "$PGTWIN_CONTAINER_IMAGE" 2>/dev/null
    } | sha256sum | cut -c1-16
}
#######################################################################
# State
#######################################################################

pgtwin_container_exists() {
    podman container exists "$(get_container_name)" 2>/dev/null
}

pgtwin_container_is_running() {
    [ "$(podman inspect --format '{{.State.Running}}' "$(get_container_name)" 2>/dev/null)" = "true" ]
}

pgtwin_container_pg_running() {
    pgtwin_container_ids || return 1
    _pgtwin_exec sh -c 'p=$(head -n 1 "$PGDATA/postmaster.pid" 2>/dev/null) && [ -n "$p" ] && kill -0 "$p"' >/dev/null 2>&1
}
#######################################################################
# Ownership checks (unchanged behaviour: PGDATA and its parent must belong
# to the host's PostgreSQL user)
#######################################################################

pgtwin_check_pgdata_ownership() {
    local expected_uid="$1" expected_gid="$2"
    local pgdata_path="${PGDATA:-/var/lib/pgsql/data}"
    local pgdata_parent cur
    pgdata_parent=$(dirname "$pgdata_path")
    if [ -d "$pgdata_path" ]; then
        cur=$(stat -c '%u:%g' "$pgdata_path" 2>/dev/null)
        if [ "$cur" != "${expected_uid}:${expected_gid}" ]; then
            ocf_log err "PGDATA ${pgdata_path} belongs to ${cur}, expected ${expected_uid}:${expected_gid} (${OCF_RESKEY_pguser:-postgres}); fix: chown -R ${OCF_RESKEY_pguser:-postgres}: ${pgdata_path}" >&2
            return 1
        fi
    fi
    cur=$(stat -c '%u:%g' "$pgdata_parent" 2>/dev/null)
    if [ "$cur" != "${expected_uid}:${expected_gid}" ]; then
        ocf_log err "${pgdata_parent} belongs to ${cur}, expected ${expected_uid}:${expected_gid}; fix: chown ${OCF_RESKEY_pguser:-postgres}: ${pgdata_parent}" >&2
        return 1
    fi
    return 0
}

#######################################################################
# Lifecycle
#######################################################################

# Create (or re-create, see pgtwin.spec above) and start the container.
# PostgreSQL itself is started by the agent.
pgtwin_ensure_container_running() {
    local name spec cur major
    name=$(get_container_name)
    get_container_cmd >/dev/null || return 1
    pgtwin_container_ids || return 1
    [ -n "$PGTWIN_CONTAINER_IMAGE" ] || get_postgres_container_image || return 1
    pgtwin_check_pgdata_ownership "$PGTWIN_UID" "$PGTWIN_GID" || return 1
    pgtwin_container_mounts >/dev/null || return 1

    # socket directory on the host (tmpfs, gone after a reboot when no
    # PostgreSQL package created it)
    if [ ! -d /run/postgresql ]; then
        install -d -m 2775 -o "$PGTWIN_UID" -g "$PGTWIN_GID" /run/postgresql || return 1
    fi

    if ! podman image exists "$PGTWIN_CONTAINER_IMAGE" 2>/dev/null; then
        ocf_log info "Pulling ${PGTWIN_CONTAINER_IMAGE} (pull it in advance to keep this out of the start timeout)" >&2
        podman pull -q "$PGTWIN_CONTAINER_IMAGE" >/dev/null || {
            ocf_log err "Cannot pull ${PGTWIN_CONTAINER_IMAGE}" >&2
            return 1
        }
    fi

    spec=$(pgtwin_container_spec)
    if pgtwin_container_exists; then
        cur=$(podman inspect --format '{{index .Config.Labels "pgtwin.spec"}}' "$name" 2>/dev/null)
        if [ "$cur" != "$spec" ]; then
            if pgtwin_container_pg_running; then
                ocf_log warn "Container ${name} was created with other settings, but PostgreSQL runs in it: keeping it until PostgreSQL is stopped" >&2
            else
                ocf_log info "Container ${name} was created with other settings (pgtwin.spec '${cur}' != '${spec}'): creating it again" >&2
                podman rm -f "$name" >/dev/null 2>&1 || {
                    ocf_log err "Cannot remove container ${name}" >&2
                    return 1
                }
            fi
        fi
    fi

    if ! pgtwin_container_exists; then
        local args=()
        mapfile -t args < <(pgtwin_container_create_args)
        ocf_log info "Creating container ${name} from ${PGTWIN_CONTAINER_IMAGE} (user ${PGTWIN_UID}:${PGTWIN_GID}, ${PGTWIN_STATE_DIR})" >&2
        podman create "${args[@]}" "--label=pgtwin.spec=${spec}" "$PGTWIN_CONTAINER_IMAGE" -f /dev/null >/dev/null || {
            ocf_log err "Cannot create container ${name}" >&2
            return 1
        }
    fi

    if ! pgtwin_container_is_running; then
        pgtwin_container_stop_order "$name" write
        podman start "$name" >/dev/null || {
            ocf_log err "Cannot start container ${name}" >&2
            return 1
        }
    fi
    pgtwin_container_stop_order "$name" check

    # the image must hold the major version of the data directory
    if [[ "${OCF_RESKEY_pg_major_version}" =~ ^[0-9]+$ ]]; then
        major=$(podman exec "$name" postgres --version 2>/dev/null | grep -oE '[0-9]+' | head -n 1)
        if [ "$major" != "${OCF_RESKEY_pg_major_version}" ]; then
            ocf_log err "Image ${PGTWIN_CONTAINER_IMAGE} has PostgreSQL ${major:-?}, pg_major_version is ${OCF_RESKEY_pg_major_version}" >&2
            return 1
        fi
    fi
    return 0
}

# At a shutdown or reboot of the node systemd stops all units at the same time:
# it killed the container while Pacemaker was only beginning to stop. PostgreSQL
# died without a clean shutdown and the standby was not promoted. With this
# drop-in the container's scope is stopped after Pacemaker (the same way as
# drop_in_dependency of ocf:heartbeat:podman). systemd removes it together with
# the scope, so it is written before every start.
pgtwin_container_stop_order() {
    local cid scope dir="${PGTWIN_SYSTEMD_TRANSIENT:-/run/systemd/transient}"
    [ -d "$dir" ] || return 0
    cid=$(podman inspect --format '{{.Id}}' "$1" 2>/dev/null)
    [ -n "$cid" ] || return 0
    if [ "$2" = "check" ] && systemctl show -p Before "libpod-${cid}.scope" 2>/dev/null | grep -q 'pacemaker\.service'; then
        return 0
    fi
    for scope in "libpod-${cid}.scope.d" "libpod-conmon-${cid}.scope.d"; do
        mkdir -p "${dir}/${scope}" && printf '[Unit]\nBefore=pacemaker.service\n' > "${dir}/${scope}/50-pgtwin.conf" || {
            ocf_log warn "Cannot write ${dir}/${scope}: at a reboot PostgreSQL may be killed before Pacemaker hands over" >&2
            return 0
        }
    done
    [ "$2" = "check" ] || return 0
    systemctl daemon-reload || ocf_log warn "systemctl daemon-reload failed: at a reboot PostgreSQL may be killed before Pacemaker hands over" >&2
    return 0
}

# Start the container if needed (no validation output when it already runs)
pgtwin_container_up() {
    pgtwin_container_is_running && return 0
    pgtwin_ensure_container_running
}

# Run a command in the container as the host's PostgreSQL user. Used by the
# agent's run_as_pguser, many times per monitor. When the container does not
# run (_pgtwin_exec returns 125 and the command did not run), start it and run
# the command again. -i passes stdin (heredocs
# that write configuration).
pgtwin_container_exec_as_pguser() {
    local rc
    pgtwin_container_ids || return 1
    _pgtwin_exec "$@"
    rc=$?
    if [ $rc -eq 125 ] && ! pgtwin_container_is_running; then
        pgtwin_container_up || return 1
        _pgtwin_exec "$@"
        rc=$?
    fi
    return $rc
}

_pgtwin_exec() {
    local env
    _pgtwin_container_pid || return 125
    env=(PATH=/usr/local/bin:/usr/bin:/bin LC_MESSAGES=C "HOME=${PGTWIN_HOME}" "PGDATA=${PGDATA}")
    [ -n "${PGCONNECT_TIMEOUT:-}" ] && env+=("PGCONNECT_TIMEOUT=${PGCONNECT_TIMEOUT}")
    [ -n "${PGREQUIREAUTH:-}" ] && env+=("PGREQUIREAUTH=${PGREQUIREAUTH}")
    # Join the container's cgroup first, so that processes started here
    # (the postmaster from pg_ctl start) belong to the container, as with
    # podman exec. Then enter its namespaces as the PostgreSQL user; the
    # network namespace is the host's (--network host).
    (
        [ -n "$PGTWIN_CTR_CGROUP" ] && echo "$BASHPID" > "/sys/fs/cgroup${PGTWIN_CTR_CGROUP}/cgroup.procs" 2>/dev/null
        exec nsenter --target "$PGTWIN_CTR_PID" --mount --uts --ipc --pid \
            --setuid "$PGTWIN_UID" --setgid "$PGTWIN_GID" env -i "${env[@]}" "$@"
    )
}

# PID (host namespace), start time and cgroup of the container's init. A
# podman exec costs 0.3-0.5 s of CPU on a small node and the monitor sends
# about ten commands, so commands enter the container with nsenter (about
# 20 ms) and only this lookup goes through podman, once per agent call. The
# start time detects a container that was restarted in between.
_pgtwin_container_pid() {
    local st
    if [ -n "${PGTWIN_CTR_PID:-}" ]; then
        st=$(_pgtwin_pid_starttime "$PGTWIN_CTR_PID")
        [ -n "$st" ] && [ "$st" = "$PGTWIN_CTR_START" ] && return 0
    fi
    PGTWIN_CTR_PID=$(podman inspect --format '{{if .State.Running}}{{.State.Pid}}{{end}}' "$(get_container_name)" 2>/dev/null)
    case "$PGTWIN_CTR_PID" in
        ''|0|*[!0-9]*) PGTWIN_CTR_PID=""; return 1 ;;
    esac
    PGTWIN_CTR_START=$(_pgtwin_pid_starttime "$PGTWIN_CTR_PID")
    PGTWIN_CTR_CGROUP=$(sed -n 's/^0:://p' "/proc/${PGTWIN_CTR_PID}/cgroup" 2>/dev/null)
    [ -n "$PGTWIN_CTR_START" ]
}

_pgtwin_pid_starttime() {
    # Field 22 of /proc/PID/stat; the command name in field 2 can hold spaces.
    sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20
}

# The same as a command prefix for scripts the agent runs in the background
# (pg_basebackup under nohup); the container must already run.
pgtwin_container_exec_prefix() {
    pgtwin_container_ids || return 1
    echo "podman exec --user ${PGTWIN_UID}:${PGTWIN_GID} -e LC_MESSAGES=C -e HOME=${PGTWIN_HOME} -e PGCONNECT_TIMEOUT=${PGCONNECT_TIMEOUT:-5} $(get_container_name)"
}

pgtwin_container_stop() {
    is_container_mode || return 0
    pgtwin_container_is_running || return 0
    ocf_log info "Stopping container $(get_container_name)"
    podman stop -t 60 "$(get_container_name)" >/dev/null 2>&1 || podman kill "$(get_container_name)" >/dev/null 2>&1
    return 0
}

pgtwin_container_cleanup() {
    is_container_mode || return 0
    pgtwin_container_exists && podman rm -f "$(get_container_name)" >/dev/null 2>&1
    return 0
}

#######################################################################
# Version
#######################################################################

# Major version of the PostgreSQL binaries pgtwin runs: the image in
# container mode, ${OCF_RESKEY_pg_bindir}/postgres on bare metal (before
# 1.8.6 bare metal used the first postgres in PATH, which differs from
# pg_bindir when several major versions are installed).
pgtwin_get_pg_major_version() {
    if is_container_mode; then
        echo "${OCF_RESKEY_pg_major_version}"
        return 0
    fi
    local pg_binary="${OCF_RESKEY_pg_bindir:-/usr/bin}/postgres" fallback
    if [ ! -x "$pg_binary" ]; then
        for fallback in /usr/bin/postgres /usr/pgsql-*/bin/postgres; do
            if [ -x "$fallback" ]; then
                pg_binary="$fallback"
                break
            fi
        done
    fi
    "$pg_binary" --version 2>/dev/null | grep -oE '[0-9]+' | head -n 1
}
