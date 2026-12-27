# pgtwin v1.8.8 Release Notes

**Release date:** 2026-12-27
**Type:** security and bug fix release with new features; recommended for every installation. With contributions by dmkif
(PR #22, PR #23, branch `fix/promote-fenced-survivor`). pgtwin-migrate 2.1.3 (experimental) contains only the security
fix.

## Overview

| # | Problem in 1.8.7 | Now |
|---|---|---|
| 1 | A standby could be promoted with old data after only its cluster had been restarted: **acknowledged commits lost** | it waits for the other node or for the operator |
| 2 | No primary at all after the old one was fenced and stayed away (two causes) | the survivor is promoted |
| 3 | A former primary that came back right after a failover could stay out for 5 minutes | rejoins at once with pg_rewind |
| 4 | After a split brain the commits of the losing primary were dropped without a trace | they are kept (`preserve_diverged`) |
| 5 | A planned switchover took about 30 s | about 8 s |
| 6 | Every monitor run asked cluster and database many times | asked once; about 40 % less CPU on the primary |
| 7 | `synchronous_commit=remote_write` was reported as OK | warning, `on` is recommended |
| 8 | **Security:** the PostgreSQL user, and so any database superuser, could run commands as root | closed (section 5) |
| 9 | `fence_pgtwin` confirmed a node as dead whose address it could not resolve, or if `ping` did not work | refuses |
| 10 | A replication slot above 500 MB was dropped whatever the configured limit, and the standby rebuilt | the limit counts |

An unplanned failover (crash of the primary) is **not** faster: 15-20 s in the lab, as before. Most of that is detecting
the failure and fencing.

## 1. Promotion with old data

A lone standby may be promoted if it has followed the primary as a healthy standby. That was remembered until the next
reboot. If only the cluster was stopped on the standby (`crm cluster stop`, no reboot), the primary went on alone and
then failed for good, the standby was promoted on its next start. In the lab 50 of 70 acknowledged rows were lost, also
after the old primary had come back. The memory now ends with the run of Pacemaker on that node.

After such a restart the standby logs "This node is alone ..." until the other node is back. If that node is lost for
good, the operator decides: "Choosing the primary by hand" in QUICKSTART.md.

## 2. No primary after a confirmed fence

- A standby with a leftover `synchronous_standby_names` (a former primary that rejoined without pg_rewind) refused the
  promotion.
- A standby that lost replication a few seconds before the primary left the cluster stayed ineligible.

Both cases ended without any primary. Now, in the lab: promoted after 14 s and 24 s, no acknowledged rows lost.

## 3. Rows kept after a split brain (`preserve_diverged`, default `true`)

A primary that starts to acknowledge commits without its standby records this in `/var/lib/pgtwin` (root only). If it
later has to follow another primary, its commits after the split are counted and the data directory is copied to
`<PGDATA>.diverged.<time>` before the rewind. The log says `SPLIT BRAIN`, the node attribute `pgtwin-diverged-commits`
holds the number. How to read the copy: "Rows kept after a split brain" in QUICKSTART.md.

- Only the WAL is kept if the data directory is larger than `preserve_diverged_limit_mb` (4096), with less than twice its
  size free, if the copy needs more than a third of the operation's timeout, with tablespaces, or if `pg_wal` is a link.
- pgtwin never deletes these copies. They contain all data: remove them after use.

## 4. Planned switchover

The old primary records its clean shutdown, and the new one promotes without the full checks if it has received
everything up to there. In all other cases the full checks run. Long-lived client connections need a TCP keepalive, or
they can hang after a switchover: "Client connections: set a keepalive" in QUICKSTART.md.

Clear a `crm resource move` only once the VIP runs on the new node.

## 5. Security

- The background shell of pg_basebackup runs as root and contained the user and host from `.pgpass` as part of its code.
  That file belongs to the PostgreSQL user. The values are now passed as variables.
- Numbers from state files next to PGDATA went into shell arithmetic unchecked. Bash runs command substitutions hidden in
  such a value. Only digits are accepted now, also in three queries of pgtwin-migrate.

`test/test-outside-values.sh` checks both, and the new refusals of `fence_pgtwin`.

## 6. Other distributions

PostgreSQL tools are always taken from `pg_bindir`, `.pgpass` from the home of the PostgreSQL user, and `bc` is no longer
needed. Tested on openSUSE only.

Repeated code in the agent was moved into functions (all queries, the standby configuration, `pg_controldata`, container
mode). This showed a few more errors, among them: the divergence checks were skipped without a message if
`pg_controldata` is not in `PATH`, and `container_mode=yes` worked only in part. List: CHANGELOG.md.

## 7. Lab tests (PG17 pair in a four-node cluster, bare metal, SELinux enforcing)

| Test | Result |
|---|---|
| Planned switchover, 6 moves with the last three builds | 7.5 to 7.7 s (4), 8.7 s and 10.6 s until new connections worked; no acknowledged rows lost |
| PostgreSQL killed on the primary | 15.5 s, no rows lost |
| Primary reset (power) | 20.4 s, no rows lost, back in sync 56 s after the reset |
| Rolling update from 1.8.7, moves with mixed versions in both directions | no rows lost; 20 to 30 s, fast only when both nodes have 1.8.8 |
| Only the cluster restarted on the standby, primary then lost | not promoted; 70 of 70 rows after the primary returned (1.8.7: 20 of 70) |
| Fenced primary stays away (two cases) | promoted after 14 s and 24 s (1.8.7: never) |
| Former primary with commits of its own (crashed once, stopped cleanly twice) | all 70 rows in the kept copy |
| Forced rebuild with pg_basebackup | standby in sync again |
| `test-pgtwin-ha-suite.sh` | 12 of 12 |
| Unit tests (`test/test-*.sh`) | pass |

Container mode was only tried on a single node outside the cluster (start, monitor, promote, demote, stop).

Not tested: container mode as a pair, pgtwin-migrate with this version, a network partition of the running pair with
`preserve_diverged` (dmkif tested that with the version of the pull request).

## Upgrade notes

- Update the standby first, then move the primary, then update the other node. Mixed versions work, with slow moves.
- `preserve_diverged` is on by default and can use disk space next to PGDATA after a split brain.
- `synchronous_commit=remote_write` now gives a warning at every start: set it to `on`.
- New dependency `iproute2` (`ss`, `ip`).
- Replace agents by copy + rename (`install -m 755 pgtwin pgtwin.new && mv pgtwin.new pgtwin`); `make install` and RPM
  updates are safe.
- `fence_pgtwin`: check that every address in `extra_addresses` and the corosync node list resolves on both nodes, best
  with `/etc/hosts`. Names that depend on a DNS server can block the confirmation when that server is gone.
- **Other home than `/var/lib/pgsql`:** `.pgpass` is now used from, or copied to, the home of the PostgreSQL user.
