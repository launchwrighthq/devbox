#!/bin/bash
# Tests for the token pool, run against a temp state dir rather than /run.
# The reaper case is the one that matters: a killed job must not leak its
# tokens, or the pool drains to zero and every later job waits forever.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens

POOL=../server/bin/devbox-pool
STATE="$(mktemp -d)"
# Removed by a trap rather than by an `rm -rf` at the bottom of the file. That
# line is only reached on the path that runs to the end, and this file spends
# seconds inside timed waits: a Ctrl-C or run-tests.sh's timeout(1) killed it
# mid-run and left the directory in /tmp. An EXIT trap runs on every path out.
trap 'rm -rf "$STATE"' EXIT
export DEVBOX_POOL_DIR="$STATE" DEVBOX_TOKENS=32 DEVBOX_MAX_JOBS=2 DEVBOX_MIN_WAIT=0
# No memory reserve and no headroom, so the memory rule admits every job and
# only the token and job counts this file tests decide a grant. With the
# defaults, the rule read this laptop's MemAvailable: with under 18 GB free the
# pool held each job back, and the file overran run-tests.sh's 120 s limit.
# tests/test-pool-memory-admission.sh tests the memory rule against a fixture.
export DEVBOX_MEMORY_RESERVE=0 DEVBOX_MEMORY_HEADROOM=0

# `status` now prints the machine's load average under its first line, on every
# call, so that ONE line is dropped here and everything else is still compared.
# It carries a number that changes between two runs of this file, and it is the
# only line of this output that is not written from the pool's own state.
# Dropping it by its own words rather than by its indent keeps this case exactly
# as strict as it was about the thing it is testing: a stray GRANT line on an
# empty pool still fails the comparison below.
#
# The memory line is dropped by its own words for the same reason: it reads
# this machine's /proc/meminfo on every call. tests/test-pool-memory-admission.sh
# checks that line against a fixture. The admission line is dropped the same
# way, and tests/test-pool-pressure.sh checks it under both rules.
assert_eq "0/32 0/2" "$(bash "$POOL" status | grep -v 'RESERVED tokens' | grep -v '^       memory: ' | grep -v '^       admission: ')" \
  "a fresh pool is empty"

# A grant from a live PID is respected; this shell is alive, so use its PID.
#
# `status` prints one detail line per grant BELOW its first line, so every
# assertion on the summary reads that first line alone. The empty-pool case
# above deliberately still compares the whole output bar the load line: an empty
# pool has nothing to detail, and a stray line there would be a bug.
mkdir -p "$STATE/grants"
echo 24 >"$STATE/grants/$$"
assert_eq "24/32 1/2" "$(bash "$POOL" status | head -1)" \
  "a live grant counts against the budget"

# A grant from a PID that cannot exist is reaped on the next read.
echo 8 >"$STATE/grants/4194304"
assert_eq "24/32 1/2" "$(bash "$POOL" status | head -1)" \
  "a grant whose process is gone is reaped, so a killed job cannot leak tokens"
assert_fail "the reaped grant file is deleted, not just ignored" \
  test -e "$STATE/grants/4194304"

# `run` is the real entry point: it must hold the grant for the command's
# lifetime and hand the count to the command as DEVBOX_TOKENS.
assert_eq "8" "$(bash "$POOL" run 8 4 -- bash -c 'echo $DEVBOX_TOKENS')" \
  "a job that fits is granted what it wanted, and the count reaches the command"

assert_eq "24/32 1/2" "$(bash "$POOL" status | head -1)" \
  "the grant is released when the command exits, leaving only the held 24"

assert_eq "7" "$(bash "$POOL" run 8 4 -- bash -c 'exit 7'; echo $?)" \
  "run returns the command's exit code, not its own"

# A corrupt grant file must kill the pool, not make it spin. pool_held returns
# non-zero on a bad value, and without a distinct exit code for that the
# acquire loop reads the failure as "no tokens free yet" and waits forever.
#
# The corrupt file has to belong to a LIVE pid, hence $$: _reap runs before
# pool_held and would delete a grant whose process is gone, so a dead pid would
# test the reaper instead of the guard.
printf 'not-a-number\n' >"$STATE/grants/$$"
assert_eq "2" "$(bash "$POOL" run 8 4 -- true >/dev/null 2>&1; echo $?)" \
  "a corrupt grant file exits 2 rather than looping forever"

rm -f "$STATE/grants/$$"

# Real contention, not simulated: DEVBOX_MIN_WAIT=0 above lets every want
# degrade to "take what's free" before it ever waits, so nothing above has
# exercised the flock critical section under two live acquirers, the
# head-of-queue gate, or an actual MIN_WAIT-driven wait. Restore the
# production default for this one pair of assertions.
export DEVBOX_MIN_WAIT=60
bash "$POOL" run 24 8 -- sleep 2 &
bg_pid=$!
# Poll for the background grant instead of assuming a fixed sleep beat it to
# acquiring, which would race (and falsely pass) on a loaded machine.
wait_start=$SECONDS
while [ "$(bash "$POOL" status | head -1)" != "24/32 1/2" ] && [ $((SECONDS - wait_start)) -lt 10 ]; do
  sleep 0.2
done
start=$SECONDS
run_rc=0
timeout 10 bash "$POOL" run 24 8 -- true >/dev/null 2>&1 || run_rc=$?
elapsed=$((SECONDS - start))
wait "$bg_pid"
export DEVBOX_MIN_WAIT=0

assert_eq "0" "$run_rc" \
  "a second 24-token run eventually succeeds once the first releases, rather than hanging past its deadline"
assert_ok "the second run actually blocked instead of degrading to a partial grant at once" \
  test "$elapsed" -ge 1

# MAX_JOBS enforced through the pool itself, not merely inside
# pool_may_grant's own unit test: two live job slots must refuse a third even
# though most of the 32 tokens are still free. DEVBOX_POOL_DEADLINE and
# DEVBOX_POOL_POLL are cut to 1s each so the refusal (which can never
# succeed, since both live grants outlast the wait) surfaces in about a
# second instead of the production default of an hour.
sleep 5 &
extra_pid=$!
echo 4 >"$STATE/grants/$$"
echo 4 >"$STATE/grants/$extra_pid"
run_rc=0
DEVBOX_POOL_DEADLINE=1 DEVBOX_POOL_POLL=1 \
  bash "$POOL" run 4 2 -- true >/dev/null 2>&1 || run_rc=$?
assert_eq "75" "$run_rc" \
  "a third job is refused for want of a job slot even though most tokens are free, and DEADLINE's give-up is 75, the same code the caller's own ceiling gives"
kill "$extra_pid" 2>/dev/null
wait "$extra_pid" 2>/dev/null
rm -f "$STATE/grants/$$" "$STATE/grants/$extra_pid"

# ── the grant's identity and its age ─────────────────────────────────────────
#
# The incident these cover, more than once: a leaked test transaction
# left a gate blocked forever on a Postgres lock. The process stayed ALIVE, so
# `kill -0` never reaped it, its tokens never came back, and every other
# project's gate on that devbox starved. Liveness cannot see that, and neither
# could `status`. meta/<pid> records the two things that can: the process
# identity and the moment the grant was taken.

# Field 22 of /proc/<pid>/stat, written here rather than by calling the pool's
# own parser: an assertion that reuses the code under test can only ever agree
# with it. Field 2 is the executable name in parentheses and may hold spaces, so
# the cut is at the LAST ')'.
#
# In a file of its own because the probe below runs in another process and must
# apply the same rule. Two copies of it would be the drift this repository
# exists to prevent, in the test that proves the rule.
cat >"$STATE/starttime.sh" <<'EOF'
starttime_of() { awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$1/stat"; }
EOF
# shellcheck source=/dev/null
source "$STATE/starttime.sh"
is_uint() { [[ "${1-}" =~ ^[0-9]+$ ]]; }

# Runs INSIDE the grant, so $PPID is the pool process that holds it and /proc
# still has it. Prints what the pool recorded, what the same rule reads live,
# and the pid, so the assertions below can compare all three.
cat >"$STATE/probe.sh" <<'EOF'
source "$DEVBOX_POOL_DIR/starttime.sh"
st="unreadable"
read -r st _ <"$DEVBOX_POOL_DIR/meta/$PPID" || true
printf '%s %s %s\n' "$st" "$(starttime_of "$PPID")" "$PPID"
EOF

# A bash copied to a name holding a space and a ')', so field 2 of its
# /proc/<pid>/stat carries both. A parser that counted columns from the start of
# the line reads some other number for a process called `(pool name) x`, and the
# two start times below then disagree.
cp "$(command -v bash)" "$STATE/(pool name) x"
meta_out="$("$STATE/(pool name) x" "$POOL" run 8 4 -- bash "$STATE/probe.sh")"
read -r meta_recorded meta_live meta_pid <<<"$meta_out"

assert_ok "acquire recorded a start time that is an integer, so the next assertion is not comparing two empty strings" \
  is_uint "$meta_recorded"
assert_eq "$meta_live" "$meta_recorded" \
  "the recorded start time is field 22 counted from the LAST ')', so a process name holding a space and a ')' is still recorded correctly"
assert_fail "release removes the meta file with the grant, leaving no bookkeeping for tokens nobody holds" \
  test -e "$STATE/meta/$meta_pid"

# The rest drives status against grants written by hand, because a real hung
# grant cannot be produced in a hermetic test.
now="$(date +%s)"
echo 24 >"$STATE/grants/$$"
printf '%s %s\n' "$(starttime_of $$)" "$((now - 137))" >"$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"

# meta/ is a SIBLING of grants/, and this is the assertion that says so: a meta
# file written inside grants/ would be summed by pool_held as somebody's tokens,
# and the pool would under-allocate for the rest of its life.
assert_eq "24/32 1/2" "$(head -1 "$STATE/status.out")" \
  "the first line keeps its exact shape with the detail below it, and the meta file is not counted as tokens"
assert_ok "a healthy grant is listed with its pid, its tokens and its age" \
  grep -qE "^       pid $$ tokens 24 age 13[0-9]s$" "$STATE/status.out"
assert_fail "a grant well inside the cap is not marked stale" \
  grep -q STALE "$STATE/status.out"

# The same grant, unchanged, against a tighter cap. The verdict follows the cap
# rather than the age alone, which is what makes it a deployment's setting.
DEVBOX_MAX_GRANT_SECONDS=60 bash "$POOL" status >"$STATE/status.out"
assert_ok "the same 137s grant is stale against a 60s cap, so the cap is what decides" \
  grep -q "STALE held past DEVBOX_MAX_GRANT_SECONDS=60" "$STATE/status.out"

# The leak itself: the holder is alive, so nothing above this line can see it.
printf '%s %s\n' "$(starttime_of $$)" "$((now - 9000))" >"$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"
assert_eq "24/32 1/2" "$(head -1 "$STATE/status.out")" \
  "a stale grant does not change the first line, because reporting is not reclaiming"
assert_ok "a grant held past DEVBOX_MAX_GRANT_SECONDS is marked stale, with the cap it passed" \
  grep -q "STALE held past DEVBOX_MAX_GRANT_SECONDS=3600" "$STATE/status.out"
assert_ok "the stale grant is still listed with its pid and its tokens, so a person knows what to chase" \
  grep -qE "^       pid $$ tokens 24 age 90[0-9][0-9]s " "$STATE/status.out"

# A three-field meta file, the shape every grant takes once it carries a
# label. Reading it with the two-variable `read` this loop used to use would
# put the label inside $granted_at (read hands every leftover field to the
# last variable named), fail the digit check, and report this grant's age as
# UNKNOWN forever: the same defect closed for devbox-runner in
# tests/test-reconcile.sh, in the sibling function that reads this same file.
# Same over-cap age as above, this time with a label riding along.
printf '%s %s %s\n' "$(starttime_of $$)" "$((now - 9000))" "demo-slug" >"$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"
assert_ok "a labelled grant's age is still a real number, not unknown" \
  grep -qE "^       pid $$ tokens 24 age 90[0-9][0-9]s " "$STATE/status.out"
assert_ok "and it is still marked STALE past the cap, exactly like an unlabelled grant" \
  grep -q "STALE held past DEVBOX_MAX_GRANT_SECONDS=3600" "$STATE/status.out"

# A grant whose project set a longer DEVBOX_GATE_MAX_SECONDS. MEASURED: this
# line read STALE twice for a gate well inside the longer limit its project set,
# while reconcile and the watchdog judged it inside that limit, and the gate
# finished. The line applies reconcile's cap now, devbox_grant_cap.
own_limit() {  # $1 the age, $2 the grant's max-seconds, $3 its go, seconds after the grant
  {
    printf '%s %s %s\n' "$(starttime_of $$)" "$((now - $1))" "demo-slug"
    printf 'max-seconds %s\n' "$2"
    [ -z "${3-}" ] || printf 'go %s\n' "$((now - $1 + $3))"
  } >"$STATE/meta/$$"
  bash "$POOL" status >"$STATE/status.out"
}
own_limit 4120 7200
assert_fail "a 4120 s grant inside its own 7200 s limit is not stale past the 3600 s host cap" \
  grep -q STALE "$STATE/status.out"
own_limit 7300 7200
assert_ok "past its own limit it is stale, and the line names that limit" \
  grep -q "STALE held past its own DEVBOX_GATE_MAX_SECONDS of 7200s$" "$STATE/status.out"
own_limit 7400 7200 300
assert_fail "the limit counts from the go: 7400 s with a go 300 s in is inside it" \
  grep -q STALE "$STATE/status.out"
own_limit 7600 7200 300
assert_ok "and 7600 s is past it, with the go named" \
  grep -q "STALE held past its own DEVBOX_GATE_MAX_SECONDS of 7200s after its go, 300s into the grant$" "$STATE/status.out"
own_limit 3700 600
assert_ok "a limit shorter than the host cap leaves the host cap, by its own name" \
  grep -q "STALE held past DEVBOX_MAX_GRANT_SECONDS=3600$" "$STATE/status.out"
own_limit 3000 600
assert_fail "  and nothing under it" grep -q STALE "$STATE/status.out"

# PID reuse. A start time that no longer matches means this pid is not the
# process that took the grant, which `kill -0` reports as alive forever.
printf '%s %s\n' 1 "$((now - 40))" >"$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"
assert_ok "a grant whose pid no longer carries the recorded start time is marked recycled" \
  grep -q "STALE pid $$ was recycled: this grant recorded start 1," "$STATE/status.out"

# A grant taken before meta/ existed. Its age is UNKNOWN and never 0: an age of
# 0 reads as a grant taken this second, which would hide a leak running all day.
rm -f "$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"
assert_ok "a grant with no meta file reports an unknown age rather than a made-up one" \
  grep -qE "^       pid $$ tokens 24 age unknown " "$STATE/status.out"
assert_fail "a grant with no meta file is never marked stale, because nothing may be reclaimed on an unknown age" \
  grep -q STALE "$STATE/status.out"

# A malformed meta file reads exactly like a missing one, rather than throwing
# on the arithmetic or reporting an age computed from a word.
printf 'not a meta file\n' >"$STATE/meta/$$"
bash "$POOL" status >"$STATE/status.out"
assert_ok "a meta file this script did not write reports an unknown age" \
  grep -qE "^       pid $$ tokens 24 age unknown " "$STATE/status.out"

# The reaper owns both files, in both directions.
echo 8 >"$STATE/grants/4194304"
printf '1 2\n' >"$STATE/meta/4194304"
bash "$POOL" status >/dev/null
assert_fail "reaping a dead grant removes its meta file too" \
  test -e "$STATE/meta/4194304"
printf '1 2\n' >"$STATE/meta/4194305"
bash "$POOL" status >/dev/null
assert_fail "an orphan meta file whose grant is gone is dropped as well" \
  test -e "$STATE/meta/4194305"

# A cap that is not an integer makes every `[ -ge ]` print an error and answer
# false, which would turn the whole age check off silently.
rc=0
DEVBOX_MAX_GRANT_SECONDS=an-hour bash "$POOL" status >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" \
  "a non-integer DEVBOX_MAX_GRANT_SECONDS exits 2 rather than quietly disabling the age check"

rm -f "$STATE/grants/$$" "$STATE/meta/$$"

# ── every directory the pool keeps state in is provisioned by the installer ──
#
# server/install.sh's own comment states the rule and the damage it prevents:
# 0755 root-owned and never world-writable, because a second uid writing this
# state makes _reap's `kill -0` answer EPERM on a live process, which reads as
# death and deletes a live grant. That line named grants/ and queue/ and
# neither meta/ nor history/, while README named all four, so the two
# directories holding a grant's identity and the duration ring were created by
# devbox-pool's own `mkdir -p` under whatever umask the first caller had, and
# the owner and mode the installer exists to set were applied to half the
# pool's state.
#
# The list is READ OUT of devbox-pool's own mkdir rather than written here, so
# a fifth state directory added tomorrow fails this file on the day it lands
# rather than the day somebody remembers to update a list.
INSTALL=../server/install.sh
# The single quotes are the point: `$DIR` is text being searched for inside
# another file, never a value this shell may expand. Expanding it would search
# devbox-pool for whatever DIR happens to hold here, which is nothing.
# shellcheck disable=SC2016
pool_dirs="$(grep -m1 'mkdir -p "\$DIR/' "$POOL" | grep -o '\$DIR/[a-z]*' | sed 's|.*/||' | sort | tr '\n' ' ')"
pool_dirs="${pool_dirs% }"
assert_eq "grants history meta queue stopped" "$pool_dirs" \
  "devbox-pool creates five state directories, read out of its own mkdir rather than listed here"

# The provisioning command is one remote string of `mkdir && chown && chmod`,
# so it is split on && and each directory is looked for in all three parts. A
# directory that is created and then left unowned and unmoded is the exact
# half-applied rule this case exists to catch, and a test that only grepped the
# whole line would call that a pass.
prov="$(grep -m1 'mkdir -p /run/devbox-pool' "$INSTALL")"
prov_mkdir="${prov%%&&*}"
prov_rest="${prov#*&&}"
prov_chown="${prov_rest%%&&*}"
prov_chmod="${prov_rest#*&&}"
# The --dry-run plan is held to the SAME list. install.sh's own header states
# that the dry run prints every step, and this repository already asserts that
# property for the memory cap in tests/test-workspace-memory.sh. The plan line
# and the provisioning line are one claim written twice: adding meta/ and
# history/ to the second and not the first left the plan narrower than the run,
# and an operator reading it was under-told what a root command would do on
# their box. Both gates stayed green through that, because nothing compared the
# two lines.
prov_plan="$(grep -m1 'would create /run/devbox-pool' "$INSTALL")"
for d in $pool_dirs; do
  assert_ok "server/install.sh creates /run/devbox-pool/$d, which is where devbox-pool keeps $d" \
    grep -q "/run/devbox-pool/$d" <<<"$prov_mkdir"
  assert_ok "and chowns it, so no second uid can write the pool's $d state" \
    grep -q "/run/devbox-pool/$d" <<<"$prov_chown"
  assert_ok "and sets its mode explicitly, rather than leaving it to the umask of whichever pool command creates it first" \
    grep -q "/run/devbox-pool/$d" <<<"$prov_chmod"
  assert_ok "and the --dry-run plan names it too, so the plan is never narrower than the run it describes" \
    grep -q "/run/devbox-pool/$d" <<<"$prov_plan"
done

# ── the grant is announced, so a running gate is tellable from a queued one ──
#
# devbox-verify's last line before the gate is "==> waiting for N tokens (min
# M)", and until cmd_run said otherwise that stayed the last line anyone saw for
# the WHOLE run of a gate that was granted immediately. MEASURED once: a
# session read a running gate as a blocked queue, reported the pool as the
# thing holding it up while status showed a granted run, and moved the work onto
# a laptop that was already overloaded. These cases hold the line
# that ended that.
#
# The grants an earlier case parked under this pid are cleared first: they are
# live grants, this shell is alive, and 24 of them still held would change which
# branch of cmd_run the cases below take.
mkdir -p "$STATE/grants" "$STATE/queue"
rm -f "$STATE"/grants/* "$STATE"/queue/*

# The seconds are stripped rather than matched. The wait is 0s on an idle pool
# and this suite runs on loaded machines, so asserting the number would fail for
# the one reason that is not the behaviour under test.
run_err="$(bash "$POOL" run 8 4 -- true 2>&1 >/dev/null)"
assert_eq "==> granted 8 tokens" "$(sed -E 's/ after [0-9]+s$//' <<<"$run_err")" \
  "run announces a full grant, so a granted gate no longer reads as a queued one"

run_out="$(bash "$POOL" run 8 4 -- echo GATE-OUTPUT 2>/dev/null)"
assert_eq "GATE-OUTPUT" "$run_out" \
  "and announces it on stderr, so the wrapped gate's stdout stays exactly its own"

# 28 of 32 held by a live pid leaves 4 free: under the 8 asked for, at the 4
# floor, which is the partial grant cmd_acquire hands out once MIN_WAIT passes.
echo 28 >"$STATE/grants/$$"
part_err="$(bash "$POOL" run 8 4 -- true 2>&1 >/dev/null)"
assert_eq "==> granted 4 of 8 tokens" "$(sed -E 's/ after [0-9]+s$//' <<<"$part_err")" \
  "a partial grant says which number it got, because 4 workers is not the gate that was asked for"
rm -f "$STATE/grants/$$"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
