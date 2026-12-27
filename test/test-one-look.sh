#!/bin/bash
# Unit test for the values an agent run looks up once: node attributes read in one query, live lookup without
# them, the promotion score written only if it changes, failed lookups not kept, and the combined local query.
# Usage: bash test/test-one-look.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
# shared functions of the agent, not faked
for f in container_mode_on sql_local sql_remote sync_standby_streams node_app_name controldata controldata_field clear_unsynced; do
    eval "$(extract $f)"
done
for f in pgtwin_need pgtwin_read_attrs node_attr cluster_xml pgtwin_read_local pgtwin_local_recent \
         write_promotion_score; do
    code=$(extract $f); [ -n "$code" ] || { echo "FAIL: $f not found in agent"; exit 1; }
    eval "$code"
done
STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }
calls() { local n; n=$(grep -c -- "$1" "$STORE/calls" 2>/dev/null); : > "$STORE/calls"; echo "$n"; }

cibadmin() {
    echo cibadmin >> "$STORE/calls"; [ "$FAKE_CIB" = down ] && return 1
    cat <<X
<cib epoch="7">
  <configuration>
    <crm_config><cluster_property_set id="p"><nvpair id="p1" name="fencing-enabled" value="true"/></cluster_property_set></crm_config>
    <nodes>
      <node id="1" uname="pg1">
        <instance_attributes id="nodes-1">
          <nvpair id="nodes-1-u" name="pgtwin-unsynced-db" value="1798380000"/>
        </instance_attributes>
        <utilization id="u">
          <nvpair id="u-1" name="memory" value="4096"/>
        </utilization>
      </node>
      <node id="2" uname="pg2"/>
    </nodes>
    <resources>
      <primitive id="db"><instance_attributes id="db-i"><nvpair id="x" name="pgport" value="5432"/></instance_attributes></primitive>
    </resources>
  </configuration>
  <status>
    <node_state id="2" uname="pg2" in_ccm="1">
      <transient_attributes id="2">
        <instance_attributes id="status-2">
          <nvpair id="s2" name="master-db" value="-INFINITY"/>
        </instance_attributes>
      </transient_attributes>
      <lrm id="2"><lrm_resources/></lrm>
    </node_state>
    <node_state id="1" uname="pg1" in_ccm="1">
      <transient_attributes id="1">
        <instance_attributes id="status-1">
          <nvpair id="s1" name="master-db" value="10"/>
        </instance_attributes>
      </transient_attributes>
    </node_state>
  </status>
</cib>
X
}
crm_attribute() { echo "crm_attribute $*" >> "$STORE/calls"; case "$*" in *-G*) echo live ;; esac; }
crm_mon() { echo crm_mon >> "$STORE/calls"; [ "$FAKE_MON" = down ] && return 1; echo "<crm_mon/>"; }

check "without a copy: live" live "$(node_attr pg1 master-db reboot)"
calls x >/dev/null
FAKE_CIB=down; pgtwin_need ATTRS; check "failed query is not kept" "" "${PGTWIN_ATTRS:-}"
FAKE_CIB=; pgtwin_need ATTRS; pgtwin_need ATTRS
check "asked again after the failure, then never" 2 "$(calls cibadmin)"
check "transient value" 10 "$(node_attr pg1 master-db reboot)"
check "value of the other node" -INFINITY "$(node_attr pg2 master-db reboot)"
check "permanent value" 1798380000 "$(node_attr pg1 pgtwin-unsynced-db forever)"
check "lifetimes are kept apart" "" "$(node_attr pg1 pgtwin-unsynced-db reboot)"
node_attr pg2 pgtwin-unsynced-db forever >/dev/null; check "unknown attribute -> 1" 1 "$?"
check "parameters of resources and utilization are no node attributes" "" "$(node_attr pg1 memory forever)$(node_attr pg2 pgport forever)$(node_attr pg2 pgport reboot)"
check "no crm_attribute call for all that" 0 "$(calls crm_attribute)"

write_promotion_score pg1 master-db 10; check "same score: not written" 0 "$(calls crm_attribute)"
write_promotion_score pg1 master-db -INFINITY; check "other score: written" 1 "$(calls '-v -INFINITY')"
check "copy dropped after the write" live "$(node_attr pg1 master-db reboot)"
calls x >/dev/null; write_promotion_score pg1 master-db 10; check "no copy: always written" 1 "$(calls '-v 10')"

FAKE_MON=down; pgtwin_need CLUSTER_XML; check "failed crm_mon is not kept" "" "${PGTWIN_CLUSTER_XML:-}"
FAKE_MON=; pgtwin_need CLUSTER_XML; calls x >/dev/null; cluster_xml >/dev/null; check "crm_mon: copy used" 0 "$(calls crm_mon)"

# combined local query
OCF_RESKEY_pgport=5432; OCF_RESKEY_slot_name=ha_slot; PRIMARY_TIMELINE_SQL=1; STANDBY_SLOT_SQL="SELECT '@SLOT@'"
PSQL=fake; run_as_pguser() { [ -n "$FAKE_ROW" ] && printf '%b\n' "$FAKE_ROW"; }
FAKE_ROW='f\x1f12\x1fpg2\x1f1.5\x1f1\x1f2\x1fpg2\x1ebackup tool\x1fon\x1f3\x1f\x1f\x1f\x1fend'
pgtwin_read_local; check "query answered" 0 "$?"
check "fields" "f 12 pg2 1.5 1 2 on 3" "$PGLOCAL_RECOVERY $PGLOCAL_TLI $PGLOCAL_SYNC_NAMES $PGLOCAL_SLOT_MB $PGLOCAL_N_SYNC $PGLOCAL_N_STREAMING $PGLOCAL_ARCHIVE_MODE $PGLOCAL_ARCHIVE_FAILED"
check "standbys one per line" "pg2|backup tool" "$(echo "$PGLOCAL_STREAMING" | paste -sd'|')"
check "empty fields stay empty" "||" "$PGLOCAL_ARCHIVE_LAST|$PGLOCAL_WALRECEIVER|$PGLOCAL_SLOT_STATE"
FAKE_ROW='t\x1f\x1f\x1f\x1f0\x1f0\x1f\x1foff\x1f0\x1f\x1fstreaming\x1fadvance 0/3000028\x1fend'
PGLOCAL_AT=$(( $(date +%s) - 5 )); pgtwin_local_recent
check "old view is read again" "t streaming advance 0/3000028" "$PGLOCAL_RECOVERY $PGLOCAL_WALRECEIVER $PGLOCAL_SLOT_STATE"
FAKE_ROW='t\x1f\x1f'; pgtwin_read_local; check "incomplete answer -> 1, nothing kept" "1 " "$? ${PGLOCAL_AT:-}"

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
