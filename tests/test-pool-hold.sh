#!/bin/bash
# `devbox-pool run --hold`: the grant comes first, the gate starts on `go`.
#
# MEASURED: tickets waited up to tens of minutes in the queue of a full target
# while a second target ran at about a third of its CPU. The client had chosen
# the target before it queued. A client now queues on every eligible target and
# takes the first grant, so a host must be able to hold a grant, wait for the
# client to prepare, and release it at once when another target won.
#
# Each case runs the shipped pool against a fake docker, with stdin on a FIFO
# this file writes to, so a case sends `go`, `abort` or nothing at the moment it
# chooses and reads the pool's state in between.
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
POOL_BIN="$REPO/server/bin/devbox-pool"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
PIDS=()
cleanup() {
  [ "${#PIDS[@]}" -eq 0 ] || kill "${PIDS[@]}" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

POOL="$TMP/pool"
ENVDIR="$TMP/run"
LOG="$TMP/docker.log"
mkdir -p "$TMP/bin" "$POOL" "$ENVDIR"
: >"$LOG"

# The fake docker. `inspect` knows no container, so no CPU limit is written:
# tests/test-pool-cpu-limit.sh owns that. `exec` records its argv, reads an
# --env-file the way docker does and records the file's mode, exports each
# `-e NAME=value`, then runs the command with the stdin it was given.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOG"
[ "${1-}" = exec ] || exit 1
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --env-file)
      printf 'envfile %s %s\n' "$(stat -c %a "$2")" "$2" >>"$LOG"
      while IFS= read -r l; do export "$l"; done <"$2"
      shift 2 ;;
    -e) case "${2-}" in *=*) export "${2?}" ;; esac; shift 2 ;;
    -u|-w) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
exec "$@"
STUB
chmod +x "$TMP/bin/docker"

LANE1=laptop-app-main-a1b2c3
LANE2=laptop-app-main-d4e5f6
RUNID=0123456789abcdef.4242

# The gate: what a test needs to see from inside it, written to $TMP/gate.
# shellcheck disable=SC2016  # the gate's own shell expands these, inside the workspace
GATE='printf "tokens %s\nparent %s\nsecret %s\nstdin %s\n" "$DEVBOX_TOKENS" "$PPID" "${DEMO_SECRET:-}" "$(cat)" >"$OUT/gate"; exit "${GATE_RC:-0}"'

penv() {
  PENV=(PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_TOTAL_TOKENS=32 DEVBOX_MAX_JOBS=4
    DEVBOX_MIN_WAIT=0 DEVBOX_POOL_POLL=1 DEVBOX_CPU_LIMIT=1 LOG="$LOG" OUT="$TMP"
    ${EXTRA[@]+"${EXTRA[@]}"})
}
EXTRA=()

# Start a held run in the background, stdin on a FIFO held open on fd 7. $P is
# the pool's own pid: `env` execs bash, so $! is the pool.
start_hold() {
  rm -f "$TMP/in" "$TMP/err" "$TMP/out" "$TMP/gate"
  mkfifo "$TMP/in"
  penv
  env "${PENV[@]}" bash "$POOL_BIN" run --hold --env-header-dir "$ENVDIR" --label "$LANE1" \
    --run-id "$RUNID" --max-seconds 600 "$@" -- \
    docker exec -i -u dev -w /home/dev/app -e DEVBOX_TOKENS -e PYTEST_WORKERS "ws-$LANE2" bash -c "$GATE" \
    <"$TMP/in" >"$TMP/out" 2>"$TMP/err" &
  P=$!
  PIDS+=("$P")
  exec 7>"$TMP/in"
}
# $1 tenths of a second, then the command.
wait_until() {
  local n="$1" i=0; shift
  while [ "$i" -lt "$n" ]; do "$@" && return 0; sleep 0.1; i=$((i + 1)); done
  return 1
}
held() { grep -q '^devbox-pool: held ' "$TMP/err" 2>/dev/null; }
gone() { ! kill -0 "$P" 2>/dev/null; }
finish() { local rc=0; wait "$P" 2>/dev/null || rc=$?; RC="$rc"; exec 7>&- 2>/dev/null; }
grants() { find "$POOL/grants" -type f 2>/dev/null | wc -l | tr -d ' '; }
no_grants() { [ "$(grants)" = 0 ]; }
samples() { grep -c . "$POOL/history/$1" 2>/dev/null || echo 0; }

# ═══ go: the gate runs in the process that holds the grant (R2) ══════════════
start_hold 8 4
assert_ok "a held run prints its held line once granted" wait_until 50 held
assert_eq "devbox-pool: held 8 8" "$(grep '^devbox-pool: held ' "$TMP/err")" \
  "the held line names the granted tokens and the want"
assert_eq "1" "$(grants)" "the grant is taken before the client prepares anything"
assert_fail "and no gate has started" test -e "$TMP/gate"
meta="$(cat "$POOL/meta/$P")"
assert_ok "the meta file names the container whose limit the grant raises" grep -qx "container ws-$LANE2" <<<"$meta"
assert_fail "and holds no go line before go: the watchdog's clock has not started (D10)" grep -q '^go ' <<<"$meta"
assert_eq "$LANE1" "$(head -1 "$POOL/meta/$P" | cut -d' ' -f3)" "its first line is unchanged, with the history slug as label"
# D10: the grant is held for three seconds before go, and the history sample
# runs from the grant, so it includes them.
sleep 3
printf 'go\n1\nDEMO_SECRET=s3cret value\nscript-on-stdin\n' >&7
exec 7>&-
finish
assert_eq "0" "$RC" "the gate's own status comes back"
assert_eq "tokens 8" "$(grep '^tokens ' "$TMP/gate")" "the gate runs with DEVBOX_TOKENS set to the grant"
assert_eq "parent $P" "$(grep '^parent ' "$TMP/gate")" "under the pool process that holds the grant: the docker exec is its child"
assert_eq "secret s3cret value" "$(grep '^secret ' "$TMP/gate")" "the env header after go reaches the gate through an env file"
assert_eq "stdin script-on-stdin" "$(grep '^stdin ' "$TMP/gate")" "and the rest of stdin is the gate's own, untouched"
exec_line="$(grep '^exec ' "$LOG" | tail -1)"
assert_ok "--env-file goes right after exec, ahead of the run marker and the caller's flags" \
  grep -qE "^exec --env-file $ENVDIR/devbox-env-$LANE2-[A-Za-z0-9]{8}\.env -e DEVBOX_POOL_RUN_ID=[0-9]+\.t?[0-9]+ -i -u dev " <<<"$exec_line"
assert_ok "the env file is mode 0600 while the gate runs, named after the lane whose workspace runs" \
  grep -qE "^envfile 600 $ENVDIR/devbox-env-$LANE2-" "$LOG"
assert_eq "" "$(ls "$ENVDIR")" "and it is gone once the run ends"
assert_eq "0" "$(grants)" "the grant is released"
assert_eq "1" "$(samples "$LANE1")" "one duration is recorded, under lane 1's slug although lane 2's workspace ran it (R12)"
assert_eq "0" "$(samples "$LANE2")" "and none under lane 2's slug"
sample="$(cat "$POOL/history/$LANE1" 2>/dev/null)"
assert_ok "the sample runs from the grant and includes the 3 seconds before go (D10)" test "${sample:-0}" -ge 3

# ═══ the go line in meta, at go ══════════════════════════════════════════════
rm -rf "$POOL/history"
start_hold 4 4
wait_until 50 held
before="$(date +%s)"
printf 'go\n0\n' >&7
assert_ok "go adds a go line to the meta file, at the moment of go" \
  wait_until 50 grep -q '^go ' "$POOL/meta/$P"
go_at="$(awk '$1 == "go" {print $2}' "$POOL/meta/$P" 2>/dev/null)"
assert_ok "and its epoch is the moment go arrived" test "${go_at:-0}" -ge "$before"
exec 7>&-
finish
assert_eq "0" "$RC" "an empty env header runs the gate too"
assert_fail "with no env file at all" grep -q -- '--env-file' <<<"$(grep '^exec ' "$LOG" | tail -1)"

# ═══ abort releases at once and records nothing (R1, R3) ═════════════════════
rm -rf "$POOL/history"
start_hold 8 4
wait_until 50 held
t0="$(date +%s%N)"
printf 'abort\n' >&7
assert_ok "abort releases the grant" wait_until 50 no_grants
t1="$(date +%s%N)"
assert_ok "within one poll of DEVBOX_POOL_POLL=1, so a duplicate grant on a second target costs seconds (R3)" \
  test "$(( (t1 - t0) / 1000000 ))" -le 1000
finish
assert_eq "0" "$RC" "an aborted hold exits 0"
assert_fail "no gate ran" test -e "$TMP/gate"
assert_eq "0" "$(samples "$LANE1")" "and no duration is recorded: a run that never started is not a sample"
assert_fail "the abort prints no prep-limit line" grep -q 'no go within' "$TMP/err"

# ═══ a signal during the hold stops nothing and releases ═════════════════════
start_hold 8 4
wait_until 50 held
: >"$LOG"
kill -TERM "$P"
finish
assert_eq "143" "$RC" "a TERM during the hold ends the run with 143"
assert_eq "0" "$(grants)" "and releases the grant"
assert_fail "without asking docker about work that never started" grep -q . "$LOG"
assert_fail "or claiming that work was not stopped" grep -q 'NOT stopped' "$TMP/err"

# ═══ the end of stdin is an abort ════════════════════════════════════════════
start_hold 8 4
wait_until 50 held
exec 7>&-
finish
assert_eq "0" "$RC" "a client that closed the session releases the grant, exit 0"
assert_eq "0" "$(grants)" "and the grant is gone"
assert_eq "0" "$(samples "$LANE1")" "with no duration"

# ═══ the prep limit (D5) ═════════════════════════════════════════════════════
EXTRA=(DEVBOX_HOLD_PREP_SECONDS=3)
start_hold 8 4
wait_until 50 held
t0="$(date +%s)"
assert_ok "a held run with no go ends by itself" wait_until 100 gone
t1="$(date +%s)"
finish
EXTRA=()
assert_eq "80" "$RC" "a prep limit that ran out exits 80"
assert_ok "and prints its line" grep -qx 'devbox-pool: released the grant: no go within 3s' "$TMP/err"
assert_ok "after the limit and not before" test "$((t1 - t0))" -ge 2
assert_eq "0" "$(grants)" "the grant is released"
assert_eq "0" "$(samples "$LANE1")" "and no duration is recorded"
exec 7>&- 2>/dev/null

# ═══ the prep limit does not count a seed (gate fixes 4.0.1, D5) ═════════════
#
# MEASURED: a seed of a few GiB took most of the window on a busy disk. The
# sync and setup then passed the 900 s window, the pool released the grant,
# and the run prepared again from the start on another host. The seed verb
# writes `<pid> <starttime> <start epoch> <end epoch or ->` to seeds/<slug>,
# and the held run moves its deadline by the seed's span.
mkdir -p "$POOL/seeds"
# Field 22 of /proc/<pid>/stat, cut at the last ')' as the pool cuts it.
starttime() {
  local l
  local -a f
  read -r l <"/proc/$1/stat" || return 1
  read -ra f <<<"${l##*)}"
  printf '%s' "${f[19]}"
}
sleep 300 >/dev/null 2>&1 &
SEEDER=$!
PIDS+=("$SEEDER")

# A seed still running: the deadline waits for it.
EXTRA=(DEVBOX_HOLD_PREP_SECONDS=3)
start_hold 8 4
wait_until 50 held
printf '%s %s %s -\n' "$SEEDER" "$(starttime "$SEEDER")" "$(date +%s)" >"$POOL/seeds/$LANE2"
sleep 5
assert_fail "D5: a held run whose seed still runs keeps its grant past the 3s window" gone
# In a subshell: a pool that already released closed the FIFO, and the write's
# SIGPIPE then ends the subshell and not this file.
( printf 'go\n0\n' >&7 ) 2>/dev/null
exec 7>&-
finish
assert_eq "0" "$RC" "D5: and its gate runs on go"

# A seed that took 4 s: the window ends 4 s later than it would.
start_hold 8 4
wait_until 50 held
t0="$(date +%s)"
printf '%s %s %s %s\n' "$SEEDER" "$(starttime "$SEEDER")" "$t0" "$((t0 + 4))" >"$POOL/seeds/$LANE2"
assert_ok "D5: a held run whose seed took 4s ends by itself" wait_until 150 gone
t1="$(date +%s)"
finish
assert_eq "80" "$RC" "D5: still with exit 80"
assert_ok "D5: after the 3s window and the 4s seed, not before" test "$((t1 - t0))" -ge 6
assert_ok "D5: and its line names the seed" grep -qx 'devbox-pool: released the grant: no go within 3s, besides the 4s seed' "$TMP/err"
exec 7>&- 2>/dev/null

# A seed whose runner died without its end: it no longer holds the grant.
sleep 300 >/dev/null 2>&1 &
DEAD=$!
DEAD_ST="$(starttime "$DEAD")"
kill "$DEAD"
wait "$DEAD" 2>/dev/null
start_hold 8 4
wait_until 50 held
t0="$(date +%s)"
printf '%s %s %s -\n' "$DEAD" "$DEAD_ST" "$t0" >"$POOL/seeds/$LANE2"
assert_ok "D5: a seed whose runner is gone without an end mark adds nothing" wait_until 60 gone
finish
assert_eq "80" "$RC" "D5: and the window ends with exit 80"
assert_ok "D5: at the 3s window" grep -qx 'devbox-pool: released the grant: no go within 3s' "$TMP/err"
exec 7>&- 2>/dev/null

# A mark an earlier run left counts for nothing.
now="$(date +%s)"
printf '%s %s %s %s\n' "$SEEDER" "$(starttime "$SEEDER")" "$((now - 100))" "$now" >"$POOL/seeds/$LANE2"
start_hold 8 4
wait_until 50 held
assert_ok "D5: a seed mark from before the grant adds nothing" wait_until 60 gone
finish
assert_eq "80" "$RC" "D5: and the window ends at 3s with exit 80"
exec 7>&- 2>/dev/null
EXTRA=()
# The gate that ran on go above recorded a duration, which the cases below
# count from none.
rm -rf "$POOL/seeds/$LANE2" "$POOL/history"

EXTRA=(DEVBOX_HOLD_PREP_SECONDS=soon)
penv
rc=0; env "${PENV[@]}" bash "$POOL_BIN" run --hold 1 1 -- true </dev/null >/dev/null 2>"$TMP/err" || rc=$?
EXTRA=()
assert_eq "2" "$rc" "a DEVBOX_HOLD_PREP_SECONDS that is not a number is refused with exit 2"
assert_ok "naming the key" grep -q "DEVBOX_HOLD_PREP_SECONDS must be a positive whole number of seconds, as in 900, got 'soon'" "$TMP/err"
assert_eq "" "$(ls "$POOL/queue")" "before the run takes a ticket"

# ═══ what is refused after the grant ═════════════════════════════════════════
refused() {
  start_hold 8 4
  wait_until 50 held
  printf '%s' "$1" >&7
  exec 7>&-
  finish
}
refused $'start\n'
assert_eq "2" "$RC" "a word other than go or abort is refused with exit 2"
assert_ok "naming the word" grep -q "refusing 'start' on a held run: the client sends go or abort, so the grant is released and nothing ran" "$TMP/err"
assert_eq "0" "$(grants)" "and the grant is released"
refused $'go\n1\n1BAD=x\n'
assert_eq "2" "$RC" "an env name that is not a POSIX name is refused"
assert_ok "by the library's guard, naming the header" grep -q "refusing '1BAD' in the run env header from stdin" "$TMP/err"
refused $'go\n300\n'
assert_eq "2" "$RC" "an env header of more than 256 lines is refused"
refused $'go\n1\nNOEQUALS\n'
assert_eq "2" "$RC" "an env line with no = is refused"
refused $'go\n2\nA=1\n'
assert_eq "2" "$RC" "a header that promises more lines than stdin holds is refused"
refused $'go\n'
assert_eq "2" "$RC" "a go with no env header at all is refused"
assert_fail "and none of them ran a gate" test -e "$TMP/gate"
assert_eq "0" "$(samples "$LANE1")" "or recorded a duration"
assert_eq "" "$(ls "$ENVDIR")" "or left an env file behind"
assert_eq "0" "$(grants)" "or kept a grant"

# ═══ the ticket's third line (R10) ═══════════════════════════════════════════
#
# A ticket only exists while its run waits, so the pool is filled first.
sleep 300 &
blocker=$!
PIDS+=("$blocker")
echo 32 >"$POOL/grants/$blocker"
penv
env "${PENV[@]}" DEVBOX_POOL_DEADLINE=3 bash "$POOL_BIN" run --run-id "$RUNID" --label "$LANE1" 8 8 -- true \
  </dev/null >/dev/null 2>&1 &
W=$!
PIDS+=("$W")
assert_ok "a waiting run leaves a ticket" wait_until 50 compgen -G "$POOL/queue/*.$W"
ticket="$(cat "$POOL"/queue/*."$W" 2>/dev/null)"
assert_eq "8 8 $LANE1" "$(head -1 <<<"$ticket")" "its first line is unchanged, so a reader of line 1 works as before"
assert_eq "starttime" "$(sed -n 2p <<<"$ticket" | cut -d' ' -f1)" "its second line is the start time"
assert_eq "run $RUNID" "$(sed -n 3p <<<"$ticket")" "and its third line names the run"
assert_ok "and snapshot carries the run id as the ticket record's last field" \
  grep -qE "^ticket 1 $W [0-9]+ 8 8 $LANE1 - $RUNID\$" <<<"$(env "${PENV[@]}" bash "$POOL_BIN" snapshot)"
wait "$W" 2>/dev/null
rm -f "$POOL/grants/$blocker"

# ═══ a queued run whose session is gone leaves the queue (section 9) ═════════
#
# A client leaves the queues that lost the race by killing that join's ssh. A
# queued pool reads no stdin, so its ticket used to stay until its own grant, up
# to DEVBOX_POOL_DEADLINE, and a phantom at the head blocked every run behind
# it. The session is a sleep here, named by DEVBOX_POOL_WATCH_PID as gate-root
# names sshd's session process, and stdin stays open, as the real ssh's does.
echo 32 >"$POOL/grants/$blocker"
sleep 300 >/dev/null 2>&1 &
S=$!
PIDS+=("$S")
rm -f "$TMP/qin"
mkfifo "$TMP/qin"
penv
env "${PENV[@]}" DEVBOX_POOL_WATCH_PID="$S" bash "$POOL_BIN" run --hold --run-id "$RUNID" --label "$LANE1" 8 8 -- true \
  <"$TMP/qin" >/dev/null 2>"$TMP/qerr" &
W=$!
PIDS+=("$W")
exec 8>"$TMP/qin"
assert_ok "a held run waits in the queue with a ticket" wait_until 50 compgen -G "$POOL/queue/*.$W"
kill "$S"
q_gone() { ! compgen -G "$POOL/queue/*.$W" >/dev/null && ! kill -0 "$W" 2>/dev/null; }
assert_ok "its session gone, the run and its ticket leave the queue within a few polls" wait_until 60 q_gone
assert_ok "and stdin was still open: the session alone told it" test -p "$TMP/qin"
exec 8>&-
wait "$W" 2>/dev/null
assert_ok "the pool says why the wait stopped" grep -q "which queued for 8 tokens, is gone, so its wait stops" "$TMP/qerr"
rm -f "$POOL/grants/$blocker"

# ═══ a queued run whose stdin ends leaves the queue (gate overload, D2) ══════
#
# MEASURED: most tickets in one host's queue belonged to clients that
# had exited tens of minutes earlier. The session watch above ends a ticket
# only when the session process exits. A held run's stdin is the client's own
# channel, so its end ends the ticket while the session process still lives.
# The fake session pid here lives through every case of this section.
start_queued() {
  rm -f "$TMP/qin" "$TMP/qerr"
  mkfifo "$TMP/qin"
  penv
  env "${PENV[@]}" DEVBOX_POOL_WATCH_PID="$S" bash "$POOL_BIN" run --hold --run-id "$RUNID" --label "$LANE1" 8 8 -- true \
    <"$TMP/qin" >/dev/null 2>"$TMP/qerr" &
  W=$!
  PIDS+=("$W")
  exec 8>"$TMP/qin"
}
q_ticket() { compgen -G "$POOL/queue/*.$W" >/dev/null; }
q_finish() { RC=0; wait "$W" 2>/dev/null || RC=$?; exec 8>&- 2>/dev/null; }
sleep 300 >/dev/null 2>&1 &
S=$!
PIDS+=("$S")

echo 32 >"$POOL/grants/$blocker"
start_queued
assert_ok "D2: a held run waits in the queue behind a full pool" wait_until 50 q_ticket
t0="$(date +%s%N)"
exec 8>&-
assert_ok "D2: its stdin ended, the run and its ticket leave the queue" wait_until 50 q_gone
t1="$(date +%s%N)"
assert_ok "D2: within one queue pass of DEVBOX_POOL_POLL=1, with the read's 1 s at most beside it" \
  test "$(( (t1 - t0) / 1000000 ))" -le 2500
q_finish
assert_eq "0" "$RC" "D2: exit 0, the code of an abort"
assert_ok "D2: and says why on stderr" \
  grep -qx 'devbox-pool: the client of this queued run is gone, so its ticket goes' "$TMP/qerr"
assert_ok "D2: while the watched session process still lives, so stdin alone told it" kill -0 "$S"
assert_eq "1" "$(grants)" "D2: and no grant was taken, the blocker's alone stands"

# The client's own path out of a queue that lost: `abort`, then the end.
start_queued
wait_until 50 q_ticket
printf 'abort\n' >&8
exec 8>&-
assert_ok "D2: an abort and then the end of stdin leave the queue too" wait_until 50 q_gone
q_finish
assert_eq "0" "$RC" "D2: with exit 0"
assert_fail "D2: and without a grant" grep -q '^devbox-pool: held ' "$TMP/qerr"

# ═══ a line written while the run queues is the hold's (gate overload, D2a) ══
start_queued
wait_until 50 q_ticket
printf 'abort\n' >&8
sleep 3
assert_ok "D2a: an abort with stdin still open keeps the run in its queue" q_ticket
assert_fail "D2a: and does not read as the end of stdin" grep -q 'client of this queued run is gone' "$TMP/qerr"
rm -f "$POOL/grants/$blocker"
assert_ok "D2a: with the head freed, the run is granted and ends" wait_until 50 q_gone
q_finish
assert_eq "0" "$RC" "D2a: exit 0: the hold read the abort the queue kept"
assert_ok "D2a: it held the grant first" grep -q '^devbox-pool: held 8 8$' "$TMP/qerr"
assert_eq "0" "$(grants)" "D2a: and released it at once, with no go and no prep limit"
assert_fail "D2a: so no prep-limit line" grep -q 'no go within' "$TMP/qerr"

# ═══ the options' shapes ═════════════════════════════════════════════════════
usage() { penv; rc=0; env "${PENV[@]}" bash "$POOL_BIN" "$@" </dev/null >/dev/null 2>"$TMP/err" || rc=$?; echo "$rc"; }
assert_eq "2" "$(usage run --run-id nothex.1 1 1 -- true)" "a run id that is not hex is refused"
assert_ok "by the library's guard" grep -q "devbox-pool: refusing run id 'nothex.1' from the --run-id option" "$TMP/err"
assert_eq "2" "$(usage run --run-id 0123456789abcdef 1 1 -- true)" "and so is one with no pid"
assert_eq "2" "$(usage run --hold --env-header-dir run 1 1 -- true)" "--env-header-dir must be absolute"
assert_eq "2" "$(usage run --hold --env-header-dir "$TMP/missing" 1 1 -- true)" "and must be a directory"
assert_eq "2" "$(usage run --env-header-dir "$ENVDIR" 1 1 -- true)" "--env-header-dir needs --hold"
assert_eq "2" "$(usage run --hold --env-header-dir "$ENVDIR" 1 1 -- true)" "and a docker exec to put the file into"
assert_eq "2" "$(usage acquire --hold 1 1)" "acquire takes no --hold: no gate in it holds the tokens"
assert_eq "" "$(ls "$POOL/queue")" "and no refused run left a ticket"
assert_ok "the usage line names the hold options" grep -qF -- "[--run-id <id>] [--hold [--env-header-dir <dir>]]" <<<"$(penv; env "${PENV[@]}" bash "$POOL_BIN" 2>&1 1>/dev/null)"

# ═══ a plain run starts its gate at the grant ════════════════════════════════
penv
# shellcheck disable=SC2016  # the wrapped bash expands these, as the pool's child
env "${PENV[@]}" bash "$POOL_BIN" run --label "$LANE1" 2 2 -- bash -c 'cat "$DEVBOX_POOL_DIR/meta/$PPID"' \
  </dev/null >"$TMP/out" 2>/dev/null
granted_at="$(head -1 "$TMP/out" | cut -d' ' -f2)"
assert_eq "go $granted_at" "$(grep '^go ' "$TMP/out")" \
  "a plain run's meta has a go line at its grant, so the watchdog's clock is unchanged for it"
assert_fail "and names no container when it wraps no docker exec" grep -q '^container' "$TMP/out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
