#!/bin/bash
# usage: german.sh <primary-lc_messages>      (e.g. de_DE.utf8 or C)
# Run after setup.sh: generates a German locale in both containers, sets the primary's
# lc_messages, builds a standby with German lc_messages in postgresql.conf and recycles its WAL.
# Then: ./runra.sh <path-to-pgtwin> start
#   primary C:          the fixed agent rebuilds (RC=7); 1.8.4 also rebuilds, because the
#                       walsender's part of the error line is in the primary's language
#   primary de_DE.utf8: RC=1 with either agent (the primary must run with English messages too,
#                       which the fixed agent ensures when it starts that primary)
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
PRIMARY_LC=${1:-de_DE.utf8}
for c in pgp pgs; do podman exec $c localedef -i de_DE -c -f UTF-8 de_DE.UTF-8; done
podman restart pgp >/dev/null     # a running server does not see a locale generated after its start
for i in $(seq 30); do podman exec pgp pg_isready -U postgres >/dev/null 2>&1 && break; sleep 1; done
podman exec pgp psql -U postgres -qc "ALTER SYSTEM SET lc_messages='${PRIMARY_LC}'" -c "SELECT pg_reload_conf()" >/dev/null
"$H/mkstandby.sh"
podman exec -u postgres pgs sh -c "echo \"lc_messages = 'de_DE.utf8'\" >> /var/lib/pgsql/data/postgresql.conf"
"$H/churn.sh"
