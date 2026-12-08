# pgtwin v1.8.6 Release Notes

**Release date:** 2026-12-08
**Type:** security hardening release; recommended for every installation. Reported by dmkif.
pgtwin-migrate 2.1.1 (experimental) fixes one bug.

## Overview

| # | Problem in 1.8.5 | Impact |
|---|---|---|
| 1 | If `pgtwin-container-lib.sh` was missing from `OCF_FUNCTIONS_DIR`, pgtwin sourced `/tmp/pgtwin-container-lib.sh` | any local user, `postgres` included, could place that file and have it run as root at the next monitor |
| 2 | pgtwin wrote temp files as root under guessable names in `/tmp` (`/tmp/.pgtwin_<x>.$$`, `/tmp/pg_rewind_$$.log`) | a local user could plant a symlink and make root overwrite another file, or feed the agent a wrong value (application_name, group) |
| 3 | pgtwin-migrate: SQL with `read_only_override` was written to a root-owned temp file (mode 0600) and run with `psql -f` as postgres | `psql` could not open the file ("Permission denied"); creating the publication or subscription failed in that mode |

## 1. No library from /tmp

The `/tmp` fallback was a development aid. pgtwin now loads the container library only from
`OCF_FUNCTIONS_DIR` (`/usr/lib/ocf/lib/heartbeat/`), where the RPM installs it since 1.8.5. With
`container_mode=true` and no library there, validation fails with `OCF_ERR_INSTALLED` and names the missing
file, instead of failing later on a missing function. Bare-metal mode does not need the library.

## 2. One private temp directory per agent run

New helpers in pgtwin:

- `pgtwin_tmpdir_init` creates one directory per agent run with `mktemp -d` in `HA_RSCTMP`
  (`/run/resource-agents`, writable only by root): random name, mode 0700, never an existing path. Without
  `HA_RSCTMP` it uses `mktemp -d` under the default temp directory, which is just as safe.
- `pgtwin_mktemp <name>` creates a file inside it.
- The EXIT trap removes the directory. Directories of runs that Pacemaker killed are removed after a day by a
  later run. `meta-data` does not create one.

The peer probe cache and the pg_rewind log use it. The other temp files only held the output of one command
and are now command substitutions. After a failed pg_rewind, the first 20 lines of its output are logged as
before; the full log file is no longer kept.

## 3. pgtwin-migrate 2.1.1

The root shell now feeds the SQL file to `psql` on stdin (`-f - < file`), with `ON_ERROR_STOP=1`, so an SQL
error still fails the step (without it, psql reading a script exits 0 after an error).

## Testing

| Test | Result |
|---|---|
| `make test`, `test/test-*.sh`, `test/wal-removed-repro/unit.sh` | pass (13/13); `test-pgtwin-ha-suite.sh` needs a live cluster |
| PG17 lab pair, SELinux enforcing: monitors | one 0700 directory per run in `/run/resource-agents`, removed after the run; nothing in `/tmp` |
| switchover pg1 → pg2 | 45 s, no pg_rewind needed |
| primary crash (`virsh destroy`) | other node promoted (timeline 128); the crashed node rejoined, ran pg_rewind through the private temp file, sync standby 64 s after the crash; nothing left behind |
| pgtwin-migrate SQL as postgres from a root temp file | old: "Permission denied"; new: runs, SQL error gives rc 3 |

Not tested: a failing pg_rewind; pgtwin-migrate in a real cutover; container mode.

## Upgrade notes

- **Container mode:** make sure `/usr/lib/ocf/lib/heartbeat/pgtwin-container-lib.sh` exists on every node
  before the update (the RPM installs it since 1.8.5). A copy only in `/tmp` is no longer used.
- Replace agents by copy + rename (`install -m 755 pgtwin pgtwin.new && mv pgtwin.new pgtwin`); `make install`
  and RPM updates are safe. The update works in any order.
- Old files `/tmp/.pgtwin_*` or `/tmp/pg_rewind_*.log` from earlier versions can be deleted.
- `fence_pgtwin`: only its version string changed.
