#!/bin/bash
# A run that waits in the queue reads the host's capacity again on every pass.
#
# The incident, MEASURED on a live host: an operator raised DEVBOX_MAX_JOBS in
# the config while runs were queued. New runs used the new limit, but the run at
# the head of the queue kept the limit its process read at start. Only the head
# may take tokens, so every run behind it waited as well, with free job slots,
# free tokens and idle CPU, until a running job ended.
#
# Each case below queues a waiter behind a full job limit held by a live
# process, changes the config under it, and judges the waiter while that holder
# still runs. A waiter that is granted only after the holder ends proves
# nothing, so no case here ends a holder before its waiter is judged.
#
# The pool is driven as a COPY whose two host paths, /etc/devbox/config and
# /proc/meminfo, point into one mktemp dir. Both redirects are ASSERTED before
# any case runs, for the reason tests/test-pool-capacity.sh gives: a source that
# renamed either path would leave this file driving a pool with no fixture.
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
TMP="$(mktemp -d)"

# Holders and waiters are live processes, so a trap removes them on every path
# out, a run-tests.sh timeout included.
LIVE=()
cleanup() {
  local p
  for p in ${LIVE[@]+"${LIVE[@]}"}; do
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ the fixture, and the proof that it is the fixture ═══════════════════════

FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
POOL="$FAKE/server/bin/devbox-pool"
CONFIG="$TMP/etc-config"
MEMFIX="$TMP/meminfo"
STATE="$TMP/state"
SOURCED="$TMP/sourced"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#^MEMINFO=/proc/meminfo\$#MEMINFO=$MEMFIX#" \
  "$REPO/server/bin/devbox-pool" >"$POOL"

assert_ok "the copy under test reads the fixture config file, not the host's" \
  grep -q "$CONFIG" "$POOL"
assert_fail "and no real /etc/devbox/config read survives in it" \
  grep -q "/etc/devbox/config" "$POOL"
assert_eq "1" "$(grep -c "^MEMINFO=$MEMFIX\$" "$POOL")" \
  "the copy reads the fixture meminfo, so the memory rule admits a second job on any host"

# Far more memory than the default reserve and headroom ask for, so only the
# job limit decides each grant below.
printf 'MemTotal:       67108864 kB\nMemAvailable:   62914560 kB\nSwapTotal:      0 kB\nSwapFree:       0 kB\n' >"$MEMFIX"

# Every capacity name is unset, so the config file is the only source of the
# job limit. The deadline is cut to 30 seconds, far above any wait a case here
# makes and far below run-tests.sh's timeout, so a waiter that never sees the
# change fails here rather than hanging. DEVBOX_MIN_WAIT stays at 60, so no
# partial grant can stand in for the change under test.
waiter() {
  env -u DEVBOX_TOTAL_TOKENS -u DEVBOX_TOKENS -u DEVBOX_MAX_JOBS \
      -u DEVBOX_MEMORY_RESERVE -u DEVBOX_MEMORY_HEADROOM \
      DEVBOX_POOL_DIR="$STATE" DEVBOX_MIN_WAIT=60 DEVBOX_POOL_DEADLINE=30 DEVBOX_POOL_POLL=1 \
      bash "$POOL" acquire 1 1 >"$TMP/out" 2>"$TMP/err" &
  WAITER=$!
  LIVE+=("$WAITER")
}

# A config whose every sourcing appends a line to $SOURCED, so a case can count
# how often the pool read it. Its mtime goes to the second given in $1, which is
# never the current one, so the pool's stamp settles at once.
conf() {
  local mtime="$1"; shift
  { printf 'echo x >>%s\n' "$SOURCED"; printf '%s\n' "$@"; } >"$CONFIG"
  touch -d "@$mtime" "$CONFIG"
}
NOW="$(date +%s)"

# A live process standing in for a running job, and a grant file keyed to it.
hold() {
  sleep 300 &
  HOLDER=$!
  LIVE+=("$HOLDER")
  printf '%s\n' "$1" >"$STATE/grants/$HOLDER"
}

# The holder, and a waiter a failed case left queuing. Without the second, that
# waiter puts its ticket back in the next case's queue/ and heads it, so one
# failure would read as three.
end_case() {
  kill "$HOLDER" "$WAITER" 2>/dev/null
  wait "$HOLDER" "$WAITER" 2>/dev/null
}

fresh_state() {
  rm -rf "$STATE"
  mkdir -p "$STATE/grants" "$STATE/meta" "$STATE/queue"
  : >"$SOURCED"
}

# Until the waiter's ticket is in queue/, proving it queued rather than was
# granted at once.
wait_queued() {
  local _
  for _ in $(seq 1 50); do
    compgen -G "$STATE/queue/*.$WAITER" >/dev/null && return 0
    sleep 0.1
  done
  return 1
}

# Until the waiter exits, for at most $1 seconds. Sets WRC to its status, or to
# "running" when it did not exit in time.
wait_exit() {
  local _
  WRC=running
  for _ in $(seq 1 $(($1 * 10))); do
    if ! kill -0 "$WAITER" 2>/dev/null; then
      WRC=0
      wait "$WAITER" 2>/dev/null || WRC=$?
      return 0
    fi
    sleep 0.1
  done
}

# ═══ a raised job limit reaches the run that is already queued ═══════════════

fresh_state
conf "$((NOW - 100))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=1
hold 1
waiter
assert_ok "the waiter queues behind a job limit of 1 that one live job fills" wait_queued

# An unchanged config is not read again: the stamp holds, so three passes cost
# three stats and no sourcing.
sleep 1
before="$(wc -l <"$SOURCED")"
sleep 3
assert_eq "$before" "$(wc -l <"$SOURCED")" \
  "three passes over an unchanged config source it no more times"
assert_eq "running" "$(kill -0 "$WAITER" 2>/dev/null && echo running)" \
  "and the waiter still queues, because the job limit is still full"

conf "$((NOW + 100))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=2
wait_exit 6
assert_eq "0" "$WRC" \
  "after the config raises DEVBOX_MAX_JOBS to 2, the queued waiter is granted within a few passes"
assert_eq "1" "$(cat "$TMP/out")" "and it is granted the token it asked for"
assert_ok "while the job that filled the old limit is still running" kill -0 "$HOLDER"
assert_ok "stderr names the key, the file, the old value and the new one" \
  contains "DEVBOX_MAX_JOBS in $CONFIG changed from 1 to 2 while this run queued; the new job limit applies from this pass" "$(cat "$TMP/err")"

# ═══ a bad value read while queued keeps the run waiting ═════════════════════
#
# Start-up refuses DEVBOX_MAX_JOBS=0 with exit 2 (tests/test-pool-capacity.sh).
# A waiting run must not: an operator mid-edit would end every queued gate.

end_case
fresh_state
conf "$((NOW - 100))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=1
hold 1
waiter
assert_ok "a second waiter queues behind the same full job limit" wait_queued

conf "$((NOW + 200))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=0
wait_exit 3
assert_eq "running" "$WRC" \
  "a config rewritten to DEVBOX_MAX_JOBS=0 does not end the waiting run with exit 2"
err="$(cat "$TMP/err")"
assert_ok "stderr names the refused value and its origin" \
  contains "refusing '0' as this pool's job limit, from DEVBOX_MAX_JOBS in $CONFIG" "$err"
assert_ok "and says the run keeps its last good value" \
  contains "This run keeps its job limit of 1 and goes on queuing" "$err"

# The same bad value under a new stamp is said once, not once per change.
conf "$((NOW + 210))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=0
sleep 2
assert_eq "1" "$(grep -c "refusing '0'" "$TMP/err")" \
  "the same refused value is said once, however often the file is touched"

conf "$((NOW + 220))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=2
wait_exit 6
assert_eq "0" "$WRC" "once the config is fixed to 2, the waiter is granted"
assert_ok "while the job that filled the limit is still running" kill -0 "$HOLDER"
assert_ok "and the change it took is from the last good value, 1, to 2" \
  contains "DEVBOX_MAX_JOBS in $CONFIG changed from 1 to 2" "$(cat "$TMP/err")"

# ═══ a config that does not parse keeps the run waiting ══════════════════════
#
# bash stops at a syntax error, so a read of that file is half a capacity, and
# _config_key falls back to nproc and 3 for it. A waiting run keeps its values.

end_case
fresh_state
conf "$((NOW - 100))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=1
hold 1
waiter
assert_ok "a third waiter queues behind the same full job limit" wait_queued

conf "$((NOW + 300))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=1 'if then'
wait_exit 3
assert_eq "running" "$WRC" \
  "a config that does not parse leaves the run queued, not granted on a default of 3 jobs"
assert_ok "stderr says the file does not parse and which values the run keeps" \
  contains "$CONFIG does not parse now, so this run keeps its total of 8 and its job limit of 1" "$(cat "$TMP/err")"

conf "$((NOW + 310))" DEVBOX_TOTAL_TOKENS=8 DEVBOX_MAX_JOBS=2
wait_exit 6
assert_eq "0" "$WRC" "once the file parses again with a limit of 2, the waiter is granted"
assert_ok "while the job that filled the limit is still running" kill -0 "$HOLDER"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
