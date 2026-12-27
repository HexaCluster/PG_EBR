#!/bin/bash
# Promote reviewed pg_regress results to expected outputs:  bash scripts/accept.sh 03_session [...]
# A changed or new result is accepted only when pg_regress ran that test and its output is clean.
# Raw SQL/assertion failures, connection errors and incomplete runs are always refused.
set -euo pipefail
EXT="$(cd "$(dirname "$0")/../extension" && pwd)"
[ $# -gt 0 ] || { echo "usage: $0 test_name ..." >&2; exit 1; }
SUMMARY="$EXT/test/out/regression.out"
[ -f "$SUMMARY" ] || { echo "no pg_regress summary: $SUMMARY" >&2; exit 1; }
# A summary without its plan, or with missing test result lines, is not a
# complete run (and stale result files must not be promoted).
if ! grep -qE '^[0-9]+\.\.[0-9]+[[:space:]]*$' "$SUMMARY"; then
  echo "REFUSED: incomplete pg_regress summary (missing test plan)" >&2; exit 1
fi
DECLARED="$(grep -E '^[0-9]+\.\.[0-9]+[[:space:]]*$' "$SUMMARY" | tail -1 | awk -F. '{print $3}')"
ACTUAL="$(grep -cE '^(not )?ok[[:space:]]+[0-9]+[[:space:]]+-[[:space:]]' "$SUMMARY" || true)"
if [ "$ACTUAL" != "$DECLARED" ]; then
  echo "REFUSED: incomplete pg_regress summary ($ACTUAL results, expected $DECLARED)" >&2; exit 1
fi
if grep -qiE 'could not connect|connection[^[:cntrl:]]*(failed|failure)|psql:.*(error|fatal)|server closed the connection|no response' "$SUMMARY"; then
  echo "REFUSED: pg_regress summary contains a connection error" >&2; exit 1
fi
for t in "$@"; do
  case "$t" in
    ''|*[!A-Za-z0-9_]*)
      echo "invalid test name: $t" >&2; exit 1 ;;
  esac
  r="$EXT/test/out/results/$t.out"
  expected="$EXT/test/expected/$t.out"
  [ -f "$r" ] || { echo "no result for $t" >&2; exit 1; }
  [ -s "$r" ] || { echo "empty result for $t" >&2; exit 1; }
  STATUS="$(grep -E "^(not )?ok[[:space:]]+[0-9]+[[:space:]]+-[[:space:]]+$t([[:space:]]|$)" "$SUMMARY" || true)"
  [ -n "$STATUS" ] || { echo "REFUSED $t: no pg_regress result for this test" >&2; exit 1; }
  if [ "$(printf '%s\n' "$STATUS" | wc -l)" -ne 1 ]; then
    echo "REFUSED $t: ambiguous pg_regress result" >&2; exit 1
  fi
  if grep -nEi '(^|[^[:alnum:]_])(ERROR:|FAIL:|FATAL:)|not ok|psql:.*(error|fatal)|could not connect|connection[^[:cntrl:]]*(failed|failure)|server closed the connection|no response' "$r"; then
    echo "REFUSED $t: result contains failures (above)" >&2; exit 1
  fi
  # A not-ok line is allowed here: pg_regress uses it for an expected-output
  # diff too.  The clean-result check above is the safety gate; the operator
  # explicitly requested promotion after reviewing the diff.
  cp -- "$r" "$expected"
  case "$STATUS" in
    not\ ok*) echo "accepted $t (reviewed pg_regress difference)" ;;
    *) echo "accepted $t" ;;
  esac
done
