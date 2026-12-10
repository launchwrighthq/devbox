#!/bin/bash
# The busy wait (docs/specs/2026-11-16-gate-overload-design.md, rows D4, D4a,
# D4b and D6).
#
# MEASURED: a run takes the first grant of the targets it queues on, and gates
# landed on a crowded host that granted first at a short idle moment while
# another host had most of its cores free. They ran two to three times slower
# there. With a job running, the head now waits DEVBOX_ADMIT_BUSY_DELAY times
# the missing share of its want: wait = delay * max(0, want - free) / want,
# with free the idle share times the 16 cores, rounded down.
#
# Hermetic, on the fixtures of tests/pool-pressure-fixture.sh: a copy of the pool
# reads fixture pressure files, a fixture /proc/stat that a background writer
# keeps moving, a fixture meminfo and a fixture config, and nproc answers 16.
#
# The pool reads its clock with `date`, and a stub answers from $CLOCK, so the
# wait is judged on a clock this file moves. A case holds the clock one second
# short of the wait and finds no grant, then moves it to the wait and finds the
# grant. Neither check rests on how fast this machine runs: a run timed on real
# seconds failed under a load average several times the core count, because
# the grant and the reads came late.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
LIVE=()
WRITER=""
# tests/lib.sh stop_fixture_jobs says why the stop file comes first and the
# directory goes last.
cleanup() {
  stop_fixture_jobs "$TMP/out" ${LIVE[@]+"${LIVE[@]}"} ${WRITER:+"$WRITER"}
  rm -rf "$TMP"
}
trap cleanup EXIT

PRESS="$TMP/pressure"
STAT="$TMP/stat"
CONF="$TMP/config"
MEMFIX="$TMP/meminfo"
OUT="$TMP/out"
POOL="$TMP/pool"
CLOCK="$TMP/clock"
mkdir -p "$TMP/fake/server/bin" "$TMP/fake/lib" "$TMP/bin" "$PRESS" "$OUT" "$POOL"
cp "$REPO/lib/devbox-lib.sh" "$TMP/fake/lib/devbox-lib.sh"
sed -e "s#^PRESSURE_DIR=/proc/pressure\$#PRESSURE_DIR=$PRESS#" \
    -e "s#^PROC_STAT=/proc/stat\$#PROC_STAT=$STAT#" \
    -e "s#^MEMINFO=/proc/meminfo\$#MEMINFO=$MEMFIX#" \
    -e "s#/etc/devbox/config#$CONF#g" "$REPO/server/bin/devbox-pool" >"$TMP/fake/server/bin/devbox-pool"
FAKE_POOL="$TMP/fake/server/bin/devbox-pool"

# 64 GiB available and no swap, so the memory rule never refuses here; memory
# some and io full read 0.00.
printf 'MemTotal:       67108864 kB\nMemFree:        67108864 kB\nMemAvailable:   67108864 kB\nSwapTotal:      0 kB\nSwapFree:       0 kB\n' >"$MEMFIX"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' >"$PRESS/memory"
cp "$PRESS/memory" "$PRESS/io"
: >"$CONF"

printf '#!/bin/bash\necho 16\n' >"$TMP/bin/nproc"
# `date +%s` answers $CLOCK, and `date +%s%N`, a ticket's sequence, answers
# $CLOCK with this machine's nanoseconds, so a ticket arrives at $CLOCK.
# Anything else goes to the real date, resolved before PATH is touched so the
# stub can never call itself.
real_date="$(command -v date)"
cat >"$TMP/bin/date" <<EOF
#!/bin/bash
c="\$(cat "$CLOCK")"
case "\${1-}" in
  +%s) printf '%s\n' "\$c" ;;
  +%s%N) printf '%s%s\n' "\$c" "\$($real_date +%N)" ;;
  *) exec $real_date "\$@" ;;
esac
EOF
chmod +x "$TMP/bin/nproc" "$TMP/bin/date"
T0="$("$real_date" +%s)"
# The clock at T0 plus $1 seconds.
clock() { printf '%s\n' "$((T0 + $1))" >"$CLOCK"; }

EXTRA=()
penv() {
  PENV=(PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_POOL_POLL=1 DEVBOX_MAX_JOBS=6
    DEVBOX_ADMIT_SETTLE=1 DEVBOX_CPU_LIMIT=0 OUT="$OUT" FIXTURE_TEST_PID="$$" ${EXTRA[@]+"${EXTRA[@]}"})
}
pool() { penv; env "${PENV[@]}" bash "$FAKE_POOL" "$@"; }
# All cores $1 percent idle, from now on, from a writer whose idle percent is
# read from $OUT/dial on every tick. The share then moves while the counters
# keep counting up: a writer restarted with counters back at 0 reads to a
# queued pool as no reading at all. It ends by itself once this test shell is
# gone, as tests/lib.sh proc_stat_writer does.
dial() {
  printf '%s\n' "$1" >"$OUT/dial"
  if [ -z "$WRITER" ]; then
    (
      i=0; b=0
      # $$ in this subshell is the test shell's pid.
      while kill -0 "$$" 2>/dev/null; do
        read -r p <"$OUT/dial" || p=0
        i=$((i + p)); b=$((b + 100 - p))
        printf 'cpu  %s 0 0 %s 0 0 0 0 0 0\n' "$b" "$i" >"$STAT.tmp" && mv -f "$STAT.tmp" "$STAT"
        sleep 0.1
      done
    ) </dev/null >/dev/null 2>&1 &
    WRITER=$!
  fi
  sleep 0.3
}
reset_case() {
  stop_fixture_jobs "$OUT" ${LIVE[@]+"${LIVE[@]}"}
  LIVE=()
  [ -z "$WRITER" ] || { kill "$WRITER" 2>/dev/null; wait "$WRITER" 2>/dev/null; }
  WRITER=""
  rm -rf "${POOL:?}"/* "${OUT:?}"/*
  EXTRA=()
  clock 0
  dial 60
}
# A gate that runs until $OUT/stop-<name> or $OUT/stop-all exists, and first
# records the DEVBOX_TOKENS it got: tests/lib.sh FIXTURE_GATE.
GATE="$FIXTURE_GATE"
# A held job, in the background, named $1, asking $2 tokens.
hold_job() {
  penv
  env "${PENV[@]}" NAME="$1" bash "$FAKE_POOL" run --label lab "$2" 1 -- bash -c "$GATE" \
    >/dev/null 2>"$OUT/err-$1" &
  LIVE+=("$!")
}
# Wait until $OUT/tokens-$1 exists, for at most 30 seconds: the slack of a
# slow machine, never the measure of a wait, which the clock holds.
granted() {
  local n=0
  until [ -e "$OUT/tokens-$1" ]; do
    [ "$n" -lt 300 ] || return 1
    sleep 0.1; n=$((n + 1))
  done
}
# Is a run queued? Its process is up and has written its ticket.
queued() {
  local n=0
  until grep -qs . "$POOL"/queue/*; do
    [ "$n" -lt 300 ] || return 1
    sleep 0.1; n=$((n + 1))
  done
}
# The busy part of the status line's admission detail.
busy_status() { pool status | grep -o 'busy wait [^,]*, [^,]*, [^,]*'; }
# A running holder, granted at clock 0, then the clock past its 1 s settle time
# to clock $1. A run queued next arrives at clock $1.
holder_at() {
  hold_job holder 4
  granted holder
  clock "$1"
}
# Watch $OUT/tokens-$1 stay absent for 3 seconds, three passes of the pool.
stays_queued() {
  sleep 3
  [ ! -e "$OUT/tokens-$1" ]
}

# ═══ D6: the default is 60 s ═════════════════════════════════════════════════
# An empty value in the environment reads as unset.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=)
assert_ok "with no DEVBOX_ADMIT_BUSY_DELAY the admission line names the 60 s default, the free cores and the queue" \
  grep -qE '^ok pressure: .*, at most 6 jobs, busy wait up to 60s, (9|10) of 16 cores free, no run queued$' <<<"$(pool admission)"
printf 'DEVBOX_ADMIT_BUSY_DELAY=45\n' >"$CONF"
assert_ok "the config file sets the delay" grep -qE ', busy wait up to 45s, ' <<<"$(pool admission)"
: >"$CONF"
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=0)
assert_ok "a delay of 0 is named as off" grep -qE ', at most 6 jobs, busy wait off$' <<<"$(pool admission)"

# ═══ D4a: no job runs, so the head is granted at once ════════════════════════
# The clock never moves, so a grant that waited for any busy time would never
# come. 1 % of the cores idle is no core free, the whole 600 s delay.
reset_case
dial 1
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=600 DEVBOX_ADMIT_CPU_IDLE=1)
hold_job a 16
assert_ok "D4a: an empty host grants on a clock that never moves, with a 600 s delay and no core free" granted a
assert_ok "  and the grant is the whole want" grep -qx 16 "$OUT/tokens-a"

# ═══ D4: the head waits by the free cores, from its arrival ══════════════════
# All the want free: 60 % of 16 is 9 free for a want of 8, a wait of 0 s. The
# clock stands at 1, past the settle time and no further.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=60)
holder_at 1
hold_job all 8
assert_ok "D4: with the whole want free, a busy host grants on a clock that stands at 0 s of a 60 s delay" granted all

# Some free: 50 % of 16 is 8 free for a want of 16, so 8 * 8 / 16 = 4 s from
# its arrival at clock 1.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=8)
holder_at 1
dial 50
hold_job some 16
queued
clock 4
assert_eq "busy wait up to 8s, 8 of 16 cores free, the head wants 16 and has 1s of its 4s busy wait left" \
  "$(busy_status)" "D4: with 8 of a want of 16 free, the wait is 4 s of an 8 s delay"
assert_ok "D4: one second short of it, no grant" stays_queued some
clock 5
assert_ok "D4: at the fourth second of its wait, the grant" granted some

# None free: 5 % of 16 is 0 free, so the whole 6 s delay from clock 1.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=6 DEVBOX_ADMIT_CPU_IDLE=1)
holder_at 1
dial 5
hold_job none 16
queued
clock 6
assert_eq "busy wait up to 6s, 0 of 16 cores free, the head wants 16 and has 1s of its 6s busy wait left" \
  "$(busy_status)" "D4: with no core free, the wait is the whole 6 s delay"
assert_ok "  and the status says the next job waits" grep -qE 'so the next job waits$' <<<"$(pool status)"
assert_ok "D4: one second short of it, no grant" stays_queued none
clock 7
assert_ok "D4: at the sixth second of its wait, the grant" granted none

# ═══ D6: 0 is the rule before the busy wait ══════════════════════════════════
# The same busy host as above, and a clock that stands past the settle time.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=0 DEVBOX_ADMIT_CPU_IDLE=1)
holder_at 1
dial 5
hold_job off 16
assert_ok "D6: DEVBOX_ADMIT_BUSY_DELAY=0 grants on the same busy host with the clock standing still" granted off

# ═══ D4b: the wait follows the idle share of each pass ═══════════════════════
# With no core free the head waits the whole 30 s from clock 1, and the clock
# stands at 10.
# The host then frees every core. The share over the pool's window of about
# 10 s rises with each pass, so the wait falls below the 10 s queued and the
# head is granted on a clock that never moved.
reset_case
EXTRA=(DEVBOX_ADMIT_BUSY_DELAY=30 DEVBOX_ADMIT_CPU_IDLE=1)
holder_at 1
dial 5
hold_job freed 16
queued
clock 10
assert_eq "busy wait up to 30s, 0 of 16 cores free, the head wants 16 and has 21s of its 30s busy wait left" \
  "$(busy_status)" "D4b: with no core free, 21 s of the 30 s wait are left"
assert_ok "D4b: no grant while no core is free" stays_queued freed
dial 100
assert_ok "D4b: once the host frees its cores, the grant comes with the clock still at 10 s" granted freed

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
