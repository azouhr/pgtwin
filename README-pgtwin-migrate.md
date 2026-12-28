# pgtwin-migrate

**A Pacemaker OCF agent that orchestrates PostgreSQL cluster migrations via logical replication (major version upgrades, vendor migrations, hosting provider changes, etc.)**

> **WARNING**: pgtwin-migrate v2.4.0 is EXPERIMENTAL. Test thoroughly before production use. The package moves to
> 2.x once pgtwin-migrate is considered stable.

## Overview

pgtwin-migrate enables **PostgreSQL migrations with a short cutover window** by orchestrating logical replication between two parallel PostgreSQL clusters managed by Pacemaker. It handles the complete migration lifecycle: forward replication, cutover automation, and reverse replication for fallback scenarios.

### Use Cases

- **Major version upgrades** (e.g., PostgreSQL 17 → 18)
- **Vendor migrations** (e.g., on-premise → cloud)
- **Hosting provider changes** (e.g., AWS RDS → self-hosted)
- **Architecture changes** (e.g., physical → containerized)

### Key Features

- ✅ **Short downtime** - Applications keep running during the copy; only the cutover needs a short quiesce
  (see [Cutover Phase](#3-cutover-phase-automated))
- ✅ **Bidirectional failover** - Switch production between clusters using `production_cluster` parameter (v2.0)
- ✅ **Dynamic database discovery** - Databases discovered at runtime, no explicit list needed (v2.0)
- ✅ **New database auto-setup** - New databases detected and replicated automatically (v2.0)
- ✅ **Schema changes during the migration** - carried over through the mirror, in order with the data
- ✅ **Survives a failover** - of either pair, without setting the mirror up again (v2.4, PostgreSQL 17 or later)
- ✅ **Direction-aware** - Correctly handles both forward and reverse directions (v2.0)
- ✅ **Self-healing** - Automatically reconciles missing components

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                      BEFORE MIGRATION                               │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  Source Cluster (PG17)              Target Cluster (PG18)           │
│  ┌────────────────┐                 ┌────────────────┐              │
│  │ Primary (RW)   │──────────────>  │ Primary (RW)   │              │
│  │ pgtwin01       │  Logical Rep    │ pgtwin02       │              │
│  └────────────────┘  (Forward)      └────────────────┘              │
│  ┌────────────────┐                 ┌────────────────┐              │
│  │ Standby        │                 │ Standby        │              │
│  │ pgtwin11       │                 │ pgtwin12       │              │
│  └────────────────┘                 └────────────────┘              │
│                                                                     │
│  Production VIP: 192.168.60.100 → Points to Source (PG17)           │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────┐
│                       AFTER CUTOVER                                 │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  Source Cluster (PG17)              Target Cluster (PG18)           │
│  ┌────────────────┐                 ┌────────────────┐              │
│  │ Primary (RW)   │  <──────────────│ Primary (RW)   │              │
│  │ pgtwin01       │  Logical Rep    │ pgtwin02       │              │
│  └────────────────┘  (Reverse)      └────────────────┘              │
│  ┌────────────────┐                 ┌────────────────┐              │
│  │ Standby        │                 │ Standby        │              │
│  │ pgtwin11       │                 │ pgtwin12       │              │
│  └────────────────┘                 └────────────────┘              │
│                                                                     │
│  Production VIP: 192.168.60.100 → Points to Target (PG18)           │
│  Applications now running on new PostgreSQL version!                │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

## Migration Phases (v2.0)

### 1. Start Phase (Automated)

When you start the migration resource:
- Discovers all databases from the production cluster (no explicit list needed)
- Checks every database first and refuses with a list of what cannot be migrated: tables without a primary key
  (`UPDATE` and `DELETE` on them would fail on production), roles missing on the target, unlogged tables and large
  objects (not mirrored; copy them by hand and set `accept_unmirrored=true`)
- Copies the whole schema with `pg_dump`: all objects with owners and rights, the database with its settings. The
  database must not exist on the target, or be empty
- Creates publication and subscription for each database and copies the data

### 2. Monitoring Phase (Continuous)

- Logs how much is left to synchronize ("Mirror ... KB left to synchronize")
- A mirror that stands still is shown as node attribute `pgtwin-mirror-stopped` (`crm_mon -A`); the reason is in the
  PostgreSQL log of the subscriber
- New databases get a mirror (checked every 10th monitor)

**Schema changes** work as usual on the production cluster and are carried over in order with the data. Refused, with
an error for the client, is what cannot be repeated reliably:

| Refused | Instead |
|---|---|
| several statements in one string, changes inside functions or `DO` blocks | one statement each |
| `CREATE TABLE AS`, `SELECT INTO` | `CREATE TABLE`, then `INSERT ... SELECT` |
| new column with `DEFAULT now()`, `gen_random_uuid()`, a sequence or identity | add it without default, `SET DEFAULT`, then `UPDATE` |
| dropping or renaming in a table during an initial copy | when the copy is finished |
| everything during the setup and during a cutover | before or after |

`CREATE ROLE` is not seen by the mirror: create the role on both clusters before you use it in `GRANT` or as an owner.
Tools that create partitions in functions (pg_partman) have to be paused, or create them in advance. To change
something on one side only: `SET pgtwin_migrate.allow_ddl = on` in that session.

**Failover of a pair** (crash or planned move) does not interrupt the migration when both sides run PostgreSQL 17 or
later. The replication slots are copied to the standby of the publishing pair, changes leave the publisher only when
its standby has them, and the receiving pair confirms them only when its own standby has them. Whether both pairs are
ready for a failover is in the cluster property `migration-failover`:

```bash
crm_attribute -G -n migration-failover -q
# <publishing cluster> <its primary> <ready> <receiving primary> <ready>
# postgres-clone pg1 yes pg4 yes
```

"no" is normal, with the reason in the log ("A failover of ... would now lose the mirror"):

- while more than `lag_threshold` KB are left (initial copy, bulk load): the mirror then runs at full speed without
  waiting for the standby of the receiving pair
- for about 10 to 30 s after a start, a cutover, a failover or the return of a standby
- while a standby is missing: the mirror goes on without it

A failover during "no" may have lost changes for the mirror. It is then stopped and reported, see
[Mirror lost](#mirror-lost). Production and its data are not affected in any of these cases.

For this the agent sets `sync_replication_slots` and `hot_standby_feedback` on all four nodes and
`synchronized_standby_slots` on the publishing primary. Finalizing takes the settings back.

### 3. Cutover Phase (Automated)

**Triggered by:** Changing the `production_cluster` parameter

```bash
crm_resource --resource migration-forward \
  --set-parameter production_cluster \
  --parameter-value postgres-clone-18
```

**What the agent does:**

0. Waits until the new production cluster is stable and no more than `lag_threshold` KB are left to synchronize (up to
   `stability_timeout`; a table that is still being copied counts with its size), fills the materialized views, creates
   the replication slots of the new direction, stops schema changes and lets the last new tables finish, while writes
   go on
1. Sets the old production read-only, waits until new sessions really are, and ends the open client sessions over TCP;
   their open transactions roll back, so no commit is acknowledged after this point. The migration user is exempted
   (`ALTER ROLE ... SET default_transaction_read_only = off`)
2. Waits until everything up to that point has arrived; what is left can only get smaller now
3. Sets the sequences
4. Turns the mirror around, all databases in parallel, without copying data
5. Gives the production address to the new production and the other address to the old one, and waits until each
   answers from the right side
6. Sets the old production read-write again (it is now the subscriber)
7. Records the new production in the cluster property `migration-production-cluster`

**Interrupted or failed cutover (v2.2.0).** The property `migration-cutover` (`<from>:<to>:<phase>`) holds the state,
so any node can go on after a crash. Phase `prepare` (steps 0b to 4) is rolled back, phase `switch` (from step 5) is
completed. A cutover that failed is not repeated (`migration-cutover-failed`): set `production_cluster` back to the
current production, wait for one monitor, then request it again. If the recorded production and the location of the
production address disagree, the resource refuses to start and says so.

Any failure before step 5 sets the old production read-write again and leaves the VIP where it was. Clients
see "cannot execute ... in a read-only transaction" errors and one refused connection during the window, never
an acknowledgement that is later lost. Lab (two databases, four writers through the VIP): 3.5 to 7.5 s without an
acknowledged write, no acknowledged row lost. When the node that runs the cutover fails, fencing is added (19 s). The databases are handled in parallel.

### 4. Failback Option (v2.0)

Can switch production back to source cluster at any time:
```bash
crm_resource --resource migration-forward \
  --set-parameter production_cluster \
  --parameter-value postgres-clone
```

### 5. Finalization (When Ready)

When confident the migration is complete:
```bash
# Mark for cleanup
crm_resource --resource migration-forward \
  --set-parameter finalize_replication \
  --parameter-value true

# Stop resource (triggers cleanup)
crm resource stop migration-forward
```

This works from any state, also when the resource has failed or is stopped: then start it with
`finalize_replication=true`; it removes everything and does nothing afterwards.

**Afterwards, check the `vip` parameter of both pgtwin resources.** The cutover has exchanged the two addresses. pgtwin
(1.8.9 or later) ignores the address when no node of its own cluster is behind it and finds the primary through
`node_list`; set `vip` to the address the cluster has now. Older versions tried to rebuild a returning node from the
other cluster.

## Installation

```bash
# Copy agent to OCF directory (all cluster nodes)
# Copy to a new file and rename it: a monitor running while the file is overwritten in place
# reads a half-written agent and fails hard (Pacemaker then moves the primary)
sudo install -m 755 pgtwin-migrate /usr/lib/ocf/resource.d/heartbeat/pgtwin-migrate.new && sudo mv /usr/lib/ocf/resource.d/heartbeat/pgtwin-migrate.new /usr/lib/ocf/resource.d/heartbeat/pgtwin-migrate

# Copy setup wizard (admin workstation or one cluster node)
sudo cp pgtwin-migrate-setup /usr/local/bin/
sudo chmod 755 /usr/local/bin/pgtwin-migrate-setup
```

## Quick Start (v2.0)

### Option A: Interactive Setup (Recommended)

```bash
# Step 1: Run setup wizard
./pgtwin-migrate-setup

# Wizard will ask for:
# - Source and target cluster names
# - VIP resource names
# - Migration user credentials
# - Which databases to migrate (or auto-discover)

# Generates:
#   migration-forward.conf  - Configuration file
#   migration-forward.crm   - Pacemaker configuration

# Step 2: Apply configuration
crm configure load update migration-forward.crm

# Step 3: Start migration
crm resource start migration-forward
```

### Option B: Manual Configuration

```bash
# Configure cluster resource (v2.0 parameters)
crm configure primitive migration-forward ocf:heartbeat:pgtwin-migrate \
    params \
        source_cluster="postgres-clone" \
        target_cluster="postgres-clone-18" \
        production_cluster="postgres-clone" \
        production_vip_resource="postgres-vip" \
        target_vip_resource="postgres-vip-18" \
        source_replication_vip="192.168.60.10" \
        target_replication_vip="192.168.60.20" \
        source_pgpassfile="/var/lib/pgsql/.pgpass" \
        target_pgpassfile="/var/lib/pgsql/.pgpass" \
        migration_dbuser="pgmigrate" \
    op start timeout=300s \
    op stop timeout=120s \
    op monitor interval=30s timeout=60s \
    meta \
        target-role=Stopped \
        migration-threshold=3 \
        failure-timeout=300s
```

The `op monitor` line is required: the monitor checks the mirror and starts a requested cutover. Without it a
change of `production_cluster` only restarts the resource and nothing else happens (lab 2026-11-16).

`production_vip_resource` and `target_vip_resource` must both already exist
as Pacemaker `IPaddr2` primitives before starting the migration resource,
each colocated with its own cluster's Promoted role (see
[Preparing the clusters](#preparing-the-clusters)). Cutover works by swapping the two resources' `ip=`
values, not by moving either resource - without that colocation the IP swap
still happens but the resource carrying the production address can end up
running on an arbitrary node instead of the actual new primary.

`source_replication_vip`/`target_replication_vip` are plain IP addresses
(not resource names) and `source_pgpassfile`/`target_pgpassfile` are not
auto-discovered from the corresponding `pgtwin` primitive despite the
`ocf-tester`-visible parameter descriptions suggesting otherwise - set them
explicitly. Authentication uses `.pgpass` (matching the main `pgtwin` RA),
there is no `migration_dbpassword` parameter.

## Usage (v2.0)

### Start Migration

```bash
# Start forward replication (databases discovered automatically)
crm resource start migration-forward

# Monitor progress
crm_attribute -G -n migration-state -q
journalctl -u pacemaker -f | grep migration-forward
```

### Trigger Cutover

```bash
# Switch production to target cluster
crm_resource --resource migration-forward \
  --set-parameter production_cluster \
  --parameter-value postgres-clone-18

# Monitor cutover progress (completes in seconds)
journalctl -u pacemaker -f | grep -i cutover
```

### Failback (if needed)

```bash
# Switch production back to source cluster
crm_resource --resource migration-forward \
  --set-parameter production_cluster \
  --parameter-value postgres-clone
```

### Finalize Migration

```bash
# When confident, mark for cleanup
crm_resource --resource migration-forward \
  --set-parameter finalize_replication \
  --parameter-value true

# Stop resource (triggers cleanup)
crm resource stop migration-forward
```

### Verify Migration

```bash
# Check current state
crm_attribute -G -n migration-state -q

# Check replication on target
ssh root@<target-primary> "sudo -u postgres psql -x -c \
  'SELECT * FROM pg_stat_subscription;'"

# Test DDL replication
ssh root@<target-primary> "sudo -u postgres psql -c \
  'CREATE TABLE migration_test (id INT PRIMARY KEY);'"

ssh root@<source-primary> "sudo -u postgres psql -c \
  '\\d migration_test'"  # Should exist (reverse replication)
```

## Configuration Parameters

### Required

| Parameter | Description | Example |
|-----------|-------------|---------|
| `source_cluster` | Source cluster resource name | `postgres-clone` |
| `target_cluster` | Target cluster resource name | `postgres-clone-18` |
| `production_cluster` | Which cluster is production (v2.0) | `postgres-clone` |
| `production_vip_resource` | Production VIP resource name - must already exist as an `IPaddr2` primitive colocated with `source_cluster`'s Promoted role | `postgres-vip` |
| `target_vip_resource` | The VIP resource that gets swapped with `production_vip_resource` during cutover - must already exist as an `IPaddr2` primitive colocated with `target_cluster`'s Promoted role | `postgres-vip-18` |
| `source_replication_vip` | IP address (not a resource name) used to reach the source cluster's primary for logical replication | `192.168.60.10` |
| `target_replication_vip` | IP address (not a resource name) used to reach the target cluster's primary for logical replication | `192.168.60.20` |
| `source_pgpassfile` | Path to the `.pgpass` file to use against the source cluster - not auto-discovered, must be set explicitly | `/var/lib/pgsql/.pgpass` |
| `target_pgpassfile` | Path to the `.pgpass` file to use against the target cluster - not auto-discovered, must be set explicitly | `/var/lib/pgsql/.pgpass` |

### Optional

| Parameter | Default | Description |
|-----------|---------|-------------|
| `accept_unmirrored` | `false` | Start although unlogged tables or large objects are not mirrored |
| `databases` | (auto-discover) | Comma-separated list of databases. If not set, discovers from production cluster. |
| `migration_dbuser` | `pgmigrate` | Migration user for logical replication. Authenticates via `.pgpass` - there is no `migration_dbpassword` parameter. |
| `pgport` | `5432` | PostgreSQL port |
| `source_node_role` | `Promoted` | Source node to use: "Promoted" or "Unpromoted" |
| `finalize_replication` | `false` | When true, stop (or start) cleans up all replication infrastructure |
| `lag_threshold` | `1024` | KB left to synchronize up to which a cutover starts and the mirror is kept ready for a failover |
| `stability_timeout` | `300` | Seconds to wait for cluster stability before cutover |

### v2.0 Parameter Changes

| Change | Parameter | Notes |
|--------|-----------|-------|
| **NEW** | `production_cluster` | Which cluster should be production. Changing triggers cutover. |
| **NEW** | `finalize_replication` | When true, stop cleans up all replication infrastructure. |
| **NEW** | `stability_timeout` | Seconds to wait for cluster stability before cutover. |
| **REMOVED** | `cutover_ready` | Replaced by `production_cluster` |
| **CHANGED** | `databases` | Now optional - auto-discovers if not specified |

## Version History

- **v2.4.0** (pgtwin 1.8.9) - the mirror survives a failover of either pair (PostgreSQL 17+), finalize from any state
- **v2.3.0** (pgtwin 1.8.9) - whole schema copied, sequences, schema changes carried over through the mirror, checks before
  the start, shorter cutover
- **v2.2.0** (pgtwin 1.8.9) - cutover state in the CIB, interrupted cutovers are completed or rolled back
- **v2.1.0** (2026-11-16, pgtwin 1.8.4) - **EXPERIMENTAL**, review requested
  - Cutover: no acknowledged commit lost (read-only that works, sync check on the publisher's slots, no copy
    for a direction created by a cutover, slots checked before the VIP swap); write window about 11 s
  - A missing slot or subscription is reported ("Mirror incomplete"), not recreated at the current position
  - No automatic stop after a cutover; the monitor checks the active direction
  - Sanity checks on start, `validate-all` and before every cutover: both clusters are pgtwin clones with
    `node_list` naming their own two nodes, no overlap, each clone runs only on its list; pgtwin 1.8.4 or newer;
    `resource-discovery=never` protection for every node outside a clone's `node_list`; a warning when corosync
    has more than two votes and `no-quorum-policy` is not `ignore`
- **v2.0.0** (2026-01-19) - **EXPERIMENTAL** Major redesign
  - Bidirectional failover with `production_cluster` parameter
  - Dynamic database discovery (no explicit `databases` parameter needed)
  - Direction-aware start function
  - New database auto-setup in monitor
  - Delete/create approach for cutover (no stale subscriptions)
- **v1.0.8** (2026-01-10) - Multi-database migration support
- **v1.0.7** (2026-01-07) - Auto-stop, quiesce-based reverse slots
- **v1.0.6** (2026-01-02) - Self-healing + cluster attribute fix
- **v1.0.5** (2026-01-02) - Cutover window optimization
- **v1.0.4** (2026-01-02) - Bidirectional DDL replication
- **v1.0.3** (2026-01-02) - Completion detection + reliability
- **v1.0.2** (2025-12-30) - Production cutover validation
- **v1.0.1** (2025-12-29) - Log retention enhancements
- **v1.0.0** (2025-12-28) - Initial release

## Documentation

- [PGTWIN_CONCEPTS.md](PGTWIN_CONCEPTS.md) - conceptual overview of pgtwin and pgtwin-migrate
- [doc/FEATURE_MULTI_DATABASE_MIGRATION_v1.0.8.md](doc/FEATURE_MULTI_DATABASE_MIGRATION_v1.0.8.md) - multi-database migration
- [doc/BUGFIX_AUTO_STOP_TIMING_v1.0.7.md](doc/BUGFIX_AUTO_STOP_TIMING_v1.0.7.md) - auto-stop timing
- [doc/STATE_MATRIX.md](doc/STATE_MATRIX.md) - cluster states, including four nodes with a logical subscriber (section 7)

## Requirements

- Two pgtwin-managed PostgreSQL clusters (source and target) in one Pacemaker cluster, both healthy.
- **PostgreSQL 17 or later on both clusters**, the same or different major versions. Failover slots exist only from
  17 on: with an older version on either side the mirror is lost with every failover, and that is not tested.
- pgtwin 1.8.9 or later on every node.
- `pgtwin-migrate` installed on every node of both clusters.

The steps below are what the 2026-11 lab setup (PG17 pair pg1/pg2, PG18 pair pg3/pg4) needed.

## Preparing the clusters

### 1. Add the target nodes to the existing cluster

Before the new nodes join, keep each pair's resources off the other pair, and stop Pacemaker from even probing
them there. Without `resource-discovery=never`, a probe of the PG17 resource on a PG18 node finds a running
PostgreSQL and can trigger recovery actions against the wrong cluster:

```bash
crm configure location postgres-avoid-pg3 postgres-clone resource-discovery=never -inf: pg3
crm configure location postgres-avoid-pg4 postgres-clone resource-discovery=never -inf: pg4
crm configure location vip-avoid-pg3 vip resource-discovery=never -inf: pg3
crm configure location vip-avoid-pg4 vip resource-discovery=never -inf: pg4
```

Extend the fence devices (host map or host list) to the new nodes. A clone meant for every node, such as a ping
clone, must not keep `clone-max=2`.

Then join each new node with `crm cluster join -c <existing node>`. crmsh changes cluster properties on join:

| Property | Before | After join | Action |
|----------|--------|------------|--------|
| `no-quorum-policy` | `ignore` | deleted | set again after the last join |
| `priority-fencing-delay` | e.g. `5` | `0` | set again |
| `rsc_defaults priority` | e.g. `1` | `0` | set again |
| `fencing-timeout` | e.g. `30` | recalculated (69 in the lab) | check the value |
| corosync `two_node` | `1` | off (4 votes, quorum 3) | expected |

```bash
crm configure property no-quorum-policy=ignore priority-fencing-delay=5
crm configure rsc_defaults priority=1
```

**Both** pgtwin clones need `node_list` with the two nodes of their own pair (`node_list="pg1 pg2"` on the
source, `node_list="pg3 pg4"` on the target) **before the third node joins**. From pgtwin 1.8.4 on, a clone
without `node_list` refuses to start in a cluster of more than two nodes, and its monitor logs an error. Before
1.8.4, pgtwin took the first other node of the whole cluster as its peer, which in the lab made a PG18 node
record a PG17 node and promote without checking its own standby (481 acknowledged commits lost). Check:

```bash
crm configure show | grep -E '^primitive|node_list'
```

pgtwin-migrate 2.1.0 checks this, the probe protection below and the pgtwin version on start, on
`validate-all` and before every cutover, and refuses with the reason. To check before creating the resource:
`crm_resource -r migration-forward --validate`.

Create the target pgtwin clone with `node_list` set to the target nodes, and keep it and its VIP off the source
nodes the same way. The first standby start can run while the new primary is still promoting. It then fails with
"unable to discover primary" and is retried only after `failure-timeout`; a
`crm resource cleanup <target-clone>` after the promote shortens this.

### 2. `wal_level = logical`

The source needs `wal_level = logical`, and so does the target for the reverse direction after cutover. Put it
into `postgresql.custom.conf` on **both** nodes of each pair. `ALTER SYSTEM` on the primary only does not reach
the standby, which then runs with a different setting after the next switchover.

```ini
# postgresql.custom.conf, every node of both clusters
wal_level = logical
max_replication_slots = 10
max_wal_senders = 10
max_logical_replication_workers = 10
max_worker_processes = 20
```

Each database needs one logical replication worker on the receiving side, further subscriptions and the copying of
tables need more. The start refuses if there are too few and names the numbers.

`wal_level` needs a restart. Restart node by node: the standby first, then the old primary, so the standby
takes over in between. Do not use `crm resource restart` of the clone, which stops production:

```bash
crm node standby <standby-node>; crm node online <standby-node>   # wait until it streams again
crm node standby <primary-node>; crm node online <primary-node>   # the standby takes over
```

### 3. Migration user, `pg_hba.conf`, `.pgpass`

Create a superuser for the migration on both primaries. It creates publications, subscriptions and event
triggers:

```sql
CREATE ROLE pgmigrate WITH LOGIN SUPERUSER PASSWORD '...';
```

The cutover sets the old production read-only and exempts this user with
`ALTER ROLE pgmigrate SET default_transaction_read_only = off` (2.1.0 does this itself), so that it can drop the
old direction and create the new one there. Applications must not use this role: its sessions are neither
read-only nor ended during the cutover. Logical replication does not copy roles: create the application roles
on both clusters.

The agent connects to **every** migrated database, not only to `postgres`. Allow the user for all databases on
both nodes of each pair, then reload. `pg_hba.conf` is not replicated, and a node that becomes primary later
needs the line too:

```
host  all  pgmigrate  <node and VIP network>  scram-sha-256
```

`.pgpass` on every node, owned by postgres, mode 0600, with `*` as the database:

```
<source-replication-vip>:5432:*:pgmigrate:<password>
<target-replication-vip>:5432:*:pgmigrate:<password>
<each node address>:5432:*:pgmigrate:<password>
```

The target nodes also need their own `replicator` lines for pgtwin's physical replication (see QUICKSTART.md).

For the copying of slots, each standby also connects to the database `postgres` of its primary as `replicator` (the
same access pg_rewind needs): `host postgres replicator <network> scram-sha-256` in `pg_hba.conf`, and `*` or
`postgres` besides `replication` as database in `.pgpass`.

### 4. Replication VIPs

`source_replication_vip` and `target_replication_vip` are IP addresses that always point to the primary of their
own cluster. They must be separate from the production VIPs, because those are swapped at cutover:

```bash
crm configure primitive vip17-repl IPaddr2 params ip=192.168.122.22 cidr_netmask=24 op monitor interval=10s
crm configure colocation vip17-repl-with-primary inf: vip17-repl postgres-clone:Promoted
crm configure order vip17-repl-after-promote Mandatory: postgres-clone:promote vip17-repl:start
# the same for the target (vip18-repl with pg18-clone); keep each VIP off the other pair
```

Check both before starting the migration resource:

```bash
sudo -u postgres psql -h <source-replication-vip> -U pgmigrate -d postgres -c 'select version()'
sudo -u postgres psql -h <target-replication-vip> -U pgmigrate -d postgres -c 'select version()'
```

## Troubleshooting

### Migration won't start

```bash
# Check cluster state
crm_attribute -G -n migration-state -q

# If stale state exists
crm_attribute -D -n migration-state

# Verify clusters healthy
crm status

# Check for existing publications (v2.0 checks these)
ssh root@<source-primary> "sudo -u postgres psql -c \
  \"SELECT pubname FROM pg_publication WHERE pubname LIKE 'pgtwin_migrate_%';\""
```

### Mirror lost

"The mirror ... is incomplete and has to be set up again": a pair failed over while its standby was not ready for it
(property `migration-mirror-incomplete`). Production goes on normally. The other side may lack changes, so it is filled
again from scratch:

```bash
# 1. Remove what is left of the mirror
crm_resource -r migration-forward -p finalize_replication -v true
crm resource cleanup migration-forward
crm resource start migration-forward      # removes everything, then does nothing
crm resource stop migration-forward

# 2. On the primary that is NOT production: drop the migrated databases (check twice where you are)
crm_attribute -G -n migration-production-cluster -q
sudo -u postgres psql -c 'DROP DATABASE <database>'      # empty the database postgres instead of dropping it

# 3. Set it up again
crm_resource -r migration-forward -p finalize_replication -v false
crm resource start migration-forward
```

### Cutover fails

```bash
# Check logs
journalctl -u pacemaker -f | grep -i cutover

# Check current production_cluster value
crm_resource --resource migration-forward --get-parameter production_cluster

# Verify both clusters are healthy before cutover
crm status
```

### New database not being replicated

```bash
# Check if database exists on subscriber
ssh root@<target-primary> "sudo -u postgres psql -l"

# Check for missing publications (v2.0 auto-detects every 10th monitor cycle)
ssh root@<source-primary> "sudo -u postgres psql -c \
  \"SELECT pubname FROM pg_publication WHERE pubname LIKE 'pgtwin_migrate_%';\""

# Force re-check by restarting resource
crm resource restart migration-forward
```

### max_logical_replication_workers limit

```bash
# Check current setting
ssh root@<target-primary> "sudo -u postgres psql -c 'SHOW max_logical_replication_workers;'"

# Increase in postgresql.custom.conf (NOT postgresql.conf)
echo "max_logical_replication_workers = 10" >> /var/lib/pgsql/data/postgresql.custom.conf

# Restart PostgreSQL
crm resource restart postgres-clone-18
```

### Reverse replication not working

```bash
# Check reverse subscription on source
ssh root@<source-primary> "sudo -u postgres psql -x -c \
  'SELECT * FROM pg_stat_subscription;'"

# Schema changes: mode (queue: normal, copy: initial copy, block: refused) and the last ones carried over
ssh root@<production-primary> "sudo -u postgres psql -d <database> -c \
  'SELECT mode FROM pgtwin_migrate.state' -c 'SELECT at, tag, role, statement FROM pgtwin_migrate.ddl_queue ORDER BY at DESC LIMIT 5'"

# The mirror stands still (crm_mon -A shows pgtwin-mirror-stopped): the reason
ssh root@<other-primary> "grep -A3 ERROR /var/lib/pgsql/data/log/postgresql-*.log | tail"
```

## Known Limitations (v2.4)

- **A failover loses the mirror** if one side runs PostgreSQL 16 or older, during the initial copy or while the mirror
  catches up, and for some seconds after a start or cutover (`migration-failover` says "no"). It is detected and
  reported: [Mirror lost](#mirror-lost).
- **Roles are not copied.** The start names the missing ones. Create them on the target, for example from
  `pg_dumpall --roles-only` on the source (only those roles: the others, such as `replicator`, exist with their own
  passwords).
- **`pg_dump` must be at least as new as the server it reads.** A database that is created after the cutover is dumped
  from the new version, so the resource should then run on a node of that cluster.
- **`pg_bindir` is not in pgtwin's metadata**: `crm configure` rejects it; set it with
  `crm_resource --set-parameter` when the second cluster runs another PostgreSQL version.

1. **max_logical_replication_workers limit** - PostgreSQL default is 4 workers. For migrations with many databases, increase this setting in `postgresql.custom.conf`.

## Migration from v1.x

1. Complete any in-progress migrations
2. Stop and delete old migration resource
3. Deploy pgtwin-migrate v2.4
4. Use pgtwin-migrate-setup to generate new configuration
5. Test with non-production data first

**Breaking changes:**
- `cutover_ready` parameter removed - use `production_cluster` instead
- Cutover triggered by changing `production_cluster`, not setting a trigger attribute

## License

GPL-2.0-or-later

## Support

For issues and questions:
- GitHub: https://github.com/azouhr/pgtwin/issues

---

**pgtwin-migrate v2.4.0 (EXPERIMENTAL) - Pacemaker OCF agent for PostgreSQL cluster migrations via logical replication**
