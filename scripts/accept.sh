#!/bin/bash
# Promote reviewed pg_regress results to expected outputs:  bash scripts/accept.sh 03_session [...]
# Refuses any result that contains a FAIL line or an uncaught ERROR (errors a test expects are
# caught by ebr_test.err and printed as "ok: ..."), so an expected file can never enshrine a failure.
# Run it only after reading the result file line by line.
set -eu
EXT="$(cd "$(dirname "$0")/../extension" && pwd)"
[ $# -gt 0 ] || { echo "usage: $0 test_name ..."; exit 1; }
for t in "$@"; do
  r="$EXT/test/out/results/$t.out"
  [ -f "$r" ] || { echo "no result for $t"; exit 1; }
  if grep -nE '^ERROR:|FAIL:' "$r" | grep -v 'RAISE EXCEPTION'; then
    echo "REFUSED $t: result contains failures (above)"; exit 1
  fi
  cp "$r" "$EXT/test/expected/$t.out"
  echo "accepted $t"
done
