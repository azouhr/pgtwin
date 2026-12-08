# pgtwin v1.8.7 Release Notes

**Release date:** 2026-12-08
**Type:** security release; recommended for every installation. Container mode works again (contributed by
dmkif, PR #21). pgtwin-migrate 2.1.2 (experimental) fixes a root code execution.

## Overview

| # | Problem in 1.8.6 | Impact |
|---|---|---|
| 1 | Root followed symbolic links in directories of the PostgreSQL user when writing, `chown`ing and `chmod`ing the agent's files | the PostgreSQL user could get ownership of any file or empty directory (e.g. `/etc/sudoers.d`), overwrite or create files as root: root access |
| 2 | Old PGDATA backups were removed with `ls ... \| xargs rm -rf` | a directory name with a blank made root remove another path |
| 3 | The PID in the pg_basebackup pid file (owned by the PostgreSQL user) was killed with `kill -9` | root killed any process the PostgreSQL user named |
| 4 | pgtwin-migrate sourced its cutover state file as root from the PostgreSQL user's home | anything that user wrote there ran as root |
| 5 | Container mode did not work since 1.6.7, and the container library changed bare-metal nodes since 1.8.5 | see section 4 |

Items 1-4 need the rights of the operating system user `postgres`. Any database superuser has them
(`COPY ... TO PROGRAM` runs shell commands as that user), as does code in an untrusted language or extension. In
1.8.6 and before, a database superuser could therefore become root on the node.

## 1. Files in directories of the PostgreSQL user

PGDATA, its parent (`/var/lib/pgsql`, where the agent keeps its `.pgtwin_*` state files) and the PostgreSQL
user's home belong to that user. Root must treat everything there as possibly replaced. The kernel's
`protected_symlinks` does not help here: it only covers sticky world-writable directories like `/tmp`.

Rules in pgtwin 1.8.7:

- At the start of every agent run, symbolic links named `.pgtwin_*` in the state directory are removed and
  logged: `Removed symbolic link ... -> ...: pgtwin does not write through links in directories of postgres`.
  No such link is ever created by pgtwin.
- Files are written with `pgtwin_write` / `pgtwin_append`. A link or other non-regular file at the path is moved
  out of the way first; the write opens with `O_NOFOLLOW|O_NONBLOCK` (`dd`), so a link planted in between makes
  the write fail instead of following it.
- Files whose content decides about a kill or a restore (pg_basebackup pid and rc files) are read with
  `O_NOFOLLOW`, and the values must be numbers.
- Ownership changes use `chown -h` (a link itself, never its target). Mode changes run as the PostgreSQL user,
  which can only change its own files.
- **PGDATA as a symbolic link** (an admin's link to another disk) is still supported, but pgtwin no longer
  changes ownership through it: the target must already belong to the PostgreSQL user. Otherwise the start
  fails with the `chown` command to run as root.
- Old backups are removed with `find ... -exec rm -rf -- {} +`. Only directories `<PGDATA>.backup.<digits>` of
  the PostgreSQL user that contain a `PG_VERSION` are restored after a failed rebuild.
- A pg_basebackup PID is killed on timeout only if `/proc/<pid>/cmdline` is a pg_basebackup process.
- Renames use `mv -T`, never into a directory a path may point to.
- The `.pgpass` copy (`pgpassfile` outside the home) never writes through a link, and does not follow a link as
  its source if the source lies in a directory of the PostgreSQL user.
- pg_ctl output and the version checks before pg_basebackup no longer use files in the state directory.

Hard links are covered by the kernel (`fs.protected_hardlinks=1`, the default on openSUSE and SLES).

## 2. pgtwin-migrate 2.1.2

Migration and cutover state files and cutover logs moved from the PostgreSQL user's home to the root-only
directory `/var/lib/pgtwin-migrate` (mode 0700):

| Before (`~postgres`) | Now (`/var/lib/pgtwin-migrate`) |
|---|---|
| `.cutover_in_progress_<resource>` | `cutover_in_progress_<resource>` |
| `.cutover-<time>.log`, `.cutover.log` | `cutover-<time>.log`, `cutover.log` |
| `.migration_state_<db>`, `.migration_databases_baseline` | `migration_state_<db>`, `migration_databases_baseline` |

## 3. Lab tests (PG17 pair, SELinux enforcing, bare metal, with the new container library installed)

The PostgreSQL user planted links to a root-only file at every state file, plus backup directories with
crafted names, a fake newest backup and a link named like a backup:

| Test | Result |
|---|---|
| Standby restart with links at the start log and log snapshot | links removed and logged, start log a regular file of postgres, root file unchanged, sync standby |
| Forced rebuild (pg_basebackup) with links at the pid, log, rc and marker files, `data.backup.0 victimdir`, `data.backup.9999999999` (empty), `data.backup.5 -> /root` | all links removed at the start of the run, rebuild succeeded, only the real backup kept, crafted names and the link removed, `/root/victimdir`, `/victimdir` and the agent's working directory untouched |
| PGDATA replaced by a link to an empty root directory | start refused with the `chown` command, the directory stays root's |
| Crash of the primary (`virsh destroy`) | peer promoted, the old primary rejoined with pg_rewind, sync standby 63 s after the crash, no temp directory or `/tmp` file left |
| `make test`, `test/test-*.sh`, `wal-removed-repro/unit.sh` | pass (13/13); `test-pgtwin-ha-suite.sh` needs a live cluster |

The same lab with the 1.8.6-plus-partial-fix build showed why reads matter too: following links at the
pg_basebackup files, it read the root file as exit code and "restored" a planted empty directory as PGDATA (the
node then rebuilt itself). 1.8.7 removes such links before anything reads them.

Not tested here: pgtwin-migrate cutover with the new paths; container mode (tested by dmkif, see section 4).

## 4. Container mode (dmkif, PR #21)

Container mode had not worked since 1.6.7: the agent started PostgreSQL on the host while the monitor looked into
the container. Since 1.8.5 the packaged library also replaced `pg_ctl`, `psql` and other commands with shell
functions on bare-metal nodes. Now:

- every PostgreSQL command of the agent runs in the container (`nsenter`, as the host's PostgreSQL user; about
  20 ms per command instead of 0.3-0.5 s with `podman exec`);
- Podman only; the user is mapped with `--user`, `--passwd-entry`, `--group-entry`; no relabelling of PGDATA
  (`--security-opt label=disable`); the parent of PGDATA and `/run/postgresql` are mounted;
- `pg_major_version` is required in container mode; without `container_image` the image is
  `registry.opensuse.org/opensuse/postgres:<pg_major_version>`;
- the container is created again when its settings or the image change, only while PostgreSQL is stopped;
- on bare-metal nodes the library only defines `pgtwin_*` functions.

Details: CHANGELOG and QUICKSTART 2.6.2.

## Upgrade notes

- **PGDATA as a symbolic link:** make sure the link's target belongs to the PostgreSQL user
  (`chown postgres: <target>`); pgtwin no longer does it through the link.
- **pgtwin-migrate:** do not update during a running cutover (the state file location changed). Old files
  `~postgres/.cutover*`, `~postgres/.migration_state_*` and `~postgres/.migration_databases_baseline` can be
  deleted after the update; a running migration creates its baseline again in the new place.
- **Container mode:** Podman and `nsenter` (util-linux) required, `pg_major_version` required. On SELinux, a
  PGDATA used by container mode of 1.6.5-1.8.6 may carry `container_file_t`: `restorecon -RF <parent of PGDATA>`
  (the agent logs this when a start fails).
- If the log shows `Removed symbolic link ...` after the update, someone with the rights of the PostgreSQL user
  placed it: check that account.
- Replace agents by copy + rename (`install -m 755 pgtwin pgtwin.new && mv pgtwin.new pgtwin`); `make install`
  and RPM updates are safe. The update works in any order.
- `fence_pgtwin`: only its version string changed.
