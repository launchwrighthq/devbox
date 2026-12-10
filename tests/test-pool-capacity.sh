#!/bin/bash
# Where devbox-pool gets its capacity, and what it reports beside it.
#
# The incident, MEASURED on a shared devbox: every token reserved, 2 of 3 job
# slots used, a third job refused, and a load average of about a quarter of the
# core count with most of the memory free. The box had room for the work and the
# pool stopped it, because the only number the pool consults is a reservation
# nobody had re-measured.
#
# Three separate defects sat behind that one refusal, and this file pins the
# contract for two of them:
#
#   A. DEVBOX_TOTAL_TOKENS was INERT. The README documents it as a deployment
#      setting, deploy.sh checks it and prints it back, and nothing on the host
#      ever put it in devbox-pool's environment, so every assignment fell
#      through to nproc. A key that looks effective and is not is the exact
#      shape of green this repository keeps finding in its own history.
#   B. `status` printed a reservation and called it a status. A full pool
#      reads the same for a saturated box and for a box that is a quarter
#      busy, so the load average is printed beside it.
#
# The third defect is a MEASUREMENT (what one box should hand one gate)
# and no test can settle it, so nothing here asserts that a token count is
# correct. This file asserts only where the numbers come from and what is said
# about them.
#
# The pool is driven as a COPY, because two absolute paths in it belong to a
# provisioned host and no test may touch either: /etc/devbox/config, which a
# laptop that happens to have one would otherwise feed into every case below,
# and /proc/loadavg, which reports a number that changes between two lines of
# this file. Both are redirected into one mktemp dir and both redirections are
# ASSERTED, in both directions, before any case runs. A source that renamed
# either path would otherwise leave this whole file driving a program with no
# fixture behind it and calling that green.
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
# No memory reserve and no headroom, so only the capacity this file tests
# decides a grant. With the defaults, the rule read this laptop's MemAvailable:
# with under 18 GB free the third 20-token job was refused with exit 75, and two
# cases failed on a box whose code had not changed.
# tests/test-pool-memory-admission.sh tests the memory rule against a fixture.
export DEVBOX_MEMORY_RESERVE=0 DEVBOX_MEMORY_HEADROOM=0

# Live PIDs stand in for running jobs, so this file leaves processes behind on
# every path out that is not the last line. Removed by a trap rather than by an
# `rm -rf` at the bottom, for the reason tests/test-devbox-pool.sh gives: that
# line is only reached on the path that runs to the end, and run-tests.sh kills
# a file that overruns its timeout.
HOLDERS=()
cleanup() {
  local p
  for p in ${HOLDERS[@]+"${HOLDERS[@]}"}; do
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
# The copy sits two directories under $FAKE so devbox-pool's own library
# resolver ("$_here/../../lib/devbox-lib.sh") finds a real devbox-lib.sh. The
# library is copied and never rewritten: pool_held and pool_may_grant decide
# every grant below, so they are as much the code under test as the pool is.
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
POOL="$FAKE/server/bin/devbox-pool"
CONFIG="$TMP/etc-config"
LOADAVG="$TMP/loadavg"
STATE="$TMP/state"
mkdir -p "$STATE/grants" "$STATE/meta"

# /proc/<pid>/stat is deliberately NOT redirected. The grants below belong to
# real live processes, so the pool's own identity test must read the real /proc
# and agree with it. Only the loadavg read is redirected, because that is the
# one /proc value a test has to hold still.
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/proc/loadavg#$LOADAVG#g" \
  "$REPO/server/bin/devbox-pool" >"$POOL"

assert_ok "the copy under test reads the fixture config file, not the host's" \
  grep -q "$CONFIG" "$POOL"
assert_fail "and no real /etc/devbox/config read survives in it" \
  grep -q "/etc/devbox/config" "$POOL"
assert_ok "the copy reads the fixture loadavg file, so contract B's number is fixed for this file" \
  grep -q "$LOADAVG" "$POOL"
assert_fail "and no real /proc/loadavg read survives in it" \
  grep -q "/proc/loadavg" "$POOL"

# NPROC is the third arm of contract A's precedence, and this file has to
# compute it the same way the pool does or the un-redeployed-host case below
# asserts nothing.
NPROC="$(nproc)"

# The load average this file pins. Three DIFFERENT numbers, so an implementation
# that printed the 5- or 15-minute figure instead of the 1-minute one fails here
# rather than passing on a coincidence.
printf '9.42 7.80 6.55 3/1234 5678\n' >"$LOADAVG"

# ── running the copy ─────────────────────────────────────────────────────────
#
# Every capacity name is UNSET on each run and each case puts back only what it
# is testing. Without the unset this file would inherit whatever the shell that
# started run-tests.sh exported, and the "no config and no environment" case,
# which is the whole un-redeployed-host contract, would silently test something
# else.
#
# stdout, stderr and the exit status are kept apart. A refusal has to be judged
# on all three: the status says it refused, the message says which file the
# operator must edit, and stdout says it printed no capacity anyway.
#
# DEVBOX_POOL_DEADLINE is cut from its production hour to ten seconds on EVERY
# run, including the ones that are expected to be granted at once. A capacity
# read from the wrong place makes a job that should fit wait instead, and at the
# production deadline this file would then sit in one acquire loop for an hour.
# Ten seconds is far above any wait a hermetic case can produce and far below
# run-tests.sh's own timeout, so a broken source fails here and is never a hang.
# The cases that must be REFUSED cut it again, to one second, through POOL_ENV.
#
# DEVBOX_MIN_WAIT stays at its production 60. The "take what is free" fallback
# would otherwise degrade a want to a partial grant before any refusal below
# could happen.
POOL_ENV=()
OUT=""
ERR=""
RC=0
FIRST=""
pool() {
  RC=0
  OUT="$(env -u DEVBOX_TOTAL_TOKENS -u DEVBOX_TOKENS -u DEVBOX_MAX_JOBS \
           DEVBOX_POOL_DIR="$STATE" DEVBOX_MIN_WAIT=60 \
           DEVBOX_POOL_DEADLINE=10 DEVBOX_POOL_POLL=1 \
           ${POOL_ENV[@]+"${POOL_ENV[@]}"} \
           bash "$POOL" "$@" 2>"$TMP/err")" || RC=$?
  ERR="$(cat "$TMP/err")"
  return 0
}
# `status` plus the first line of it, which is the protocol devbox-verify,
# devbox-doctor, server/install.sh and tests/test-devbox-pool.sh all read. It
# sets a variable rather than printing, because a $( ) around it would run the
# whole thing in a subshell and throw away the exit status with it.
first() { pool status; FIRST="$(printf '%s\n' "$OUT" | head -1)"; }

conf() { printf '%s\n' "$@" >"$CONFIG"; }
no_conf() { rm -f "$CONFIG"; }

# A live process standing in for a running job, and a grant file keyed to it.
# Written by hand rather than acquired for real, because a hermetic file cannot
# produce a gate that holds 20 tokens for two seconds without racing the clock.
hold() {
  sleep 300 &
  local p=$!
  HOLDERS+=("$p")
  printf '%s\n' "$1" >"$STATE/grants/$p"
}
release_all() {
  local p
  for p in ${HOLDERS[@]+"${HOLDERS[@]}"}; do
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    rm -f "$STATE/grants/$p" "$STATE/meta/$p"
  done
  HOLDERS=()
}

# ═══ contract A: where the capacity comes from ═══════════════════════════════
#
# Precedence, highest first, and the order is the point:
#   1. the environment, so an operator running the pool by hand wins over a file
#   2. /etc/devbox/config, so a deployment's setting is finally effective
#   3. nproc for the total and 3 for the jobs, so an un-redeployed host is unchanged

# ── 3. no config and no environment ──────────────────────────────────────────
#
# The compatibility case, and the one that must not move. Every host provisioned
# before this change has no DEVBOX_TOTAL_TOKENS anywhere, and it has to keep the
# capacity it runs today.
no_conf
POOL_ENV=()
first
assert_eq "0/$NPROC 0/3" "$FIRST" \
  "with no config file and no environment the total is nproc and the jobs are 3, so an un-redeployed host behaves exactly as before"
assert_eq "0" "$RC" \
  "and a missing config file is not an error, because a laptop has none"
# The state directory redirection, proved by behaviour rather than by a grep: a
# copy that ignored DEVBOX_POOL_DIR would have written its lock under /run.
assert_ok "the pool took its lock inside the fixture state directory" \
  test -e "$STATE/lock"

# A config file that exists and mentions neither key is the same case. Reading
# "the file is there" as "the file sets a capacity" would put an empty value
# where nproc belongs.
conf 'DEVBOX_WORKSPACE_IMAGE=devbox-workspace-base:latest' 'DEVBOX_FEATURES="node python"'
first
assert_eq "0/$NPROC 0/3" "$FIRST" \
  "a config file that names neither key leaves the total at nproc and the jobs at 3"

# ── 2. the config file is used ───────────────────────────────────────────────
conf 'DEVBOX_TOTAL_TOKENS=60' 'DEVBOX_MAX_JOBS=5'
first
assert_eq "0/60 0/5" "$FIRST" \
  "a config file that sets both keys is what the pool runs on, which is the defect this work exists to close"

conf 'DEVBOX_TOTAL_TOKENS=60'
first
assert_eq "0/60 0/3" "$FIRST" \
  "a config that sets only the total leaves the job count at its default of 3"

conf 'DEVBOX_MAX_JOBS=5'
first
assert_eq "0/$NPROC 0/5" "$FIRST" \
  "a config that sets only the job count leaves the total at nproc"

# ── 1. the environment beats the config file ─────────────────────────────────
#
# The operator override. Someone debugging the pool by hand with the variable
# exported must not be answered by a file they did not write.
conf 'DEVBOX_TOTAL_TOKENS=60' 'DEVBOX_MAX_JOBS=5'
POOL_ENV=(DEVBOX_TOTAL_TOKENS=96 DEVBOX_MAX_JOBS=2)
first
assert_eq "0/96 0/2" "$FIRST" \
  "an exported DEVBOX_TOTAL_TOKENS and DEVBOX_MAX_JOBS beat the config file, because the operator at the keyboard wins"

POOL_ENV=(DEVBOX_TOTAL_TOKENS=96)
first
assert_eq "0/96 0/5" "$FIRST" \
  "the two keys are settled independently: the environment supplies the total and the config file still supplies the job count"

no_conf
POOL_ENV=(DEVBOX_TOTAL_TOKENS=96 DEVBOX_MAX_JOBS=2)
first
assert_eq "0/96 0/2" "$FIRST" \
  "the environment alone still works with no config file at all"

# ── the legacy DEVBOX_TOKENS spelling, and where it now ranks ────────────────
#
# DEVBOX_TOKENS is the OLD environment name for the total and the CURRENT name
# for one job's grant, which is why this file's own comment calls reading the
# total from it the one thing the pool exists to prevent. It stays supported
# from the environment, because tests/test-devbox-pool.sh and today's callers
# spell it that way.
no_conf
POOL_ENV=(DEVBOX_TOKENS=32)
first
assert_eq "0/32 0/3" "$FIRST" \
  "the legacy DEVBOX_TOKENS environment spelling still names the total, so today's callers keep working"

POOL_ENV=(DEVBOX_TOKENS=32 DEVBOX_TOTAL_TOKENS=96)
first
assert_eq "0/96 0/3" "$FIRST" \
  "DEVBOX_TOTAL_TOKENS beats DEVBOX_TOKENS in the environment, because only one of the two names the total unambiguously"

# The rank that matters. cmd_run EXPORTS DEVBOX_TOKENS to the command it wraps,
# so every process inside a granted job carries DEVBOX_TOKENS=<that job's grant>
# in its environment. If that legacy environment name outranked the config file,
# a pool command run from inside an 8-token job on a CONFIGURED host would read
# 8 as the whole pool's total and over-grant from there. The config file is a
# statement about the machine; DEVBOX_TOKENS in the environment may be a
# statement about one job, so the machine wins.
conf 'DEVBOX_TOTAL_TOKENS=60'
POOL_ENV=(DEVBOX_TOKENS=8)
first
assert_eq "0/60 0/3" "$FIRST" \
  "the config file's total beats a legacy DEVBOX_TOKENS in the environment, so a pool command run from inside a granted job cannot read one job's grant as the whole pool"

# ═══ contract A: a capacity that is not a positive integer ═══════════════════
#
# `[ $((total - held)) -ge "$want" ]` on a word prints an error and answers
# FALSE, and `[ "$jobs" -lt "$max_jobs" ]` on a word does the same. A limit that
# reads as false is a limit that is off. It may not happen quietly, and it may
# not be papered over by falling back to nproc either, because a fallback turns
# an operator's typo into a capacity nobody chose.
#
# Exit 2, not 1: 1 is this file's "not yet", and `run` hands back the wrapped
# command's status, so a refusal reported as 1 reads to a caller as a failed gate.
POOL_ENV=()
for bad in notanumber '' 0 -4; do
  label="${bad:-the empty string}"
  conf "DEVBOX_TOTAL_TOKENS='$bad'"
  pool status
  assert_eq "2" "$RC" \
    "a DEVBOX_TOTAL_TOKENS of $label in the config exits 2 rather than running on a limit that reads as false"
  assert_ok "and the refusal of $label names the config file, so the operator knows which file to edit" \
    contains "$CONFIG" "$ERR"
  assert_ok "and the refusal of $label names the key it refused" \
    contains "DEVBOX_TOTAL_TOKENS" "$ERR"
  assert_fail "and $label does not fall back to nproc, because a silent fallback is a capacity nobody chose" \
    contains "/$NPROC " "$OUT"
done

conf "DEVBOX_MAX_JOBS='half'"
pool status
assert_eq "2" "$RC" \
  "a DEVBOX_MAX_JOBS that is not a positive integer is refused for the same reason"
assert_ok "and that refusal names the config file too" contains "$CONFIG" "$ERR"
assert_ok "and names DEVBOX_MAX_JOBS rather than the other key" \
  contains "DEVBOX_MAX_JOBS" "$ERR"

# A bad value in the ENVIRONMENT is refused as well, and its message must not
# blame the config file. An operator sent to edit an innocent file changes it,
# sees no difference, and learns to distrust the message.
no_conf
POOL_ENV=(DEVBOX_TOTAL_TOKENS=40cores)
pool status
assert_eq "2" "$RC" \
  "a DEVBOX_TOTAL_TOKENS that is not a positive integer is refused from the environment too"
assert_ok "and that refusal names the key" contains "DEVBOX_TOTAL_TOKENS" "$ERR"
assert_fail "and it does not name the config file, which set nothing" \
  contains "$CONFIG" "$ERR"
POOL_ENV=()

# The refusal belongs to the whole program and not to one subcommand, because
# a gate calls run and never calls status. A capacity checked only on the
# reporting path would leave every real job running on the unchecked value.
conf "DEVBOX_TOTAL_TOKENS='notanumber'"
pool run 4 2 -- true
assert_eq "2" "$RC" \
  "the same bad config refuses run as well, because a gate never calls status"
# On the message and not on the status alone. A pool that never checked the
# value reaches exit 2 as well, by a much worse road: pool_may_grant's `[ -ge ]`
# throws on the word, the acquire loop reads that as "does not fit yet", and the
# gate waits out its whole deadline before failing with no idea why. The
# refusal has to name the file.
assert_ok "and it refuses by naming the config file rather than by waiting out its deadline on a comparison that throws" \
  contains "$CONFIG" "$ERR"

# A capacity is not only compared, it is SUBSTITUTED into pool_may_grant's
# `[ $((total - held)) -ge "$want" ]`, and bash re-evaluates a variable's value
# as an arithmetic expression. An array subscript inside that value is expanded
# by the shell, so `a[$(...)0]` RUNS the command substitution: verified in bash
# 5.2, where `y='a[$(touch f)0]'; : $((y + 1))` creates f. A capacity nobody
# checks is therefore a path from a file an operator edits to a command this
# host runs. The payload is written single-quoted, so sourcing the file assigns
# it as text and only that arithmetic could ever run it.
#
# TWO guards stand between the two, and this asserts the pair. The validation
# above is the first. `set -u` is the second, and it is the one that happens to
# hold today: the subscript names an unset array, so bash aborts the expansion
# before the substitution runs. Measured in this repository by
# removing both from a throwaway copy, which does create the file. Neither guard
# is worth removing on the strength of the other.
conf "DEVBOX_TOTAL_TOKENS='a[\$(touch $TMP/pwned)0]'"
pool run 4 2 -- true
assert_eq "2" "$RC" \
  "a DEVBOX_TOTAL_TOKENS carrying a command substitution is refused"
assert_fail "and the command inside it never ran, because the value is checked before any arithmetic expands it" \
  test -e "$TMP/pwned"

# A config file that does not PARSE is a third answer, and it is not the same as
# a file that sets nothing. Every assignment after the error is skipped, so a
# host whose config records 40 runs at nproc while its file says otherwise, and
# on a box where nproc happens to equal the recorded number the two are
# indistinguishable. The fallback stands, because refusing to run the pool would
# stop every gate on the box over a stray bracket, but it may never be silent.
conf 'DEVBOX_TOTAL_TOKENS=60' 'DEVBOX_MAX_JOBS=5' 'if ['
pool status
assert_eq "0/$NPROC 0/3" "$(printf '%s\n' "$OUT" | head -1)" \
  "a config file that does not parse falls back to nproc and 3, because a stray bracket may not stop every gate on the box"
assert_eq "0" "$RC" "and status still answers"
# In this program's own voice, not merely bash's. The shell prints its own
# syntax error naming the same file, and a reader who saw only that line would
# not learn that the pool carried on at a capacity the file never set.
assert_ok "but devbox-pool says so itself, and names the file to repair" \
  grep -q "^devbox-pool: .*$CONFIG" <<<"$ERR"
assert_ok "and names what the pool is really running on, which is the one thing the numbers cannot show" \
  contains "nproc" "$ERR"

# ═══ contract A: the import hazard ═══════════════════════════════════════════
#
# The config file is a shell file an operator edits, and sourcing it into THIS
# shell would let any line in it overwrite any variable the pool holds. Two of
# those names are dangerous by construction and the rest are dangerous by
# accident, so the import runs in a SUBSHELL and takes back exactly the two keys
# it asked for.

# DEVBOX_TOKENS in the config file is the nested-grant bug arriving by a third
# route. The pool's own comment describes the bug: one job's grant read as the
# whole pool's total, and over-granting from there.
conf 'DEVBOX_TOKENS=8'
POOL_ENV=()
# nproc on this machine may itself be 8, which would make this one line agree by
# coincidence. The case below it cannot, and carries the weight.
first
assert_eq "0/$NPROC 0/3" "$FIRST" \
  "a config file that sets DEVBOX_TOKENS does not set the pool's total, because that name means one job's grant"

conf 'DEVBOX_TOKENS=8' 'DEVBOX_TOTAL_TOKENS=60'
first
assert_eq "0/60 0/3" "$FIRST" \
  "and with both names in the file the total is the 60 the operator wrote, never the 8"

# A key the import never asked for must not reach the pool's own variables. Each
# probe below is a DIFFERENT observable, because a leak into a non-exported
# shell variable is invisible to a child process and only the pool's own
# behaviour can show it.

# DEVBOX_POOL_DIR: devbox-runner's own comment records this one, and it is the
# worst of them. A pool that read its state directory from a config file would
# hand a second directory's grants to a machine that already has one.
conf 'DEVBOX_TOTAL_TOKENS=60' "DEVBOX_POOL_DIR=$TMP/hijacked"
first
assert_eq "0/60 0/3" "$FIRST" \
  "a DEVBOX_POOL_DIR line in the config does not move the pool's state directory"
assert_fail "and the directory it named was never created, so nothing read or wrote there" \
  test -e "$TMP/hijacked"

# DEVBOX_MAX_GRANT_SECONDS: read by this program from its own environment, and
# a leak would show only as a healthy grant reported stale. A cap of 1 against a
# grant taken five seconds ago is a verdict the default 3600 never gives.
conf 'DEVBOX_TOTAL_TOKENS=60' 'DEVBOX_MAX_GRANT_SECONDS=1'
hold 8
leak_pid="${HOLDERS[-1]}"
printf '%s %s\n' "$(awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$leak_pid/stat")" \
  "$(( $(date +%s) - 5 ))" >"$STATE/meta/$leak_pid"
pool status
assert_eq "8/60 1/3" "$(printf '%s\n' "$OUT" | head -1)" \
  "the held grant is counted, so the next assertion is reading a real report"
assert_fail "a DEVBOX_MAX_GRANT_SECONDS line in the config does not become this program's cap, so a five-second grant is not called stale" \
  contains "STALE" "$OUT"
release_all

# An unrelated key, in the one spelling that WOULD reach the wrapped command if
# the file were sourced into this shell. cmd_run hands the command the pool's
# environment, so an exported variable from the config file would arrive inside
# a project's test suite.
conf 'DEVBOX_TOTAL_TOKENS=60' 'export DEVBOX_POOL_CANARY=leaked'
# Single quotes are what make this a probe. The name must be expanded by the
# command the POOL wraps, in the environment the pool hands it, and never by
# this shell before the pool ever runs.
# shellcheck disable=SC2016
pool run 4 2 -- bash -c 'printf %s "${DEVBOX_POOL_CANARY:-absent}"'
assert_eq "absent" "$OUT" \
  "no other key in the config file reaches the command the pool wraps, because the file is sourced in a subshell and only two names come back"

# And the name the pool DOES export still carries this job's grant, not the
# config file's total, with both numbers in play at once.
# shellcheck disable=SC2016
pool run 4 2 -- bash -c 'printf %s "$DEVBOX_TOKENS"'
assert_eq "4" "$OUT" \
  "DEVBOX_TOKENS reaching the wrapped command is still that job's grant, even when the config file names a total of 60"

# ═══ granting against the new capacity ═══════════════════════════════════════
#
# The refusals below cut the deadline again, from the ten seconds `pool` gives
# every run to one, so a wait that can never end surfaces in about a second.

# ── at 60 tokens the third 20-token job RUNS ─────────────────────────────────
#
# The whole point of the work. Two gates hold 20 each, 20 tokens are free, and
# the third job is granted what it asked for.
conf 'DEVBOX_TOTAL_TOKENS=60' 'DEVBOX_MAX_JOBS=3'
POOL_ENV=()
hold 20
hold 20
first
assert_eq "40/60 2/3" "$FIRST" \
  "two 20-token gates against a configured total of 60 leave 20 tokens and one job slot free"

# Read from INSIDE the third grant, which is the nested-grant case running for
# real: this process carries DEVBOX_TOKENS=20 in its environment, and the total
# it reports must still be the machine's 60.
cat >"$TMP/inside.sh" <<EOF
bash "$POOL" status | head -1
EOF
pool run 20 8 -- bash "$TMP/inside.sh"
assert_eq "0" "$RC" \
  "a third 20-token job is granted at a total of 60, which is the refusal this work exists to end"
assert_eq "60/60 3/3" "$OUT" \
  "and while it holds them all three grants are counted, read by a pool command running inside the granted job itself"
first
assert_eq "40/60 2/3" "$FIRST" \
  "the third grant is released when its command exits, leaving the two that were there before"

# ── a fourth job is refused for the JOB SLOT, with tokens to spare ───────────
#
# Small grants, so the refusal cannot be blamed on the token count: 36 of 60
# tokens are free and the answer is still no.
release_all
hold 8
hold 8
hold 8
first
assert_eq "24/60 3/3" "$FIRST" \
  "three small gates fill every job slot while leaving 36 tokens free"
POOL_ENV=(DEVBOX_POOL_DEADLINE=1 DEVBOX_POOL_POLL=1)
pool run 4 2 -- true
assert_eq "75" "$RC" \
  "a fourth job is refused for want of a job slot even with 36 tokens free, because DEVBOX_MAX_JOBS bounds memory while tokens bound CPU, and the give-up code is 75 rather than 2"

# ── at 40 tokens the third 20-token job WAITS ────────────────────────────────
#
# The behaviour of a host whose total is two grants, pinned so that what changes
# above is the CAPACITY and not the pool's rules. The job slot is free and the
# tokens are not, which is the whole of the incident.
release_all
conf 'DEVBOX_TOTAL_TOKENS=40' 'DEVBOX_MAX_JOBS=3'
hold 20
hold 20
POOL_ENV=()
first
assert_eq "40/40 2/3" "$FIRST" \
  "two 20-token gates saturate a total of 40 while a job slot is still free"
POOL_ENV=(DEVBOX_POOL_DEADLINE=1 DEVBOX_POOL_POLL=1)
pool run 20 8 -- true
assert_eq "75" "$RC" \
  "the third 20-token job waits on TOKENS at a total of 40, which is the incident, and it gives up with 75 rather than 2"
assert_ok "and the refusal says it was waiting for tokens, not for a job slot" \
  contains "waiting for 20 tokens" "$ERR"

# ═══ contract B: the reservation, and the machine under it ═══════════════════
#
# A full reservation says nothing about whether the box is busy. It can mean a
# machine that is a quarter busy, so a person reading the pool could not tell a
# full machine from a full reservation. The measurement goes beside the
# reservation, and the first line does not move: devbox-verify, devbox-doctor,
# server/install.sh and tests/test-devbox-pool.sh all read that line.
POOL_ENV=()
pool status
assert_eq "40/40 2/3" "$(printf '%s\n' "$OUT" | head -1)" \
  "the first line keeps its exact shape with a saturated pool, because four other programs parse it"
assert_fail "and the load average is not on that line, because it is a protocol and not a sentence" \
  contains "9.42" "$(printf '%s\n' "$OUT" | head -1)"
assert_ok "the load average the machine actually carries is reported" \
  contains "9.42" "$OUT"
assert_ok "it is named as a load average, so the number is not read as a second token count" \
  grep -qi 'load average' <<<"$OUT"
assert_ok "and the report says the token figure is a RESERVATION, which is the difference the whole line exists to show" \
  grep -qi 'reserv' <<<"$OUT"
# Seven spaces, which is devbox-doctor's continuation column and the column
# _status_grants already uses. doctor prints this whole output inside one `ok`
# line, and a detail line indented by two would start where a status word
# belongs and break its list.
assert_ok "the load line sits at devbox-doctor's continuation column, like every other detail line" \
  grep -qE '^ {7}.*[Ll]oad average.*9\.42' <<<"$OUT"

# Read, not remembered. A hardcoded 9.42 would satisfy every assertion above.
printf '3.05 4.10 5.15 1/99 100\n' >"$LOADAVG"
pool status
assert_ok "the reported load follows the machine, so it is read on each call rather than baked in" \
  contains "3.05" "$OUT"
assert_fail "and the earlier reading is gone" contains "9.42" "$OUT"
assert_eq "40/40 2/3" "$(printf '%s\n' "$OUT" | head -1)" \
  "and a different load does not move the first line by a byte"

# The grant detail lines are untouched by the new one. They are what names the
# job to chase when a reservation turns out to be a leak.
assert_ok "the per-grant detail lines still list the pid and its tokens" \
  grep -qE "^       pid ${HOLDERS[0]} tokens 20 age " <<<"$OUT"

# An empty pool is what a person reads when they are asking whether there is
# room, so the measurement belongs there most of all.
release_all
pool status
assert_eq "0/40 0/3" "$(printf '%s\n' "$OUT" | head -1)" \
  "an empty pool still opens with its first line"
assert_ok "and an empty pool reports the machine's load as well, because that is when a person is asking whether there is room" \
  contains "3.05" "$OUT"
assert_fail "an empty pool lists no grant, so the load line can never be read as a job" \
  grep -q '^       pid ' <<<"$OUT"
assert_eq "0" "$RC" "status still exits 0"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
