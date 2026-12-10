#!/bin/bash
# Admission on memory and I/O pressure (docs/specs/2026-11-15-prep-throughput-design.md
# section 4, row D5): each limit refuses on its own, with a job running and the
# settle time past. tests/pool-pressure-fixture.sh holds the measured failure
# and the fixture.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh

reset_case
hold_job holder 4
granted holder
refuses "memory some at 6.00 over a limit of 5 refuses" 0.00 6.00 0.00
refuses "io full at 11.00 over a limit of 10 refuses" 0.00 0.00 11.00
refuses "memory some AT its limit refuses too: healthy is below it" 0.00 5.00 0.00
pressure 90.00 4.99 9.99 80.00
try_run 4 3
assert_eq "0" "$RC" "every pressure reading just below its limit admits, and io some at 80 is not read: io is judged by full"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
