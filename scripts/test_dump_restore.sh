#!/bin/bash
# pg_dump a database that uses pg_ebr, restore it into a new database and check that the restored
# one behaves identically. Run after the extension is installed (build_and_test.sh runs it):
#   bash scripts/test_dump_restore.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$HERE/extension/test/dump"
OUT="$(cd "$(dirname "$0")" && pwd)/logs"
mkdir -p "$OUT"
WORK="$(mktemp -d)"
SUFFIX="$(basename "$WORK" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9_')"
SRC="ebr_dump_src_$SUFFIX"
DST="ebr_dump_dst_$SUFFIX"
ROLE="regress_ebr_dumpapp_$SUFFIX"
SRC_CREATED=0
DST_CREATED=0
ROLE_CREATED=0
Q=(psql -X -q -v ON_ERROR_STOP=1)
# Keep the caller's connection/session options when supplied (useful for an
# isolated pg_regress instance); default to the installed extension library.
export PGOPTIONS="${PGOPTIONS:--c session_preload_libraries=pg_ebr}"

cleanup() {
  rc=$?
  trap - EXIT
  set +e
  if [ "$DST_CREATED" -eq 1 ]; then dropdb --if-exists "$DST"; fi
  if [ "$SRC_CREATED" -eq 1 ]; then dropdb --if-exists "$SRC"; fi
  if [ "$ROLE_CREATED" -eq 1 ]; then "${Q[@]}" -d postgres -c "DROP ROLE IF EXISTS \"$ROLE\""; fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

# Never drop a pre-existing object: unique names and createdb make collisions fail closed.
createdb --template=template0 "$SRC"
SRC_CREATED=1
createdb --template=template0 "$DST"
DST_CREATED=1
"${Q[@]}" -d postgres -c "CREATE ROLE \"$ROLE\" LOGIN"
ROLE_CREATED=1
sed "s/regress_ebr_dumpapp/$ROLE/g" "$T/setup.sql" > "$WORK/setup.sql"
"${Q[@]}" -d "$SRC" -f "$WORK/setup.sql"
"${Q[@]}" -d "$SRC" -f "$T/verify.sql" > "$WORK/src.out" 2>&1
pg_dump -Fc -d "$SRC" -f "$WORK/ebr.dump"
PGOPTIONS="$PGOPTIONS -c ebr.internal=on" pg_restore --exit-on-error --single-transaction -d "$DST" "$WORK/ebr.dump"
PGOPTIONS="$PGOPTIONS -c ebr.internal=on" "${Q[@]}" -d "$DST" -c "CALL ebr.after_restore()"
"${Q[@]}" -d "$DST" -f "$T/verify.sql" > "$WORK/dst.out" 2>&1
cp "$WORK/src.out" "$OUT/dump_restore_source.out"
cp "$WORK/dst.out" "$OUT/dump_restore_restored.out"
if diff -u "$WORK/src.out" "$WORK/dst.out"; then
  echo "DUMP/RESTORE OK: restored database behaves identically ($(wc -l < "$WORK/src.out") lines compared)"
else
  echo "DUMP/RESTORE MISMATCH" >&2
  exit 1
fi
