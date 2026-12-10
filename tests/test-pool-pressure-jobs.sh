#!/bin/bash
# Admission on pressure past the token total, under the job limit
# (docs/specs/2026-11-15-prep-throughput-design.md section 4, rows D5 and D5b).
# tests/pool-pressure-fixture.sh holds the measured failure and the fixture.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh

# ═══ D5: a healthy host grants past the token total ══════════════════════════
reset_case
EXTRA=(DEVBOX_TOTAL_TOKENS=2)
hold_job a 8
assert_ok "under pressure the first run is granted" granted a
hold_job b 8
assert_ok "and a second run on a healthy host, past a token total of 2" granted b
assert_eq "16/16 2/6" "$(pool status | head -1)" \
  "status reports the sum of the hints over the 16 cores, not the token total, and the job limit"
assert_eq "ok pressure: cpu idle 60.00 (at least 25), memory some 0.00 (limit 5), io full 0.00 (limit 10), settle 1s, at most 6 jobs, busy wait off" \
  "$(pool admission)" "the admission line is ok, with each reading beside its limit"
assert_ok "status names the jobs that run beside the job limit" grep -qE '^       admission: pressure, .*, 2 of at most 6 jobs run, so the next job fits$' <<<"$(pool status)"

# ═══ D5b: the job limit holds under pressure ═════════════════════════════════
#
# MEASURED with no job limit under pressure: a host ran more gates than its
# DEVBOX_MAX_JOBS, because each new gate was granted while the running ones were
# still in npm ci or rsync with their cores idle. A healthy host still refuses
# a run past the limit.
reset_case
EXTRA=(DEVBOX_MAX_JOBS=2)
hold_job a 4
granted a
hold_job b 4
assert_ok "under pressure a second run is granted below DEVBOX_MAX_JOBS=2" granted b
try_run 4 3
assert_eq "75" "$RC" "  and a third is refused on a healthy host with 60 % of its cores idle"
assert_eq "8/16 2/2" "$(pool status | head -1)" "  and status names the job limit"
assert_ok "  and the admission line says the next job waits" grep -qE '^       admission: pressure, .*, 2 of at most 2 jobs run, so the next job waits$' <<<"$(pool status)"
assert_eq "pool 8 16 2 2 0 60" "$(pool snapshot | head -1)" "the snapshot names the job limit under pressure"

reset_case
rm -f "$PRESS"/*
EXTRA=(DEVBOX_MAX_JOBS=1 DEVBOX_TOTAL_TOKENS=16)
hold_job a 4
granted a
try_run 4 3
assert_eq "75" "$RC" "with no pressure readings DEVBOX_MAX_JOBS=1 refuses a second run with 12 tokens free"
assert_eq "4/16 1/1" "$(pool status | head -1)" "  and status names the limit"

reset_case
EXTRA=(DEVBOX_MAX_JOBS=1 DEVBOX_TOTAL_TOKENS=16 DEVBOX_ADMISSION=tokens)
hold_job a 4
granted a
try_run 4 3
assert_eq "75" "$RC" "DEVBOX_ADMISSION=tokens keeps DEVBOX_MAX_JOBS=1"
assert_eq "pool 4 16 1 1 0 60" "$(pool snapshot | head -1)" "  and the snapshot names it"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
