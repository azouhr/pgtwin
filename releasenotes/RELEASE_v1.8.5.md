# pgtwin v1.8.5 Release Notes

**Release date:** 2026-12-07
**Type:** bug fix release; recommended for every installation whose PostgreSQL messages are not English, and for
every installation with `max_slot_wal_keep_size` set. Code contributed by dmkif (PR #20). pgtwin-migrate is
unchanged (2.1.0, experimental).

## Overview

| # | Problem in 1.8.4 | Impact |
|---|---|---|
| 1 | A standby whose WAL was removed on the primary was rebuilt only if the server log contained the English text "requested WAL segment ... has already been removed" | with `lc_messages=de_DE` (or any other language), or `log_destination=syslog`, the standby looped through monitor failures and restarts until Pacemaker banned it; PGDATA had to be emptied by hand |
| 2 | A replication slot invalidated by `max_slot_wal_keep_size` (`wal_status = 'lost'`) was reused | every rebuild failed on it (`pg_basebackup -S`: "can no longer access replication slot"), the backup was restored and the next start tried again |

## 1. Removed WAL is decided from state, not from the log text

pgtwin now compares the position the standby's walreceiver asks the primary for with the oldest WAL segment in
the primary's `pg_wal`:

- running standby: the greater of `pg_last_wal_receive_lsn()` and `pg_last_wal_replay_lsn()` (replay can lag
  behind receive by segments; recovery asks the primary only after the received WAL);
- stopped standby: the end of the valid local WAL after the redo point, read with `pg_waldump`;
- the primary's `pg_wal` is listed with `pg_ls_dir('pg_wal', true, false)` as the replication user. The grant is
  already part of QUICKSTART 1.6.1 (pg_rewind needs it); without it pgtwin logs the missing `GRANT` and falls back
  to the log scan.

The check runs in the start path and in the standby monitor (after `replication_failure_threshold` cycles). It
works with any message language and log destination, and also while the primary still runs an older pgtwin
(the update case). When it cannot decide (a `restore_command` is set, the primary is unreachable, no grant), the
log scan runs as before; the log scans now also read journald when `log_destination` includes `syslog`.

## 2. English messages

pgtwin exports `LC_MESSAGES=C` for its tools (an `LC_ALL` moves to `LANG`) and starts PostgreSQL with
`-c lc_messages=C`: `pg_rewind` ("no rewind required"), `pg_controldata` and the invalid-WAL scan match text.
Container mode passes `LC_MESSAGES=C` into `podman exec`.

**This changes what clients see.** The server log is English, and every session gets English error messages
unless it sets its own: `ALTER DATABASE ... SET lc_messages`, `ALTER ROLE ... SET lc_messages` and
`SET lc_messages` rank above the command line and still apply. Applications that show database errors to users
see English text after the update.

## 3. Invalidated replication slot

Before it creates the slot, pgtwin drops an inactive slot with `wal_status = 'lost'` and creates it again with
WAL reserved. The basebackup path uses the same helper as the start path.

## Tests

Lab, two nodes, PostgreSQL 17, `lc_messages = 'de_DE.UTF-8'`, `max_slot_wal_keep_size = 64MB`:

| run | result |
|---|---|
| 1.8.4, standby down, slot lost | German "WAL-Segment ... wurde schon entfernt", monitor failures and restarts, no rebuild (bug reproduced) |
| 1.8.5 on the stuck standby, primary still 1.8.4 and German | gap found, lost slot replaced, basebackup, sync standby 2 min 16 s after the agent swap |
| 1.8.5 on both, same scenario | rebuilt, sync 59 s after `crm node online` |
| replay paused (lag of several segments), replication rejected in `pg_hba.conf` | no "removed" verdict, no needless rebuild (an earlier draft that used the replay position rebuilt here) |

dmkif's Podman harness (`test/wal-removed-repro`, PostgreSQL 18, German, syslog, missing grant, invalidated
slot) and two-node lab (rolling upgrade and two hard failovers with a writer, 0 acknowledged commits lost) are
described in PR #20. `test/wal-removed-repro/unit.sh`: 13/13. Not tested: container mode (`pg_waldump` is called
from `pg_bindir` on the host; when it is missing the check is undecided and the log scan runs).

## Upgrade notes

- **Check `GRANT EXECUTE ON FUNCTION pg_ls_dir(text, boolean, boolean) TO replicator;`** on the primary
  (QUICKSTART 1.6.1). Without it the new check logs the missing grant and pgtwin relies on the log text as before.
- **Error messages to clients become English** after PostgreSQL is restarted by the new agent. Set
  `lc_messages` per database or role if applications need another language.
- Replace agents by copy + rename (`install -m 755 pgtwin pgtwin.new && mv pgtwin.new pgtwin`); `make install`
  and RPM updates are safe. The update works in any order: a 1.8.5 standby also detects removed WAL next to a
  1.8.4 primary.
- `fence_pgtwin`: only its version string changed.

## Packaging

- `pgtwin.spec` in git follows the spec used on OBS (`pgtwin` and `pgtwin-doc`).
- **The RPM now contains `pgtwin-container-lib.sh`** (`/usr/lib/ocf/lib/heartbeat/`). No package had it before;
  container mode needed a manual copy. An existing manual copy is replaced by the package.
- The doc package takes all `*.md`, so a new file in `doc/` no longer breaks the build.
- `make tarball` (local builds) creates `pgtwin-<version>.tar.xz` with `git archive HEAD`.
  `make install` also installs `pgtwin-migrate`, `fence_pgtwin` and the container library.

## Documentation

- README: removed-WAL rebuild decided from state, English messages including client messages, troubleshooting.
- QUICKSTART: "Choosing the fence device"; production checklist (independent corosync rings, ring tests, alerts);
  `pg_ls_dir` also for the removed-WAL check; logging note on `lc_messages=C`.
- QUICKSTART_DUAL_RING_HA: fencing from outside the node, watchdog paragraph, missing `pg_read_all_stats` grant.
