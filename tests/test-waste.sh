#!/bin/bash
# `devbox waste`: the step-seconds of the records of a period, by step, by plan
# and by reason, and the steps that ran twice on one content.
#
# The records are written by hand in the format of client/libexec/devbox-record,
# so each sum below is known.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
CO="$TMP/co" RECORDS="$TMP/co/.git/devbox/records"
mkdir -p "$CO"
git -C "$CO" init -q -b main
NOW="$(date +%s)"

out="" rc=0
waste() { rc=0; out="$(cd "$CO" && bash "$REPO/client/bin/devbox" waste "$@" 2>&1)" || rc=$?; }
# gate_record <run> <hours ago> <line>...: one record, its fields split by `|`.
gate_record() {
  local run="$1" at=$((NOW - $2 * 3600)) line
  shift 2
  mkdir -p "$RECORDS"
  {
    printf 'run\t%s\nat\t%s\nclient\t1.0.0\nbranch\tmain\ncommit\tabc\ntarget\tlocal\nscope\tfull\ncomplete\t1\n' "$run" "$at"
    for line in "$@"; do printf '%s\n' "${line//|/$'\t'}"; done
  } >"$RECORDS/$run.record"
}
row() { grep -E "^$1 +" <<<"$out" | tr -s ' '; }

echo "-- no record"
waste
assert_eq 1 "$rc" "with no record at all it exits 1"
assert_ok "and names the period and the folder" grep -qE "^devbox waste: no gate record since [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{5} under $RECORDS$" <<<"$out"
gate_record 00.1 72 'step|lint|k|pass|40|0|full'
waste --days 2
assert_eq 1 "$rc" "a record older than the period does not count"

echo "-- the sums"
gate_record 00.2 30 'step|lint|k|pass|10|0|full' 'step|unit|k|pass|100|0|full' 'file|unit|pytest|t/a.py|pass|9' \
  'plan|lint|full|step-line|.devbox/steps' 'plan|unit|full|no-map|none' 'tree|aaa'
gate_record 00.3 20 'step|lint|k|carried|0|0|full' 'step|unit|k|fail|30|1|selected' 'file|unit|pytest|t/a.py|fail|9' \
  'plan|lint|carried|pass|none' 'plan|unit|selected|changed=2,read=10|t/a.py' 'tree|bbb'
gate_record 00.4 10 'step|lint|k|carried|0|0|full' 'step|unit|k|pass|20|0|selected' \
  'plan|lint|carried|pass|none' 'plan|unit|selected|changed=1,read=4|t/a.py' 'tree|bbb'
gate_record 00.5 5 'step|lint|k|pass|15|0|full' 'step|unit|k|pass|25|0|narrowed'
waste --days 2
assert_eq 0 "$rc" "it reads the records of the period"
assert_eq "4 gates in 2 days, 200 step-seconds, 50 per gate" "$(head -n 1 <<<"$out")" "with the gates, the seconds and the seconds per gate"
assert_ok "and the full runs of a step with test files" grep -qx 'full runs of steps with test files: 100 seconds, 50.0%' <<<"$out"
assert_eq "full no-map 100 50.0% 1" "$(row 'full no-map')" "one row per plan and reason, with its share and gates"
assert_eq "selected changed,read 50 25.0% 2" "$(row 'selected changed,read')" "a selection is counted by its reasons, whatever the count of files"
assert_eq "full unknown 15 7.5% 1" "$(row 'full unknown')" "a record with no reason counts as unknown, with its seconds"
assert_eq "narrowed unknown 25 12.5% 1" "$(row 'narrowed unknown')" "and its plan is the mode of the step"
assert_eq "unit 175 87.5% 4" "$(row unit)" "one row per step"
assert_eq "full no-map|selected changed,read|narrowed unknown|full unknown|full step-line|carried pass" \
  "$(sed -n '/^plan and reason/,/^$/p' <<<"$out" | sed '1d;$d' | sed -E 's/ +[0-9]+ +[0-9.]+% +[0-9]+$//' | paste -sd'|')" "the largest first"
assert_ok "a step that ran twice on one content is named" grep -qx 'gates that ran a step twice on one content: 1, 20 seconds' <<<"$out"
assert_ok "with both runs" grep -qx '  run 00.4 after run 00.3: 1 steps, 20 seconds' <<<"$out"
waste
assert_eq "5 gates in 7 days, 240 step-seconds, 48 per gate" "$(head -n 1 <<<"$out")" "the default period is 7 days"

echo "-- one step, and JSON"
waste --days 2 --step lint
assert_eq "4 gates in 2 days, 25 step-seconds, 6 per gate" "$(head -n 1 <<<"$out")" "--step counts that step alone"
assert_eq "" "$(row unit)" "and shows no other"
waste --days 2 --step nosuch
assert_eq 1 "$rc" "a step no gate had exits 1"
assert_ok "and names it" grep -q '^devbox waste: no gate record of step nosuch since ' <<<"$out"
waste --days 2 --json
if command -v python3 >/dev/null; then
  assert_eq "4 200 100 no-map 100 0.5 00.4 00.3 20" "$(python3 -c '
import json, sys
d = json.load(sys.stdin)
r, t = d["reasons"][0], d["reruns"][0]
print(d["gates"], d["seconds"], d["full_test_seconds"], r["reason"], r["seconds"], r["share"], t["run"], t["earlier_run"], d["rerun_seconds"])' <<<"$out")" \
    "--json holds the same data"
else
  echo "  SKIP the JSON parse: no python3"
fi

echo "-- arguments"
for args in "--days" "--days 0" "--days x" "--step Bad!" "extra"; do
  # shellcheck disable=SC2086  # the words of one case
  waste $args
  assert_eq 2 "$rc" "waste $args is refused"
done
rc=0
(cd "$TMP" && GIT_CEILING_DIRECTORIES="$TMP" bash "$REPO/client/bin/devbox" waste >/dev/null 2>&1) || rc=$?
assert_eq 2 "$rc" "and so is a directory outside a checkout"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
