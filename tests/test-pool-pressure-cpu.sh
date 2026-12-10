#!/bin/bash
# Admission on the idle share of all cores, and never on CPU pressure
# (docs/specs/2026-11-15-prep-throughput-design.md section 4, row D5), with a
# job running and the settle time past. tests/pool-pressure-fixture.sh holds the
# measured failure and the fixture.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh

reset_case
hold_job holder 4
granted holder
# The measured failure of a CPU pressure rule: a single fork-heavy gate read
# high CPU pressure while most of the host's cores stood idle.
pressure 90.00 0.00 0.00
try_run 4 3
assert_eq "0" "$RC" "cpu some at 90.00 with 60 % of the cores idle grants: CPU pressure is never read"
idle 10
refuses "10 % of the cores idle refuses the next run" 0.00 0.00 0.00
idle 25
try_run 4 3
assert_eq "0" "$RC" "25 % idle, exactly the limit, admits: healthy is at least it"
idle 10
assert_ok "status says why the next job waits" grep -qE 'admission: pressure, .*cpu idle 10\.00 \(at least 25\).*so the next job waits$' <<<"$(pool status)"
EXTRA=(DEVBOX_ADMIT_CPU_IDLE=5)
try_run 4 3
assert_eq "0" "$RC" "DEVBOX_ADMIT_CPU_IDLE moves the idle limit"

# A /proc/stat that cannot be read refuses a pass with a job running, and never
# sends the host back to tokens: /proc/pressure decides that.
EXTRA=()
idle 60
kill "$WRITER" 2>/dev/null; wait "$WRITER" 2>/dev/null; WRITER=""
rm -f "$STAT"
try_run 4 3
assert_eq "75" "$RC" "a missing /proc/stat refuses the next run while a job runs"
assert_fail "  and the run does not fall back to tokens" grep -q 'no pressure readings' <<<"$ERR"
assert_eq "skipped $STAT holds no cpu line this program reads, so every pass with a job running refuses" \
  "$(pool admission)" "the admission line is skipped, never ok, when the idle share cannot be read"
printf 'cpu  1 0 0 1 0 0 0 0 0 0\n' >"$STAT"
try_run 4 3
assert_eq "75" "$RC" "a /proc/stat that never moves is no reading, and refuses too"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
