#!/bin/bash
# Build, install and test pg_ebr. Run on the database host as an OS user that is a PostgreSQL
# superuser reachable without a password (peer authentication), with pg_config on PATH:
#   bash scripts/build_and_test.sh [test ...]
# With test names, only those run (for example 01_editions); otherwise the whole suite runs,
# followed by the dump / restore test. The output of every run is kept in logs/ next to this script.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
EXT="$HERE/extension"
LOGDIR="$(cd "$(dirname "$0")" && pwd)/logs"
mkdir -p "$LOGDIR"
STAMP="$(date +%Y%m%d_%H%M%S)"
LOG="$LOGDIR/run_$STAMP.log"
BUILD_LOG="$LOGDIR/build_$STAMP.log"
{
  echo "== pg_ebr build and test $STAMP"
  echo "== $(psql -d postgres -Atc 'select version()')"
  cd "$EXT"
  if ! make -s clean >"$BUILD_LOG" 2>&1; then
    cat "$BUILD_LOG"
    echo "CLEAN FAILED"
    exit 2
  fi
  if ! make -s >>"$BUILD_LOG" 2>&1; then
    cat "$BUILD_LOG"
    echo "BUILD FAILED"
    exit 2
  fi
  grep -iE "warning|error" "$BUILD_LOG" | grep -v "^gcc" || true
  [ -f pg_ebr.so ] || { echo "BUILD FAILED: pg_ebr.so missing"; exit 2; }
  [ -f "sql/pg_ebr--0.1.0.sql" ] || { echo "BUILD FAILED: install SQL missing"; exit 2; }
  # sudo resets PATH: install with the same pg_config the build used
  if ! sudo make -s install PG_CONFIG="$(command -v pg_config)" >>"$BUILD_LOG" 2>&1; then
    cat "$BUILD_LOG"
    echo "INSTALL FAILED"
    exit 3
  fi
  # the library is loaded in every session, as in production (shared_preload_libraries there)
  export PGOPTIONS="-c session_preload_libraries=pg_ebr"
  rc=0
  if [ $# -gt 0 ]; then
    if make -s installcheck REGRESS="$*"; then
      rc=0
    else
      rc=$?
    fi
  else
    if make -s installcheck; then
      rc=0
    else
      rc=$?
    fi
  fi
  if [ "$rc" -ne 0 ] && [ -f test/out/regression.diffs ]; then
    echo "== regression.diffs"
    cat test/out/regression.diffs
  fi
  if [ $# -eq 0 ] && [ "$rc" -eq 0 ]; then
    echo "== dump / restore (NFR-02)"
    if bash "$(dirname "$LOGDIR")/test_dump_restore.sh"; then
      :
    else
      rc=1
    fi
  fi
  echo "== exit $rc"
  exit "$rc"
} 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
ln -sf "run_$STAMP.log" "$LOGDIR/latest.log"
exit "$rc"
