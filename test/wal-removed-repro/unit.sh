#!/bin/bash
# unit test of the log-scan helpers, extracted from the RA
# new_pg_log_text() was split out of standby_start_failed_for_missing_wal() in 1.7.10+;
# without it every scan failed with "command not found"
# usage: unit.sh [agent file]   (default: the pgtwin in this checkout)
RA=${1:-$(dirname "$0")/../../pgtwin}
eval "$(sed -n '/^pgtwin_clear_path() {/,/^}/p;/^pgtwin_write() {/,/^}/p;/^snapshot_pg_logs() {/,/^}/p;/^new_pg_log_text() {/,/^}/p;/^standby_start_failed_for_missing_wal() {/,/^}/p' "$RA")"
CONF_log_destination=stderr CONF_syslog_ident=
get_pg_config_value() { local v="CONF_$1"; echo "${!v}"; }
T=$(mktemp -d); LD=$T/log; mkdir $LD
get_pg_log_directory() { echo $LD; }
ERR='2026-10-10 03:57:25 UTC [1] FATAL:  could not receive data from WAL stream: ERROR:  requested WAL segment 0000005B0000001800000097 has already been removed'
t() { local exp=$1 name=$2; shift 2; "$@"; local rc=$?; [ $rc -eq $exp ] && echo "PASS $name" || echo "FAIL $name (rc=$rc, want $exp)"; }
echo "$ERR" > $LD/old.log; : > $T/start.log
snapshot_pg_logs $T/snap
t 1 "old line only -> no escalation"        standby_start_failed_for_missing_wal $T/snap $T/start.log
echo "unrelated line" >> $LD/old.log
t 1 "unrelated new line -> no escalation"   standby_start_failed_for_missing_wal $T/snap $T/start.log
echo "$ERR" >> $LD/old.log
t 0 "error appended to existing log"        standby_start_failed_for_missing_wal $T/snap $T/start.log
snapshot_pg_logs $T/snap2
echo "$ERR" > $LD/new.log
t 0 "error in log file created by attempt"  standby_start_failed_for_missing_wal $T/snap2 $T/start.log
snapshot_pg_logs $T/snap3
t 1 "nothing new since snapshot"            standby_start_failed_for_missing_wal $T/snap3 $T/start.log
echo "$ERR" > $T/start.log
t 0 "error only in start log (no collector)" standby_start_failed_for_missing_wal $T/snap3 $T/start.log
get_pg_log_directory() { :; }
t 1 "no log dir, clean start log"           standby_start_failed_for_missing_wal $T/snap3 /dev/null
# log_destination=syslog: the lines are read back from journald (stubbed) since the snapshot
JSINCE=""; JIDENT=""
journalctl() { while [ $# -gt 0 ]; do case "$1" in -t) JIDENT=$2; shift;; --since) JSINCE=$2; shift;; esac; shift; done
               echo "$JOURNAL" > $T/jcalled; echo "ident=$JIDENT since=$JSINCE" >> $T/jcalled; [ -n "$JOURNAL" ] && echo "$JOURNAL"; }
snapshot_pg_logs $T/snap4
JOURNAL="$ERR"
t 1 "syslog destination off -> journald not read" standby_start_failed_for_missing_wal $T/snap4 /dev/null
CONF_log_destination=syslog
t 0 "error in journald (log_destination=syslog)" standby_start_failed_for_missing_wal $T/snap4 /dev/null
grep -q "ident=postgres since=@$(sed -n 's/^@since //p' $T/snap4)" $T/jcalled && echo "PASS journald queried with ident postgres and snapshot time" || echo "FAIL journald arguments: $(tail -1 $T/jcalled)"
CONF_log_destination="stderr,syslog" CONF_syslog_ident=pg_custom
t 0 "error in journald (stderr,syslog, custom ident)" standby_start_failed_for_missing_wal $T/snap4 /dev/null
grep -q "ident=pg_custom" $T/jcalled && echo "PASS custom syslog_ident used" || echo "FAIL custom ident: $(tail -1 $T/jcalled)"
JOURNAL="unrelated line"
t 1 "unrelated journald line -> no escalation" standby_start_failed_for_missing_wal $T/snap4 /dev/null
rm -rf $T
