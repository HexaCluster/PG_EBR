#!/bin/bash
# Build, install and test pg_ebr. Run on the database host as an OS user that is a PostgreSQL
# superuser reachable without a password (peer authentication), with pg_config on PATH:
#   bash scripts/build_and_test.sh [test ...]
# With test names, only those run (for example 01_editions); otherwise the whole suite runs,
# followed by the dump / restore test. The output of every run is kept in logs/ next to this script.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
EXT="$HERE/extension"
LOGDIR="$(cd "$(dirname "$0")" && pwd)/logs"
mkdir -p "$LOGDIR"
STAMP="$(date +%Y%m%d_%H%M%S)"
LOG="$LOGDIR/run_$STAMP.log"
{
  echo "== pg_ebr build and test $STAMP"
  echo "== $(psql -d postgres -Atc 'select version()')"
  cd "$EXT"
  make -s clean >/dev/null 2>&1
  make -s 2>&1 | grep -iE "warning|error" | grep -v "^gcc"
  [ -f pg_ebr.so ] || { echo "BUILD FAILED"; exit 2; }
  # sudo resets PATH: install with the same pg_config the build used
  sudo make -s install PG_CONFIG="$(command -v pg_config)" || { echo "INSTALL FAILED"; exit 3; }
  # the library is loaded in every session, as in production (shared_preload_libraries there)
  export PGOPTIONS="-c session_preload_libraries=pg_ebr"
  if [ $# -gt 0 ]; then
    make -s installcheck REGRESS="$*"
  else
    make -s installcheck
  fi
  rc=$?
  if [ $rc -ne 0 ] && [ -f test/out/regression.diffs ]; then
    echo "== regression.diffs"; cat test/out/regression.diffs
  fi
  if [ $# -eq 0 ]; then
    echo "== dump / restore (NFR-02)"
    bash "$(dirname "$LOGDIR")/test_dump_restore.sh" 2>&1 | grep -vE 'does not exist, skipping|circular foreign-key|detail: edition|hint: (You might|Consider)'
    [ ${PIPESTATUS[0]} -eq 0 ] || rc=1
  fi
  echo "== exit $rc"
  exit $rc
} 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
ln -sf "run_$STAMP.log" "$LOGDIR/latest.log"
exit $rc
