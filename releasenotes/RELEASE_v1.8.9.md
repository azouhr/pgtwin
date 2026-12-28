# pgtwin v1.8.9 Release Notes

**Release date:** 2026-12-28
**Type:** bug fixes in pgtwin, large update of pgtwin-migrate (2.4.0, still experimental). Recommended for every
installation with logical replication, required for pgtwin-migrate 2.4.0.

## Overview

| # | Problem in 1.8.8 | Now |
|---|---|---|
| 1 | After a pgtwin-migrate cutover a returning node looked for its primary in the **other** cluster and tried to rebuild itself from there | only nodes of its own cluster count |
| 2 | Logical subscribers were taken for standbys: commits waited for a standby that was already stopped | only standbys count |
| 3 | `synchronous_standby_names` was `'*'` for some seconds after the start of a standby, or when a standby streamed under an unexpected name: a subscriber could confirm commits | always the name of the standby |
| 4 | A planned move with logical subscribers took 30 s longer | they are not waited for |
| 5 | Taking the standby out of service blocked writes while it wrote its changed pages | written beforehand |
| 6 | pgtwin-migrate: incomplete schema, no sequences, schema changes stopped the mirror | carried over |
| 7 | pgtwin-migrate: a cutover that was interrupted left both clusters in a wrong state | completed or rolled back |
| 8 | pgtwin-migrate: a failover of the production pair lost the mirror | the mirror goes on (PostgreSQL 17+) |

Without logical replication, only 5 and the unexpected name in 3 make a difference.

## pgtwin-migrate 2.4.0 (experimental)

**Requires PostgreSQL 17 or later on both clusters.**

Migration from one major version to the next (or between two installations) with an interruption of seconds. Lab, PG17
and PG18, four writers, no acknowledged row missing, schema and data identical afterwards:

| | Writes interrupted |
|---|---|
| Cutover | 3.5 to 7.5 s (cutover job killed: up to 9.3 s; its node reset: 19.4 s) |
| Production primary crashes while the mirror runs | 18 to 29 s |
| Production pair moved to its standby | 12 to 14 s |
| Crash or move of the receiving pair | not |

Schema changes work while the two sides synchronize and are refused during the cutover. A cutover does not need a
completed initial copy, only little left to synchronize (`lag_threshold`). Details, limits and the preparation of the
clusters: `README-pgtwin-migrate.md`.

## Upgrade

- pgtwin: replace the agent on all nodes (copy and rename, not in place) and synchronize the disk. No restart, no change
  of the configuration.
- pgtwin-migrate: finalize a mirror of an older version first, install both agents, set it up again. It needs pgtwin
  1.8.9 on all nodes and enough workers (`max_logical_replication_workers`, `max_worker_processes`; the start names the
  numbers).
- After a finished migration set the `vip` parameter of both pgtwin resources to the address each cluster has now.
