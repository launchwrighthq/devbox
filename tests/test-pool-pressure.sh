#!/bin/bash
# Admission on pressure, its rule and its keys (docs/specs/2026-11-15-prep-throughput-design.md
# section 4, row D5): the tokens rule when no pressure reading exists or
# DEVBOX_ADMISSION=tokens asks for it, a bad admission key refused by name, the
# keys read again while a run queues, and a reading that does not parse.
# tests/pool-pressure-fixture.sh holds the measured failure and the fixture;
# tests/test-pool-pressure-*.sh hold the other rows.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/pool-pressure-fixture.sh
source ./pool-pressure-fixture.sh

assert_eq "1" "$(grep -c '^PRESSURE_DIR=/proc/pressure$' "$POOL_SRC")" \
  "devbox-pool reads every pressure figure through one PRESSURE_DIR line"
assert_eq "1" "$(grep -c "^PRESSURE_DIR=$PRESS\$" "$FAKE_POOL")" \
  "and the test copy reads that line from the fixture"
assert_eq "1" "$(grep -c '^PROC_STAT=/proc/stat$' "$POOL_SRC")" \
  "devbox-pool reads the idle share through one PROC_STAT line"
assert_eq "1" "$(grep -c "^PROC_STAT=$STAT\$" "$FAKE_POOL")" \
  "and the test copy reads that line from the fixture"
assert_eq "0" "$(grep -c 'DEVBOX_ADMIT_CPU_PRESSURE\|pressure/cpu\|avg10 cpu' "$POOL_SRC")" \
  "devbox-pool reads no CPU pressure at all"

# ═══ D5a: no pressure readings, and the rollback switch ══════════════════════
reset_case
rm -f "$PRESS"/*
EXTRA=(DEVBOX_TOTAL_TOKENS=4)
hold_job holder 4
assert_ok "with no pressure files, a run is still granted" granted holder
try_run 4 3
assert_eq "75" "$RC" "and the tokens rule refuses a second run for want of tokens"
assert_eq "1" "$(grep -cx 'devbox-pool: no pressure readings, admitting on tokens' <<<"$ERR")" \
  "and says once, over several passes, that it admits on tokens"
assert_eq "skipped no pressure readings in $PRESS, so the pool admits on tokens" "$(pool admission)" \
  "the admission line says the same, as skipped"
assert_ok "status names the rule it runs" grep -qF "admission: tokens, because $PRESS gives no pressure readings" <<<"$(pool status)"

reset_case
EXTRA=(DEVBOX_TOTAL_TOKENS=4 DEVBOX_ADMISSION=tokens)
hold_job holder 4
granted holder
try_run 4 3
assert_eq "75" "$RC" "DEVBOX_ADMISSION=tokens refuses a second run for want of tokens on a calm host"
assert_fail "and prints no pressure line" grep -q 'pressure readings' <<<"$ERR"
assert_eq "4/4 1/6" "$(pool status | head -1)" "status counts tokens against DEVBOX_TOTAL_TOKENS"
assert_eq "skipped tokens, from DEVBOX_ADMISSION in this environment" "$(pool admission)" \
  "the admission line is skipped, naming where tokens came from"

reset_case
printf 'DEVBOX_ADMISSION=tokens\n' >"$CONF"
assert_eq "skipped tokens, from DEVBOX_ADMISSION in $CONF" "$(pool admission)" \
  "the config file sets the rule"
: >"$CONF"

# A typo stops the pool and names the key: read as "no limit", it would admit
# while every line said the limit held.
for bad in DEVBOX_ADMISSION=token DEVBOX_ADMIT_SETTLE=0 DEVBOX_ADMIT_SETTLE=030 DEVBOX_ADMIT_CPU_IDLE=0 \
           DEVBOX_ADMIT_CPU_IDLE=101 DEVBOX_ADMIT_MEMORY_PRESSURE=05 DEVBOX_ADMIT_IO_PRESSURE=x \
           DEVBOX_ADMIT_BUSY_DELAY=060 DEVBOX_ADMIT_BUSY_DELAY=1000000 DEVBOX_ADMIT_BUSY_DELAY=-1; do
  EXTRA=("$bad")
  rc=0; err="$(pool status 2>&1 >/dev/null)" || rc=$?
  assert_eq "2" "$rc" "$bad is refused with exit 2"
  assert_ok "  naming the key and its origin" grep -qF "as ${bad%%=*}, from ${bad%%=*} in this environment" <<<"$err"
done
EXTRA=(DEVBOX_ADMIT_CPU_IDLE=100)
assert_ok "a limit of 100 is a limit" pool status
printf 'DEVBOX_ADMIT_IO_PRESSURE=0\n' >"$CONF"
EXTRA=()
rc=0; err="$(pool status 2>&1 >/dev/null)" || rc=$?
assert_eq "2" "$rc" "a bad limit in the config file is refused too"
assert_ok "  naming the file" grep -qF "as DEVBOX_ADMIT_IO_PRESSURE, from DEVBOX_ADMIT_IO_PRESSURE in $CONF" <<<"$err"
: >"$CONF"

# A queued run reads the admission keys again when the config changes, as it
# reads the job limit: a run that kept the limit it started with waited on the
# old one while the operator's new one admitted every run behind it.
reset_case
hold_job holder 4
granted holder
idle 10
penv
env "${PENV[@]}" bash "$FAKE_POOL" run --max-wait 10 4 1 -- true >/dev/null 2>"$OUT/err-reread" &
waiter=$!
LIVE+=("$waiter")
sleep 2
printf 'DEVBOX_ADMIT_CPU_IDLE=5\n' >"$CONF"
rc=0; wait "$waiter" || rc=$?
assert_eq "0" "$rc" "a queued run held by busy cores is granted once the config lowers the idle limit below them"
assert_ok "  and says the limit changed" grep -qF "to 5, from DEVBOX_ADMIT_CPU_IDLE in $CONF, while this run queued" "$OUT/err-reread"
: >"$CONF"

# A pressure file that does not parse is no reading, so the run admits on
# tokens and says so, as a host without the files does.
reset_case
EXTRA=(DEVBOX_TOTAL_TOKENS=4)
hold_job holder 2
granted holder
printf 'some avg10=x\n' >"$PRESS/memory"
try_run 2 3
assert_eq "0" "$RC" "a reading that does not parse leaves the tokens rule, which grants 2 of 4 tokens"
assert_ok "  and the run says it admits on tokens" grep -qx 'devbox-pool: no pressure readings, admitting on tokens' <<<"$ERR"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
