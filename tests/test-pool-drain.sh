#!/bin/bash
# The pool on a drained host (docs/specs/2026-11-21-host-drain-design.md,
# section 4): no grant under either admission rule, not even on an empty
# host, every running grant untouched, every queued ticket kept in its place
# until the undrain, and a queue estimate that never says `now`.
#
# MEASURED: an operator had to restart shared hosts and could only wait for
# an idle moment and race the next grant. A drain that let one grant through,
# on an empty host under rule 1 of the pressure rule or after the token
# rule's min wait, is the race again.
#
# tests/pool-pressure-fixture.sh holds the fixture. Its copy of the pool reads
# the drain from $DRAIN, a file this test writes and removes.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

assert_eq "1" "$(grep -c '^DRAIN_FILE=/etc/devbox/drain$' "$POOL_SRC")" \
  "devbox-pool reads the drain through one DRAIN_FILE line"
assert_eq "1" "$(grep -c "^DRAIN_FILE=$DRAIN\$" "$FAKE_POOL")" \
  "  and the copy under test reads the fixture's drain"

# 1763719200 is 2025-11-21T10:00:00Z.
DRAIN_TEXT="drained by the operator since 2025-11-21T10:00:00Z: kernel update"
drain_on() { printf '1763719200 kernel update\n' >"$DRAIN"; }

# ═══ pressure: an empty drained host grants nothing ══════════════════════════
reset_case
drain_on
try_run 4 3
assert_eq "75" "$RC" "under pressure, an empty drained host grants nothing, where rule 1 would grant at once"
assert_ok "  and the run says why it waited" contains "$DRAIN_TEXT, so this run keeps its place in the queue" "$ERR"
assert_eq "" "$(ls "$POOL/grants")" "  and no grant file was written"
rm -f "$DRAIN"
try_run 4 3
assert_eq "0" "$RC" "after the undrain the same run is granted"

# ═══ pressure: a running grant goes on, a queued ticket keeps its place ══════
reset_case
hold_job a 8
granted a
drain_on
try_run 4 3
assert_eq "75" "$RC" "with a job running and the host healthy, a drained host grants nothing"
assert_ok "  and the running grant is untouched" test -e "$POOL/grants/${LIVE[0]}"
assert_ok "  and its gate still runs" kill -0 "${LIVE[0]}"
hold_job b 4
sleep 3
assert_fail "a run queued on the drained host is not granted" test -e "$OUT/tokens-b"
assert_eq "1" "$(find "$POOL/queue" -type f -name '*.*' ! -name '*.tmp' | wc -l | tr -d ' ')" \
  "  and its ticket stays in the queue"
assert_ok "  and the queue estimate puts no start on it" \
  grep -qE '^ticket 1 [0-9]+ [0-9]+ 4 1 lab - -$' <(pool snapshot)
rm -f "$DRAIN"
assert_ok "after the undrain that queued run is granted, from its place in line" granted b

# ═══ tokens: the same refusal under the token rule ═══════════════════════════
reset_case
EXTRA=(DEVBOX_ADMISSION=tokens DEVBOX_TOTAL_TOKENS=16)
drain_on
try_run 4 3
assert_eq "75" "$RC" "under tokens, a drained host with every token free grants nothing"
EXTRA=(DEVBOX_ADMISSION=tokens DEVBOX_TOTAL_TOKENS=16 DEVBOX_MIN_WAIT=0)
try_run 4 3
assert_eq "75" "$RC" "  and the min-wait path grants nothing either"
rm -f "$DRAIN"
try_run 4 3
assert_eq "0" "$RC" "  and after the undrain the run is granted"
reset_case
EXTRA=(DEVBOX_ADMISSION=tokens DEVBOX_TOTAL_TOKENS=16)
hold_job a 4
granted a
drain_on
try_run 4 3
assert_eq "75" "$RC" "under tokens, with a job running, a drained host grants nothing"
assert_ok "  and the running grant is untouched" test -e "$POOL/grants/${LIVE[0]}"

# ═══ the queue estimate never says now ═══════════════════════════════════════
reset_case
assert_eq "now" "$(pool queue-estimate 4 1 | head -1 | cut -d' ' -f1)" "an empty healthy host answers now"
drain_on
est="$(pool queue-estimate 4 1)"
assert_eq "unknown - 0 0/16 0/6 0" "$(head -1 <<<"$est")" \
  "a drained empty host answers unknown with no number, in the line's own format"
assert_ok "  and the admission record follows as the second line" grep -q '^admission pressure 0 ' <<<"$est"
assert_ok "  and the detail names the drain and the way out" \
  contains "$DRAIN_TEXT, so this pool grants nothing until devbox-runner drain off on this host" "$est"
assert_eq "never" "$(pool queue-estimate 20 20 | head -1 | cut -d' ' -f1)" \
  "a min above the total is still never on a drained host, because it stays true after the undrain"
EXTRA=(DEVBOX_ADMISSION=tokens DEVBOX_TOTAL_TOKENS=16)
assert_eq "unknown - 0 0/16 0/6 0" "$(pool queue-estimate 4 1 | head -1)" "  and under tokens the answer is the same"
EXTRA=()

# ═══ admission and status say drained ════════════════════════════════════════
assert_eq "skipped $DRAIN_TEXT, so the pool grants nothing until devbox-runner drain off" \
  "$(pool admission)" "the doctor's admission line is skipped with the drain's words, never ok"
st="$(pool status)"
assert_ok "the status names the drain on its admission line" \
  contains "admission: $DRAIN_TEXT, so this pool grants nothing until devbox-runner drain off; running grants go on" "$st"
assert_fail "  and claims no rule's verdict" contains "so the next job fits" "$(grep 'admission:' <<<"$st")"
assert_eq "0/16 0/6" "$(head -1 <<<"$st")" "  and its first line keeps its format"
printf 'garbage, here\n' >"$DRAIN"
assert_ok "a drain file that does not parse still drains" \
  contains "drained by the operator; $DRAIN does not read as <epoch> <reason>" "$(pool admission)"
try_run 4 2
assert_eq "75" "$RC" "  and the pool grants nothing on it"
rm -f "$DRAIN"
assert_ok "with no drain file the admission line is the rule's own" grep -q '^ok pressure: ' <(pool admission)

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
