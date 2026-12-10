#!/bin/bash
# Admission asks the machine, not only the count, and it asks for a fixed
# headroom (spec A1).
#
# DEVBOX_MAX_JOBS is a worst case: the box's RAM divided by the per-workspace
# cap, which assumes every gate has grown to its cap. MEASURED once: every gate
# held under half its cap, the pool read full and refused another, a third of
# the tokens sat unusable with jobs queued behind it, and the box ran mostly
# idle. The rule that followed charged every new job the whole cap and every
# young job a ramp on top, and MEASURED again: one host refused a job with three
# quarters of a cap free beyond the reserve and the ramp, at under a third of
# its CPU.
#
# The functions are EXTRACTED FROM THE SHIPPED FILE AND RUN, with the one
# impure reader replaced, so a case cannot pass over a rule that has stopped
# being applied. The end-to-end cases run a copy of the pool whose one meminfo
# path names a fixture.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens
REPO="$(cd .. && pwd)"
POOL="$REPO/server/bin/devbox-pool"

FNS="$(awk '/^_bytes_of\(\) \{/,/^\}/' "$POOL")
$(awk '/^_memory_admits\(\) \{/,/^\}/' "$POOL")"
assert_ok "the admission functions were found in the shipped pool" test -n "$FNS"

# $1 available, $2 reserve, $3 headroom, $4 running jobs. Empty available
# stands for a /proc/meminfo this host cannot read.
admits() {
  bash -c "$FNS"'
    _mem_available_bytes() { [ -n "'"$1"'" ] || return 1; printf "%s" "'"$1"'"; }
    MEMORY_RESERVE="'"$2"'"; MEMORY_HEADROOM="'"$3"'"
    _memory_admits "'"$4"'"'
}
g() { printf '%s' "$(( $1 * 1024 * 1024 * 1024 ))"; }
MB=$((1024 * 1024))

# ── the shape parser ─────────────────────────────────────────────────────────
bytes() { bash -c "$FNS"'
  _bytes_of "'"$1"'"'; }
assert_eq "12884901888" "$(bytes 12g)" "12g is parsed as bytes"
assert_eq "12582912"    "$(bytes 12m)" "and 12m"
assert_eq "12288"       "$(bytes 12k)" "and 12k"
assert_eq "12"          "$(bytes 12)"  "a bare integer is already bytes"
assert_fail "a value that is not that shape is refused, not guessed at" bytes "12gb"
assert_fail "and neither is a negative one" bytes "-12g"

# ── the rule: MemAvailable - reserve >= headroom ─────────────────────────────
assert_ok "reserve plus headroom exactly admits" admits "$(g 18)" 6g 12g 3
assert_fail "one MB below it does not" admits "$(( $(g 18) - MB ))" 6g 12g 3
assert_ok "a larger headroom free admits" admits "$(g 40)" 6g 12g 3
assert_ok "the headroom is the operator's: 4g asks for less" admits "$(g 11)" 6g 4g 3
assert_fail "and a reserve of 8g asks for more" admits "$(g 19)" 8g 12g 3

# ── it only ever narrows ─────────────────────────────────────────────────────
#
# A host that cannot answer must behave exactly as it did before this existed,
# or raising DEVBOX_MAX_JOBS would oversubscribe the RAM.
assert_ok "an unreadable /proc/meminfo admits, leaving the count in charge" \
  admits "" 6g 12g 3
assert_ok "a headroom this file cannot parse admits too, and status names it" \
  admits "$(g 1)" 6g "twelve" 3

# ── the safety valve ─────────────────────────────────────────────────────────
#
# Whatever else on the box is holding memory, refusing the FIRST job turns a
# busy devbox into an idle one nobody can use, and that one job is still bounded
# by its own cgroup cap.
assert_ok "the first job is admitted however little is free" admits "$(g 0)" 6g 12g 0
assert_fail "but the second is not, on the same reading" admits "$(g 0)" 6g 12g 1

# ── the cap, the ramp and the young-job count are gone ───────────────────────
for word in DEVBOX_MEMORY_RAMP_SECONDS DEVBOX_MEMORY_RAMP_ESTIMATE _young_jobs WORKSPACE_MEMORY; do
  assert_eq "0" "$(grep -c "^[^#]*$word" "$POOL")" "no line of code in devbox-pool reads $word"
done

# ═══ end to end: a copy of the pool whose meminfo is a fixture ═══════════════
TMP="$(mktemp -d)" || exit 1
LIVE=()
cleanup() {
  [ "${#LIVE[@]}" -eq 0 ] || kill "${LIVE[@]}" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$TMP/fake/server/bin" "$TMP/fake/lib" "$TMP/pool"
cp "$REPO/lib/devbox-lib.sh" "$TMP/fake/lib/devbox-lib.sh"
MEMFIX="$TMP/meminfo"
sed -e "s#^MEMINFO=/proc/meminfo\$#MEMINFO=$MEMFIX#" "$POOL" >"$TMP/fake/server/bin/devbox-pool"
FAKE_POOL="$TMP/fake/server/bin/devbox-pool"
assert_eq "1" "$(grep -c '^MEMINFO=/proc/meminfo$' "$POOL")" \
  "devbox-pool reads every memory figure through one MEMINFO line"
assert_eq "1" "$(grep -c "^MEMINFO=$MEMFIX\$" "$FAKE_POOL")" \
  "and the test copy reads that line from the fixture"

# $1 MemAvailable in kB, $2 SwapTotal in kB, $3 SwapFree in kB.
meminfo() {
  printf 'MemTotal:       67108864 kB\nMemFree:         1048576 kB\nMemAvailable:   %s kB\nSwapCached:            0 kB\nSwapTotal:      %s kB\nSwapFree:       %s kB\n' \
    "$1" "$2" "$3" >"$MEMFIX"
}
pool() {
  env DEVBOX_POOL_DIR="$TMP/pool" DEVBOX_TOTAL_TOKENS=32 DEVBOX_MAX_JOBS=4 DEVBOX_MIN_WAIT=0 \
    DEVBOX_POOL_POLL=1 DEVBOX_MEMORY_RESERVE=6g DEVBOX_MEMORY_HEADROOM=12g \
    bash "$FAKE_POOL" "$@"
}

# Two YOUNG jobs, granted this second. The ramp rule charged each of them an
# estimate on top of the memory they already hold, and the headroom rule
# charges them nothing beyond what MemAvailable already counts.
now="$(date +%s)"
mkdir -p "$TMP/pool/grants" "$TMP/pool/meta"
for _ in 1 2; do
  sleep 300 &
  LIVE+=("$!")
  echo 4 >"$TMP/pool/grants/$!"
  printf '%s %s young\n' "$(awk '{print $22}' "/proc/$!/stat")" "$now" >"$TMP/pool/meta/$!"
done

KB18G=$((18 * 1024 * 1024))
meminfo "$KB18G" 16777216 16777216
rc=0; pool run --max-wait 1 4 1 -- true >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "with two young jobs running, MemAvailable at reserve plus headroom admits a third"
meminfo "$((KB18G - 1024))" 16777216 16777216
rc=0; pool run --max-wait 1 4 1 -- true >/dev/null 2>&1 || rc=$?
assert_eq "75" "$rc" "and 1 MB below it the third job waits, until its own ceiling ends the wait"

# ── status prints swap in use beside MemAvailable (R28, the pool's part) ─────
#
# 60 % of a 16G swap in use. Swap is what now absorbs a burst the headroom let
# in, so the operator reads it on the same line as the rule that admitted it.
meminfo $((20 * 1024 * 1024)) 16777216 6710886
assert_eq "       memory: 20.0G available, 6.0G reserved, a job needs 12.0G headroom, swap 9.6G in use of 16.0G, so the next job fits" \
  "$(pool status | grep '^       memory: ')" \
  "status prints MemAvailable, the reserve, the headroom, swap in use and that the next job fits"
meminfo "$((KB18G - 1024))" 0 0
assert_eq "       memory: 17.9G available, 6.0G reserved, a job needs 12.0G headroom, no swap, so the next job waits" \
  "$(pool status | grep '^       memory: ')" \
  "and a host with no swap says so, and that the next job waits"
printf 'MemTotal: 1 kB\n' >"$MEMFIX"
assert_ok "a meminfo with no MemAvailable is named, and the job limit stays the only rule" \
  grep -q "^       $MEMFIX cannot be read here, so the job limit above is the only admission rule\$" \
  <<<"$(pool status)"
meminfo $((20 * 1024 * 1024)) 16777216 6710886
assert_ok "a headroom this file cannot parse is named on the status line" \
  grep -q "DEVBOX_MEMORY_HEADROOM is twelve, which is not a size" \
  <<<"$(env DEVBOX_POOL_DIR="$TMP/pool" DEVBOX_TOTAL_TOKENS=32 DEVBOX_MAX_JOBS=4 DEVBOX_MEMORY_HEADROOM=twelve bash "$FAKE_POOL" status)"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
