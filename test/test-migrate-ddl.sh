#!/bin/bash
# Which schema changes pgtwin-migrate carries over and which it refuses (event
# triggers of the schema pgtwin_migrate). Needs a running local PostgreSQL in
# which the user postgres is superuser; creates and drops the database
# pgtwin_ddl_test and the role pgtwin_ddl_test.
# Usage: bash test/test-migrate-ddl.sh [path of the agent]
AGENT="${1:-$(cd "$(dirname "$0")" && pwd)/../pgtwin-migrate}"
D=pgtwin_ddl_test; KIT=$(mktemp); trap 'rm -f "$KIT"' EXIT
sed -n "/^    cat <<'PGTWIN_KIT'/,/^PGTWIN_KIT/p" "$AGENT" | sed '1d;$d' > "$KIT"
[ -s "$KIT" ] || { echo "FAIL: no schema found in the agent"; exit 1; }
cd /
as() { if [ "$(id -un)" = postgres ]; then "$@"; else sudo --preserve-env=PGOPTIONS -u postgres "$@"; fi; }
PSQL() { PGOPTIONS="-c client_min_messages=warning $OPTS" as psql -X -q -v ON_ERROR_STOP=1 "$@"; }
A() { OPTS="-c pgtwin_migrate.allow_ddl=on" PSQL -d $D "$@"; }
PSQL -d postgres -c "SELECT 1" >/dev/null 2>&1 || { echo "SKIP: no local PostgreSQL"; exit 0; }
[ -z "$(PSQL -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname = '$D' UNION SELECT 1 FROM pg_roles WHERE rolname = '$D'")" ] || {
    echo "FAIL: database or role $D exists already, not touched"; exit 1; }
trap 'rm -f "$KIT"; PSQL -d postgres -c "DROP DATABASE IF EXISTS $D" -c "DROP ROLE IF EXISTS $D"' EXIT
PSQL -d postgres -c "CREATE ROLE $D" -c "CREATE DATABASE $D OWNER $D" || exit 1
A < "$KIT" && A < "$KIT" || { echo "FAIL: schema cannot be installed twice"; exit 1; }

pass=0; fail=0
count() { A -Atc "SELECT count(*) FROM pgtwin_migrate.ddl_queue"; }
mode() { A -c "INSERT INTO pgtwin_migrate.state VALUES (1, '$1') ON CONFLICT (id) DO UPDATE SET mode = excluded.mode"; }
# t <number of statements queued|refused> <statement>...
t() {
    local exp=$1 a=() s n out got; shift
    for s in "$@"; do a+=(-c "$s"); done
    n=$(count); out=$(PSQL -d $D -c "SET ROLE $D" "${a[@]}" 2>&1) && got="" || got=refused
    n=$(( $(count) - n ))
    if [ -z "$got" ]; then got=$n; elif [ $n -ne 0 ]; then got="refused but queued $n"; fi
    if [ "$got" = "$exp" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: expected $exp, got $got: ${*: -1}: ${out%%$'\n'*}"; fi
}
t refused "CREATE TABLE a(id int)"          # no mode set: nothing is allowed
mode queue
t 1 "CREATE TABLE a(id int PRIMARY KEY, t text DEFAULT 'x;y')"
t 0 "CREATE TEMP TABLE tt(id int PRIMARY KEY)" "CREATE INDEX ON tt(id)" "DROP TABLE tt"
t 0 "CREATE TEMP TABLE t2 AS SELECT 1"
t 1 "/* c; */ ALTER TABLE a ADD c int DEFAULT 5 -- x; y"
t refused "ALTER TABLE a ADD d timestamptz DEFAULT now()"
t refused "ALTER TABLE a ADD d uuid DEFAULT gen_random_uuid()"
t refused "ALTER TABLE a ADD d bigserial"
t refused "ALTER TABLE a ADD d int GENERATED ALWAYS AS IDENTITY"
t 1 "ALTER TABLE a ADD g int GENERATED ALWAYS AS (c*2) STORED"
t 1 "ALTER TABLE a ALTER c TYPE bigint, DROP COLUMN g"
t 3 "ALTER TABLE a ADD d timestamptz" "ALTER TABLE a ALTER d SET DEFAULT now()" "CREATE TABLE b(id serial PRIMARY KEY, d timestamptz DEFAULT now())"
t refused "CREATE TABLE c(id int); CREATE TABLE d(id int)"
t refused "DO \$\$BEGIN CREATE TABLE c(id int); END\$\$"
t refused "CREATE TABLE c AS SELECT 1 x"
t refused "SELECT 1 x INTO c"
t 1 "CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS \$b\$BEGIN NEW.t:='a;b'; RETURN NEW; END\$b\$"
t 1 "CREATE INDEX CONCURRENTLY a_t ON a(t)"
t 1 "DROP INDEX CONCURRENTLY a_t"
t 1 "COMMENT ON TABLE a IS E'it\\'s; ok'"
t 1 "GRANT SELECT ON a TO PUBLIC"
t 0 "DROP TABLE IF EXISTS nothere"
t 1 "CREATE MATERIALIZED VIEW mv AS SELECT * FROM a"
t 0 "REFRESH MATERIALIZED VIEW mv"
t 1 "DROP MATERIALIZED VIEW mv"
t 2 "BEGIN" "SAVEPOINT s" "CREATE TABLE sv(id int)" "SET search_path=public" "DROP TABLE sv" "COMMIT"
t 0 "BEGIN" "CREATE TABLE sv(id int)" "ROLLBACK"
mode copy
t refused "ALTER TABLE a DROP COLUMN t"
t refused "ALTER TABLE a RENAME t TO u"
t refused "ALTER TABLE a RENAME TO aa"
t refused "ALTER TABLE a SET SCHEMA public"
t 1 "ALTER TABLE a ADD \"drop\" int"
t 1 "CREATE TABLE during_copy(id int PRIMARY KEY)"
t 1 "CREATE INDEX ON a(t)"
mode block
t refused "CREATE TABLE blocked(id int)"
t refused "DROP TABLE b"
t 0 "INSERT INTO a(id) VALUES (1)"
t refused "INSERT INTO pgtwin_migrate.ddl_queue(tag, role, search_path, statement) VALUES ('x', 'postgres', '', 'x')"
t refused "UPDATE pgtwin_migrate.state SET mode = 'queue'"
echo "passed: $pass, failed: $fail"; [ $fail -eq 0 ]
