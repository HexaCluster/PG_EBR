#!/bin/bash
# pg_upgrade a cluster that uses pg_ebr and check that the upgraded database behaves identically.
# pg_ebr must be installed for both versions. Everything runs in a temporary directory with its own
# clusters; run as an ordinary OS user (initdb refuses root):
#   bash scripts/test_pg_upgrade.sh /usr/lib/postgresql/18/bin /usr/lib/postgresql/19/bin
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 old_bindir new_bindir" >&2; exit 1; }
OLD="$1"
NEW="$2"
T="$(cd "$(dirname "$0")/../extension/test/dump" && pwd)"
WORK="$(mktemp -d)"
RUNNING=""
cleanup() {
  rc=$?
  trap - EXIT
  set +e
  [ -z "$RUNNING" ] || "$RUNNING/pg_ctl" -D "$WORK/$([ "$RUNNING" = "$OLD" ] && echo old || echo new)" -m immediate stop >/dev/null 2>&1
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT
export PGHOST="$WORK" PGPORT=5499 PGUSER=postgres
unset PGOPTIONS PGDATABASE
Q=(-X -q -v ON_ERROR_STOP=1 -d ebr_upgrade)

"$OLD/initdb" -D "$WORK/old" -U postgres -A trust >/dev/null
"$NEW/initdb" -D "$WORK/new" -U postgres -A trust >/dev/null
# pg_upgrade wants the same data checksum setting on both sides (the default changed in 18)
if [ "$("$OLD/pg_controldata" "$WORK/old" | grep -i 'page checksum version' | tr -dc 0-9)" = 0 ]; then
  rm -rf "$WORK/new"
  "$NEW/initdb" --no-data-checksums -D "$WORK/new" -U postgres -A trust >/dev/null 2>&1 ||
    "$NEW/initdb" -D "$WORK/new" -U postgres -A trust >/dev/null
fi
for d in old new; do
  printf "shared_preload_libraries = 'pg_ebr'\nunix_socket_directories = '%s'\nlisten_addresses = ''\nport = 5499\n" "$WORK" >> "$WORK/$d/postgresql.conf"
done

"$OLD/pg_ctl" -D "$WORK/old" -l "$WORK/old.log" -w start >/dev/null
RUNNING="$OLD"
"$OLD/createdb" --template=template0 ebr_upgrade
"$OLD/psql" "${Q[@]}" -c "CREATE ROLE regress_ebr_dumpapp LOGIN"
"$OLD/psql" "${Q[@]}" -f "$T/setup.sql" >/dev/null
"$OLD/psql" "${Q[@]}" -f "$T/verify.sql" > "$WORK/old.out" 2>&1
"$OLD/pg_ctl" -D "$WORK/old" -w stop >/dev/null
RUNNING=""

if ! (cd "$WORK" && "$NEW/pg_upgrade" -b "$OLD" -B "$NEW" -d "$WORK/old" -D "$WORK/new" -U postgres -s "$WORK" > "$WORK/upgrade.log" 2>&1); then
  tail -20 "$WORK/upgrade.log" >&2
  find "$WORK/new/pg_upgrade_output.d" -name 'pg_upgrade_dump_*.log' -exec grep -A8 'error:' {} + >&2 || true
  echo "PG_UPGRADE FAILED" >&2
  exit 1
fi

"$NEW/pg_ctl" -D "$WORK/new" -l "$WORK/new.log" -w start >/dev/null
RUNNING="$NEW"
PGOPTIONS="-c ebr.internal=on" "$NEW/psql" "${Q[@]}" -c "CALL ebr.after_restore()"
"$NEW/psql" "${Q[@]}" -f "$T/verify.sql" > "$WORK/new.out" 2>&1
if diff -u "$WORK/old.out" "$WORK/new.out"; then
  echo "PG_UPGRADE OK: upgraded database behaves identically ($(wc -l < "$WORK/old.out") lines compared)"
else
  echo "PG_UPGRADE MISMATCH" >&2
  exit 1
fi
