#!/bin/bash
# `devbox flaky`: the files that passed on their retry alone, from the records
# of a period or of one gate. The records are written by hand in the format of
# client/libexec/devbox-record, so each count below is known.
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
flaky() { rc=0; out="$(cd "$CO" && bash "$REPO/client/bin/devbox" flaky "$@" 2>&1)" || rc=$?; }
# gate_record <run> <hours ago> <line>...: one record, its fields split by `|`.
gate_record() {
  local run="$1" at=$((NOW - $2 * 3600)) line
  shift 2
  mkdir -p "$RECORDS"
  {
    printf 'run\t%s\nat\t%s\nbranch\tmain\nscope\tfull\ncomplete\t1\nstep\tunit\tk\tpass\t9\t0\tfull\n' "$run" "$at"
    for line in "$@"; do printf '%s\n' "${line//|/$'\t'}"; done
  } >"$RECORDS/$run.record"
}

flaky
assert_eq 1 "$rc" "with no record it exits 1"
assert_ok "and names the period and the folder" grep -qE "^devbox flaky: no gate record since [0-9-]+ [0-9:]+ under $RECORDS$" <<<"$out"

gate_record 00.1 240 'file|unit|vitest|t/old.ts|flaky|1|fail'
gate_record 00.2 30 'file|unit|vitest|t/a.ts|flaky|1|fail' 'file|unit|vitest|t/b.ts|pass|1' 'file|api|pytest|t/c.py|flaky|1|fail'
gate_record 00.3 20 'file|unit|vitest|t/b.ts|fail|1|fail' 'file|api|pytest|t/c.py|flaky|1|fail'
gate_record 00.4 10 'file|unit|vitest|t/a.ts|pass|1'
flaky
assert_eq "0|    2  api  t/c.py  last in run 00.3|    1  unit  t/a.ts  last in run 00.2" "$rc|$(paste -sd'|' <<<"$out")" \
  "the files of the last 7 days, the most often flaky first; a file that failed twice is not flaky"
flaky --days 30
assert_eq 3 "$(wc -l <<<"$out")" "--days widens the period"
flaky --run 00.2
assert_eq "    1  api  t/c.py  last in run 00.2|    1  unit  t/a.ts  last in run 00.2" "$(paste -sd'|' <<<"$out")" "--run reads one gate"
flaky --run 00.4
assert_eq "0 no flaky test file in run 00.4" "$rc $out" "a gate with none exits 0 and says so"
flaky --run 00.1
assert_eq 0 "$rc" "--run has no period"
flaky --run 99.9
assert_eq "1 devbox flaky: no gate record of run 99.9 under $RECORDS" "$rc $out" "an unknown run exits 1"
flaky --run 00.3 --json
assert_eq "{\"run\":\"00.3\",\"gates\":1,\"files\":[{\"step\":\"api\",\"path\":\"t/c.py\",\"count\":1,\"last_run\":\"00.3\",\"last_at\":$((NOW - 72000))}]}" "$out" "--json of one run"
flaky --json
assert_eq "{\"days\":7,\"gates\":3" "$(cut -d, -f1,2 <<<"$out")" "--json of a period"
rm "$RECORDS/00.2.record" "$RECORDS/00.3.record"
flaky --days 7
assert_eq "0 no flaky test file in 1 gates of the last 7 days" "$rc $out" "a period with none exits 0"
for args in "--days" "--days 0" "--run" "--run ../x" "--days 2 --run 00.1" "extra"; do
  # shellcheck disable=SC2086  # the words of one case
  flaky $args
  assert_eq 2 "$rc" "flaky $args is refused"
done

echo "$TESTS_RUN $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
