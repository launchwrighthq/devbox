#!/bin/bash
# devbox-pool snapshot: the whole pool as records, for `devbox status`.
#
# Every case writes a DEVBOX_POOL_DIR by hand, as tests/test-pool-queue.sh does,
# because the snapshot and the queue simulation behind it are a pure function
# of files on disk.
#
# The simulation used to live inside queue-estimate alone, which simulated every
# ticket ahead and then reported only the caller's. It is one function now,
# which both verbs run, and two cases here hold the two verbs to one answer: the
# start of the LAST ticket in a snapshot is the queue-estimate answer for the
# same ask on the same state, and queue-estimate's first line is the one it gave
# before the move, byte for byte. devbox-verify reads that line through the
# probe, so a change to it is a change to the protocol.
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
LIVE=()
cleanup() {
  [ "${#LIVE[@]}" -eq 0 ] || kill "${LIVE[@]}" 2>/dev/null
  rm -rf "$STATE"
}
trap cleanup EXIT
export DEVBOX_POOL_DIR="$STATE" DEVBOX_TOTAL_TOKENS=32 DEVBOX_MAX_JOBS=2 DEVBOX_MIN_WAIT=60

# The clock is frozen ahead of PATH, for the reason test-pool-queue.sh gives: a
# second boundary between this file's `date` and the pool's would lower every
# expected number by one, a few runs in a hundred.
real_date="$(command -v date)"
now="$(date +%s)"
mkdir -p "$STATE/clockbin"
cat >"$STATE/clockbin/date" <<EOF
#!/bin/bash
if [ "\${1-}" = "+%s" ]; then printf '%s\n' $now; exit 0; fi
exec $real_date "\$@"
EOF
chmod +x "$STATE/clockbin/date"

# docker and sleep fail and leave a mark. The snapshot runs under the pool lock,
# and every acquire on a host polls that lock, so neither may ever run inside it.
mkdir -p "$STATE/forbidden"
for tool in docker sleep; do
  cat >"$STATE/forbidden/$tool" <<EOF
#!/bin/bash
echo $tool >>"$STATE/forbidden.log"
exit 1
EOF
  chmod +x "$STATE/forbidden/$tool"
done

# A grant or a ticket is reaped when its pid is gone, so each one needs a live
# process. These are this file's own children.
for _ in 1 2 3; do
  sleep 300 &
  LIVE+=("$!")
done
P1="${LIVE[0]}"; P2="${LIVE[1]}"; P3="${LIVE[2]}"

fresh() { rm -rf "$STATE"/grants "$STATE"/queue "$STATE"/meta "$STATE"/history "$STATE"/stopped
          mkdir -p "$STATE"/grants "$STATE"/queue "$STATE"/meta "$STATE"/history "$STATE"/stopped; }
snap() { PATH="$STATE/forbidden:$STATE/clockbin:$PATH" bash "$POOL" snapshot; }
est() { PATH="$STATE/clockbin:$PATH" bash "$POOL" queue-estimate "$@" | head -1; }
lines() { printf '%s\n' "$@"; }

# ── an empty pool ───────────────────────────────────────────────────────────
fresh
assert_eq "pool 0 32 0 2 0 60" "$(snap)" \
  "an empty pool is one pool record: held, total, jobs, max jobs, queued, min wait"

# ── grants ──────────────────────────────────────────────────────────────────
#
# One grant with a full meta file, its wall-clock limit on the second line, and
# a history. One grant with no meta file at all, which is what every grant
# taken before meta/ existed looks like, and what a grant whose start time
# could not be read looks like.
fresh
echo 24 >"$STATE/grants/$P1"
printf '%s %s %s\nmax-seconds 3600\n' 4711 "$((now - 100))" alpha >"$STATE/meta/$P1"
printf '300\n200\n400\n' >"$STATE/history/alpha"
echo 8 >"$STATE/grants/$P2"
out="$(snap)"
assert_eq "pool 32 32 2 2 0 60" "$(head -1 <<<"$out")" "two grants are summed in the pool record"
assert_eq "grant $P1 4711 24 $((now - 100)) alpha 3600 300 3 - -" "$(grep "^grant $P1 " <<<"$out")" \
  "a grant record carries the start time, tokens, grant time, slug, limit, median and samples"
assert_eq "grant $P2 - 8 - - - - - - -" "$(grep "^grant $P2 " <<<"$out")" \
  "a grant with no meta file keeps its record, with - in every meta field and never a 0"

# The run id and the lane's container of a grant, from its meta file, as the
# last two fields. gate-root's cancel stops the grant of one run id, and the
# ticket that carried that id is gone once the grant is taken.
fresh
echo 8 >"$STATE/grants/$P1"
printf '%s %s %s\ncontainer %s\nrun %s\ngo %s\n' 4711 "$((now - 5))" laptop-app-main-a1b2c3 \
  ws-laptop-app-main-7c209c 0123456789abcdef.4242 "$((now - 5))" >"$STATE/meta/$P1"
assert_eq "grant $P1 4711 8 $((now - 5)) laptop-app-main-a1b2c3 - - 0 0123456789abcdef.4242 ws-laptop-app-main-7c209c" \
  "$(snap | grep '^grant ')" "a grant record ends with its run id and its lane's container"
# A meta file is state on disk, and the record reaches a client: a run id or a
# container of another shape leaves as -.
printf '%s %s %s\ncontainer %s\nrun %s\n' 4711 "$((now - 5))" laptop-app-main-a1b2c3 \
  'ws-x;id' '0123456789ABCDEF.1' >"$STATE/meta/$P1"
assert_eq "grant $P1 4711 8 $((now - 5)) laptop-app-main-a1b2c3 - - 0 - -" \
  "$(snap | grep '^grant ')" "a run id or a container of another shape is -"
# The grant writes that line itself. acquire exits after it prints the grant,
# and its meta file stays until the next command reaps the gone pid.
fresh
PATH="$STATE/clockbin:$PATH" bash "$POOL" acquire --label laptop-app-main-a1b2c3 \
  --run-id 0123456789abcdef.4242 4 4 >/dev/null
assert_eq "run 0123456789abcdef.4242" "$(cat "$STATE"/meta/* 2>/dev/null | grep '^run ')" \
  "a grant taken with --run-id records it in its meta file"
fresh
PATH="$STATE/clockbin:$PATH" bash "$POOL" acquire --label laptop-app-main-a1b2c3 4 4 >/dev/null
assert_eq "" "$(cat "$STATE"/meta/* 2>/dev/null | grep '^run ')" \
  "and a grant taken without one records no run line"

# A grant with a slug that has no history: a median it cannot compute is -, and
# the sample count it can is 0.
fresh
echo 16 >"$STATE/grants/$P1"
printf '%s %s %s\n' 4711 "$((now - 5))" fresh-slug >"$STATE/meta/$P1"
assert_eq "grant $P1 4711 16 $((now - 5)) fresh-slug - - 0 - -" "$(snap | grep '^grant ')" \
  "a slug with no history gives median - and 0 samples, and no limit gives -"

# A grant file that is not a token count. pool_held refuses it, so the held
# field is one the pool cannot read, and the rest of the snapshot still stands.
fresh
echo garbage >"$STATE/grants/$P1"
out="$(snap 2>/dev/null)"; rc=$?
assert_eq "0" "$rc" "a corrupt grant does not end the snapshot"
assert_eq "pool - 32 1 2 0 60" "$(head -1 <<<"$out")" "and its held field is -"
assert_eq "grant $P1 - - - - - - - - -" "$(grep '^grant ' <<<"$out")" "and its token field is -"

# A grant whose pid is gone is reaped under the lock, as status reaps it.
fresh
echo 8 >"$STATE/grants/4194304"
assert_eq "pool 0 32 0 2 0 60" "$(snap)" "a grant whose process is gone is reaped and not reported"

# ── tickets, in FIFO order ──────────────────────────────────────────────────
#
# seq is `date +%s%N`. 9000000000 sorts AFTER 10000000000 as text and before it
# as a number, which is the day the sequence gains a digit. A lexical sort
# reorders the whole queue that day.
fresh
printf '8 4 lab-b\n' >"$STATE/queue/10000000000.$P2"
printf '16 8 lab-a\n' >"$STATE/queue/9000000000.$P1"
out="$(snap)"
# The pool is empty, so the head starts now. lab-a has no history, so nothing
# behind it can be projected.
assert_eq "$(lines "ticket 1 $P1 9 16 8 lab-a 0 -" "ticket 2 $P2 10 8 4 lab-b - -")" \
  "$(grep '^ticket ' <<<"$out")" \
  "tickets are numbered from 1 in numeric seq order, across a change in its digit count"
assert_eq "pool 0 32 0 2 2 60" "$(head -1 <<<"$out")" "and the pool record counts them"

# A ticket file that does not read keeps its record, with - for its ask.
fresh
printf 'many few\n' >"$STATE/queue/9000000000.$P1"
assert_eq "ticket 1 $P1 9 - - - - -" "$(snap | grep '^ticket ')" \
  "a ticket whose ask does not read keeps its record with - in each field"

# The run id, the ticket's last field (R10). The client sends one id to every
# target it queues on, and `devbox status` joins the tickets of one run by it.
# Lines after the first are read by their first word, in either order.
fresh
# The start time is the live pid's own, or the reaper would drop the ticket as
# one whose pid was reused. Field 22 of a `sleep`'s stat line.
printf '16 8 lab-a\nstarttime %s\nrun 0123456789abcdef.4242\n' "$(awk '{print $22}' "/proc/$P1/stat")" \
  >"$STATE/queue/9000000000.$P1"
printf '8 4 lab-b\nrun 0123456789abcdef.4343\nstarttime %s\n' "$(awk '{print $22}' "/proc/$P2/stat")" \
  >"$STATE/queue/10000000000.$P2"
assert_eq "$(lines "ticket 1 $P1 9 16 8 lab-a 0 0123456789abcdef.4242" "ticket 2 $P2 10 8 4 lab-b - 0123456789abcdef.4343")" \
  "$(snap | grep '^ticket ')" \
  "a ticket's run id is its last field, read by key wherever its line stands"
printf '16 8 lab-a\nrun ../../etc;x\n' >"$STATE/queue/9000000000.$P1"
assert_eq "ticket 1 $P1 9 16 8 lab-a 0 -" "$(snap | grep '^ticket 1 ')" \
  "a run id that is not the library's shape leaves as -, never as written"

# ── the start estimate is the queue-estimate answer ─────────────────────────
#
# One gate holds 24 of the 32 tokens, granted 100s ago, with a 300s median: it
# is projected to end in 200s. Ticket A asks for 16 and waits for that end, then
# holds its tokens for its own 300s median. Ticket B asks for all 32 and waits
# for A. B's label has no history, and B still gets a number: a ticket's own
# grant needs every job AHEAD of it and never its own duration.
fresh
echo 24 >"$STATE/grants/$P1"
printf '%s %s %s\n' 4711 "$((now - 100))" alpha >"$STATE/meta/$P1"
printf '300\n300\n300\n' >"$STATE/history/alpha"
printf '16 16 alpha\n' >"$STATE/queue/$(( (now - 50) * 1000000000 )).$P2"
printf '32 32 never-ran\n' >"$STATE/queue/$(( now * 1000000000 )).$P3"
out="$(snap)"
assert_eq "$(lines "ticket 1 $P2 $((now - 50)) 16 16 alpha 200 -" "ticket 2 $P3 $now 32 32 never-ran 500 -")" \
  "$(grep '^ticket ' <<<"$out")" \
  "each ticket gets its own start: A when the gate ends, B when A ends"
assert_ok "and nothing in the snapshot ran docker or sleep" test ! -e "$STATE/forbidden.log"

# The same ask, on the same state, through queue-estimate. Its caller joins the
# tail arriving now, which is where B stands, so B's ticket file is the caller.
last_start="$(grep '^ticket ' <<<"$out" | tail -1 | awk '{print $8}')"
rm -f "$STATE/queue/$(( now * 1000000000 )).$P3"
qe="$(est 32 32)"
assert_eq "wait 500 3 24/32 1/2 1" "$qe" "queue-estimate answers the same state and ask"
assert_eq "$last_start" "$(awk '{print $2}' <<<"$qe")" \
  "the start of the last ticket in a snapshot equals the queue-estimate answer for its ask"

# A ticket AHEAD whose label has no history: the tickets behind it cannot be
# projected, which is the rule queue-estimate has always applied to its caller.
fresh
echo 24 >"$STATE/grants/$P1"
printf '%s %s %s\n' 4711 "$((now - 100))" alpha >"$STATE/meta/$P1"
printf '300\n' >"$STATE/history/alpha"
printf '16 16 never-ran\n' >"$STATE/queue/$(( (now - 50) * 1000000000 )).$P2"
printf '8 8 alpha\n' >"$STATE/queue/$(( now * 1000000000 )).$P3"
assert_eq "$(lines "ticket 1 $P2 $((now - 50)) 16 16 never-ran 200 -" "ticket 2 $P3 $now 8 8 alpha - -")" \
  "$(snap | grep '^ticket ')" \
  "a ticket behind one with no history gets - and the one ahead still gets its number"
rm -f "$STATE/queue/$(( now * 1000000000 )).$P3"
assert_eq "unknown - 0 24/32 1/2 1" "$(est 8 8)" \
  "and queue-estimate answers unknown for the same ask on the same state"

# A running gate with no history: no ticket can be projected at all.
fresh
echo 24 >"$STATE/grants/$P1"
printf '%s %s %s\n' 4711 "$((now - 100))" alpha >"$STATE/meta/$P1"
printf '16 16 alpha\n' >"$STATE/queue/$(( now * 1000000000 )).$P2"
assert_eq "ticket 1 $P2 $now 16 16 alpha - -" "$(snap | grep '^ticket ')" \
  "a running gate the pool never measured leaves every ticket's start at -"

# ── queue-estimate's first line, before and after the move ──────────────────
#
# The answers the verb gave before its simulation became _simulate_queue, on
# the states below. tests/test-pool-queue.sh pins many more of them; these sit
# beside the snapshot so that both verbs are read on one state.
fresh
assert_eq "now 0 0 0/32 0/2 0" "$(est 8 4)" "queue-estimate on an empty pool is unchanged"
echo 24 >"$STATE/grants/$P1"
printf '%s %s %s\n' 4711 "$((now - 100))" alpha >"$STATE/meta/$P1"
printf '300\n300\n300\n' >"$STATE/history/alpha"
assert_eq "now 0 3 24/32 1/2 0" "$(est 8 4)" "an ask that fits beside a gate is unchanged"
assert_eq "wait 200 3 24/32 1/2 0" "$(est 32 32)" "an ask that waits for the gate is unchanged"
assert_eq "never - 0 24/32 1/2 0" "$(est 33 33)" "an ask above the total is unchanged"
printf '16 16 alpha\n' >"$STATE/queue/$(( (now - 50) * 1000000000 )).$P2"
assert_eq "wait 500 3 24/32 1/2 1" "$(est 32 32)" "an ask behind a ticket is unchanged"

# ── the verb's shape ────────────────────────────────────────────────────────
rc=0; bash "$POOL" snapshot extra >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "snapshot takes no words, and a word sent to it is a usage error"
assert_ok "the usage line names snapshot" grep -qF "|snapshot|" <<<"$(bash "$POOL" 2>&1 1>/dev/null)"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
