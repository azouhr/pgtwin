#!/bin/bash
#
# Container Mode Primary Node Initialization
# Performs all Part 1 setup steps via temporary container
#
# Usage: sudo [PGUSER=postgres] [PGDATA=/var/lib/pgsql/data] [PGPORT=5432] \
#             [REPLICATION_PASSWORD=...] [NODE1_IP=...] [NODE2_IP=...] [PG_IMAGE=...] \
#             ./container-mode-primary-init.sh
#
# The temporary container uses the same settings as the agent's container
# (pgtwin-container-lib.sh): it runs as the host user PGUSER, so the files keep
# their host ownership and the agent can take over PGDATA as it is.
#

set -e

# Configuration
PG_IMAGE="${PG_IMAGE:-registry.opensuse.org/opensuse/postgres:17}"
PGUSER="${PGUSER:-postgres}"     # must match the pguser parameter of the resource
PGDATA="${PGDATA:-/var/lib/pgsql/data}"
PGPORT="${PGPORT:-5432}"
STATE_DIR=$(dirname "$PGDATA")    # mounted into the container, holds .pgpass
CONTAINER_NAME="postgres-init-temp"
REPLICATION_USER="replicator"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-changeme}"  # CHANGE THIS!
NODE1_IP="${NODE1_IP:-192.168.122.60}"                    # CHANGE THIS!
NODE2_IP="${NODE2_IP:-192.168.122.120}"                   # CHANGE THIS!

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Check prerequisites
check_prerequisites() {
    log_info "Checking prerequisites..."

    if ! id "$PGUSER" >/dev/null 2>&1; then
        log_warn "User $PGUSER does not exist - creating it"
        groupadd -r "$PGUSER"
        useradd -r -g "$PGUSER" -d "$STATE_DIR" -s /bin/bash -c "PostgreSQL Server" "$PGUSER"
    fi

    POSTGRES_UID=$(id -u "$PGUSER")
    POSTGRES_GID=$(id -g "$PGUSER")
    log_info "User $PGUSER: UID=${POSTGRES_UID} GID=${POSTGRES_GID}"

    # Check container runtime
    # Podman only: --passwd-entry and --image-volume are Podman options
    if command -v podman >/dev/null 2>&1; then
        CONTAINER_CMD="podman"
    else
        log_error "podman not found"
        exit 1
    fi
    log_info "Container runtime: ${CONTAINER_CMD}"

    # Ensure parent directory exists and is owned by postgres
    PGDATA_PARENT=$(dirname "$PGDATA")
    if [ ! -d "$PGDATA_PARENT" ]; then
        log_info "Creating parent directory: $PGDATA_PARENT"
        mkdir -p "$PGDATA_PARENT"
        chown "${POSTGRES_UID}:${POSTGRES_GID}" "$PGDATA_PARENT"
        chmod 755 "$PGDATA_PARENT"
    else
        # Fix ownership if directory exists but has wrong owner
        CURRENT_OWNER=$(stat -c '%U' "$PGDATA_PARENT" 2>/dev/null)
        if [ "$CURRENT_OWNER" != "$PGUSER" ]; then
            log_warn "Fixing ownership of $PGDATA_PARENT (was: $CURRENT_OWNER)"
            chown "${POSTGRES_UID}:${POSTGRES_GID}" "$PGDATA_PARENT"
        fi
    fi

    # Check if PGDATA directory exists and is owned by postgres
    if [ ! -d "$PGDATA" ]; then
        log_info "Creating PGDATA directory: $PGDATA"
        mkdir -p "$PGDATA"
        chown "${POSTGRES_UID}:${POSTGRES_GID}" "$PGDATA"
        chmod 700 "$PGDATA"
    fi

    # Check if PGDATA is empty or if reinitializing
    if [ -f "$PGDATA/PG_VERSION" ]; then
        log_warn "PGDATA appears to already be initialized (PG_VERSION exists)"
        read -p "Continue anyway? This will NOT reinitialize. (y/N) " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    fi
}

# Pull container image
pull_image() {
    if $CONTAINER_CMD image exists "$PG_IMAGE"; then
        log_info "Image present: $PG_IMAGE"
        return 0
    fi
    log_info "Pulling PostgreSQL container image..."
    $CONTAINER_CMD pull "$PG_IMAGE"
}

# Create and start temporary container
start_container() {
    log_info "Creating temporary container: $CONTAINER_NAME"

    # Remove old container if exists
    if $CONTAINER_CMD ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
        log_warn "Removing existing container: $CONTAINER_NAME"
        $CONTAINER_CMD stop "$CONTAINER_NAME" 2>/dev/null || true
        $CONTAINER_CMD rm "$CONTAINER_NAME" 2>/dev/null || true
    fi

    # Run container as the host user's UID/GID: files keep their host ownership
    log_info "Starting container with UID=${POSTGRES_UID}, GID=${POSTGRES_GID}"

    # Same settings as the agent's container (pgtwin-container-lib.sh): the
    # parent directory of PGDATA mounted without SELinux relabelling (":Z" or
    # relabel=private would relabel the data to container_file_t, and a
    # bare-metal PostgreSQL could no longer read it), a passwd entry for the
    # host UID (initdb looks the user up), no image entrypoint or VOLUME.
    local state_dir="$STATE_DIR"
    mkdir -p "$PGDATA"
    [ -d /run/postgresql ] || install -d -m 2775 -o "$POSTGRES_UID" -g "$POSTGRES_GID" /run/postgresql
    chown "${POSTGRES_UID}:${POSTGRES_GID}" "$PGDATA"
    chmod 700 "$PGDATA"
    $CONTAINER_CMD run -d \
        --name "$CONTAINER_NAME" \
        --user "${POSTGRES_UID}:${POSTGRES_GID}" \
        --passwd-entry "${PGUSER}:*:${POSTGRES_UID}:${POSTGRES_GID}::${state_dir}:/bin/sh" \
        --group-entry "${PGUSER}:x:${POSTGRES_GID}:" \
        --network host \
        --init \
        --entrypoint tail \
        --image-volume ignore \
        --security-opt label=disable \
        --mount "type=bind,source=${state_dir},destination=${state_dir}" \
        --mount "type=bind,source=/run/postgresql,destination=/run/postgresql" \
        -e PGDATA="${PGDATA}" \
        -e HOME="${state_dir}" \
        "$PG_IMAGE" \
        -f /dev/null

    log_info "Container started successfully"
}

# Initialize PostgreSQL database
initialize_database() {
    log_info "Initializing PostgreSQL database..."

    if [ -f "$PGDATA/PG_VERSION" ]; then
        log_warn "Database already initialized, skipping initdb"
        return
    fi

    $CONTAINER_CMD exec "$CONTAINER_NAME" initdb -D "$PGDATA"
    log_info "Database initialized"
}

# Create postgresql.custom.conf
create_custom_config() {
    log_info "Creating postgresql.custom.conf..."

    cat > "${PGDATA}/postgresql.custom.conf" << 'CUSTOMCONF'
# HA CRITICAL SETTINGS
restart_after_crash = off              # CRITICAL: Must be 'off' for Pacemaker
wal_level = replica                    # REQUIRED for physical replication
max_wal_senders = 16                   # REQUIRED (minimum: 2)
max_replication_slots = 16             # REQUIRED (match wal_senders)
hot_standby = on                       # Allows read queries on standby

# PRODUCTION TIMEOUTS (v1.5 standards)
wal_sender_timeout = 30000             # 30 seconds (prevents false disconnections)
max_standby_streaming_delay = 60000    # 60 seconds (bounds replication lag)
max_standby_archive_delay = 60000      # 60 seconds (bounds replication lag)

# NETWORK & CONNECTION
port = 5432                            # PostgreSQL listening port (change if running multiple instances)
listen_addresses = '*'                 # Or specific IPs: 'localhost,192.168.122.60'

# REPLICATION
synchronous_commit = on                # For zero data loss (sync replication)
synchronous_standby_names = '*'        # Match any standby

# ARCHIVE (optional - for PITR)
archive_mode = off                     # Enable if you need point-in-time recovery
# archive_command = 'rsync -a %p /archive/%f || /bin/true'  # Must have error handling!

# LOGGING
log_destination = 'stderr'
logging_collector = on
log_directory = 'log'
log_filename = 'postgresql-%a.log'
log_truncate_on_rotation = on
log_rotation_age = 1d
log_line_prefix = '%t [%p]: [%l-1] user=%u,db=%d,app=%a,client=%h '
log_checkpoints = on
log_connections = on
log_disconnections = on
log_lock_waits = on
log_temp_files = 0
log_autovacuum_min_duration = 0
log_replication_commands = on
CUSTOMCONF

    # Copy to PGDATA
    sed -i "s/^port = 5432 /port = ${PGPORT} /" "${PGDATA}/postgresql.custom.conf"
    chown "${POSTGRES_UID}:${POSTGRES_GID}" "${PGDATA}/postgresql.custom.conf"

    log_info "Custom configuration created"
}

# Update postgresql.conf to include custom config
update_main_config() {
    log_info "Updating postgresql.conf to include custom config..."

    if grep -q "include.*postgresql.custom.conf" "${PGDATA}/postgresql.conf"; then
        log_warn "postgresql.conf already includes custom config"
    else
        echo "" >> "${PGDATA}/postgresql.conf"
        echo "include = 'postgresql.custom.conf'" >> "${PGDATA}/postgresql.conf"
        log_info "Added include directive to postgresql.conf"
    fi
}

# Configure pg_hba.conf
configure_pg_hba() {
    log_info "Configuring pg_hba.conf..."

    cat > "${PGDATA}/pg_hba.conf" << PGHBACONF
# TYPE  DATABASE        USER            ADDRESS                 METHOD

# Local connections
local   all             all                                     peer
host    all             all             127.0.0.1/32            scram-sha-256
host    all             all             ::1/128                 scram-sha-256

# Replication connections from cluster network
host    replication     ${REPLICATION_USER}      ${NODE1_IP}/32          scram-sha-256
host    replication     ${REPLICATION_USER}      ${NODE2_IP}/32          scram-sha-256

# postgres database access for pg_rewind (required for auto-recovery)
host    postgres        ${REPLICATION_USER}      ${NODE1_IP}/32          scram-sha-256
host    postgres        ${REPLICATION_USER}      ${NODE2_IP}/32          scram-sha-256

# Application connections
host    all             all             192.168.122.0/24        scram-sha-256
PGHBACONF

    chown "${POSTGRES_UID}:${POSTGRES_GID}" "${PGDATA}/pg_hba.conf"
    log_info "pg_hba.conf configured"
}

# Temporarily disable synchronous_standby_names for startup
disable_sync_for_startup() {
    log_info "Temporarily disabling synchronous_standby_names for startup..."

    cp -a "${PGDATA}/postgresql.custom.conf" "${PGDATA}/postgresql.custom.conf.backup"
    sed -i "s/^synchronous_standby_names = .*/synchronous_standby_names = ''/" "${PGDATA}/postgresql.custom.conf"

    log_info "Synchronous replication disabled temporarily"
}

# Start PostgreSQL
start_postgresql() {
    log_info "Starting PostgreSQL..."

    $CONTAINER_CMD exec "$CONTAINER_NAME" pg_ctl -D "$PGDATA" -l "${PGDATA}/pg.log" start
    sleep 3

    # Verify it's running
    if $CONTAINER_CMD exec "$CONTAINER_NAME" pg_isready -q -p "$PGPORT"; then
        log_info "PostgreSQL started successfully"
    else
        log_error "PostgreSQL failed to start"
        log_error "Check logs: cat ${PGDATA}/pg.log"
        exit 1
    fi
}

# Create replication user
create_replication_user() {
    log_info "Creating replication user: ${REPLICATION_USER}..."

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "CREATE USER ${REPLICATION_USER} WITH REPLICATION PASSWORD '${REPLICATION_PASSWORD}';"

    # Grant necessary privileges for pg_rewind
    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "GRANT pg_read_all_data TO ${REPLICATION_USER};"

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "GRANT EXECUTE ON FUNCTION pg_ls_dir(text, boolean, boolean) TO ${REPLICATION_USER};"

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "GRANT EXECUTE ON FUNCTION pg_stat_file(text, boolean) TO ${REPLICATION_USER};"

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "GRANT EXECUTE ON FUNCTION pg_read_binary_file(text) TO ${REPLICATION_USER};"

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "GRANT EXECUTE ON FUNCTION pg_read_binary_file(text, bigint, bigint, boolean) TO ${REPLICATION_USER};"

    log_info "Replication user created with necessary privileges"
}

# Create replication slot
create_replication_slot() {
    log_info "Creating replication slot: ha_slot..."

    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c \
        "SELECT pg_create_physical_replication_slot('ha_slot');"

    log_info "Replication slot created"
}

# Restore synchronous_standby_names
restore_sync_config() {
    log_info "Restoring synchronous_standby_names configuration..."

    mv "${PGDATA}/postgresql.custom.conf.backup" "${PGDATA}/postgresql.custom.conf"

    # Reload configuration
    $CONTAINER_CMD exec "$CONTAINER_NAME" psql -U "$PGUSER" -p "$PGPORT" -c "SELECT pg_reload_conf();"

    log_info "Configuration restored"
}

# Stop PostgreSQL
stop_postgresql() {
    log_info "Stopping PostgreSQL..."

    $CONTAINER_CMD exec "$CONTAINER_NAME" pg_ctl -D "$PGDATA" stop

    log_info "PostgreSQL stopped"
}

# Clean up container
cleanup_container() {
    log_info "Removing temporary container..."

    $CONTAINER_CMD stop "$CONTAINER_NAME" 2>/dev/null || true
    $CONTAINER_CMD rm "$CONTAINER_NAME" 2>/dev/null || true

    log_info "Container removed"
}

# Create .pgpass file
create_pgpass() {
    log_info "Creating .pgpass file..."

    PGPASS_FILE="${STATE_DIR}/.pgpass"

    cat > "$PGPASS_FILE" << PGPASSEOF
# Replication credentials for cluster
# Format: hostname:port:database:username:password
*:${PGPORT}:replication:${REPLICATION_USER}:${REPLICATION_PASSWORD}
*:${PGPORT}:postgres:${REPLICATION_USER}:${REPLICATION_PASSWORD}
PGPASSEOF

    chown "${POSTGRES_UID}:${POSTGRES_GID}" "$PGPASS_FILE"
    chmod 600 "$PGPASS_FILE"

    log_info ".pgpass file created"
}

# Print summary
print_summary() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "${GREEN}✓ Primary Node Initialization Complete${NC}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "Configuration Summary:"
    echo "  • PGDATA: ${PGDATA}"
    echo "  • User: ${PGUSER} (UID=${POSTGRES_UID})"
    echo "  • Replication User: ${REPLICATION_USER}"
    echo "  • Replication Slot: ha_slot"
    echo "  • PostgreSQL Port: ${PGPORT}"
    echo ""
    echo "Next Steps:"
    echo "  1. Copy .pgpass file to standby node:"
    echo "     scp ${STATE_DIR}/.pgpass root@node2:${STATE_DIR}/"
    echo ""
    echo "  2. On standby node (container mode):"
    echo "     • Create user ${PGUSER} with UID ${POSTGRES_UID} and GID ${POSTGRES_GID}"
    echo "     • Create ${PGDATA} owned by ${PGUSER} (mode 700)"
    echo "     • Ensure .pgpass file has correct permissions (600)"
    echo ""
    echo "  3. Configure Pacemaker cluster (Part 2 of QUICKSTART)"
    echo "     • Use container_mode=\"true\" parameter"
    echo "     • Use pguser=\"${PGUSER}\", pgport=\"${PGPORT}\", pgpassfile=\"${PGPASS_FILE}\""
    echo "     • The standby will auto-initialize on first start"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

# Main execution
main() {
    log_info "Starting Container Mode Primary Node Initialization"
    log_info "Image: ${PG_IMAGE}"
    log_info "PGDATA: ${PGDATA}"
    echo ""

    log_warn "Please review configuration at the top of this script:"
    log_warn "  - REPLICATION_PASSWORD"
    log_warn "  - NODE1_IP and NODE2_IP"
    echo ""
    if [ "${ASSUME_YES:-}" = 1 ]; then
        REPLY=y
    else
        read -p "Continue with initialization? (y/N) " -n 1 -r
        echo
    fi
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        log_info "Aborted by user"
        exit 0
    fi

    check_prerequisites
    pull_image
    start_container

    initialize_database
    create_custom_config
    update_main_config
    configure_pg_hba
    disable_sync_for_startup
    start_postgresql

    create_replication_user
    create_replication_slot

    restore_sync_config
    stop_postgresql
    cleanup_container

    create_pgpass

    print_summary

    log_info "Initialization complete!"
}

# Run main function
main "$@"
