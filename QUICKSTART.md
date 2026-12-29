# pgtwin - Quick Start Guide

**pgtwin** is a PostgreSQL High Availability OCF resource agent for **2-node clusters** using Pacemaker and Corosync.

---

## Prerequisites

- 2 Linux nodes (SUSE/openSUSE/RHEL/CentOS)
- **Choose deployment mode**:
  - **Bare-Metal**: PostgreSQL 17.x installed on both nodes
  - **Container**: Podman and nsenter installed (PostgreSQL runs in containers)
- Pacemaker 3.0.1+ and Corosync installed
- Network connectivity between nodes
- Optional: Shared block device for SBD STONITH fencing

---
## Part 1: PostgreSQL Configuration for HA -- Bare-Metal Mode

### 1.1 Install PostgreSQL 17

```bash
# On both nodes (openSUSE/SUSE)
sudo zypper ref
sudo zypper up   # or 'zypper dup' on Tumbleweed

# On both nodes (openSUSE/SUSE)
sudo zypper install postgresql17 postgresql17-server postgresql17-contrib sudo

# On both nodes (RHEL/CentOS)
sudo dnf install postgresql17 postgresql17-server postgresql17-contrib
```

**NOTE**: On Tumbleweed, `postgresql17-server` also pulls in the small noarch package `postgresql-server-18`. It contains only wrapper scripts, no PostgreSQL 18 binaries, and can be ignored.

**IMPORTANT**: After installing `postgresql17-server`, the binaries may not be linked to `/usr/bin`. Check with `pg_ctl --version`. If the command is not found, link the PostgreSQL 17 binaries directly:

```bash
# On both nodes - link the PostgreSQL 17 binaries into /usr/bin
# (Current Tumbleweed uses libalternatives, there is no /etc/alternatives directory any more.
#  Existing files in /usr/bin are left untouched.)
for f in /usr/lib/postgresql17/bin/*; do
    [ -e "/usr/bin/$(basename "$f")" ] || sudo ln -s "$f" "/usr/bin/$(basename "$f")"
done

# Verify binaries are accessible and point to version 17
which psql pg_ctl initdb
pg_ctl --version     # pg_ctl (PostgreSQL) 17.x
```

Alternatively, leave `/usr/bin` alone and set the resource parameter `pg_bindir="/usr/lib/postgresql17/bin"` (section 2.7). pgtwin calls all PostgreSQL tools through `pg_bindir` (default: `/usr/bin`).

### 1.2 Initialize PostgreSQL (Primary Node Only)

```bash
# On node 1 only
sudo systemctl start postgresql
sudo systemctl stop postgresql
```

### 1.3 Configure PostgreSQL for Replication

Create `/var/lib/pgsql/data/postgresql.custom.conf`:

```ini
# HA CRITICAL SETTINGS
restart_after_crash = off              # CRITICAL: Must be 'off' for Pacemaker
wal_level = replica                    # REQUIRED for physical replication
max_wal_senders = 16                   # REQUIRED (minimum: 2)
max_replication_slots = 16             # REQUIRED (match wal_senders)
hot_standby = on                       # Allows read queries on standby
wal_log_hints = on                     # REQUIRED for pg_rewind (unless data checksums are enabled)

# PRODUCTION TIMEOUTS (v1.5 standards)
wal_sender_timeout = 30000             # 30 seconds (prevents false disconnections)
max_standby_streaming_delay = 60000    # 60 seconds (bounds replication lag)
max_standby_archive_delay = 60000      # 60 seconds (bounds replication lag)

# NETWORK & CONNECTION
port = 5432                            # PostgreSQL listening port (change if running multiple instances)
listen_addresses = '*'                 # Or specific IPs: 'localhost,192.168.122.60'

# REPLICATION
synchronous_commit = on                # For zero data loss (sync replication)
synchronous_standby_names = ''         # IMPORTANT: Start with empty (async mode) - pgtwin will enable sync based on rep_mode
                                       # (the configuration check warns about the empty value on the first start; expected)

# ARCHIVE (optional - for PITR)
archive_mode = off                     # Enable if you need point-in-time recovery
# archive_command = 'rsync -a %p /archive/%f || /bin/true'  # Must have error handling!

# LOGGING (pgtwin starts the server with lc_messages=C: the log and client error messages are English
# whatever is set here; ALTER DATABASE/ROLE ... SET lc_messages still applies per session)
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
```

Include custom config in `/var/lib/pgsql/data/postgresql.conf`:

```ini
include = 'postgresql.custom.conf'
```

**Using Non-Standard Ports**:

If you change the port (e.g., `port = 5433` for running multiple PostgreSQL versions):
- Update `postgresql.custom.conf` on both nodes
- Match the port in cluster configuration: `pgport="5433"` (see section 2.7)
- Update firewall rules to allow the new port
- This allows running multiple PostgreSQL instances on the same host

### 1.4 Configure pg_hba.conf

Edit `/var/lib/pgsql/data/pg_hba.conf`:

```
# TYPE  DATABASE        USER            ADDRESS                 METHOD

# Local connections
local   all             all                                     peer
host    all             all             127.0.0.1/32            scram-sha-256
host    all             all             ::1/128                 scram-sha-256

# Replication connections from cluster network
host    replication     replicator      192.168.122.0/24        scram-sha-256

# pgtwin discovery, pg_rewind and promotion data-state check (replicator on database "postgres")
host    postgres        replicator      192.168.122.0/24        scram-sha-256

# Application connections
host    all             all             192.168.122.0/24        scram-sha-256
```

For production, allow `replication` and `postgres` for the replication user only from the two node addresses
(`192.168.122.60/32`, `192.168.122.120/32`) instead of the whole network: `application_name` is no
authentication, anyone with the replication password who may connect could act as the synchronous standby.

**IMPORTANT**: Do not leave backup copies or other files owned by `root` inside PGDATA (for example
`cp pg_hba.conf pg_hba.conf.orig` run as root). `pg_basebackup` copies every file in PGDATA and aborts with
`could not open file "./pg_hba.conf.orig": Permission denied`, so the standby can never be initialized. Keep
backups outside PGDATA, or check with `sudo find /var/lib/pgsql/data ! -user postgres` (must print nothing).

### 1.5 Start PostgreSQL on Primary (Temporarily)

Start PostgreSQL on node 1 to create the replication user:

```bash
# On node 1 only - start PostgreSQL temporarily
sudo systemctl start postgresql

# Test connection
sudo -u postgres psql -c "SELECT version();"
sudo -u postgres psql -c "SHOW wal_level;"
sudo -u postgres psql -c "SHOW restart_after_crash;"  # Must show 'off'
```

**Note**: Since `synchronous_standby_names = ''` (async mode) in our initial configuration, PostgreSQL will start normally without hanging. pgtwin will enable synchronous replication automatically based on the cluster's `rep_mode` parameter once both nodes are online.

### 1.6 Create Replication User

```bash
# On primary node (while PostgreSQL is running)
sudo -u postgres psql << EOF
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'strong_password_here';
GRANT pg_read_all_data TO replicator;
GRANT pg_read_all_stats TO replicator;
EOF
```

`pg_read_all_stats` lets the standby read its own `sync_state` in `pg_stat_replication` on the primary. pgtwin
checks it before a promotion while the primary still answers (for example when only the cluster network is
interrupted); without it PostgreSQL hides the column and the promotion is blocked.

### 1.6.1 Grant pg_rewind Permissions

**CRITICAL for fast recovery**: Grant the replication user permissions for pg_rewind to access system files. Without these permissions, pg_rewind will fail and pgtwin will fall back to the slower pg_basebackup.

```bash
# On primary node - grant pg_rewind system function permissions
sudo -u postgres psql << EOF
GRANT EXECUTE ON FUNCTION pg_ls_dir(text, boolean, boolean) TO replicator;
GRANT EXECUTE ON FUNCTION pg_stat_file(text, boolean) TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text) TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text, bigint, bigint, boolean) TO replicator;
EOF
```

**Why this is needed:**
- pg_rewind performs fast timeline reconciliation after failover
- Reads system files (`pg_control`, WAL files) to calculate minimal changes
- Without these grants: pg_rewind fails → falls back to full pg_basebackup (slow)
- With these grants: pg_rewind succeeds → seconds instead of minutes recovery
- `pg_ls_dir` also lets pgtwin see which WAL segments the primary still has: a standby whose WAL was removed is
  then rebuilt with pg_basebackup whatever the language or destination of the server log. Without it pgtwin
  logs `Cannot list pg_wal on primary` and has to rely on the English text of the server log.

**Note:** These permissions are also required in `pg_hba.conf` (configured in section 1.4):
```
host    postgres     replicator      192.168.122.0/24        scram-sha-256
```

### 1.7 Create Replication Slot

```bash
# On primary node - create the replication slot for standby
sudo -u postgres psql << EOF
SELECT pg_create_physical_replication_slot('ha_slot', true);  -- true = reserve WAL immediately
EOF

# Verify slot creation
sudo -u postgres psql -c "SELECT * FROM pg_replication_slots;"
```

### 1.8 Configure /etc/hosts (Both Nodes)

Ensure nodes can resolve each other's hostnames:

```bash
# On both nodes - verify or add hostname resolution
sudo tee -a /etc/hosts <<EOF
192.168.122.60   pg1
192.168.122.120  pg2
EOF

# Test resolution
ping -c 1 pg1
ping -c 1 pg2
```

**NOTE**: Adjust IP addresses to match your network configuration. Alternatively, you can use IP addresses directly in `.pgpass` (see below).

### 1.9 Create .pgpass File (Both Nodes)

The `.pgpass` file is used for two purposes:
1. **Discovery queries**: Connect to `postgres` database to check which node is promoted
2. **Replication**: Connect to `replication` database for pg_basebackup

```bash
# On both nodes - using hostnames (requires /etc/hosts or DNS)
sudo -u postgres bash -c 'cat > /var/lib/pgsql/.pgpass << EOF
pg1:5432:replication:replicator:strong_password_here
pg2:5432:replication:replicator:strong_password_here
pg1:5432:postgres:replicator:strong_password_here
pg2:5432:postgres:replicator:strong_password_here
EOF'

sudo chmod 600 /var/lib/pgsql/.pgpass
sudo chown postgres:postgres /var/lib/pgsql/.pgpass

# Alternative: Use IP addresses if DNS/hostnames are unavailable
# sudo -u postgres bash -c 'cat > /var/lib/pgsql/.pgpass << EOF
# 192.168.122.60:5432:replication:replicator:strong_password_here
# 192.168.122.120:5432:replication:replicator:strong_password_here
# 192.168.122.60:5432:postgres:replicator:strong_password_here
# 192.168.122.120:5432:postgres:replicator:strong_password_here
# EOF'
```

**IMPORTANT**:
- Each node should have entries for **both** nodes (including itself)
- Each node needs **both** `replication` and `postgres` database entries
- pgtwin automatically filters out the local node entry
- Use either hostnames (with proper resolution) OR IP addresses consistently

### 1.10 Prepare Standby Node for Automatic Initialization

**NEW in v1.6.6**: pgtwin now **automatically initializes** standby nodes with empty PGDATA directories. No manual pg_basebackup required!

#### Recommended Approach: Controlled Startup Sequence

For first-time cluster setup, use a controlled startup to avoid race conditions:

```bash
# On node 2 - create an empty PGDATA directory
sudo mkdir -p /var/lib/pgsql/data
sudo chown postgres:postgres /var/lib/pgsql/data
sudo chmod 700 /var/lib/pgsql/data
```

Node 2 is put into cluster standby in section 2.5.1 (the cluster does not exist yet at this point).

**What happens next:**
1. You'll configure the cluster in Part 2 and put node 2 in standby before the resources are created (only node 1 will start initially)
2. Node 1 becomes promoted (primary)
3. You bring node 2 online → **automatic initialization triggers**
4. pgtwin will:
   - Detect the empty PGDATA directory
   - Discover the primary node (pg1)
   - Run pg_basebackup in the background
   - Configure replication settings
   - Start PostgreSQL as standby

**Why use controlled startup?**
- ✅ Cleaner logs (no "could not discover" warnings)
- ✅ No retry delays
- ✅ Primary is guaranteed to be ready before standby initializes
- ✅ Recommended for production deployments

**Note**: This is only needed for **first-time setup**. For ongoing operations (disk replacement, recovery), automatic initialization works immediately without any special sequencing.

#### Alternative: Simultaneous Startup

If you prefer to start both nodes simultaneously:

```bash
# On node 2 - just create an empty PGDATA directory
sudo mkdir -p /var/lib/pgsql/data
sudo chown postgres:postgres /var/lib/pgsql/data
sudo chmod 700 /var/lib/pgsql/data

# Don't put node in standby - let both start together
```

**Expected behavior:**
- You may see "WARNING: Could not discover promoted node" in logs
- This is **normal** - it's a timing issue during first startup
- pgtwin automatically retries every monitor interval
- Once pg1 is promoted, pg2 discovers it and completes initialization
- Total delay: ~30-60 seconds

**Monitor automatic initialization**:
```bash
# Watch Pacemaker logs for progress
sudo journalctl -u pacemaker -f

# Expected log sequence:
# 1. "WARNING: Could not discover promoted node" (initial retries, if simultaneous start)
# 2. "Discovered promoted node: pg1" (once primary is ready)
# 3. "Auto-initializing standby from primary: pg1"
# 4. "Basebackup in progress..." (progress updates)
# 5. "PostgreSQL started successfully" (complete)

# Watch pg_basebackup progress
sudo tail -f /var/lib/pgsql/.pgtwin_basebackup.log
```

#### Option B: Manual pg_basebackup (Alternative)

If you prefer to initialize manually (e.g., for faster first startup or to avoid retry warnings):

```bash
# On node 2 - copy from node 1 (use the replication slot created earlier)
sudo -u postgres pg_basebackup -h pg1 -U replicator -D /var/lib/pgsql/data -P -R -S ha_slot

# Verify standby.signal was created
ls -l /var/lib/pgsql/data/standby.signal
```

**NOTE**: The `-S ha_slot` parameter uses the replication slot created in step 1.7. This ensures the primary retains all necessary WAL files during the initial copy.

### 1.11 Stop PostgreSQL

```bash
# On node 1 - stop PostgreSQL - Pacemaker will manage it from now on
sudo systemctl stop postgresql
```

**NOTE**: pgtwin will manage `synchronous_standby_names` automatically based on the cluster's `rep_mode` parameter. When you configure the cluster with `rep_mode=sync`, pgtwin notify support will enable synchronous replication dynamically once both nodes are online.


### 1.12 Configure Firewall (Both Nodes)

If you're using firewalld, you need to open PostgreSQL port for replication:

```bash
# On both nodes
sudo firewall-cmd --permanent --add-service=postgresql
sudo firewall-cmd --reload

# Verify
sudo firewall-cmd --list-services
# Should show: dhcpv6-client high-availability postgresql ssh
```

**Why this is needed:**
- Auto-initialization requires connecting to the primary for discovery and pg_basebackup
- Without this, you'll see "No route to host" errors

---


---

## Part 2: Pacemaker Cluster Setup

### 2.1 Install Cluster Software (Both Nodes)

```bash
# openSUSE/SUSE
sudo zypper install pacemaker corosync crmsh resource-agents fence-agents-common fence-agents-sbd

# RHEL/CentOS
sudo dnf install pacemaker corosync pcs
```

### 2.2 Install pgtwin OCF Agent (Both Nodes)

```bash
# openSUSE Tumbleweed
sudo zypper ar https://download.opensuse.org/repositories/home:azouhr:d3v/openSUSE_Factory_standard azouhr-d3v
sudo zypper in pgtwin

# For others, there is no package available yet:
# Copy to a new file and rename it: a monitor running while the file is overwritten in place
# reads a half-written agent and fails hard (Pacemaker then moves the primary)
sudo install -m 755 pgtwin /usr/lib/ocf/resource.d/heartbeat/pgtwin.new && sudo mv /usr/lib/ocf/resource.d/heartbeat/pgtwin.new /usr/lib/ocf/resource.d/heartbeat/pgtwin

# Verify installation
ls -l /usr/lib/ocf/resource.d/heartbeat/pgtwin
```

### 2.3 Watchdog for SBD (Both Nodes)

SBD fencing needs a watchdog device (`/dev/watchdog`). Check first:

```bash
ls -l /dev/watchdog*
```

If there is none:

```bash
# The openSUSE Minimal VM image ships kernel-default-base, which contains NO watchdog
# drivers (not even softdog). Install the full kernel and reboot:
sudo zypper install kernel-default
sudo reboot

# KVM guests: add a watchdog device to the VM definition (virsh edit) and load its driver
#   <watchdog model='itco' action='reset'/>
echo iTCO_wdt | sudo tee /etc/modules-load.d/watchdog.conf
sudo modprobe iTCO_wdt

# Without a hardware/emulated watchdog, softdog works for test setups:
#   echo softdog | sudo tee /etc/modules-load.d/watchdog.conf; sudo modprobe softdog
```

### 2.4 Configure Cluster

```bash
# On node 1 - with SBD on a shared disk (here /dev/vdb) and the watchdog
sudo crm cluster init --name CLUSTERNAME -i <interface> -s /dev/vdb -w /dev/watchdog

# On node 2
sudo crm cluster join -c pg1 -i <interface>
```

Without `-y`, crmsh asks the open questions interactively. `crm cluster join` needs SSH access from node 2 to
node 1 as root (crmsh asks for the password if no key is set up). crmsh configures corosync with `two_node: 1`,
creates the `fence_sbd` resource and enables fencing. SBD keeps this quickstart self-contained (one shared disk,
no BMC needed); for production see "Choosing the fence device" in the Production Checklist, in particular for two
data centres.

A two-node cluster needs `two_node: 1` in the `quorum` section of corosync.conf (crmsh and pcs set it; a
hand-written corosync.conf must contain it). Check on both nodes once node 2 has joined:

```bash
sudo corosync-quorumtool -s | grep Flags
# Flags:            2Node Quorate WaitForAll
```

See "Quorum in a two-node cluster" in the Production Checklist for what it does.

### 2.5 Configure Cluster Properties

```bash
# On node 1
sudo crm configure property cluster-recheck-interval=1min

# Only now, after node 2 has joined: every "crm cluster join" deletes this property
sudo crm configure property no-quorum-policy=ignore

# Verify that fencing is enabled
# (Pacemaker 3 renamed stonith-enabled to fencing-enabled; crm cluster init with -s sets it to true)
sudo crm configure show | grep -E "fencing-enabled|stonith-enabled"
```

**Note**: Only for a test setup without any fencing device: `sudo crm configure property fencing-enabled=false`
(`stonith-enabled=false` on Pacemaker 2). Never run a production cluster without fencing.

**`no-quorum-policy=ignore`** is the pgtwin reference (variant A). It lets a node that restarts while its peer is
away come back by itself, and it keeps production running while a second pgtwin pair is a member of the cluster
(a `pgtwin-migrate` migration). A cluster that always stays at two nodes may leave the property unset instead
(variant B). The reasons and costs of both are in "Quorum in a two-node cluster" in the Production Checklist.
`crm cluster join` removes `ignore` on every join (crmsh `join_cluster`): set it again after each join, also after
a node has been rebuilt or new nodes have been added. Check with
`crm_attribute -t crm_config -n no-quorum-policy -G`.

**Failover time after a node crash is dominated by fencing, not by pgtwin.** Measured on a two-node KVM lab with
the values `crm cluster init` sets (power-off of the primary until the standby is promoted, 114 s in total):

| Phase | Time | Setting |
|---|---|---|
| Corosync declares the node lost | 11 s | `token` 5 s + `consensus` 6 s |
| Fencing delay | 60 s + 0-30 s | `priority-fencing-delay=60`, `pcmk_delay_max=30s` on the fencing resource |
| SBD fence completes | 30 s | `msgwait` in the SBD disk header (2 x watchdog timeout) |
| pgtwin promote | ~5-10 s | data-state check, `pg_ctl promote`, slot |

`priority-fencing-delay` gives the node that holds the primary a head start in a split brain (both nodes alive,
network down): the other side waits before fencing it. When the primary really died, the standby waits the full
delay. `pcmk_delay_max` is a second, random tie-break for the same purpose. Check your values with
`sudo crm configure show | grep -E "priority-fencing-delay|pcmk_delay_max|fencing-timeout"` and
`sudo sbd -d /dev/vdb dump`, and decide on the trade-off between split-brain protection and failover time for your
environment before going to production.

#### 2.5.1 Put Node 2 in Standby (Controlled Startup)

If you use the controlled startup from section 1.10, put node 2 in standby **before** creating the resources:

```bash
sudo crm node standby pg2
```

---

### 2.6 Prepare for PostgreSQL Resource

**Choose your deployment mode** and follow the appropriate preparation section:

#### 2.6.1 Bare-Metal Mode Preparation

**If using bare-metal mode** (PostgreSQL installed directly on hosts):

✅ **Checklist**:
- PostgreSQL 17 packages installed (from Part 1)
- postgres user exists (auto-created by package installation)
- PGDATA initialized and configured (from Part 1)

**No additional preparation needed** - proceed to section 2.7.

---

#### 2.6.2 Container Mode Preparation

> ⚠️ **EXPERIMENTAL FEATURE**
>
> Container mode has received limited production testing. For production, prefer bare-metal mode
> (section 2.6.1). Test it in staging first.

**How it works**: Pacemaker, Corosync and the agent stay on the host. On each node the agent keeps one
container (`container_name`) running as a shell around the image's PostgreSQL binaries and starts and stops
PostgreSQL in it with `pg_ctl`, as on bare metal. Every PostgreSQL command of the agent enters the container
as the host's PostgreSQL user (same UID/GID, `nsenter` into the container's namespaces and cgroup). Nothing in
the container runs as root, data and configuration stay on the host. The container is created with:

- `--user <uid>:<gid>` and `--passwd-entry`/`--group-entry` of the host user: PGDATA keeps its host ownership,
  the image's `/etc/passwd` is not changed.
- a bind mount of the **parent directory** of PGDATA (usually `/var/lib/pgsql` with `.pgpass`) at the same
  path, and of `/run/postgresql` (socket for local clients on the host);
- `--network host`, `--init`, `--entrypoint tail` (the image's entrypoint script is not run),
  `--image-volume ignore`, `--no-healthcheck`, `--security-opt label=disable` (no SELinux relabelling of PGDATA);
- `--ipc host` (shared memory as on bare metal; with the 64 MB of a container larger parallel queries fail) and
  `--pids-limit -1` (no limit of 2048 processes).

At a reboot systemd stops the container only after Pacemaker, so that PostgreSQL is handed over first.

The create arguments and the image ID are stored as a hash in the label `pgtwin.spec`. When they change (new
pgtwin, changed parameters, image pulled again), the agent creates the container again the next time it starts
PostgreSQL. A running PostgreSQL is never moved.

**Requirements** (both nodes):
- Podman (Docker is not supported: `--passwd-entry` and `--image-volume` are Podman options) and `nsenter`
  (util-linux).
- `pg_major_version` is required: it must match the data directory and the image (checked at start).
- The image must contain every extension your databases use. The openSUSE image contains **none** of the `-contrib`
  package (`pgcrypto`, `pg_stat_statements`, `postgres_fdw`, ...), see "Extensions" below.
- The collation version of the image must match that of the data (see "Switching an existing database" below).
- Pull the image in advance (`podman pull <image>`). A pull during the start counts against the start timeout.
  With an image from a private registry or a pinned digest, tag it locally and set `container_image`.

**Step 1: Install Podman** (Both Nodes)

```bash
sudo zypper install podman
podman --version
```

**Step 2: Create PostgreSQL User** (Both Nodes)

Container mode requires a user on the host that matches the `pguser` parameter you'll configure in step 2.7.
PGDATA and its parent directory must belong to this user.

```bash
PGUSER="postgres"  # ← must match the pguser parameter (default postgres)
if ! id "$PGUSER" &>/dev/null; then
    sudo groupadd -r "$PGUSER"
    sudo useradd -r -g "$PGUSER" -d /var/lib/pgsql -s /bin/bash -c "PostgreSQL Server" "$PGUSER"
fi
sudo mkdir -p /var/lib/pgsql/data
sudo chown "$PGUSER:$PGUSER" /var/lib/pgsql /var/lib/pgsql/data
```

**Step 3: Container Library** (Both Nodes)

The `pgtwin` package installs `/usr/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh`. Without the package:

```bash
sudo install -m 0644 pgtwin-container-lib.sh /usr/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh
```

**Step 4: Pull the image** (Both Nodes)

```bash
sudo podman pull registry.opensuse.org/opensuse/postgres:17   # default when container_image is not set
```

**Extensions**: build an image that has them, on every node or in your registry, and set `container_image`:

```bash
sudo podman build -t localhost/postgres:18-contrib - <<'EOF'
FROM registry.opensuse.org/opensuse/tumbleweed AS pkg
RUN zypper -n install cpio && zypper -n install --download-only --no-recommends postgresql18-contrib
RUN mkdir /x && cd /x && rpm2cpio /var/cache/zypp/packages/*/*/postgresql18-contrib-18*.rpm | cpio -idm
FROM registry.opensuse.org/opensuse/postgres:18
COPY --from=pkg /x/usr/lib/postgresql18 /usr/lib/postgresql18
COPY --from=pkg /x/usr/share/postgresql18 /usr/share/postgresql18
EOF
# container_image="localhost/postgres:18-contrib"
```

The Perl and Python variants (`hstore_plperl`, ...) and `xml2` need further libraries that are not in this image.

**Paths outside of `/var/lib/pgsql`** are not visible in the container. PostgreSQL runs `archive_command` there and
opens tablespaces and certificates there: list them in `container_mounts`, for example
`container_mounts="/srv/archive /etc/ssl/pg:ro"`. Each path must exist on both nodes.

**Switching an existing database** from bare metal: compare first. Every extension in use must be in the image, and the
two collation versions must be equal (otherwise indexes on text have to be rebuilt, see `REFRESH COLLATION VERSION`):

```bash
sudo -u postgres psql -d <database> -c 'SELECT extname FROM pg_extension'
sudo -u postgres psql -c 'SELECT datname, datcollversion FROM pg_database'      # glibc of the data
sudo podman run --rm --entrypoint ldd <image> --version | head -1               # glibc of the image
```

**Updating PostgreSQL** (minor release): pull or build the new image on both nodes, nothing happens yet. Then take the
standby out and in (`crm node standby <standby>`, `crm node online <standby>`), wait until it streams, and move the
primary to it (`crm resource move`, then `crm resource clear`). Each start takes the new image.

**Notes**:
- Change `container_mode` only while the resource is stopped. The agent refuses to start a second postmaster
  on a PGDATA that is in use.
- PostgreSQL writes its log on the host (PGDATA). `log_destination=syslog` from inside the container does
  not reach the host's journal.
- Speed (lab, 2026-12): the same as bare metal. Monitor 0.35 s (bare metal 0.3 to 0.5 s), planned move 7.3 s (7.2 s),
  crash of the primary 31 s (30 s), reboot of the primary 6.2 s.
- pgtwin-migrate runs `psql` and `pg_dump` on the host: install the client package (`postgresql18`) there.
- **Upgrading from pgtwin 1.6.5 to 1.8.5 container mode on SELinux hosts**: these versions mounted PGDATA
  with `:Z`, which relabels it to `container_file_t`. Bare-metal PostgreSQL then fails with
  "Permission denied". Restore the labels with `restorecon -RF /var/lib/pgsql` (`-F`: the type is
  customizable, plain `-R` keeps it).

**Container Mode Benefits**:
- ✅ No PostgreSQL server packages needed on host
- ✅ Version switching by image (`pg_major_version`, `container_image`)
- ✅ Same file ownership as bare metal (host UID/GID, no root in the container)

**Ready** - proceed to section 2.7.

---

### 2.7 Create PostgreSQL Resource

**This configuration works for BOTH bare-metal and container mode.**

The only differences are the container parameters, see the parameter guide and the two examples below.
Copy one of the examples as a whole: every line except the last must end with `\`, and comment lines
must not be placed inside the command (a `#` line ends the command and the remaining `op ...` lines
would run as separate shell commands). Clone options (`notify`, `promoted-max`, ...) are set on the
clone in section 2.8, not on the primitive.

**Parameter Guide**:

| Parameter | Bare-Metal | Container Mode | Notes |
|-----------|-----------|----------------|-------|
| `pgdata` | Required | Required | Same for both |
| `pgport` | Required | Required | Same for both |
| `rep_mode` | Required | Required | Same for both |
| `node_list` | Required | Required | The two nodes of this PostgreSQL cluster, same on both; enforced when the Pacemaker cluster has more than two nodes (1.8.4) |
| `vip` | Recommended | Recommended | Same address as the VIP resource (section 2.9), used to discover the primary |
| `promotion_peer_wait` | Optional | Optional | Default 60 s: wait for the peer's data state before promoting without a running primary (0 = off) |
| `pg_bindir` | Optional | - | Directory of the PostgreSQL binaries (default `/usr/bin`) |
| `pguser` | Optional | Optional | **If set, must match host username** |
| `container_mode` | - | **"true"** | Enables container mode |
| `pg_major_version` | - | **Required**, e.g. "17" | Major version of the data directory and the image |
| `container_name` | - | Optional | Container name (default "postgres-ha") |
| `container_mounts` | - | Optional | Further host paths PostgreSQL needs: WAL archive, tablespaces, certificates (`:ro` for read-only) |
| `container_image` | - | Optional | Image (default `registry.opensuse.org/opensuse/postgres:<pg_major_version>`) |

**Example: Bare-Metal Configuration**

```bash
sudo crm configure primitive postgres-db ocf:heartbeat:pgtwin \
  params \
    pgdata="/var/lib/pgsql/data" \
    pgport="5432" \
    rep_mode="sync" \
    node_list="pg1 pg2" \
    vip="192.168.122.20" \
    backup_before_basebackup="true" \
    basebackup_timeout="3600" \
    pgpassfile="/var/lib/pgsql/.pgpass" \
    slot_name="ha_slot" \
  op start timeout="120s" interval="0" \
  op stop timeout="120s" interval="0" \
  op monitor interval="10s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted" \
  op promote timeout="120s" interval="0" \
  op demote timeout="120s" interval="0" \
  op notify timeout="90s" interval="0"
```

**Example: Container Mode Configuration**

```bash
sudo crm configure primitive postgres-db ocf:heartbeat:pgtwin \
  params \
    container_mode="true" \
    pg_major_version="17" \
    container_name="postgres-ha" \
    pgdata="/var/lib/pgsql/data" \
    pgport="5432" \
    rep_mode="sync" \
    node_list="pg1 pg2" \
    vip="192.168.122.20" \
    backup_before_basebackup="true" \
    basebackup_timeout="3600" \
    pgpassfile="/var/lib/pgsql/.pgpass" \
    slot_name="ha_slot" \
  op start timeout="120s" interval="0" \
  op stop timeout="120s" interval="0" \
  op monitor interval="10s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted" \
  op promote timeout="120s" interval="0" \
  op demote timeout="120s" interval="0" \
  op notify timeout="90s" interval="0"
```

---

### 2.8 Create Clone Resource

```bash
sudo crm configure clone postgres-clone postgres-db \
  meta \
    promotable="true" \
    promoted-node-max="1" \
    clone-max="2" \
    clone-node-max="1" \
    notify="true" \
    failure-timeout="5m" \
    migration-threshold="5" \
    interleave="true"
```

**Large databases**: the `op start timeout` and `op promote timeout` of 120 s in this guide limit how long pgtwin waits
for PostgreSQL to finish recovery after a crash (the agent keeps 25 s of it as reserve). Set both to more than the
longest crash recovery you expect, otherwise the start fails and is repeated only after `failure-timeout`. Do not set
them much higher than needed: while a start is running, Pacemaker waits for it before it does anything else.

**IMPORTANT**: `migration-threshold` and `failure-timeout` are **required**, not optional tuning. They bound how
often a node whose recovery keeps failing can be retried, and therefore how often it can pull promotion away from
a healthy primary (see issue #3).

### 2.9 Create Virtual IP Resource

```bash
sudo crm configure primitive vip IPaddr2 \
  params ip="192.168.122.20" cidr_netmask="24" \
  op monitor interval="10s" timeout="20s"
```

### 2.10 Create Network Monitoring Resource (Recommended)

The ping resource monitors external network connectivity and helps the cluster make intelligent failover decisions.

**Benefits:**
- Detects network isolation vs. complete node failure
- Prefers primary role on nodes with working external connectivity
- Prevents running database on nodes unreachable by clients
- Complements SBD/STONITH fencing

```bash
# Create ping resource - monitors gateway connectivity
sudo crm configure primitive ping-gateway ocf:pacemaker:ping \
  params \
    host_list="192.168.122.1" \
    multiplier="100" \
    attempts="3" \
    timeout="2" \
  op monitor interval="10s" timeout="60s"

# Clone to run on all nodes
sudo crm configure clone ping-clone ping-gateway \
  meta clone-max="2" clone-node-max="1"
```

**Configuration:**
- `host_list`: Gateway IP, DNS server, or critical network host to monitor
- `multiplier`: Score added when target is reachable (default: 100)
- `attempts`: Number of ping attempts before declaring failure
- `timeout`: Seconds to wait for each ping response

### 2.11 Create Constraints

```bash
# Set resource stickiness to prevent unnecessary failback.
# Use rsc_defaults: the old cluster property default-resource-stickiness is ignored by current Pacemaker.
# The Promoted role gets the stickiness twice (directly and through the colocated VIP), so the value has to
# stay below 75 for these locations, otherwise a primary without connectivity is not replaced (see below).
# A node that is still recovering does not need a higher stickiness to be held back:
# pgtwin vetoes its promotion itself (see "Dynamic promotion eligibility" below).
sudo crm configure rsc_defaults resource-stickiness=50

# ⚠️ CRITICAL: VIP MUST run on same node as promoted database
# This colocation constraint ensures VIP follows promoted (primary) instance
# Without this, VIP can run on wrong node → connection failures!
sudo crm configure colocation vip-with-postgres inf: vip postgres-clone:Promoted

# VIP starts after promotion
sudo crm configure order promote-before-vip Mandatory: postgres-clone:promote vip:start \
     symmetrical=false

# VIP stops before demotion
sudo crm configure order vip-stop-before-demote Mandatory: vip:stop postgres-clone:demote \
     symmetrical=false

# Optional: checkpoint before a planned move, see "Checkpoint before a planned move"

# Prefer node 1 as primary
sudo crm configure location postgres-on-pg1 postgres-clone role=Promoted 100: pg1
sudo crm configure location postgres-on-pg2 postgres-clone role=Promoted 50: pg2

# Prefer promoted role on nodes with working network connectivity (if using ping resource)
sudo crm configure location prefer-connected-promoted postgres-clone role=Promoted \
     rule 200: pingd gt 0
```

**How resource placement works:**

**Scoring of the Promoted role** (measured with `crm_simulate` on Pacemaker 3.0.3, VIP colocated with the Promoted role):

`score = location + 10 (master-score) + 200 (if pingd > 0) + 2 x stickiness` for the node that holds the Promoted role,
`score = location + 10 + 200 (if pingd > 0)` for the other node. The stickiness counts twice because the VIP is colocated
with the Promoted role and is sticky itself.

**Resource stickiness (prevents unnecessary failback, must not block the connectivity failover):**
- Stickiness=50 adds 2 x 50 = 100 points to the node that is currently primary
- Prevents automatic migration back to the preferred node after recovery: needs `2 x stickiness >= 100 - 50` (a tie keeps the current primary), so stickiness >= 25
- Must stay below the connectivity bonus: `100 + 10 + 2 x stickiness < 50 + 10 + 200`, so stickiness < 75
- With stickiness 100 a primary that lost its gateway ping keeps the Promoted role (310 against 260), with 1000 it never moves
- Admin can still manually migrate: `sudo crm resource move postgres-clone pg1` (then `sudo crm resource clear postgres-clone`)

**Initial placement (fresh cluster start):** no node is the current primary, so only the location decides: pg1 (100) is preferred over pg2 (50).

**After failover (pg2 is now primary), both connected:**
- pg1: 100 + 10 + 200 = 310
- pg2: 50 + 10 + 200 + 100 (2 x stickiness) = 360
- Result: pg2 stays primary (prevents automatic failback)

**Primary loses connectivity (pg1 is primary, ping lost):**
- pg1: 100 + 10 + 100 (2 x stickiness) = 210
- pg2: 50 + 10 + 200 = 260
- Result: the connected standby is promoted

Check any change with the live CIB before you rely on it: `sudo crm_simulate -sL | grep "promotion score"`; to try the
connectivity case, copy the CIB (`sudo cibadmin -Q > /tmp/c.xml`), set `pingd` to 0 on the primary
(`sudo CIB_file=/tmp/c.xml crm_attribute -N <primary> -n pingd -v 0 -l reboot`) and run `sudo crm_simulate -x /tmp/c.xml -s`.

**Dynamic promotion eligibility (pgtwin):** a standby that is not streaming (recovering, rebuilding, WAL gone)
sets its own promotion score to `-INFINITY` and back to a positive value once it streams again. Check with
`sudo crm_mon -1A` (attribute `master-postgres-db`).

**After every real failover**, watch `sudo crm status` while the old primary reintegrates (normally `pg_rewind`,
seconds). If its recovery keeps looping, stop it (`sudo crm node standby <node>`), empty its PGDATA and bring it
back (`sudo crm node standby <node> off`): it re-initializes through the empty-PGDATA path (section 1.10).

### 2.12 Verify Configuration

```bash
# Check configuration syntax
sudo crm configure verify

# View full configuration
sudo crm configure show

# Check cluster status
sudo crm status
```

### 2.13 Bring Node 2 Online (If Using Controlled Startup)

If you put node 2 in standby mode in section 2.5.1, now bring it online:

```bash
# Bring node 2 online (crmsh 5: 'crm node online' is deprecated)
sudo crm node standby pg2 off

# Watch status
watch -n 2 'sudo crm status'
```

---

## Part 3: Verification

### 3.1 Check PostgreSQL Status

```bash
# On primary (promoted) node
sudo -u postgres psql -c "SELECT pg_is_in_recovery();"  # Should be 'f' (false)
sudo -u postgres psql -x -c "SELECT * FROM pg_stat_replication;"

# On standby (unpromoted) node
sudo -u postgres psql -c "SELECT pg_is_in_recovery();"  # Should be 't' (true)
```

### 3.2 Test VIP

```bash
# From any node or client              
ping 192.168.122.20                    

# Connect via VIP
psql -h 192.168.122.20 -U postgres -c "SELECT inet_server_addr();"
```

### 3.3 Test Failover

```bash
# Trigger manual failover to node 2
sudo crm resource move postgres-clone pg2

# Watch status
sudo crm_mon

# IMPORTANT: Clear the constraint after move!
sudo crm resource clear postgres-clone 
```

---

## Part 4: Common Operations

### Check Cluster Status

```bash
sudo crm status
sudo crm_mon -1Afr
```

### Check PostgreSQL Logs

```bash
# Pacemaker logs. This is **strongly recommended**. pgtwin will print lots of warning if the configuration is not optimal.
sudo journalctl -u pacemaker -f

# PostgreSQL logs
sudo tail -f /var/lib/pgsql/data/log/postgresql-*.log
```

### Manual Failover

```bash
# Move primary to specific node
sudo crm resource move postgres-clone <node_name>

# Wait until the VIP runs on <node_name>
sudo crm_mon -1 | grep vip

# ALWAYS clear after move!
sudo crm resource clear postgres-clone
```

Clear only once the VIP is up on the new node. Cleared earlier, Pacemaker can move the primary straight back to the
node that the location constraints prefer.

A move takes about 8 s in our lab, of which PostgreSQL needs about 100 disk syncs (shutdown, start as standby,
promotion). On a disk with slow syncs it takes longer: with 60 ms instead of 12 ms per sync it was 12-13 s. In the lab
the cause was TRIM on the SSD of the virtualization host (btrfs with `discard=async`). If moves vary, compare `sync=` and
`total=` of the "checkpoint complete" lines in the PostgreSQL log.

### Checkpoint before a planned move

The VIP stops before the demote, and the demote writes all changed pages before PostgreSQL stops. With many changed pages
or a slow disk that is most of the time without writes. A small second resource with the same agent does this work first:
Pacemaker stops it before the VIP, and its stop runs a `CHECKPOINT` while clients can still write. The database stays
promoted meanwhile. It works for `crm resource move`, `crm node standby` and a cluster stop on the primary.

To stop the cluster on the primary use `crm cluster stop`. If only Pacemaker stops (`systemctl stop pacemaker`), Corosync
goes on and the other node still counts as a member. The standby takes over just as fast (lab: 8-9 s without writes); up
to 1.8.9 it waited about 30 s for an answer of the old primary first.

**Install the new pgtwin on all cluster nodes first.** An older pgtwin does not know `mode` and would take this resource
for a second database.

```bash
grep -c 'checkpoint_main' /usr/lib/ocf/resource.d/heartbeat/pgtwin    # on every node, must not be 0

sudo crm configure <<'EOF'
primitive postgres-checkpoint ocf:heartbeat:pgtwin \
  params mode=checkpoint pgdata="/var/lib/pgsql/data" pgport=5432 \
  op start timeout=20s interval=0 \
  op stop timeout=60s interval=0 \
  meta resource-stickiness=0
colocation checkpoint-with-primary inf: postgres-checkpoint postgres-clone:Promoted
order checkpoint-before-vip-stop Mandatory: postgres-checkpoint:stop vip:stop symmetrical=false
commit
EOF
```

- **`resource-stickiness=0` is required.** Otherwise this resource adds to the score of the current primary, and a primary
  that lost its gateway may keep its role (see "How resource placement works").
- `pgdata`, `pgport`, `pguser`, `pg_bindir`, `container_mode` and `container_name` must be those of the database resource.
- The checkpoint may take as long as the timeout of the stop less 10 s (here 50 s). After that the move goes on and the
  demote waits for the rest, as without this resource. The stop never fails.
- It is skipped if no standby streams from this node, or if PostgreSQL does not answer (3 s).
- To remove it: `crm resource stop postgres-checkpoint`, then delete the two constraints and the primitive.

Lab, bare metal, PG17, 585 MB of changed pages, time without writes at the move (2026-12-29):

| Disk | Without | With this resource |
|---|---|---|
| 1 GB/s | 7.5-8.7 s | 6.5-8.6 s |
| 40 MB/s | 22.4-22.6 s | 6.5-7.6 s |
| 20 MB/s | 38.6 s | 7.5 s |

The checkpoint itself loads the disk. On the slow disks single commits waited for several seconds while it ran, up to 7.7 s
at 40 MB/s and 11.6 s at 20 MB/s. On fast disks there is little to gain. Not tested in container mode.

### Check Replication Lag

```bash
# On primary
sudo -u postgres psql -c "SELECT application_name, state, sync_state, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes FROM pg_stat_replication;"
```

### Restart Resource

```bash
# Restart PostgreSQL resource on current node
sudo crm resource restart postgres-clone
```

### Stop/Start Cluster

```bash
# Stop all cluster resources
sudo crm resource stop postgres-clone

# Start all cluster resources
sudo crm resource start postgres-clone
```

---

## Troubleshooting

### Resource Won't Start

```bash
# Check pacemaker logs
sudo journalctl -u pacemaker -n 100

# Check PostgreSQL logs
sudo cat /var/lib/pgsql/data/log/postgresql-*.log

# Check resource agent output
sudo /usr/lib/ocf/resource.d/heartbeat/pgtwin start
```

### Split-Brain Prevention

**CRITICAL**: Ensure `restart_after_crash = off` in PostgreSQL configuration!

```bash
# Verify setting
sudo -u postgres psql -c "SHOW restart_after_crash;"  # MUST be 'off'
```

### Replication Not Working

```bash
# On primary - check connections
sudo -u postgres psql -x -c "SELECT * FROM pg_stat_replication;"

# On standby - check replay status
sudo -u postgres psql -x -c "SELECT * FROM pg_stat_wal_receiver;"

# Check .pgpass permissions
ls -l /var/lib/pgsql/.pgpass  # Should be 600, owned by postgres
```

### Configuration Validation Errors

The pgtwin agent performs automatic validation on startup. Check for:

```bash
# Look for validation messages in logs
sudo journalctl -u pacemaker | grep -E "CRITICAL ERROR|WARNING"

# Common issues:
# - restart_after_crash='on' → CRITICAL ERROR (must fix immediately!)
# - wal_sender_timeout < 10s → WARNING (increase to 15-30 seconds)
# - max_standby_streaming_delay=-1 → WARNING (set to 30-60 seconds)
```

### "Could not discover promoted node" Warning

**During initial cluster startup**, this warning is **expected and normal**:

```
WARNING: Could not discover promoted node via any method
```

**What's happening:**
- The standby node (pg2) starts before the primary (pg1) is fully promoted
- pgtwin retries automatically (Pacemaker handles this)
- Once pg1 is promoted, pg2 discovers it and proceeds

**This will resolve itself in 30-60 seconds.** If it persists for more than 2 minutes:

```bash
# Check if primary is promoted
crm_mon -1
# Should show: "Promoted: [ pg1 ]"

# If primary is promoted but standby still can't discover it:
# Check network connectivity
ping pg1  # From pg2

# Check PostgreSQL is listening
sudo -u postgres psql -h pg1 -p 5432 -l

# Check .pgpass configuration
cat /var/lib/pgsql/.pgpass
```

### Automatic Initialization Issues

If automatic standby initialization doesn't start after primary is promoted:

```bash
# 1. Verify .pgpass is configured correctly
ls -l /var/lib/pgsql/.pgpass  # Should be 600, owned by postgres
cat /var/lib/pgsql/.pgpass     # Should contain both replication and postgres entries

# 2. Check that primary node is running AND promoted
sudo crm status  # Look for "Promoted: [ pg1 ]"

# 3. Verify PGDATA is empty
ls -la /var/lib/pgsql/data/  # Should be empty

# 4. Check for sufficient disk space
df -h /var/lib/pgsql/data

# 5. Check firewall
sudo firewall-cmd --list-services  # Should include "postgresql"
ping pg1  # Should work
sudo -u postgres psql -h pg1 -p 5432 -U replicator -d postgres -c "SELECT 1"  # Should connect

# 6. Monitor initialization progress
sudo journalctl -u pacemaker -f | grep -i "auto-init\|basebackup\|discover"
sudo tail -f /var/lib/pgsql/.pgtwin_basebackup.log  # Note: file is in /var/lib/pgsql/, not data/
```

See FEATURE_AUTO_INITIALIZATION.md for detailed troubleshooting.

---

## Production Checklist

Before deploying to production, verify:

- ☑ **PostgreSQL Configuration**
  - `restart_after_crash = off` (CRITICAL - prevents split-brain)
  - `wal_level = replica`
  - `max_wal_senders >= 2`
  - `wal_sender_timeout >= 15000` (15 seconds minimum)
  - `max_standby_streaming_delay != -1` (set to 30000-60000)

- ☑ **Replication**
  - `.pgpass` file configured with proper permissions (0600)
  - Replication user created with correct grants
  - `pg_hba.conf` allows replication from standby node
  - Replication slot created and active

- ☑ **Cluster Configuration**
  - Fencing enabled (`fencing-enabled=true`, Pacemaker 2: `stonith-enabled=true`); a watchdog is only needed
    for SBD
  - Fencing device configured and tested; it acts from outside the node (IPMI/BMC, hypervisor), see "Choosing
    the fence device" below
  - Two corosync rings on independent paths: ring 1 shares no switch, VLAN, bridge or uplink with ring 0, and
    neither ring runs over the network that carries the fence device (BMC network, hypervisor API, SBD's
    storage network). A direct link between the nodes without a gateway is the simplest ring 1
    (QUICKSTART_DUAL_RING_HA.md). With two VMs on one host, or both rings over one network, a full partition
    is a single fault instead of a double one
  - Decide what happens when no fence device can confirm (dead host behind hypervisor fencing, full partition):
    by default nothing fails over until someone confirms the fence by hand. `fence_pgtwin` as the last fencing
    level lets a node that no longer reaches the other one on any connection go on alone, see "When no fence
    device can confirm" below
  - Corosync has `two_node: 1` (`corosync-quorumtool -s` shows `2Node`), and `no-quorum-policy` is what you
    decided (variant A: `ignore`, set after the last `crm cluster join`; variant B: unset), see "Quorum in a
    two-node cluster" below
  - A ping resource (`ocf:pacemaker:ping`) on the gateway the clients use. For two data centres in which each side
    should go on after a partition, each side needs a gateway it reaches on its own (redundant gateway)
  - VIP configured and reachable
  - Both nodes have identical pgtwin agent version
  - Location constraints configured for both nodes

- ☑ **Security**
  - pgtwin verifies the server on every connection to the other node: `conn_require_auth="scram-sha-256"` on the
    pgtwin resource (PostgreSQL 16+ client). Without it libpq accepts a server that skips authentication, so
    whoever answers on a node address or the VIP could pose as primary or standby without any credentials. To set
    it on a running cluster without restarting the primary, see below.
  - `pg_hba.conf`: `replication` and `postgres` for the replication user only from the node addresses (`/32`)
  - Corosync: `crypto_cipher` and `crypto_hash` set (`crm cluster init` default)
  - Optional, if the network between the nodes is not trusted: TLS with a cluster CA (`sslmode=verify-full`)

- ☑ **Testing**
  - Manual failover tested successfully
  - Automatic failover tested (node power-off)
  - Each ring failed on its own (link down or cable pulled, not only a packet filter): no failover, the cluster
    stays on the other ring (`corosync-cfgtool -s`)
  - Replication lag monitored (<1 second normal)
  - VIP migration verified
  - Client reconnection tested, with long-lived connections (see "Client connections: set a keepalive")

- ☑ **Monitoring**
  - Cluster status monitoring configured
  - PostgreSQL log monitoring
  - Disk space alerts (especially for WAL)
  - Replication lag alerts
  - Alert on failed fence resources (`crm_mon`: failed monitor of the fence device) and on a ring that is down
    (`corosync-cfgtool -s`): the cluster keeps running, but it has lost a protection until it is repaired
  - Alert on the node attribute `pgtwin-unsynced-<resource>` (`crm_mon -A`): the primary stopped waiting for
    that standby, it is no promotion candidate until it is in sync again, and a failure of the primary needs an
    operator (see below)
  - Alert on failed standby monitors ("Standby cannot stream from the primary"): a standby that cannot stream is
    stopped after `replication_failure_threshold` monitor cycles

### Changing `conn_require_auth` on a running cluster

The parameter is reloadable, but Pacemaker restarts a promoted instance on any parameter change (demote, stop,
start, promote: a short write stop without failover). Without that restart:

```bash
crm configure property maintenance-mode=true
crm resource param postgres-db set conn_require_auth scram-sha-256
crm_resource --refresh -r postgres-db      # records the new parameters, nothing is restarted
crm configure property maintenance-mode=false
```

The standby switches its `primary_conninfo` with its next monitor (reload, the walreceiver reconnects). If it
cannot authenticate afterwards it is handled like any standby that cannot stream (stopped, see the monitoring
items above). To remove the parameter use `crm resource param postgres-db delete conn_require_auth` in the same
procedure.

### Client connections: set a keepalive

**Every client with a long-lived connection (pools, k3s/kine) needs a TCP keepalive.** When the VIP moves, the old
primary can no longer tell its clients that their connection has ended. A client that waits for an answer at that
moment has nothing to send, so TCP does not notice either: with the usual defaults it hangs for two hours. With a
keepalive the client asks, the new primary does not know the connection and resets it, and the client reconnects.

For libpq clients, in the connection string:

```
keepalives_idle=2 keepalives_interval=1 keepalives_count=3 tcp_user_timeout=5000 connect_timeout=2
```

`tcp_user_timeout` (ms) covers the other case, a client whose request is still unanswered at TCP level. For
clients without such options, `net.ipv4.tcp_keepalive_time`, `_intvl` and `_probes` on the client machine set the
defaults for every connection that uses keepalive at all (not tested here).

Lab, planned switchover, 20 connections with one insert every 0.1 s, one or two runs each (2026-12-27):

| | hung until the end of the test (about 28 s) | back after |
|---|---|---|
| libpq defaults | 15 of 20 | 9 to 14 s |
| with the settings above | 0 of 20 | 7.5 to 7.9 s |
| defaults, 20% packet loss | 8 of 20 | up to 18 s |
| settings above, 20% packet loss | 0 of 20 | 10 s on average, up to 18 s |

pgtwin also sends a wake-up packet (tickle ACK) to the clients of the old primary. It is a second chance, not a
replacement: it can get lost, and a stateful firewall in between drops it.

Stopping the VIP only after the demote lets the old primary close its connections itself. It is not recommended:
clients reconnect to the restarted standby in between, the switchover took 13 to 14 s instead of 8 s without packet
loss, and with packet loss a client still hung.

### Quorum in a two-node cluster

A real quorum is a majority of votes: at least three voters, preferably an odd number (with four, a 2/2 split
leaves no side with a majority). Two nodes cannot have one: each half of a split holds exactly half of the votes.

Corosync's `two_node: 1` (set by crmsh and pcs for two nodes) therefore lowers the requirement to one vote:

- **A running node keeps quorum alone.** When its peer fails, is fenced or is stopped for an update, the other
  node keeps running and failover works. That is what makes failover, switchover and rolling updates possible.
- **In a partition both halves report quorum.** "Quorate" says nothing about whether the other node is dead or
  just cut off; fencing decides.
- **`wait_for_all`** (switched on with `two_node`): after corosync starts on a node, the node counts itself
  quorate only once it has seen its peer. It affects only a node that starts while its peer is away; a running
  node never. While such a node waits, Pacemaker runs its probes and nothing else: no start, no promote, no
  fencing.

`no-quorum-policy` only matters for a partition without quorum. With two nodes that is exactly the node waiting
for its peer after its own start. `ignore` lets it act anyway: Pacemaker fences the peer it has not seen
(startup fencing, which needs a confirmation from a fence device), starts the resources, and pgtwin promotes it
only if it was primary/async ("A node that starts alone" below).

**More than two corosync members.** A `pgtwin-migrate` migration (e.g. PostgreSQL 17 to 18) adds a second pgtwin
pair, with its own primary, to the same corosync cluster. While it is a member, `two_node` is off (crmsh removes it
on the join), there are four votes and a quorum of three. With the default policy production then depends on the
votes of the second pair: when its nodes are stopped, 2 of 4 votes, no quorum, and Pacemaker stops production
PostgreSQL. With two data centres a split is always 2:2, so even four votes never give one side a majority.

The two variants:

| | Variant A: `no-quorum-policy=ignore` (pgtwin reference) | Variant B: property unset |
|---|---|---|
| Node restarts while its peer is away (repair, failed update, other data centre down) | comes back by itself: startup fence of the peer, then start; promoted only if it was primary/async | waits until released: `corosync-cmapctl -s quorum.cancel_wait_for_all u8 1` (corosync 3.1 or later), see "Choosing the primary by hand" |
| Network between the nodes fails | the loser of the fencing race reboots, fences the healthy primary at startup, and the two can keep fencing each other while the fault lasts; data stays safe through pgtwin's rules (finding E: 44 s instead of 4 s in an external lab) | the rebooted node waits, nobody is fenced wrongly |
| Second pgtwin pair in the cluster (migration) | no extra step beyond setting `ignore` again after the joins | set `ignore` after the last join of the new nodes, remove it after the old nodes have been removed; if the first is forgotten, production stops when the new nodes are stopped; if the second is forgotten, the cluster silently runs variant A |

pgtwin works with both. With variant A a migration has one quorum step (`ignore` again after the joins, because
of crmsh, see below), and if it is forgotten that shows at once; variant B has two, and a forgotten second one
does not show. Variant B suits a cluster that always stays at two nodes and values a quiet network fault more
than an automatic restart. **`crm cluster join` deletes
`no-quorum-policy=ignore` on every join** (crmsh `join_cluster`), and `crm cluster remove` restores `two_node: 1`
but leaves the policy as it is. With either variant, check the property after every join and removal:
`crm_attribute -t crm_config -n no-quorum-policy -G`.

A third vote (a QDevice, a third node) only helps if it sits in a third place that fails independently of both
data centres; in a two data centre setup there is none, and during a migration its vote would have to move with
the production role. pgtwin is built for that setup and does not rely on quorum. Its protection is:

- **fencing first**: as long as a fence device can reach the other node, it is stopped, and two primaries never
  happen;
- **never promote a node that may miss acknowledged commits**: the "not in sync" record (next section) and the
  rule for a node that starts alone (below);
- **when no fence device can confirm** (below): `fence_pgtwin` treats "no connection answers" as "this node is
  alone". In a full partition both sides may then run as primary; when they meet, the node promoted last stays
  primary. With `isolation_action=demote` the side that also lost its gateway acknowledges nothing and steps
  down.

### A standby recorded as not in sync

When the primary stops waiting for its standby (standby fenced, stopped, or gone without fencing) it first
records the standby as not in sync (`pgtwin-unsynced-<resource>`). From then on the primary may acknowledge
commits the standby does not have, so pgtwin never promotes that node automatically, not even when the primary
fails. The primary removes the record itself once the standby streams as synchronous standby again and has
caught up. If the primary is lost for good while the record exists, no failover happens: decide whether the
commits since the time in the record may be lost, then

```bash
crm_attribute -N <node> -n pgtwin-unsynced-postgres-db -l forever -D
```

and Pacemaker promotes that node.

### Rows kept after a split brain

A former primary that acknowledged commits alone and has to follow another primary now keeps them first
(`preserve_diverged`). The log says `SPLIT BRAIN`, and the node attribute `pgtwin-diverged-commits` holds the number of
commits (or `unknown`). To look at the copy, start it on another port, without network, archiving or replication:

```bash
C=$(ls -d /var/lib/pgsql/data.diverged.* | grep -v pg_wal | tail -1)
sudo -u postgres rm -f $C/standby.signal $C/postmaster.pid
sudo -u postgres pg_ctl -D $C -w -o "-p 5999 -c listen_addresses='' -c archive_mode=off -c synchronous_standby_names='' -c primary_conninfo=''" start
sudo -u postgres psql -p 5999            # compare, then pg_dump the missing rows
sudo -u postgres pg_ctl -D $C -w stop
```

Afterwards remove the copy (it holds all data) and the attribute:
`crm_attribute -N <node> -n pgtwin-diverged-commits -l forever -D`. With tablespaces, or if `pg_wal` is a link, there is
only the WAL (`data.diverged.<time>.pg_wal`, readable with `pg_waldump`).

### Choosing the primary by hand

pgtwin refuses an automatic promotion whenever the node might miss commits that were acknowledged elsewhere. If
there was a conflict, a person decides. Every block can be overridden; each override accepts losing whatever the
other node has and this one lacks (it is rewound or rebuilt when it rejoins).

| Situation (log message) | To make `<node>` primary anyway |
|---|---|
| The primary recorded `<node>` as not in sync ("recorded as not in sync") | `crm_attribute -N <node> -n pgtwin-unsynced-postgres-db -l forever -D` |
| Variant B: `<node>` restarted while its peer is away and waits for it (`crm_mon`: "partition WITHOUT quorum", `corosync-quorumtool -s`: no `Quorate` flag) | `corosync-cmapctl -s quorum.cancel_wait_for_all u8 1` on `<node>` (corosync 3.1 or later). Pacemaker then fences the peer (still needs a fence confirmation) and starts the resources; pgtwin promotes `<node>` only if it was primary/async, otherwise see the next row |
| `<node>` is alone and was not primary/async ("NO PRIMARY: ...") | `crm_attribute -N <node> -n pgtwin-promote-alone-postgres-db -l reboot -v true` |
| Both nodes up, no primary, the other node has newer data ("Cold start: <other> has the newer data state") | `crm node standby <other>`: the other node stops, `<node>` is promoted; `crm node online <other>` afterwards, it is rewound to `<node>` |
| A fence is not confirmed (no fence device reaches the other node) | only if the other node is really down: `stonith_admin --confirm <other>`. If it is alive but cut off: "Connection cut, both sides alive" below |
| Both nodes ran as primary after a full partition | before the partition heals, stop the side to discard (`crm cluster stop` there; if that hangs because a fence is open, `poweroff -f`) and start it again only after the heal (started while still cut off, it would be promoted alone again); it is rewound and its commits since the partition are lost. Without this, after the heal the node promoted last stays primary automatically |
| Alone without gateway (`isolation_action=demote`, "Alone without gateway") | restore the gateway, or `crm resource param postgres-db set isolation_action none` |

Two rows can apply at once: a standby whose cluster was stopped while the primary went on is often "recorded as not in
sync" and also "alone". Then run both commands. To see what is set on `<node>`:
`crm_attribute -N <node> -n pgtwin-unsynced-postgres-db -l forever -G`.

Check the data first: `sudo -u postgres pg_controldata /var/lib/pgsql/data | grep -E "TimeLineID|checkpoint location"`
on both nodes (higher timeline, then higher location = newer data).

### Choosing the fence device

A fence device must stop the other node **from outside**, so that a node that is sick, frozen or misbehaving does
not have to cooperate:

| Node | Device | Use |
|---|---|---|
| Hardware server | IPMI/BMC, iLO, iDRAC, switched PDU | preferred: the power is cut on hardware that does not depend on the node's operating system |
| VM | the hypervisor (`fence_virsh`, `fence_pve`, ...) | the VM is stopped by its host |
| VM whose host can be fenced | additionally the host's IPMI/BMC, as a further level | where the setup permits it (one cluster VM per host, nothing else on the host that must stay up): if the hypervisor does not answer, the whole host is powered off |
| any | `fence_pgtwin` | only as the last level, see "When no fence device can confirm" |

Why this is enough: if only the device is broken (BMC or hypervisor down, node healthy), nothing has to be fenced
and the cluster keeps running; the fence resource's monitor reports the device. If the node is sick and the device
works, the node is stopped for real and the stop is confirmed. Only both together leave a gap, and for VMs that
gap has one common cause: a host that hangs takes its VM with it. That is why a hardware server is the safer
choice, and why fencing the host itself closes the gap for VMs where that is possible.

**SBD** relies on the sick node itself: its sbd daemon has to read the reset message or stop feeding the
watchdog, and Pacemaker assumes the reset after `msgwait` instead of seeing it. On a VM the watchdog is emulated
by the same host that may be the problem. SBD fits a setup in one room whose disk survives the loss of either
node. **In two data centres it adds nothing**: the disk stands in one of them, say A, so it only makes A the
preferred site. A cut between the sites keeps A, whether or not the clients can still reach it, and the loss of
site A (with the disk) resets B as well: a full outage until someone acts. Two disks, one per site, do not help
(sbd needs a majority of its disks), and a third place that fails independently of both sites is exactly what a
two data centre setup does not have. The one arbitrator both sites share is the gateway the clients use, and that
is what pgtwin uses (`gateway_attribute`, `isolation_action`, below).

### When no fence device can confirm

Fencing first: as long as any fence device can reach the other node (hypervisor, BMC, power) it is used, and two
primaries never happen. When none of them can confirm - the host of the other node is dead, or every connection
between the nodes is cut - Pacemaker waits, and with `rep_mode=sync` writes wait as well, until someone runs
`stonith_admin --confirm <node>`.

pgtwin cannot tell a dead node from a fully partitioned one. `fence_pgtwin` (installed with pgtwin in
`/usr/sbin`) states "this node is alone" when the other node is not a cluster member and none of its addresses
(corosync ring addresses plus `extra_addresses`) answers 5 consecutive pings; any answer makes it fail, the
other node is alive. Use it only as the **last** level:

```bash
crm configure primitive fence-alone stonith:fence_pgtwin \
    params pcmk_host_list="pg1 pg2" delay=5 ping_count=5 ping_interval=2 gateway_attribute=pingd \
    op monitor interval=60s timeout=20s
crm configure fencing_topology pg1: fence-virsh fence-alone pg2: fence-virsh fence-alone
```

It adds `delay + ping_count x ping_interval` (15 s) to a fence that the real device could not do. Lab: dead
standby with an unreachable hypervisor, write gap 25 s.

**In a full partition both nodes may get here.** Both are then primary until they meet again; the node promoted
last stays primary, the other one is rewound and **loses the commits it acknowledged in between**. To keep that
to the side the clients can reach:

- `gateway_attribute=pingd` on `fence-alone`: a node that has lost its gateway never confirms, so as primary it
  keeps waiting for its standby and acknowledges nothing.
- `isolation_action=demote` on the pgtwin resource (default `none`): a primary that is alone and has lost its
  gateway gives up the primary role after `isolation_threshold` (3) monitor runs, a standby in that state is not
  promoted. Lab: the cut-off primary acknowledged nothing after the partition, the other side was primary after
  25 s, and after the heal the old primary was rewound (0 acknowledged commits lost).

Both rely on the ping resource. **Two data centres in which the services should go on on each side after a
partition need a redundant gateway setup**: every side must reach a gateway of its own (for example one per data
centre, both in the ping resource's `host_list`). A single gateway that lives in one data centre makes the other
side look cut off: with `isolation_action=demote` it gives up, without it both sides run as primary.

### Connection cut, both sides alive: choosing the side by hand

Without `fence_pgtwin`, or while it does not confirm, nothing fails over when the connection between two sites is cut
and no fence device reaches the other one. The primary waits for its standby, no write is acknowledged, and an
operator decides which side goes on:

1. **Power off every node of the side that is given up**: `poweroff -f` on the node, or by BMC, hypervisor or somebody on
   site. A normal shutdown is not enough, see below.
2. **On one node of the side that goes on**, once for each node powered off: `stonith_admin --confirm <node>`. If this side
   has the standby, it is promoted.
3. **When the connection is back**, power the nodes on again. They join as standby.

If the other side cannot be reached at first, the confirm may come before the power-off, but only if nobody confirms on
the other side as well (otherwise both run as primary). **The nodes must be off before the connection returns.** Do not
power them on earlier.

Why off and not just stopped or left waiting: a confirm counts only on the side where it is given. The other side does not
know about it, keeps trying to fence, and succeeds as soon as the connection is back. Lab (2026-12-29, two hosts, two
pairs, tunnel between them cut):

| Side that is given up | After the connection was back |
|---|---|
| powered off before the confirm | both pairs in sync after 31 s, no acknowledged row missing |
| powered off after the confirm, before the reconnect | both pairs in sync within 90 s, no acknowledged row missing |
| left running | it fenced both new primaries; on one pair the old primary stayed, and 430 acknowledged commits were left only in the copy ("Rows kept after a split brain") |
| `crm cluster stop` | PostgreSQL stopped, but Pacemaker did not finish while the fence was open (over 90 s), then rebooted both new primaries |

From the confirm until the new primary ran it took 5 to 35 s.

### A node that starts alone

With `rep_mode=sync` a node that starts while its peer is not a cluster member (the other node is down, or the
cluster network is cut) cannot compare its data with the peer. (With variant B of "Quorum in a two-node cluster"
it does not get this far: it waits for its peer until released with `cancel_wait_for_all`.) It becomes primary
only if nobody can have written after it:

- it was **primary running asynchronously** when it went down (it had recorded the standby as not in sync, so
  the standby could not be promoted after it), or
- it has been a healthy, unrecorded standby of the peer, both cluster members, since the cluster was started on
  this node (an ordinary failover).

In every other case (it was a standby, or a primary still waiting for its standby) it starts as standby, is no
promotion candidate and logs "NO PRIMARY: ..." with the reason and what to do. As soon as the other node has joined and its PostgreSQL
answers, pgtwin compares timeline and WAL position and promotes the node with the newer data. Until then there is
no primary, also if the other node is back in the cluster but its PostgreSQL does not start (exception: the other
node is recorded as not in sync, so its data is older). If the node that was primary/async does not come back, or
its PostgreSQL cannot be started, decide whether its last commits may be lost, then

```bash
crm_attribute -N <node> -n pgtwin-promote-alone-postgres-db -l reboot -v true
```

and Pacemaker promotes that node (the value is removed after the promotion and on reboot).

---

## Appendix A: Migrating from Bare-Metal to Container Mode

> ⚠️ **EXPERIMENTAL FEATURE**
>
> Container mode is experimental. See section 2.6.2 for details and recommendations.

**This section is for existing clusters migrating from bare-metal to container mode.**

If you're setting up a new cluster, you don't need this section.

---

### Overview

Migrating from bare-metal to container mode keeps PGDATA as it is: the container runs as the host's PostgreSQL
user (`--user` plus `--passwd-entry`) and mounts the parent directory of PGDATA at the same path.

**Key Principle**: Container will run as whatever user owns PGDATA, so keep ownership unchanged.

### Prerequisites

- Existing bare-metal cluster running pgtwin
- Podman and nsenter installed on both nodes, the image pulled (section 2.6.2)
- pgtwin with this container library (earlier container modes are broken, see CHANGELOG)

### Migration Procedure

**Step 1: Identify Current PostgreSQL User**

```bash
# Check current PGDATA ownership
ls -ld /var/lib/pgsql/data
# Example: drwx------ 1 postgres postgres 566 Dec 11 09:53 /var/lib/pgsql/data

# Get username
PGUSER=$(stat -c '%U' /var/lib/pgsql/data)
echo "Current PostgreSQL user: $PGUSER"
```

**Step 2: Stop Cluster Resources**

```bash
# On node 1
sudo crm resource stop postgres-clone

# Wait for all resources to stop
watch -n 2 'sudo crm status'
# Wait until: "Stopped: [ psql1 psql2 ]"
```

**Step 3: Verify PostgreSQL is Stopped**

```bash
# On both nodes
sudo systemctl status postgresql
# Should show: "inactive (dead)"

ps aux | grep postgres | grep -v grep
# Should return nothing
```

**Step 4: Backup Configuration (Recommended)**

```bash
# On node 1 - save current config
sudo crm configure show postgres-db > /tmp/postgres-db-backup.crm
```

**Step 5: Install Container Runtime and Library** (Both Nodes)

```bash
# Install Podman
sudo zypper install podman

# Install container library
sudo cp pgtwin-container-lib.sh /usr/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh
sudo chmod 644 /usr/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh
```

**Step 6: Update Cluster Configuration**

```bash
# On node 1 - add container mode parameters
# Get current config
sudo crm configure edit postgres-db

# Add these parameters:
# container_mode="true"
# pg_major_version="17"
# container_name="postgres-ha"
# pguser="postgres"  ← MUST match $PGUSER from Step 1!

# Alternative: Use crm configure primitive to rebuild
```

**Example updated configuration**:

```bash
sudo crm configure primitive postgres-db pgtwin \
  params \
    container_mode="true" \
    pg_major_version="17" \
    container_name="postgres-ha" \
    pguser="postgres" \  # ← Matches bare-metal username
    pgdata="/var/lib/pgsql/data" \
    pgport="5432" \
    rep_mode="sync" \
    node_list="psql1 psql2" \
    backup_before_basebackup="true" \
    pgpassfile="/var/lib/pgsql/.pgpass" \
    slot_name="ha_slot" \
  op start timeout="120s" interval="0s" \
  op stop timeout="120s" interval="0s" \
  op monitor interval="8s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted" \
  op promote timeout="120s" interval="0s" \
  op demote timeout="120s" interval="0s" \
  op notify timeout="90s" interval="0s"
```

**⚠️ CRITICAL**: The `pguser` parameter **MUST** match the username that owns PGDATA (from Step 1).

**Step 7: Start Cluster Resources**

```bash
# On node 1
sudo crm resource start postgres-clone

# Monitor startup
watch -n 2 'sudo crm status'

# Watch logs
sudo journalctl -u pacemaker -f
```

**Expected log output**:
```
INFO: Detected host 'postgres' UID:GID = 26:26
INFO: ✓ PGDATA ownership correct (postgres 26:26)
INFO: ✓ Startup validation passed: Ownership correct
INFO: Creating PostgreSQL container: postgres-ha
INFO: Container postgres-ha started successfully
INFO: PostgreSQL started successfully
```

**Step 8: Verify Container Mode Operation**

```bash
# Check containers are running
sudo podman ps
# Should show postgres-ha container

# Check PostgreSQL is accessible
sudo podman exec postgres-ha psql -U postgres -c "SELECT version();"

# Check replication (on primary)
sudo podman exec postgres-ha psql -U postgres -x -c "SELECT * FROM pg_stat_replication;"

# Verify cluster status
sudo crm status
# Should show: Promoted: [ psql1 ], Unpromoted: [ psql2 ]
```

**Step 9: Test Failover**

```bash
# Test manual failover
sudo crm resource move postgres-clone psql2
watch -n 2 'sudo crm status'

# Clear constraint
sudo crm resource clear postgres-clone
```

### Migration Complete!

**What changed**:
- PostgreSQL now runs in containers
- File ownership unchanged (still owned by postgres user)
- Container runs as postgres user (via `--user` flag)
- No data migration needed
- Same security model

### Rollback Plan

If needed, revert to bare-metal:

```bash
# Stop cluster
sudo crm resource stop postgres-clone

# Restore original config
sudo crm configure load update /tmp/postgres-db-backup.crm

# Start cluster
sudo crm resource start postgres-clone
```

---

## Advanced: Multi-Instance Setup (Container Mode)

> ⚠️ **EXPERIMENTAL FEATURE**
>
> Container mode is experimental. See section 2.6.2 for details and recommendations.
> Multi-instance setups add additional complexity and should be tested thoroughly.

**Running multiple PostgreSQL databases on the same hardware with different users.**

### Why Multi-Instance?

- Run production, staging, and development databases on one pair of servers
- Resource isolation via different system users
- Separate credentials (.pgpass files) per instance
- Different PostgreSQL versions possible (change `pg_major_version`)

### Architecture

Each instance requires:
- **Different host user** (postgres, postgres1, postgres2, etc.)
- **Different HOME directory** (/var/lib/pgsql, /var/lib/pgsql1, /var/lib/pgsql2)
- **Different PGDATA directory**
- **Different port** (5432, 5433, 5434, etc.)
- **Different container name**

| Instance | Host User | HOME | PGDATA | Port | Container |
|----------|-----------|------|--------|------|-----------|
| Production | postgres (UID 476) | /var/lib/pgsql | /var/lib/pgsql/data | 5432 | postgres-ha |
| Staging | postgres1 (UID 475) | /var/lib/pgsql1 | /var/lib/pgsql1/data | 5433 | postgres1-ha |
| Development | postgres2 (UID 555) | /var/lib/pgsql2 | /var/lib/pgsql2/data | 5434 | postgres2-ha |

### Setup Steps

#### 1. Create Additional Users

On **both nodes**:

```bash
# Create postgres1 user for staging instance
groupadd -r postgres1
mkdir -p /var/lib/pgsql1
useradd -r -g postgres1 -d /var/lib/pgsql1 -s /bin/bash postgres1
chown postgres1:postgres1 /var/lib/pgsql1

# Create postgres2 user for development instance
groupadd -r postgres2
mkdir -p /var/lib/pgsql2
useradd -r -g postgres2 -d /var/lib/pgsql2 -s /bin/bash postgres2
chown postgres2:postgres2 /var/lib/pgsql2
```

**IMPORTANT**: On standby node, create users with **SAME UID** as primary:

```bash
# On primary, get UIDs
ssh root@psql1 "echo postgres=$(id -u postgres) postgres1=$(id -u postgres1) postgres2=$(id -u postgres2)"
# Output: postgres=476 postgres1=475 postgres2=555

# On standby, create with matching UIDs
useradd -r -u 476 -g postgres -d /var/lib/pgsql -s /bin/bash postgres
useradd -r -u 475 -g postgres1 -d /var/lib/pgsql1 -s /bin/bash postgres1
useradd -r -u 555 -g postgres2 -d /var/lib/pgsql2 -s /bin/bash postgres2
```

#### 2. Initialize Each Instance (Primary Node)

```bash
# Instance 1: Production (default postgres user)
sudo ./container-mode-primary-init.sh

# Instance 2: Staging (postgres1 user)
sudo PGUSER=postgres1 PGDATA=/var/lib/pgsql1/data PGPORT=5433 \
     REPLICATION_PASSWORD=staging123 \
     ./container-mode-primary-init.sh

# Instance 3: Development (postgres2 user)
sudo PGUSER=postgres2 PGDATA=/var/lib/pgsql2/data PGPORT=5434 \
     REPLICATION_PASSWORD=dev123 \
     ./container-mode-primary-init.sh
```

Each instance creates its own .pgpass file:
- `/var/lib/pgsql/.pgpass` (production)
- `/var/lib/pgsql1/.pgpass` (staging)
- `/var/lib/pgsql2/.pgpass` (development)

#### 3. Copy .pgpass Files to Standby

```bash
# Copy each .pgpass file separately
scp root@psql1:/var/lib/pgsql/.pgpass root@psql2:/var/lib/pgsql/
scp root@psql1:/var/lib/pgsql1/.pgpass root@psql2:/var/lib/pgsql1/
scp root@psql1:/var/lib/pgsql2/.pgpass root@psql2:/var/lib/pgsql2/

# Fix permissions on standby
ssh root@psql2 "chown postgres:postgres /var/lib/pgsql/.pgpass && chmod 600 /var/lib/pgsql/.pgpass"
ssh root@psql2 "chown postgres1:postgres1 /var/lib/pgsql1/.pgpass && chmod 600 /var/lib/pgsql1/.pgpass"
ssh root@psql2 "chown postgres2:postgres2 /var/lib/pgsql2/.pgpass && chmod 600 /var/lib/pgsql2/.pgpass"
```

#### 4. Configure Pacemaker Resources

Create separate resources for each instance:

```bash
# Production instance (port 5432)
sudo crm configure primitive postgres-db pgtwin \
  params \
    container_mode="true" \
    pg_major_version="17" \
    container_name="postgres-ha" \
    pguser="postgres" \
    pgdata="/var/lib/pgsql/data" \
    pgport="5432" \
    pgpassfile="/var/lib/pgsql/.pgpass" \
    rep_mode="sync" \
    node_list="psql1 psql2" \
  op start timeout="120s" interval="0" \
  op stop timeout="120s" interval="0" \
  op monitor interval="10s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted"

# Staging instance (port 5433)
sudo crm configure primitive postgres1-db pgtwin \
  params \
    container_mode="true" \
    pg_major_version="17" \
    container_name="postgres1-ha" \
    pguser="postgres1" \
    pgdata="/var/lib/pgsql1/data" \
    pgport="5433" \
    pgpassfile="/var/lib/pgsql1/.pgpass" \
    rep_mode="sync" \
    node_list="psql1 psql2" \
  op start timeout="120s" interval="0" \
  op stop timeout="120s" interval="0" \
  op monitor interval="10s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted"

# Development instance (port 5434)
sudo crm configure primitive postgres2-db pgtwin \
  params \
    container_mode="true" \
    pg_major_version="17" \
    container_name="postgres2-ha" \
    pguser="postgres2" \
    pgdata="/var/lib/pgsql2/data" \
    pgport="5434" \
    pgpassfile="/var/lib/pgsql2/.pgpass" \
    rep_mode="sync" \
    node_list="psql1 psql2" \
  op start timeout="120s" interval="0" \
  op stop timeout="120s" interval="0" \
  op monitor interval="10s" timeout="60s" role="Unpromoted" \
  op monitor interval="3s" timeout="60s" role="Promoted"

# Create clones (one per instance)
sudo crm configure clone postgres-clone postgres-db \
  meta promotable="true" target-role="Started"

sudo crm configure clone postgres1-clone postgres1-db \
  meta promotable="true" target-role="Started"

sudo crm configure clone postgres2-clone postgres2-db \
  meta promotable="true" target-role="Started"
```

### How Container UID Mapping Works

Each instance's container runs as its host user, with a passwd entry of the same name:

```
Host: postgres1 (UID 475)  →  container postgres1-ha: --user 475:475, passwd entry postgres1
Host: postgres2 (UID 555)  →  container postgres2-ha: --user 555:555, passwd entry postgres2
```

The image's `/etc/passwd` is not changed and the container is not restarted. Files in PGDATA keep their host
ownership. The superuser role created by `initdb` has the name of the host user.

### Key Points

✅ **Separate HOME directories** - Each user has own .pgpass file
✅ **UID matching by Podman** - `--user` plus `--passwd-entry` per instance
✅ **Port isolation** - Each instance uses different port
✅ **Resource isolation** - Different system users prevent cross-contamination

---

## Next Steps

1. **Automatic Standby Initialization**: See FEATURE_AUTO_INITIALIZATION.md for details on auto-init feature
2. **Administration Commands**: See CHEATSHEET.md for complete command reference
3. **Architecture Details**: See README.md for design decisions and features

---

## Quick Reference

| Task | Command |
|------|---------|
| Check status | `sudo crm status` |
| Check detailed status | `sudo crm_mon -1Afr` |
| Manual failover | `sudo crm resource move postgres-clone <node>` |
| Clear constraints | `sudo crm resource clear postgres-clone` |
| Check replication | `sudo -u postgres psql -x -c "SELECT * FROM pg_stat_replication;"` |
| Check configuration | `sudo crm configure show` |
| Pacemaker logs | `sudo journalctl -u pacemaker -f` |
| PostgreSQL logs | `sudo tail -f /var/lib/pgsql/data/log/postgresql-*.log` |

---

**pgtwin** - PostgreSQL Twin: Two-Node HA Made Simple

For more information, visit: https://github.com/azouhr/pgtwin
