#!/bin/bash
# One admission at a time, the worker hint and cpu.weight by age
# (docs/specs/2026-11-15-prep-throughput-design.md section 4, rows D6 to D8).
# tests/pool-pressure-fixture.sh holds the measured failure and the fixture.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh

# ═══ D6: one admission at a time, and an empty host admits at once ═══════════
reset_case
EXTRA=(DEVBOX_ADMIT_SETTLE=6)
hold_job a 8
granted a
start=$SECONDS
hold_job b 8
assert_ok "the second run on a healthy host is granted" granted b
waited=$((SECONDS - start))
assert_ok "only once the 6s settle time after the first grant has passed (waited ${waited}s)" test "$waited" -ge 5
try_run 4 2
assert_eq "75" "$RC" "a third run inside the settle time of the second is not granted"

reset_case
pressure 90.00 50.00 90.00; idle 1
hold_job a 8
assert_ok "an empty host grants at once under any pressure, with 1 % of its cores idle" granted a
assert_ok "  with no wait" grep -qx '==> granted 8 tokens after 0s' "$OUT/err-a"

# ═══ D7: the grant is a worker hint ══════════════════════════════════════════
reset_case
hold_job a 12
granted a
hold_job b 12
granted b
hold_job c 12
granted c
assert_eq "12 8 5" "$(cat "$OUT/tokens-a" "$OUT/tokens-b" "$OUT/tokens-c" | tr '\n' ' ' | sed 's/ $//')" \
  "DEVBOX_TOKENS is 16 cores over the jobs with this one, rounded down, at most the want of 12"
assert_eq "12 8 5" "$(cat "$POOL"/grants/* | sort -rn | tr '\n' ' ' | sed 's/ $//')" \
  "and each grant file holds that hint"
assert_ok "the grant line names the hint" grep -qx '==> granted 8 of 12 tokens after [0-9]*s' "$OUT/err-b"
assert_eq "25/16 3/6" "$(pool status | head -1)" "held is the sum of the running hints"

reset_case
EXTRA=(FAKE_CORES=4)
hold_job a 8
granted a
hold_job b 8
granted b
hold_job c 8
granted c
assert_eq "4 2 2" "$(cat "$OUT/tokens-a" "$OUT/tokens-b" "$OUT/tokens-c" | tr '\n' ' ' | sed 's/ $//')" \
  "on 4 cores the hint never falls below 2"
reset_case
hold_job a 3
granted a
assert_eq "3" "$(cat "$OUT/tokens-a")" "and never rises above the want"

# ═══ D8: cpu.weight by age ═══════════════════════════════════════════════════
#
# Five gates, each in a container with a fixture cgroup, granted one settle
# time apart. DEVBOX_CPU_LIMIT=0, as on every host the spec measured, so the
# weight is the only thing written besides `max`.
# The container ws-$1, whose 64-character id repeats the letter $2.
mk_container() {
  local name="$1" id dir
  id="$(printf "${2}%.0s" $(seq 64))"
  printf '%s\n' "$id" >"$KNOWN/ws-$name"
  dir="$CG/system.slice/docker-$id.scope"
  mkdir -p "$dir"
  printf 'max 100000\n' >"$dir/cpu.max"
  printf '100\n' >"$dir/cpu.weight"
  printf '%s' "$dir" >"$OUT/dir-$name"
}
weight() { cat "$(cat "$OUT/dir-$1")/cpu.weight"; }
weights() { local n; for n in "$@"; do printf '%s ' "$(weight "$n")"; done | sed 's/ $//'; }
ws_job() {
  penv
  env "${PENV[@]}" NAME="$1" bash "$FAKE_POOL" run --label lab 4 1 -- docker exec -i -u dev "ws-$1" bash -c "$GATE" \
    >/dev/null 2>"$OUT/err-$1" &
  LIVE+=("$!")
  printf '%s' "$!" >"$OUT/pid-$1"
}
reset_case
for n in a b c d e; do mk_container "$n" "$n"; done
for n in a b c; do ws_job "$n"; granted "$n"; done
assert_eq "1000 500 250" "$(weights a b c)" \
  "after three grants the oldest gate has 1000, and each newer one half the one before"
for n in d e; do ws_job "$n"; granted "$n"; done
assert_eq "1000 500 250 125 100" "$(weights a b c d e)" "and none falls below 100"
assert_eq "max 100000" "$(cat "$(cat "$OUT/dir-a")/cpu.max")" "DEVBOX_CPU_LIMIT=0 leaves cpu.max at max"
touch "$OUT/stop-a"
wait "$(cat "$OUT/pid-a")" 2>/dev/null
assert_eq "1000 500 250 125" "$(weights b c d e)" "after the oldest releases, every newer gate moves up one place"
assert_eq "100" "$(weight a)" "and the released workspace is back at 100"
kill -KILL "$(cat "$OUT/pid-c")" 2>/dev/null
wait "$(cat "$OUT/pid-c")" 2>/dev/null
pool status >/dev/null
assert_eq "1000 500 250" "$(weights b d e)" "a holder that died is reaped, and the reap re-weighs the rest"
assert_eq "100" "$(weight c)" "  with the dead holder's workspace back at 100"

# DEVBOX_CPU_LIMIT=1 writes the hint as the cores of cpu.max, and the weight
# stays the age.
reset_case
mk_container a a
EXTRA=(DEVBOX_CPU_LIMIT=1)
ws_job a
granted a
assert_eq "400000 100000" "$(cat "$(cat "$OUT/dir-a")/cpu.max")" "DEVBOX_CPU_LIMIT=1 limits the gate to its hint in cores"
assert_eq "1000" "$(weight a)" "  and its weight is the age's, not 100 per core"
touch "$OUT/stop-a"
wait "$(cat "$OUT/pid-a")" 2>/dev/null
assert_eq "100000 100000|100" "$(cat "$(cat "$OUT/dir-a")/cpu.max")|$(weight a)" \
  "the release writes the idle limit and weight back"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
