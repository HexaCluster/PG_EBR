#!/bin/bash
# pg_dump a database that uses pg_ebr, restore it into a new database and check that the restored
# one behaves identically. Run after the extension is installed (build_and_test.sh runs it):
#   bash scripts/test_dump_restore.sh
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$HERE/extension/test/dump"
OUT="$(cd "$(dirname "$0")" && pwd)/logs"; mkdir -p "$OUT"
WORK="$(mktemp -d)"
Q="psql -X -q -v ON_ERROR_STOP=1"
export PGOPTIONS="-c session_preload_libraries=pg_ebr"
for db in ebr_dump_src ebr_dump_dst; do psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $db" ; done
psql -X -q -d postgres -c "DROP ROLE IF EXISTS regress_ebr_dumpapp"
psql -X -q -d postgres -c "CREATE DATABASE ebr_dump_src" -c "CREATE DATABASE ebr_dump_dst"
$Q -d ebr_dump_src -f "$T/setup.sql" || { echo "SETUP FAILED"; exit 1; }
$Q -d ebr_dump_src -f "$T/verify.sql" > "$WORK/src.out" 2>&1 || { cat "$WORK/src.out"; echo "VERIFY ON SOURCE FAILED"; exit 1; }
pg_dump -Fc -d ebr_dump_src -f "$WORK/ebr.dump" || { echo "PG_DUMP FAILED"; exit 1; }
PGOPTIONS="$PGOPTIONS -c ebr.internal=on" pg_restore --exit-on-error -d ebr_dump_dst "$WORK/ebr.dump" || { echo "PG_RESTORE FAILED"; exit 1; }
$Q -d ebr_dump_dst -c "CALL ebr.after_restore()" || { echo "AFTER_RESTORE FAILED"; exit 1; }
$Q -d ebr_dump_dst -f "$T/verify.sql" > "$WORK/dst.out" 2>&1 || { cat "$WORK/dst.out"; echo "VERIFY ON RESTORED FAILED"; exit 1; }
cp "$WORK/src.out" "$OUT/dump_restore_source.out"; cp "$WORK/dst.out" "$OUT/dump_restore_restored.out"
if diff -u "$WORK/src.out" "$WORK/dst.out"; then
  echo "DUMP/RESTORE OK: restored database behaves identically ($(wc -l < "$WORK/src.out") lines compared)"; rc=0
else
  echo "DUMP/RESTORE MISMATCH"; rc=1
fi
for db in ebr_dump_src ebr_dump_dst; do psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $db"; done
psql -X -q -d postgres -c "DROP ROLE IF EXISTS regress_ebr_dumpapp"
rm -rf "$WORK"
exit $rc
