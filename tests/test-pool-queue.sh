#!/bin/bash
# The pool's memory of how long grants last, and the estimate built on it.
#
# Every case here writes a DEVBOX_POOL_DIR by hand, because the simulation in
# queue-estimate is a pure function of files on disk. That is the whole reason
# it was built that way: a wait that can only be tested by waiting is a wait
# nobody tests.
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
# Every process this file starts in the background, stopped by the EXIT trap
# whatever ends the file: tests/lib.sh stop_fixture_jobs. No gate here waits on
# its stop file, which lands in $STATE just before $STATE goes.
BG=()
WRITER=""
cleanup() {
  stop_fixture_jobs "$STATE" ${BG[@]+"${BG[@]}"} ${WRITER:+"$WRITER"}
  rm -rf "$STATE"
}
trap cleanup EXIT
export DEVBOX_POOL_DIR="$STATE" DEVBOX_TOTAL_TOKENS=32 DEVBOX_MAX_JOBS=2 DEVBOX_MIN_WAIT=0

# ── the label, which becomes a filename in a program that runs as root ───────
# A bare exit-code check does not discriminate here: before --label is parsed
# at all, `run --label "$bad" 1 1 -- true` already exits 2, because "--label"
# itself is read as `want` and fails the numeric check in cmd_acquire. That
# passes for every value of $bad, including a safe one, so it proves nothing
# about the label. The message is what tells the two failures apart.
for bad in '../escape' '-dash' '..' 'has space' 'semi;colon'; do
  assert_fail "a --label of '$bad' is refused" \
    bash "$POOL" run --label "$bad" 1 1 -- true
  err="$(bash "$POOL" run --label "$bad" 1 1 -- true 2>&1 1>/dev/null)"
  assert_ok "and it is refused as an unsafe LABEL, not as a bad want" \
    grep -qF "refusing '$bad' as a label" <<<"$err"
done

# ── a finished grant records its duration, a reaped one does not ─────────────
mkdir -p "$STATE/grants" "$STATE/meta" "$STATE/history"
now="$(date +%s)"

bash "$POOL" run --label demo-slug 8 1 -- true >/dev/null 2>&1
assert_eq "1" "$(grep -c . "$STATE/history/demo-slug" 2>/dev/null || echo 0)" \
  "a run that finishes appends exactly one duration for its label"

# cmd_run announces every grant on stderr ("==> granted N tokens after Ns"), so
# stderr is no longer empty on the happy path and this case drops that one line
# by its prefix. The case keeps its teeth: the unsafe LABEL complaint the two
# guards below exist to prevent carries no "==> " prefix, so it survives the
# filter and still turns this red.
err="$(bash "$POOL" run 8 1 -- true 2>&1 1>/dev/null | grep -v '^==> ' || true)"
# Counting lines in history/demo-slug proves nothing here: the unlabelled run
# never touches that file whether the empty-label guard exists or not, so a
# mutated build with the guard deleted still passes this assertion. Asserting
# on the whole directory instead fails if an unlabelled run creates ANY file
# there, which is the actual behaviour this case means to pin.
assert_eq "demo-slug" "$(ls -A "$STATE/history")" \
  "a run with no label appends nothing, so an unlabelled grant cannot pollute a ring"
# The directory check above still passes with the empty-label guard deleted
# outright: an empty slug happens to make _record_duration target the
# history/ DIRECTORY itself, and `tail` on a directory fails on its own,
# which is a coreutils accident and not a defence. Deleting that guard falls
# through to _label_is_safe instead, which also refuses an empty value, but
# reports it on stderr as an unsafe LABEL: wrong for the ordinary case of no
# label at all. This is what actually goes red if either guard is gone.
assert_eq "" "$err" \
  "and it prints nothing to stderr: an empty label is normal, not a name worth reporting as unsafe"

# A grant whose pid is gone is reaped, and a reap records nothing. 2147483647
# is above every /proc/sys/kernel/pid_max this repository has met.
printf '%s\n' 4 >"$STATE/grants/2147483647"
printf '%s %s %s\n' 1 "$((now - 99))" "demo-slug" >"$STATE/meta/2147483647"
bash "$POOL" status >/dev/null 2>&1
assert_eq "1" "$(grep -c . "$STATE/history/demo-slug" 2>/dev/null || echo 0)" \
  "a reaped grant records no duration: a killed gate's runtime is not a sample"
# The assertion above proves nothing about reaping on its own: it would pass
# exactly the same way if `status` never reaped anything at all, since a
# grant this loop never records for either way is indistinguishable from one
# that was never reaped. This is what proves the precondition: the reap
# actually happened, so the case above really did test the reap path and not
# an accident of a grant nobody wrote to history anyway.
assert_ok "and the grant really was reaped, so the case above tested the reap path" \
  test ! -e "$STATE/grants/2147483647"

# ── the ring is bounded ──────────────────────────────────────────────────────
: >"$STATE/history/ring-slug"
# The samples start at 101, so the run below, which records 0 or 1 by where a
# second boundary falls, never writes a sample equal to the oldest one: with 1
# to 25 here, a run that crossed a boundary failed this case at random.
for i in $(seq 101 125); do printf '%d\n' "$i" >>"$STATE/history/ring-slug"; done
bash "$POOL" run --label ring-slug 8 1 -- true >/dev/null 2>&1
assert_eq "20" "$(grep -c . "$STATE/history/ring-slug")" \
  "the ring holds at most twenty samples"
assert_eq "" "$(grep -x 101 "$STATE/history/ring-slug" || true)" \
  "and the oldest sample is the one that goes"

# ── history/ has a reaper for its own temp files ──────────────────────────────
#
# A crash between _record_duration's redirect and its mv leaves
# "$DIR/history/,<pid>.<slug>.tmp" behind, and 2147483647 is the same
# above-pid_max value the reap case above already uses to fake a dead pid.
printf 'stray\n' >"$STATE/history/,2147483647.demo-slug.tmp"
bash "$POOL" status >/dev/null 2>&1
assert_fail "a stray temp file left by a crashed write, from a pid that is gone, is reaped" \
  test -e "$STATE/history/,2147483647.demo-slug.tmp"
assert_ok "and the real ring beside it survives that same reap" \
  test -e "$STATE/history/demo-slug"

# A temp file whose pid is still alive is a write genuinely in progress
# (or, here, this test process itself), and reaping it would corrupt a
# ring another release is about to land.
printf 'in progress\n' >"$STATE/history/,$$.demo-slug.tmp"
bash "$POOL" status >/dev/null 2>&1
assert_ok "a temp file whose pid is alive is left alone" \
  test -e "$STATE/history/,$$.demo-slug.tmp"
rm -f "$STATE/history/,$$.demo-slug.tmp"

# ── a failed tail must not silently discard the ring ──────────────────────────
#
# `A && B; C` runs C unconditionally, so a `tail` that failed against a
# readable ring used to leave $tmp holding only the new sample: the `||` that
# used to sit after the whole group caught a failed printf, never a failed
# tail. A fake `tail` ahead of PATH is what forces that failure without
# needing a file tail would actually refuse to read.
mkdir -p "$STATE/fakebin"
printf '#!/bin/bash\nexit 1\n' >"$STATE/fakebin/tail"
chmod +x "$STATE/fakebin/tail"
printf '111\n222\n333\n' >"$STATE/history/tail-fail-slug"
PATH="$STATE/fakebin:$PATH" bash "$POOL" run --label tail-fail-slug 8 1 -- true >/dev/null 2>&1
assert_eq "111
222
333" "$(cat "$STATE/history/tail-fail-slug")" \
  "a tail that fails leaves the existing ring untouched, rather than replacing it with just the new sample"

# ── a two-field meta file, which is every grant taken before this change ─────
echo 8 >"$STATE/grants/$$"
printf '%s %s\n' 1 "$((now - 5))" >"$STATE/meta/$$"
assert_ok "a meta file with two fields does not break status" \
  bash "$POOL" status
rm -f "$STATE/grants/$$" "$STATE/meta/$$"

# ── a slug read back from meta/<pid> is re-validated before it becomes a path ─
#
# --label is checked by _require_safe_label before cmd_run ever starts, so an
# unsafe slug cannot reach here through the normal command line. This corrupts
# meta/<pid> directly, mid-run, to reach the path that check does not cover: a
# value _record_duration reads back OUT of a file on disk, after the
# validation that ran on the way in.
#
# "unsafe;slug" rather than a value like "../escape": a slash in the slug also
# breaks the "$tmp" path this function builds, so the write fails on a missing
# directory whether or not the label is re-validated, and that accident would
# be exactly as misleading here as the empty-slug one this file already
# guards against. A semicolon has no such side effect: it stays inside
# history/ as one oddly-named file, so nothing but the explicit check stops
# the write.
bash "$POOL" run --label safe-label 8 1 -- sleep 3 >/dev/null 2>"$STATE/corrupt.err" &
corrupt=$!
BG+=("$corrupt")
wait_start=$SECONDS
while [ ! -e "$STATE/meta/$corrupt" ] && [ $((SECONDS - wait_start)) -lt 10 ]; do
  sleep 0.1
done
printf '%s %s %s\n' 1 "$((now - 5))" "unsafe;slug" >"$STATE/meta/$corrupt"
wait "$corrupt" 2>/dev/null || true
err="$(cat "$STATE/corrupt.err" 2>/dev/null)"
assert_fail "a slug that is not a safe filename writes no ring, even read back from a corrupted meta file" \
  test -e "$STATE/history/unsafe;slug"
assert_ok "and the refusal is reported, naming the unsafe label" \
  grep -qF "not a safe filename" <<<"$err"

# ── the ticket carries what the estimate needs ───────────────────────────────
# A ticket is removed the moment its grant is taken, so it is read here from a
# run that is still blocked: fill the pool first, then start a run that cannot
# be granted and look at the queue it left behind.
echo 32 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$now" "blocker" >"$STATE/meta/$$"
DEVBOX_POOL_DEADLINE=1 DEVBOX_POOL_POLL=1 bash "$POOL" run --label waiter 24 24 -- true >/dev/null 2>&1 &
waiter=$!
BG+=("$waiter")
sleep 1
ticket_body="$(cat "$STATE"/queue/* 2>/dev/null | head -1)"
wait "$waiter" 2>/dev/null || true
assert_eq "24 24 waiter" "$ticket_body" \
  "a ticket holds its want, its min and its label, which is what the queue walk reads"
# The temp-then-mv write leaves no trace behind on the ordinary path: only a
# crash between the two steps would leave a "<seq>.<pid>.tmp" file in queue/,
# and this run finished (or gave up) cleanly.
assert_eq "" "$(ls "$STATE"/queue/*.tmp 2>/dev/null)" \
  "no stray ticket temp file is left in queue/ once the write finishes normally"
rm -f "$STATE/grants/$$" "$STATE/meta/$$"

# ── a run that never finishes must not record a duration ─────────────────────
#
# cmd_run traps INT and TERM, and used to run the exact same cmd_release path
# a normal finish does: a signal to this process at all took a partial runtime
# and wrote it into the ring as if the gate had actually finished. Two ways
# that happens, both closed the same way, with RECORD_DURATION.

# First way: the pool process ITSELF is signalled, mid-run. Poll for the grant
# file rather than a fixed sleep, so this does not race a slow acquire on a
# loaded machine.
#
# Redirected the same way its siblings above are, even though neither side of
# this one writes anything today: `sleep 3` blocks cmd_run's TERM trap until
# it exits on its own, and nothing on this path prints to stdout. Both of
# those facts are non-obvious and about a version of this file that could
# change under a future edit, and an unredirected background job's stray
# stdout is indistinguishable, to tests/run-tests.sh's own `tail -1`, from the
# real "$TESTS_RUN $TESTS_FAILED" line lib.sh prints: a later line would win
# silently, with no FAIL text anywhere to explain the wrong count.
bash "$POOL" run --label sigterm-slug 8 1 -- sleep 3 >/dev/null 2>&1 &
killed=$!
BG+=("$killed")
wait_start=$SECONDS
while [ ! -e "$STATE/grants/$killed" ] && [ $((SECONDS - wait_start)) -lt 10 ]; do
  sleep 0.1
done
kill -TERM "$killed"
wait "$killed" 2>/dev/null
assert_eq "0" "$(grep -c . "$STATE/history/sigterm-slug" 2>/dev/null || echo 0)" \
  "a run killed by SIGTERM on the pool process itself records no duration"

# Second way: the WRAPPED command dies of a signal it sent itself, while the
# pool process catches nothing and exits normally. Bash reports that as a
# status of 128 or above (128 plus the signal number), exactly how the OOM
# killer ends a gate, and this repository already has a recorded incident of
# an OOM-killed gate being misread elsewhere.
bash "$POOL" run --label oom-slug 8 1 -- bash -c 'kill -KILL $$' >/dev/null 2>&1
assert_eq "0" "$(grep -c . "$STATE/history/oom-slug" 2>/dev/null || echo 0)" \
  "a wrapped command killed by a signal (status 128 or above) records no duration either"

# ── an option with nothing after it is a usage error, not a crash ────────────
#
# Before options were parsed in the dispatch, `run --label demo` reached
# cmd_acquire with want="--label" and min="demo": a bad NUMBER, but still two
# arguments, so it failed the numeric check and exited 2. Once _parse_pool_opts
# strips `--label demo` first, the same command leaves POOL_ARGS empty, and
# cmd_run's bare `$1` on zero arguments crashes on "unbound variable" and exits
# 1, this file's own "not yet" code, for a `run` that never started a gate.
rc=0
bash "$POOL" run --label demo >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" \
  "run with an option and nothing else after it exits 2, not 1's unbound-variable crash"
err="$(bash "$POOL" run --label demo 2>&1 1>/dev/null)"
assert_ok "and it prints the usage line" \
  grep -qF "usage: devbox-pool" <<<"$err"
assert_fail "rather than bash's own crash message" \
  grep -q "unbound variable" <<<"$err"

rc=0
bash "$POOL" acquire --label demo >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" \
  "acquire with an option and no want exits 2 the same way"

# ── queue-estimate, which is a simulation over files and nothing else ────────
#
# The pool reads its own `date +%s` milliseconds after this file writes a
# granted_at beside it, and a second boundary between those two lowers every
# expected number below by one. That is a case that fails a few runs in a
# hundred and reproduces for nobody, which is a test nobody trusts and then
# nobody keeps. The clock the estimate is simulated against is frozen ahead of
# PATH instead of raced against. Only `+%s` is answered here; the real binary,
# resolved before PATH is touched so the fake can never call itself, stands
# behind it for everything else.
real_date="$(command -v date)"
now="$(date +%s)"
mkdir -p "$STATE/clockbin"
cat >"$STATE/clockbin/date" <<EOF
#!/bin/bash
if [ "\${1-}" = "+%s" ]; then printf '%s\n' $now; exit 0; fi
exec $real_date "\$@"
EOF
chmod +x "$STATE/clockbin/date"

est_state() { rm -rf "$STATE"/grants "$STATE"/queue "$STATE"/meta "$STATE"/history
              mkdir -p "$STATE"/grants "$STATE"/queue "$STATE"/meta "$STATE"/history; }
est_all() { PATH="$STATE/clockbin:$PATH" bash "$POOL" queue-estimate "$@"; }
est() { est_all "$@" | head -1; }

est_state
assert_eq "now 0 0 0/32 0/2 0" "$(est 8 4)" \
  "an empty pool answers now, with no wait and no sample behind it"

# A want of 0 is legal input: it passes the same ^[0-9]+$ check cmd_acquire
# applies to its own want, so a caller asking for nothing is answered rather
# than refused. It is also the one input that makes the token-fit branch's
# own granted amount exactly 0, which every other case in this file avoids by
# always asking for at least 1 token: [ "$granted" -ge 0 ] and a mutated
# -gt 0 agree on every OTHER granted amount this suite exercises, and only
# disagree here.
assert_eq "now 0 0 0/32 0/2 0" "$(est 0 0)" \
  "a want of 0 is granted immediately, not read as nothing to grant"

# One job running, granted 100s ago, whose label has a 300s median. Of 32
# tokens, 24 are held, so an 8-token ask fits right now and a 24-token ask does
# not.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 100))" "alpha" >"$STATE/meta/$$"
printf '300\n300\n300\n' >"$STATE/history/alpha"
assert_eq "now 0 3 24/32 1/2 0" "$(est 8 4)" \
  "an ask that fits beside a running job answers now"
assert_eq "wait 200 3 24/32 1/2 0" "$(est 32 32)" \
  "an ask that does not fit waits for the running job's projected end"
# The four reported numbers describe the pool as it IS. The simulation retires
# that running job to reach the answer above, so a report built from its end
# state would say 0/32 0/2 and describe a future nobody asked about.
assert_eq "24/32 1/2" "$(est 32 32 | awk '{print $4, $5}')" \
  "and the tokens and jobs it reports are today's, not the simulation's end state"

# The same pool with no history for the running job's label.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 100))" "alpha" >"$STATE/meta/$$"
assert_eq "unknown - 0 24/32 1/2 0" "$(est 32 32)" \
  "a label the pool has never measured answers unknown, and never a guess"
assert_ok "and unknown is a verdict, not a failure, so it exits 0" \
  est_all 32 32
assert_ok "and it says why it will not put a number on this" \
  grep -qF "no recorded duration for at least one job it would have to wait behind" \
    <<<"$(est_all 32 32)"

# A grant taken before meta/<pid> carried a label reads as two fields, and that
# is every grant on a host that has not been redeployed. The ask below would
# fit this second, and the answer is still unknown: an input nobody measured
# makes the WHOLE verdict unknown, even when the arithmetic looks obvious.
#
# This case still passes with the empty-slug guard deleted outright, and that
# is an accident rather than a defence: an empty slug makes _median target the
# history/ DIRECTORY, and reading a directory fails on its own, so the same
# `unknown` comes back for the wrong reason. It is the same shape of accident
# the empty-label case above records. The granted_at case below is the one
# that actually goes red if that guard is gone.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s\n' 1 "$now" >"$STATE/meta/$$"
assert_eq "unknown - 0 24/32 1/2 0" "$(est 8 4)" \
  "a running grant with no label answers unknown, even for an ask that fits today"

# A meta file with a label the pool HAS measured and a granted_at it cannot
# read. Nothing accidental catches this one: the ring is there, the median
# comes back, and only the explicit check stops "$granted_at + 300" from being
# evaluated as arithmetic over a word.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "not-a-time" "alpha" >"$STATE/meta/$$"
printf '300\n' >"$STATE/history/alpha"
assert_eq "unknown - 0 24/32 1/2 0" "$(est 8 4)" \
  "a grant whose granted_at is not a time answers unknown, rather than being added to a median"

# The same refusal for a ticket AHEAD, which is a second place a duration is
# read and a second place it can be missing.
est_state
printf '%s %s %s\n' 8 8 "ghost" >"$STATE/queue/1000000000000000000.$$"
assert_eq "unknown - 0 0/32 0/2 1" "$(est 8 4)" \
  "a queued ticket whose label the pool has never measured answers unknown too"

# And a ticket this program did not write. The label here is a real one with a
# ring behind it, deliberately: a ticket whose LABEL is the corrupt part is
# refused by _median on its own, the same accident the two-field meta case
# above records, so it would prove nothing about this check. A bad WANT beside
# a good label reaches the simulation, where `[ 32 -ge garbage ]` prints an
# error and answers false, and the fallback arm then hands this ticket the
# whole pool.
est_state
printf '50\n' >"$STATE/history/app"
printf '%s %s %s\n' garbage 8 "app" >"$STATE/queue/1000000000000000000.$$"
assert_eq "unknown - 0 0/32 0/2 1" "$(est 8 4)" \
  "a ticket whose want is not a number is refused, never simulated as a job that takes everything"

# A min above the whole pool can never be granted, and today that spins to the
# deadline and exits 2 an hour later.
est_state
assert_eq "never - 0 0/32 0/2 0" "$(est 64 64)" \
  "a min above the pool's total answers never, in one round trip"
assert_ok "and never exits 0 as well: it is an answer, not a breakage" \
  est_all 64 64
assert_ok "and it names both numbers and where the total came from" \
  grep -qF "a min of 64 can never be granted by a pool whose total is 32, from DEVBOX_TOTAL_TOKENS in this environment" \
    <<<"$(est_all 64 64)"

# The sample count is the WEAKEST link and not a sum: an answer resting on nine
# samples of one label and one of another is a one-sample answer. The ticket is
# written under a LIVE pid, this test process's own, because _reap runs first
# and deletes the ticket of a pid that is gone: parked under a dead pid it
# would never reach the walk, and every number below would describe a queue of
# one instead of two.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 10))" "alpha" >"$STATE/meta/$$"
printf '100\n100\n100\n100\n100\n100\n100\n100\n100\n' >"$STATE/history/alpha"
printf '50\n' >"$STATE/history/app"
printf '%s %s %s\n' 8 8 "app" >"$STATE/queue/1000000000000000000.$$"
out="$(est 8 8)"
assert_eq "1" "$(printf '%s' "$out" | awk '{print $3}')" \
  "the sample count is the smallest contributing label's, not the total"
assert_eq "1" "$(printf '%s' "$out" | awk '{print $6}')" \
  "and the queued count is the tickets ahead, not counting the caller"
# 50s and not 0s or 90s: the ticket ahead takes the last 8 free tokens at once,
# holds them for ITS median rather than the running job's, and the caller's
# turn is the moment it gives them back.
assert_eq "wait 50 1 24/32 1/2 1" "$out" \
  "a ticket ahead is simulated with its own recorded duration, not the running job's"

# The MIN_WAIT fallback, which cmd_acquire applies and this simulation has to
# apply with it. The ticket ahead wants 24 and only 8 are free, so it never
# gets its want; past MIN_WAIT it takes what is free rather than hold the line,
# and the caller's turn comes 70s later when that ends. A simulation without
# the fallback leaves it holding the line until the running job retires at
# 300s, and answers a wait more than four times too long.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$now" "alpha" >"$STATE/meta/$$"
printf '300\n' >"$STATE/history/alpha"
printf '70\n' >"$STATE/history/app"
printf '%s %s %s\n' 24 8 "app" >"$STATE/queue/1000000000000000000.$$"
assert_eq "wait 70 1 24/32 1/2 1" "$(est 8 8)" \
  "a ticket ahead takes what is free after MIN_WAIT, the same fallback the real acquire applies"

# The queue is walked in NUMERIC sequence order. These two tickets sort one way
# as numbers and the other way as text, because one sequence has a digit the
# other has not: 999999999999999999 is the earlier ticket and the larger
# string. Read lexically, the 32-token job goes second, waits for the 8-token
# job to finish before it can start, and the caller is told 140s instead of
# 100s. That reordering is the starvation the FIFO exists to stop.
est_state
printf '100\n' >"$STATE/history/bigq"
printf '40\n' >"$STATE/history/smallq"
printf '%s %s %s\n' 32 32 "bigq" >"$STATE/queue/999999999999999999.$$"
printf '%s %s %s\n' 8 8 "smallq" >"$STATE/queue/1000000000000000000.$$"
assert_eq "wait 100 1 0/32 0/2 2" "$(est 8 8)" \
  "the queue is simulated in numeric sequence order, so a sequence that gains a digit does not reorder it"

# A history line that is not a number is skipped by the median and by the count
# alike. Read as a zero it would drag both toward a duration no gate ever ran,
# which is a made-up number wearing a measured one's face.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$now" "alpha" >"$STATE/meta/$$"
printf 'not-a-duration\n\n300\n' >"$STATE/history/alpha"
assert_eq "wait 300 1 24/32 1/2 0" "$(est 32 32)" \
  "a history line that is not an integer is skipped by both the median and the count"

# An even sample takes its LOWER middle. Ten runs at 100s and ten at 900s
# answer 100, because a short estimate keeps a run on the devbox and a long one
# sends it to a laptop, which is the machine that can run a weaker gate.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$now" "alpha" >"$STATE/meta/$$"
printf '100\n900\n100\n900\n' >"$STATE/history/alpha"
assert_eq "wait 100 4 24/32 1/2 0" "$(est 32 32)" \
  "an even sample takes its lower middle, so every estimate leans short"

# A job that has already run longer than every sample of it ends NOW. Left in
# the past the simulation would hand back a negative wait, and a caller reading
# seconds would be told the queue cleared before it asked.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 5000))" "alpha" >"$STATE/meta/$$"
printf '10\n10\n10\n' >"$STATE/history/alpha"
assert_eq "now 0 3 24/32 1/2 0" "$(est 32 32)" \
  "a job that has outrun its own median ends now, never in the past"

# A ticket ahead that this pool can never grant leaves the simulation with
# nothing to advance to. There is no turn to report, so there is no number.
est_state
printf '%s %s %s\n' 64 64 "hog" >"$STATE/queue/1000000000000000000.$$"
printf '120\n' >"$STATE/history/hog"
assert_eq "unknown - 0 0/32 0/2 1" "$(est 8 8)" \
  "a queue the simulation cannot reach a turn out of answers unknown, never a number"

# A grant file that is not an integer is the case pool_held refuses, and this
# verb hands that refusal straight back rather than simulating a pool it cannot
# count. 1 is this file's "not yet", so the code is 2.
#
# The status and the message are asserted TOGETHER, for the reason the want
# case below gives at length: exit 2 alone is also what an unimplemented verb
# produces.
est_state
printf 'not-a-number\n' >"$STATE/grants/$$"
rc=0
err="$(est_all 8 4 2>&1 1>/dev/null)" || rc=$?
assert_eq "2 | pool_held: not a non-negative integer in $STATE/grants/$$: not-a-number" \
  "$rc | $err" \
  "a corrupt grant file exits 2 carrying the pool's own refusal, rather than being simulated around"
rm -f "$STATE/grants/$$"

# A corrupt want is refused rather than simulated.
#
# The status and the message are asserted TOGETHER, and a bare exit-code check
# here would prove nothing at all. This is the general case of the incident
# lib.sh records against exit 127: with cmd_queue_estimate gone the dispatch
# falls through to the usage arm, which also exits 2, so `assert_fail` and a
# lone `assert_eq 2` both stay green against a verb that does not exist. The
# REFUSAL MESSAGE is what tells those two apart, because the usage arm never
# prints it.
est_state
rc=0
err="$(est_all eight 4 2>&1 1>/dev/null)" || rc=$?
assert_eq "2 | devbox-pool: want (eight) and min (4) must be non-negative integers" \
  "$rc | $err" \
  "queue-estimate refuses a non-integer want by name, and exits 2 rather than the usage line"
rc=0
err="$(est_all 8 four 2>&1 1>/dev/null)" || rc=$?
assert_eq "2 | devbox-pool: want (8) and min (four) must be non-negative integers" \
  "$rc | $err" \
  "and it checks the min by the same rule, which a want-only check would leave open"

# ── the median sorts NUMERICALLY, not as text ────────────────────────────────
#
# Every median case above happens to use samples of one digit width, so a
# median that sorted its samples as TEXT would still land on the right value:
# "100" and "900" compare the same way as text and as numbers, and so do three
# copies of "300". "9" and "10" do not: as text "10" sorts before "9", so the
# lower middle of this pair reads as 10 instead of 9, and a job granted 5s ago
# projects to end one second later than it really does.
est_state
echo 24 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 5))" "alpha" >"$STATE/meta/$$"
printf '9\n10\n' >"$STATE/history/alpha"
assert_eq "wait 4 2 24/32 1/2 0" "$(est 32 32)" \
  "the median sorts its samples numerically, so 9 and 10 land in the right order"

# ── a dead grant is reaped before the pool is measured ───────────────────────
#
# Every running-job case above writes its grant under a live pid ($$), so a
# copy of this file that answered without calling _reap first would still
# pass every one of them: nothing in those fixtures is ever left to reap.
# 2147483647 is the same above-pid_max stand-in for a gone process the rest of
# this suite already uses for that reason.
est_state
echo 24 >"$STATE/grants/2147483647"
printf '%s %s %s\n' 1 "$((now - 10))" "ghost" >"$STATE/meta/2147483647"
printf '500\n' >"$STATE/history/ghost"
assert_eq "now 0 0 0/32 0/2 0" "$(est 8 4)" \
  "a dead grant is reaped before the pool is measured, not counted as held"

# ── a crash-leftover ticket ".tmp" file is ignored, not simulated ────────────
#
# cmd_acquire writes a ticket to "<seq>.<pid>.tmp" and moves it into place. A
# crash between those two steps leaves the ".tmp" name behind, holding a
# fully-formed "<want> <min> <label>" line, and _reap leaves it alone for the
# reason its own comment gives: a pid cannot be read off a name ending in
# "tmp", so _reap cannot tell it apart from a write genuinely in progress.
# The queue walk above skips it by the same test _head_ticket already applies
# to a malformed sequence. Without that guard, "${base%.*}" on this name is
# "<seq>.<pid>", not a plain number, and turning that into an arrival time
# crashes the whole verb with a bash arithmetic error instead of answering
# anything at all.
est_state
printf '50\n' >"$STATE/history/app"
printf '%s %s %s\n' 8 8 "app" >"$STATE/queue/1700000000000000000.$$.tmp"
assert_eq "now 0 0 0/32 0/2 0" "$(est 8 4)" \
  "a ticket file still mid-write is not simulated as a real one waiting"

# ── the job-slot cap binds the simulation too, not just the token count ─────
#
# pool_may_grant refuses on EITHER bound, jobs or tokens, and cmd_acquire's
# real grant does too. Two jobs at 4 tokens each leave 24 free, so an
# 8-token ask fits by tokens alone, but DEVBOX_MAX_JOBS=2 is already full and
# the real pool still makes it wait for a slot. jobA is the sooner of the two
# to finish, at +50s, and that is the only way a slot opens.
est_state
echo 4 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 50))" "jobA" >"$STATE/meta/$$"
printf '100\n' >"$STATE/history/jobA"
sleep 60 &
second=$!
BG+=("$second")
echo 4 >"$STATE/grants/$second"
printf '%s %s %s\n' 1 "$((now - 10))" "jobB" >"$STATE/meta/$second"
printf '300\n' >"$STATE/history/jobB"
assert_eq "wait 50 1 8/32 2/2 0" "$(est 4 4)" \
  "a full job-slot table makes an ask wait even though its tokens are free"
# The same cap, reached through the MIN_WAIT fallback branch instead of the
# token-fit branch above: 30 tokens do not fit the 24 that are free, so only
# the "take what's free" branch can grant at all, and it must refuse the same
# way the token-fit branch does. A copy of this file that checked the job
# count in one branch and not the other would not have gone red above.
assert_eq "wait 50 1 8/32 2/2 0" "$(est 30 20)" \
  "and the MIN_WAIT fallback branch is held to the same job-slot cap"
kill "$second" 2>/dev/null
wait "$second" 2>/dev/null

# ── a retired job's completion is not found again on a later pass ───────────
#
# jobA and jobB together hold the whole pool. jobA retires first, at +10s, but
# frees only 16 of the 32 tokens the caller needs; jobB retires at +250s and
# frees the rest. A copy of this file that left jobA's entry in the
# "next completion" list after retiring it would find that same STALE,
# already-past time again on the very next pass, subtract its tokens a second
# time, and answer as though the caller could go at +10s: the tokens jobB
# still holds would never have been asked about.
est_state
echo 16 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$((now - 90))" "jobA" >"$STATE/meta/$$"
printf '100\n' >"$STATE/history/jobA"
sleep 60 &
second=$!
BG+=("$second")
echo 16 >"$STATE/grants/$second"
printf '%s %s %s\n' 1 "$((now - 50))" "jobB" >"$STATE/meta/$second"
printf '300\n' >"$STATE/history/jobB"
assert_eq "wait 250 1 32/32 2/2 0" "$(est 32 32)" \
  "a job's completion is retired once, not rediscovered on a later pass"
kill "$second" 2>/dev/null
wait "$second" 2>/dev/null

# ── the usage line names this verb, or a caller who mistypes it never learns it exists ─
assert_ok "usage names queue-estimate, so a caller who mistypes its arguments learns it exists" \
  grep -qF "queue-estimate <want> <min>" <<<"$(bash "$POOL" 2>&1 1>/dev/null)"

# ── the developer's own ceiling, and it is not DEADLINE ──────────────────────
# DEVBOX_POOL_DEADLINE is bounded in every case below that must not hang.
# Left at its default (an hour), a case that never grants runs into
# tests/run-tests.sh's own per-file timeout and fails the WHOLE FILE with
# "timed out", naming no assertion at all.
est_state
echo 32 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$(date +%s)" "blocker" >"$STATE/meta/$$"
marker="$STATE/it-ran"
start=$SECONDS
rc=0
err="$(DEVBOX_POOL_DEADLINE=5 DEVBOX_POOL_POLL=1 bash "$POOL" run --max-wait 2 20 8 -- touch "$marker" 2>&1 1>/dev/null)" || rc=$?
elapsed=$((SECONDS - start))
assert_eq "75" "$rc" \
  "a run that hits its max-wait exits 75, which is EX_TEMPFAIL and not a code a test runner returns"
# DEADLINE=5 outlives --max-wait=2 on purpose: a build that dropped the
# ceiling and fell through to the deadline instead would answer 2 here, not
# 75, once this case is bounded to actually finish.
assert_eq "devbox-pool: gave up queuing after 2s for 20 tokens (min 8), and ran nothing" "$err" \
  "and the message names the CEILING it hit, in the ceiling's own words, never DEADLINE's"
# The exit code and the message above read the same whether the ceiling fires
# the instant it is checked or only once $waited genuinely reaches it, so a
# comparison flipped from >= to <= would still pass both. Only the clock
# catches that: the ceiling may not answer before the two seconds are up.
assert_ok "and it actually waited out the two seconds rather than giving up on the first pass" \
  [ "$elapsed" -ge 2 ]
assert_eq "0" "$([ -e "$marker" ] && echo 1 || echo 0)" \
  "and the command it wraps never ran"
assert_eq "0" "$(find "$STATE/queue" -type f | wc -l)" \
  "and it took its ticket with it, so nothing behind it queues on a caller that left"
rm -f "$STATE/grants/$$" "$STATE/meta/$$"

# A max-wait of 0 must read as though none had ever been given. Proving that
# needs a queue this ask can never leave: on a FREE pool the first attempt
# grants before either DEADLINE or a ceiling is ever consulted, so a max-wait
# of 0 there answers rc 0 whether "0 means no limit" is implemented or not,
# and the case proves nothing. Blocked, a build that left MAX_WAIT as the
# literal string "0" instead of normalising it away would find "$waited -ge
# 0" already true before the first sleep, and exit 75 at once instead of
# riding out DEADLINE below.
est_state
echo 32 >"$STATE/grants/$$"
printf '%s %s %s\n' 1 "$(date +%s)" "blocker" >"$STATE/meta/$$"
rc=0
err="$(DEVBOX_POOL_DEADLINE=2 DEVBOX_POOL_POLL=1 bash "$POOL" run --max-wait 0 20 8 -- true 2>&1 1>/dev/null)" || rc=$?
assert_eq "75" "$rc" \
  "a max-wait of 0 is no ceiling at all, which is what an unset client key means, and DEADLINE's own give-up is 75 too"
assert_eq "devbox-pool: DEVBOX_POOL_DEADLINE (2s) expired waiting for 20 tokens (min 8), and ran nothing" "$err" \
  "and it is DEADLINE's own message, never the ceiling's: max-wait took no part at all. A build that left MAX_WAIT as \"0\" would print the ceiling's message instead, at 0s, so the text still tells the two apart"
rm -f "$STATE/grants/$$" "$STATE/meta/$$"

# ── a host that cannot write its own queue refuses, and never waits it out ───
#
# With queue/ unwritable the ticket write was swallowed: cmd_acquire ran on with
# no ticket at all, _head_ticket never answered this pid, every pass read as
# "not yet", and the wait ran out. Under a caller's --max-wait that is exit 75,
# which devbox-verify reads as "the queue was busy", and under
# DEVBOX_QUEUE_FULL_ACTION=local it answers by running the gate on the
# developer's laptop. A fault in this host's own state must not be able to move
# a gate to another machine, so it is refused with 2 and named.
est_state
chmod a-w "$STATE/queue"
# root writes into a mode-555 directory regardless, so this fixture cannot be
# built as root. It is asserted rather than skipped: a case that could not be
# built must fail loudly here, not disappear from the count and leave the suite
# green.
assert_fail "the unwritable queue fixture really is unwritable (this suite must not run as root)" \
  touch "$STATE/queue/probe"
rc=0
err="$(DEVBOX_POOL_DEADLINE=2 DEVBOX_POOL_POLL=1 bash "$POOL" run --max-wait 1 8 4 -- true 2>&1 1>/dev/null)" || rc=$?
assert_eq "2" "$rc" \
  "a queue directory that cannot be written exits 2, this file's own 'the pool state is not usable', and never the 75 a client fallback acts on"
assert_ok "and the refusal names the directory, so the repair is looked for on the host rather than in the client" \
  grep -qF "cannot write a queue ticket in $STATE/queue" <<<"$err"
chmod u+w "$STATE/queue"
est_state

assert_fail "a non-integer max-wait is refused rather than read as no ceiling" \
  bash "$POOL" run --max-wait soon 8 8 -- true
err="$(bash "$POOL" run --max-wait soon 8 8 -- true 2>&1 1>/dev/null)"
assert_ok "and it is refused by name, so a typo cannot silently disable the ceiling and let this ask through unbounded" \
  grep -qF "must be a non-negative integer, got 'soon'" <<<"$err"

# ── the usage line also names --max-wait, or a caller who mistypes it never learns it exists ─
assert_ok "usage also names --max-wait, so a caller who mistypes it learns the option exists" \
  grep -qF "max-wait" <<<"$(bash "$POOL" 2>&1 1>/dev/null)"

# ── status's first line is a protocol, and this verb is why it stays one ─────
#
# devbox-verify, devbox-doctor, server/install.sh and tests/test-devbox-pool.sh
# all read that line. The queue question is answered by a verb of its own for
# exactly that reason, so widening status to carry a verdict, a wait or a
# sample count would break four readers to save one verb. This is what goes red
# the day somebody tries.
est_state
assert_eq "0/32 0/2" "$(bash "$POOL" status | head -1)" \
  "status still answers two fields and nothing else on its first line"

# ── queue-estimate under pressure (prep-throughput spec, R2) ─────────────────
#
# The verdict keeps its format. `now` is the real rule's answer: rule 1 on an
# empty host, or a healthy host whose newest grant is settled. `wait` is the
# simulation with the core count as the total, each ticket at its worker hint
# and the settle time between grants. `never` is a min above the core count.
# A copy of the pool reads fixture pressure files and a fixture /proc/stat that
# a writer keeps moving; nproc answers 16.
mkdir -p "$STATE/pfake/server/bin" "$STATE/pfake/lib" "$STATE/pbin" "$STATE/pressure"
cp ../lib/devbox-lib.sh "$STATE/pfake/lib/"
sed -e "s#^PRESSURE_DIR=/proc/pressure\$#PRESSURE_DIR=$STATE/pressure#" \
    -e "s#^PROC_STAT=/proc/stat\$#PROC_STAT=$STATE/stat#" "$POOL" >"$STATE/pfake/server/bin/devbox-pool"
printf '#!/bin/bash\necho 16\n' >"$STATE/pbin/nproc"
chmod +x "$STATE/pbin/nproc"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/memory"
printf 'full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/io"
# All cores $1 percent idle, from now on; memory and io read 0.00.
idle() {
  [ -z "$WRITER" ] || { kill "$WRITER" 2>/dev/null; wait "$WRITER" 2>/dev/null; }
  proc_stat_writer "$STATE/stat" "$1"
  WRITER="$PROC_STAT_WRITER"
  sleep 0.3
}
# DEVBOX_ADMIT_BUSY_DELAY is 0, the rule before the busy wait, unless a case
# sets it: the gate-overload cases below do.
pest_all() {
  PATH="$STATE/clockbin:$STATE/pbin:$PATH" DEVBOX_ADMISSION=pressure DEVBOX_MEMORY_HEADROOM=1k \
    DEVBOX_ADMIT_BUSY_DELAY="${DEVBOX_ADMIT_BUSY_DELAY:-0}" \
    bash "$STATE/pfake/server/bin/devbox-pool" queue-estimate "$@"
}
pest() { pest_all "$@" | head -1; }
# The second line, the admission record of the probe verb.
pest_record() { pest_all "$@" | sed -n 2p; }
fnow="$(PATH="$STATE/clockbin:$PATH" date +%s)"
# One running job of label alpha with a hint of 8, granted $1 seconds ago, whose
# history has a 300s median.
running() {
  echo 8 >"$STATE/grants/$$"
  printf '%s %s %s\n' 1 "$((fnow - $1))" "alpha" >"$STATE/meta/$$"
  printf '300\n300\n300\n' >"$STATE/history/alpha"
}

# Under pressure the job limit holds, as it does under tokens: 2 here.
est_state; idle 1
assert_eq "now 0 0 0/16 0/2 0" "$(pest 8 4)" \
  "an empty host answers now however busy its cores, with the core count as the total and the job limit"
assert_eq "admission pressure 0 - 25 0.00 5 0.00 10 0 fits" "$(pest_record 8 4)" \
  "the second line is the admission record, with no idle share read while no job runs"
assert_eq "never - 0 0/16 0/2 0" "$(pest 32 17)" "a min above the 16 cores answers never"
assert_eq "admission pressure 0 - 25 0.00 5 0.00 10 0 fits" "$(pest_record 32 17)" \
  "  and the record follows that verdict too"
est_state; idle 60; running 100
assert_eq "now 0 3 8/16 1/2 0" "$(pest 12 4)" \
  "a healthy host whose newest grant is settled answers now, and held is the running hint"
assert_ok "  and the record carries the idle share it judged by" \
  grep -qE '^admission pressure 1 (59|60|61)\.[0-9]{2} 25 0\.00 5 0\.00 10 0 fits$' <<<"$(pest_record 12 4)"
assert_eq "wait 200 3 8/16 1/1 0" "$(DEVBOX_MAX_JOBS=1 pest 12 4)" \
  "DEVBOX_MAX_JOBS=1 holds the second job under pressure until the running job ends"
est_state; idle 60; running 5
assert_eq "wait 25 3 8/16 1/2 0" "$(pest 12 4)" \
  "inside the 30s settle time the wait is what is left of it"
assert_ok "  and the record names the 25s the newest grant has left" \
  grep -qE '^admission pressure 1 [0-9.]+ 25 0\.00 5 0\.00 10 25 fits$' <<<"$(pest_record 12 4)"
# ── the hold: a refusal on a reading lasts to the first projected release ──
#
# MEASURED: the status view showed "starts now" for a run that had queued for
# over eight minutes on a host with none of its cores free, and the probe's
# estimate of one pass kept a client inside that host's affinity grace while
# another host stood idle. The model now grants nothing while the real rule
# refuses on the idle share, a pressure limit, the memory rule or the job
# limit, until the first running job it can project ends.
est_state; idle 10; running 100
assert_eq "wait 200 3 8/16 1/2 0" "$(pest 12 4)" \
  "busy cores hold the ask until the running job is projected to end, never one pass"
assert_ok "  and the record shows the idle share below its limit" \
  grep -qE '^admission pressure 1 (9|10|11)\.[0-9]{2} 25 ' <<<"$(pest_record 12 4)"
assert_ok "  and the detail names the reading that refuses" \
  grep -qE '^ +this host refuses the head now \(cpu idle (9|10|11)\.[0-9]{2} \(at least 25\), .*\), so nothing is granted before the first running job is projected to end$' \
  <<<"$(pest_all 12 4)"
est_state; idle 60; running 100
printf 'some avg10=40.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/memory"
assert_eq "wait 200 3 8/16 1/2 0" "$(pest 12 4)" \
  "a memory pressure over its limit holds the ask to the running job's end too"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/memory"
printf 'full avg10=40.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/io"
assert_eq "wait 200 3 8/16 1/2 0" "$(pest 12 4)" "  and so does an io pressure over its limit"
printf 'full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$STATE/pressure/io"
# The job past its median ends at `now` in the model. On a host whose readings
# refuse, that end lifts nothing: its load is what refuses.
est_state; idle 10; running 400
assert_eq "unknown - 0 8/16 1/2 0" "$(pest 12 4)" \
  "busy cores and a running job past its median: no release can be projected, so no number, never now"
assert_ok "  and the detail says why" \
  grep -qF 'and every running job has outrun its recorded median, so no release can be projected' <<<"$(pest_all 12 4)"
assert_eq "unknown - 0 8/16 1/1 0" "$(DEVBOX_MAX_JOBS=1 pest 12 4)" \
  "the job limit with its one job past its median answers unknown too, never now"
assert_ok "  and the detail names the job limit" \
  grep -qF 'this host refuses the head now (1 of at most 1 jobs run' <<<"$(DEVBOX_MAX_JOBS=1 pest_all 12 4)"
# A second job, of label gamma, 100 s into a 300 s median: its end at 200 s is
# the first release the model can project. Its pid is this shell's parent, a
# live process of this user, because _reap removes a grant `kill -0` cannot
# reach.
echo 2 >"$STATE/grants/$PPID"
printf '%s %s %s\n' 1 "$((fnow - 100))" "gamma" >"$STATE/meta/$PPID"
printf '300\n300\n300\n' >"$STATE/history/gamma"
assert_eq "wait 200 3 10/16 2/6 0" "$(DEVBOX_MAX_JOBS=6 pest 12 4)" \
  "with one job past its median and one projected to end in 200 s, the hold lifts at 200 s"
rm -f "$STATE/grants/$PPID" "$STATE/meta/$PPID"
# The snapshot runs the same model for every ticket. A ticket that queued
# 500 s ago on a host with busy cores and a job past its median has no start,
# where it read 0, "starts now", before.
psnap() {
  PATH="$STATE/clockbin:$STATE/pbin:$PATH" DEVBOX_ADMISSION=pressure DEVBOX_MEMORY_HEADROOM=1k \
    DEVBOX_ADMIT_BUSY_DELAY=0 bash "$STATE/pfake/server/bin/devbox-pool" snapshot | awk '$1 == "ticket" {print $8}'
}
printf '%s %s %s\n' 8 1 beta >"$STATE/queue/$(( (fnow - 500) * 1000000000 )).$$"
printf '300\n300\n300\n' >"$STATE/history/beta"
assert_eq "-" "$(psnap)" "the snapshot gives a ticket on that host no start, never 0"
est_state; idle 10; running 100
printf '%s %s %s\n' 8 1 beta >"$STATE/queue/$(( (fnow - 500) * 1000000000 )).$$"
printf '300\n300\n300\n' >"$STATE/history/beta"
assert_eq "200" "$(psnap)" "  and with the running job projected to end in 200 s, the ticket starts then"
idle 60
assert_eq "0" "$(psnap)" "  and on a healthy host the same ticket starts now"
est_state; idle 60
printf '%s %s %s\n' 8 1 beta >"$STATE/queue/$(( fnow * 1000000000 )).$$"
printf '300\n300\n300\n' >"$STATE/history/beta"
assert_eq "wait 30 3 0/16 0/2 1" "$(pest 12 4)" \
  "a ticket ahead is granted first, and this ask waits out the settle time after it"
est_state; running 100
printf '%s %s %s\n' 8 1 beta >"$STATE/queue/$(( fnow * 1000000000 )).$$"
printf '300\n300\n300\n' >"$STATE/history/beta"
assert_eq "wait 200 3 8/16 1/2 1" "$(pest 12 4)" \
  "with every core hinted out after the ticket ahead, this ask waits for the running job's end"
assert_eq "wait 500 3 8/16 1/1 1" "$(DEVBOX_MAX_JOBS=1 pest 12 4)" \
  "  and DEVBOX_MAX_JOBS=1 holds the ticket ahead to the running job's end, and this ask to that ticket's end"

# ── the busy wait in the estimate (gate-overload spec, D5) ──────────────────
#
# The probe forwards this verb's first line. MEASURED: crowded hosts granted
# first at a short idle moment while another host had most of its cores free,
# and their gates ran two to three times slower. A host that holds the head for
# its busy wait must not answer `now`, or the client reads it as the best
# host. The fake clock stands still, so every wait below is exact.
est_state; idle 60; running 100
assert_eq "wait 15 3 8/16 1/2 0" "$(DEVBOX_ADMIT_BUSY_DELAY=60 pest 12 4)" \
  "D5: 9 of 16 cores free for a want of 12 is a wait of 60 * 3 / 12 = 15 s, never now"
assert_eq "now 0 3 8/16 1/2 0" "$(DEVBOX_ADMIT_BUSY_DELAY=60 pest 8 4)" \
  "D5: with the whole want of 8 free the wait is 0, and the answer is now"
assert_ok "  and the detail names the free cores" \
  grep -qF 'and 9 cores are free for a want of 8, so the busy wait is 0s' <<<"$(DEVBOX_ADMIT_BUSY_DELAY=60 pest_all 8 4)"
assert_eq "now 0 3 8/16 1/2 0" "$(DEVBOX_ADMIT_BUSY_DELAY=0 pest 12 4)" \
  "D6: a delay of 0 answers now for the same ask, as the rule before the wait"
est_state; idle 1
assert_eq "now 0 0 0/16 0/2 0" "$(DEVBOX_ADMIT_BUSY_DELAY=600 pest 16 4)" \
  "D4a: an empty host answers now whatever the delay"
# A ticket ahead, want 8, behind one running job with a hint of 2. 30 % of 16
# cores is 4 free, so its wait is 60 * 4 / 8 = 30 s from its arrival. The
# caller's own ask of 4 has its 4 free and waits only the settle time after
# that ticket's grant.
ahead() {
  est_state; idle 30
  echo 2 >"$STATE/grants/$$"
  printf '%s %s %s\n' 1 "$((fnow - 100))" "alpha" >"$STATE/meta/$$"
  printf '300\n300\n300\n' >"$STATE/history/alpha"
  printf '300\n300\n300\n' >"$STATE/history/beta"
  printf '%s %s %s\n' 8 1 beta >"$STATE/queue/$(( (fnow - $1) * 1000000000 )).$$"
}
ahead 10
assert_eq "wait 50 3 2/16 1/6 1" "$(DEVBOX_ADMIT_BUSY_DELAY=60 DEVBOX_MAX_JOBS=6 pest 4 4)" \
  "D5: a head 10 s into its 30 s wait is granted in 20 s, and the ask behind it 30 s of settle later"
ahead 40
assert_eq "wait 30 3 2/16 1/6 1" "$(DEVBOX_ADMIT_BUSY_DELAY=60 DEVBOX_MAX_JOBS=6 pest 4 4)" \
  "D5: a head past its wait is granted now, and the ask behind it waits the settle time alone"
assert_eq "wait 30 3 2/16 1/6 1" "$(DEVBOX_ADMIT_BUSY_DELAY=0 DEVBOX_MAX_JOBS=6 pest 4 4)" \
  "D6: with a delay of 0 the head 10 s in is granted now too"

# Under tokens the record names the rule and nothing else, and the job limit
# stays in the first line.
est_state
assert_eq "admission tokens 0 - - - - - - - -" "$(bash "$POOL" queue-estimate 8 4 | sed -n 2p)" \
  "under tokens the record carries the rule and the job count"
assert_eq "now 0 0 0/32 0/2 0" "$(bash "$POOL" queue-estimate 8 4 | head -1)" \
  "  and the first line keeps DEVBOX_MAX_JOBS"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
