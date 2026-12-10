#!/bin/bash
# devbox-runner status <machine-id>: the host half of `devbox status`, run for
# real against a written pool state dir, a stub docker and a fixture cgroup tree.
#
# What it must get right is what a developer cannot check from a laptop: which
# gate is theirs (the devbox.machine label), what each workspace uses (its
# cgroup), and whether the watchdog stopped one (stopped/<run-id>). And it must
# never hold the pool lock while it asks docker or samples the CPU, because
# every acquire on a host polls that lock.
#
# The slug of another laptop's gate must not leave the host. The case below
# checks the reply for both foreign slugs as text, not only the field.
#
# Hermetic. The real devbox-pool runs against a state dir under one mktemp -d.
# docker and sleep are stubs first on PATH: docker answers `inspect` from a
# table, and sleep moves the CPU counters forward the way one second of work
# would. Both write a mark when the pool lock is held while they run.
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
RUNNER="$REPO/server/bin/devbox-runner"
LIB="$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
LIVE=()
cleanup() {
  [ "${#LIVE[@]}" -eq 0 ] || kill "${LIVE[@]}" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# Grants and tickets are reaped when their pid is gone, so each needs a live
# process. These are this file's own children, started before PATH changes.
for _ in 1 2 3 4; do
  sleep 300 &
  LIVE+=("$!")
done
P1="${LIVE[0]}"; P2="${LIVE[1]}"; P3="${LIVE[2]}"; P4="${LIVE[3]}"

POOL="$TMP/pool"
CG="$TMP/cgroup"
WD="$TMP/watchdog"
BIN="$TMP/bin"
mkdir -p "$POOL"/grants "$POOL"/queue "$POOL"/meta "$POOL"/history "$POOL"/stopped "$CG" "$WD" "$BIN"
export DEVBOX_POOL_DIR="$POOL" DEVBOX_CGROUP_ROOT="$CG" DEVBOX_WATCHDOG_DIR="$WD"
export DEVBOX_TOTAL_TOKENS=40 DEVBOX_MAX_JOBS=3 DEVBOX_MIN_WAIT=60
export TMP

# The clock, frozen for the runner and the pool alike, for the reason
# test-pool-queue.sh gives.
real_date="$(command -v date)"
now="$(date +%s)"
cat >"$BIN/date" <<EOF
#!/bin/bash
if [ "\${1-}" = "+%s" ]; then printf '%s\n' $now; exit 0; fi
exec $real_date "\$@"
EOF
# The real pool, through a symlink: its resolver uses readlink -f, so it finds
# the checkout's library.
ln -s "$REPO/server/bin/devbox-pool" "$BIN/devbox-pool"

# docker inspect, from a table: "<name> <id> <machine label>" per line. A name
# the table does not hold is an error, as docker reports one, and the call
# still prints the names it knows. FAKE_DOCKER_FAIL makes it answer nothing.
cat >"$BIN/docker" <<'STUB'
#!/bin/bash
flock -n "$DEVBOX_POOL_DIR/lock" true || echo "docker $*" >>"$TMP/locked.log"
echo "docker $*" >>"$TMP/docker.log"
[ -z "${FAKE_DOCKER_FAIL:-}" ] || exit 1
[ "$1" = inspect ] || exit 1
shift
[ "$1" = --format ] && shift 2
rc=0
for n in "$@"; do
  line="$(awk -v n="$n" '$1 == n' "$TMP/containers")"
  if [ -n "$line" ]; then
    read -r name id label <<<"$line"
    printf '/%s %s %s\n' "$name" "$id" "$label"
  else
    echo "Error: No such object: $n" >&2
    rc=1
  fi
done
exit "$rc"
STUB
# One second of work: every cpu.stat.after replaces its cpu.stat, and the
# host's stat.after replaces its /proc/stat.
cat >"$BIN/sleep" <<'STUB'
#!/bin/bash
flock -n "$DEVBOX_POOL_DIR/lock" true || echo "sleep $*" >>"$TMP/locked.log"
echo "sleep $*" >>"$TMP/sleep.log"
find "$DEVBOX_CGROUP_ROOT" -name cpu.stat.after | while read -r f; do mv -f "$f" "${f%.after}"; done
[ ! -e "$TMP/proc/stat.after" ] || mv -f "$TMP/proc/stat.after" "$TMP/proc/stat"
STUB
# A host of 20 cores, whatever machine runs the test, so the busy figure is
# one exact number.
printf '#!/bin/bash\necho 20\n' >"$BIN/nproc"
chmod +x "$BIN/date" "$BIN/docker" "$BIN/sleep" "$BIN/nproc"

# The runner reads the host's /proc/stat, and a test cannot set the counters of
# the machine it runs on. The copy reads a fixture in its place, beside a link
# to the checkout's lib/, where the copy's resolver looks two levels up.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$TMP/proc"
ln -s "$REPO/lib" "$FAKE/lib"
sed -e "s#/proc/stat#$TMP/proc/stat#g" "$RUNNER" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_ok "the copy under test reads the fixture /proc/stat" grep -qF "$TMP/proc/stat" "$RUNNER"
assert_fail "and no real /proc/stat read survives in it" grep -qE '(^|[^A-Za-z0-9_./-])/proc/stat' "$RUNNER"

MID=0123456789abcdef
OTHER_MID=ffffeeee00001111
ID1="$(printf 'a%.0s' {1..64})"
ID2="$(printf 'b%.0s' {1..64})"

# ── the state ────────────────────────────────────────────────────────────────
#
# Two gates run. P1 is this laptop's, 6m12s in, with a limit and a history. P2
# is another laptop's, and the watchdog has stopped it. Its cgroup is in the
# cgroupfs layout, the second one container_cgroup_file reads. Two tickets
# wait: this laptop's, then another laptop's.
echo 24 >"$POOL/grants/$P1"
printf '4711 %s mine-slug\nmax-seconds 3600\n' "$((now - 372))" >"$POOL/meta/$P1"
printf '300\n300\n300\n' >"$POOL/history/mine-slug"
echo 16 >"$POOL/grants/$P2"
printf '4712 %s other-laptop-slug\n' "$((now - 63))" >"$POOL/meta/$P2"
printf '600\n' >"$POOL/history/other-laptop-slug"
printf 'it ran 3700s, past its DEVBOX_GATE_MAX_SECONDS of 3600s\n' >"$POOL/stopped/$P2.4712"
printf '40 40 mine-other-wt\n' >"$POOL/queue/$(( (now - 50) * 1000000000 )).$P3"
printf '8 8 stranger-slug\n' >"$POOL/queue/$(( now * 1000000000 )).$P4"

cat >"$TMP/containers" <<EOF
ws-mine-slug $ID1 $MID
ws-other-laptop-slug $ID2 $OTHER_MID
ws-mine-other-wt $(printf 'c%.0s' {1..64}) $MID
ws-stranger-slug $(printf 'd%.0s' {1..64}) $OTHER_MID
EOF

S1="$CG/system.slice/docker-$ID1.scope"
S2="$CG/docker/$ID2"
mkdir -p "$S1" "$S2"
cgroups() {
  printf 'usage_usec 1000000\nuser_usec 900000\n' >"$S1/cpu.stat"
  printf 'usage_usec 19300000\nuser_usec 900000\n' >"$S1/cpu.stat.after"
  printf '7600000000\n' >"$S1/memory.current"
  printf '12884901888\n' >"$S1/memory.max"
  printf 'low 0\nhigh 0\nmax 4\noom 2\noom_kill 1\noom_group_kill 0\n' >"$S1/memory.events"
  printf 'usage_usec 5000000\n' >"$S2/cpu.stat"
  printf 'usage_usec 19100000\n' >"$S2/cpu.stat.after"
  printf '4294967296\n' >"$S2/memory.current"
  printf 'max\n' >"$S2/memory.max"
  printf 'oom 0\noom_kill 0\n' >"$S2/memory.events"
  procstat
}
# The host's counters, before and after the one second. Over it: user 600,
# nice 30, system 200, idle 800, iowait 100, irq 10, softirq 10, steal 50, and
# guest 300, which user already holds. Busy is 850 of 1800 ticks, so 9.4 of 20
# cores. Iowait counted busy would read 10.6, steal counted busy 10.0, and guest
# counted again in the total 8.1.
procstat() {
  printf 'cpu  1000 100 500 8000 200 20 30 40 0 0\ncpu0 1 2 3 4 5 6 7 8 0 0\nintr 1\n' >"$TMP/proc/stat"
  printf 'cpu  1600 130 700 8800 300 30 40 90 300 0\ncpu0 1 2 3 4 5 6 7 8 0 0\nintr 2\n' >"$TMP/proc/stat.after"
}
cgroups
printf '%s degraded disk 93%%\n' "$((now - 12))" >"$WD/health"

out=""; rc=0
status() {
  : >"$TMP/docker.log"; : >"$TMP/sleep.log"; rm -f "$TMP/locked.log"
  out="$(PATH="$BIN:$PATH" bash "$RUNNER" status "$@" 2>"$TMP/stderr")"
  rc=$?
}

# ── one full reply ───────────────────────────────────────────────────────────
status "$MID"
assert_eq "0" "$rc" "status answers"
fp="$(sha256sum <"$LIB" | cut -d' ' -f1)"
proto="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$LIB")"
assert_eq "$proto $fp $now" "$(sed -n 1p <<<"$out")" \
  "the first line is the handshake and the host's own clock"
assert_ok "the host line carries the health, its age, the pool, the busy cores, the cores, the memory and the swap, then the reason" \
  grep -qE "^host degraded 12 40 40 2 3 2 9\.4 20 [0-9]+ [0-9]+ [0-9]+ [0-9]+ disk 93%$" <<<"$out"
assert_eq "run $P1.4711 me mine-slug 24 $((now - 372)) 3600 300 3 1830 7600000000 12884901888 1 running" \
  "$(grep "^run $P1\." <<<"$out")" \
  "this laptop's run: owner me, its slug, its grant, limit, median, CPU over one second, memory, cap and OOM kills"
assert_eq "run $P2.4712 other - 16 $((now - 63)) - 600 1 1410 4294967296 max 0 stopping it ran 3700s, past its DEVBOX_GATE_MAX_SECONDS of 3600s" \
  "$(grep "^run $P2\." <<<"$out")" \
  "another laptop's run: owner other, slug -, cgroupfs figures, and the watchdog's stop with its reason"
assert_eq "ticket 1 me mine-other-wt 40 40 $((now - 50)) 537 -" "$(grep '^ticket 1 ' <<<"$out")" \
  "this laptop's ticket starts when the other gate's median ends, and names no run: its ticket has no run line"
assert_eq "ticket 2 other - 8 8 $now - -" "$(grep '^ticket 2 ' <<<"$out")" \
  "another laptop's ticket shows its ask and no slug"
assert_eq "end" "$(tail -1 <<<"$out")" "the reply ends with end"
assert_fail "no slug of another laptop leaves the host" grep -qE 'other-laptop-slug|stranger-slug' <<<"$out"

assert_eq "1" "$(grep -c '^docker inspect' "$TMP/docker.log")" "one docker inspect names every container"
assert_eq "1" "$(grep -c . "$TMP/sleep.log")" "one 1-second sleep samples every container and the host"
assert_eq "sleep 1" "$(cat "$TMP/sleep.log")" "and it is one second"
assert_ok "neither docker nor sleep ran while the pool lock was held" test ! -e "$TMP/locked.log"

# The library reads it back, as the laptop will.
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
devbox_status_parse "$out"; prc=$?
assert_eq "0" "$prc" "devbox_status_parse reads the reply as complete"
assert_eq "2 2" "$STATUS_RUN_COUNT $STATUS_TICKET_COUNT" "with two runs and two tickets"
assert_eq "disk 93%" "$STATUS_HEALTH_REASON" "and the health reason with its space"
assert_eq "both halves speak protocol $STATUS_PROTOCOL and load the same devbox-lib.sh (${fp:0:12})" \
  "$(devbox_handshake_verdict "$STATUS_PROTOCOL $STATUS_LIB" "$LIB")" \
  "and the handshake passes on its first line"

# ── docker fails ─────────────────────────────────────────────────────────────
#
# No owner can be proved, so every gate is another laptop's and no slug leaves.
# No cgroup can be found without an id, so no container is sampled. The host's
# own /proc/stat still is, so the one second is still slept.
cgroups
FAKE_DOCKER_FAIL=1 status "$MID"
assert_eq "0" "$rc" "a docker that fails does not fail status"
assert_eq "run $P1.4711 other - 24 $((now - 372)) 3600 300 3 - - - - running" \
  "$(grep "^run $P1\." <<<"$out")" "a run keeps its pool fields and gets - for everything docker would have named"
assert_eq "ticket 1 other - 40 40 $((now - 50)) 537 -" "$(grep '^ticket 1 ' <<<"$out")" \
  "a ticket keeps its ask and its start"
assert_eq "end" "$(tail -1 <<<"$out")" "and the reply still ends with end"
assert_ok "the host's busy cores do not need docker" grep -qE '^host degraded 12 40 40 2 3 2 9\.4 20 ' <<<"$out"
assert_eq "sleep 1" "$(cat "$TMP/sleep.log")" "and the one sleep samples the host alone"

# ── docker fails, and /proc/stat cannot be read ──────────────────────────────
#
# No counter can be read twice, so no sample is taken, and the busy cores are -.
cgroups
rm -f "$TMP/proc/stat" "$TMP/proc/stat.after"
FAKE_DOCKER_FAIL=1 status "$MID"
assert_eq "0" "$rc" "an unreadable /proc/stat does not fail status"
assert_ok "the busy cores are -, and the cores are still read" grep -qE '^host degraded 12 40 40 2 3 2 - 20 ' <<<"$out"
assert_eq "" "$(cat "$TMP/sleep.log")" "and no sample is taken, because there is no counter to read twice"

# ── /proc/stat that does not move, or that holds no cpu line ─────────────────
cgroups
cp "$TMP/proc/stat" "$TMP/proc/stat.after"
status "$MID"
assert_ok "counters that did not move over the second read as -, never as 0.0" \
  grep -qE '^host degraded 12 40 40 2 3 2 - 20 ' <<<"$out"
cgroups
printf 'cpu  1600 130 700\n' >"$TMP/proc/stat.after"
status "$MID"
assert_ok "a cpu line with no idle field is a reading that failed" \
  grep -qE '^host degraded 12 40 40 2 3 2 - 20 ' <<<"$out"
cgroups
printf 'cpu  1000 100 500 8000 200 20 30 40 0 0\n' >"$TMP/proc/stat.after"
printf 'cpu  1600 130 700 8800 300 30 40 90 300 0\n' >"$TMP/proc/stat"
status "$MID"
assert_ok "counters that went backwards read as -" grep -qE '^host degraded 12 40 40 2 3 2 - 20 ' <<<"$out"
cgroups

# ── a pool that does not answer ──────────────────────────────────────────────
mkdir -p "$TMP/nopool"
printf '#!/bin/bash\nexit 2\n' >"$TMP/nopool/devbox-pool"
chmod +x "$TMP/nopool/devbox-pool"
out="$(PATH="$TMP/nopool:$BIN:$PATH" bash "$RUNNER" status "$MID" 2>/dev/null)"; rc=$?
assert_eq "0" "$rc" "a pool that does not answer does not fail status"
assert_ok "its fields are -" grep -qE '^host degraded 12 - - - - - ' <<<"$out"
assert_eq "end" "$(tail -1 <<<"$out")" "and the reply ends with end"

# ── no health file ───────────────────────────────────────────────────────────
rm -f "$WD/health"
status "$MID"
assert_ok "a host with no watchdog yet answers health missing and age -1, as the probe does" \
  grep -qE '^host missing -1 40 ' <<<"$out"

# ── the argument ─────────────────────────────────────────────────────────────
for bad in "" "not-hex" "0123 45"; do
  status "$bad"
  assert_eq "2" "$rc" "a machine id '$bad' is refused with exit 2"
  assert_eq "" "$out" "  and nothing is answered"
done
status
assert_eq "2" "$rc" "no machine id is refused with exit 2"
status "$MID" extra
assert_eq "2" "$rc" "two words are refused with exit 2"

# ── a gate in lane 2, and a ticket that names its run ────────────────────────
#
# Since protocol 3 a grant's label is the HISTORY slug, lane 1's, whichever lane
# the gate runs in, and the meta file's `container` line names the lane. The
# figures must come from lane 2's cgroup: lane 1's container is another run's,
# or nobody's. A ticket's last field is the run id `devbox status` joins one
# run's tickets on several targets by. The pool is a stub that prints a fixed
# snapshot, so this case reads the runner alone.
LP="$TMP/lanepool"
LPOOL="$TMP/lanes"
mkdir -p "$LP" "$LPOOL/meta"
L1=laptop-app-main-a1b2c3
L2=laptop-app-main-d4e5f6
ID_L1="$(printf 'e%.0s' {1..64})"
ID_L2="$(printf 'f%.0s' {1..64})"
cat >"$LP/devbox-pool" <<EOF
#!/bin/bash
printf '%s\n' "pool 8 40 1 3 2 60" \\
  "grant $P1 4711 8 $((now - 30)) $L1 3600 300 3" \\
  "ticket 1 $P3 $((now - 10)) 8 8 $L1 0 0123456789abcdef.4242" \\
  "ticket 2 $P4 $((now - 5)) 8 8 $L1 - XYZ"
EOF
chmod +x "$LP/devbox-pool"
printf '4711 %s %s\nmax-seconds 3600\ncontainer ws-%s\ngo %s\n' "$((now - 30))" "$L1" "$L2" "$((now - 20))" >"$LPOOL/meta/$P1"
cat >>"$TMP/containers" <<EOF
ws-$L1 $ID_L1 $MID
ws-$L2 $ID_L2 $MID
EOF
SL2="$CG/system.slice/docker-$ID_L2.scope"
mkdir -p "$SL2" "$CG/system.slice/docker-$ID_L1.scope"
printf 'usage_usec 1000000\n' >"$SL2/cpu.stat"
printf 'usage_usec 9000000\n' >"$SL2/cpu.stat.after"
printf '2147483648\n' >"$SL2/memory.current"
printf '17179869184\n' >"$SL2/memory.max"
printf 'oom 0\noom_kill 0\n' >"$SL2/memory.events"
printf '1073741824\n' >"$CG/system.slice/docker-$ID_L1.scope/memory.current"
: >"$TMP/docker.log"; : >"$TMP/sleep.log"
out="$(PATH="$LP:$BIN:$PATH" DEVBOX_POOL_DIR="$LPOOL" bash "$RUNNER" status "$MID" 2>"$TMP/stderr")"; rc=$?
assert_eq "0" "$rc" "status answers for a gate in lane 2"
assert_eq "run $P1.4711 me $L2 8 $((now - 30)) 3600 300 3 800 2147483648 17179869184 0 running" \
  "$(grep "^run $P1\." <<<"$out")" \
  "the run names lane 2's slug and reads lane 2's cgroup, not the label's lane 1"
assert_eq "ticket 1 me $L1 8 8 $((now - 10)) 0 0123456789abcdef.4242" "$(grep '^ticket 1 ' <<<"$out")" \
  "a ticket carries its run id as its last field"
assert_eq "ticket 2 me $L1 8 8 $((now - 5)) - -" "$(grep '^ticket 2 ' <<<"$out")" \
  "a run id outside its shape leaves the host as -"
devbox_status_parse "$out"; prc=$?
assert_eq "0 0123456789abcdef.4242" "$prc ${STATUS_TICKET_RUN[0]-}" "the library reads the run id back"
assert_ok "and the swap in use and the swap size, from this host's meminfo" \
  test -n "$STATUS_SWAP_USED" -a -n "$STATUS_SWAP_TOTAL" -a "$STATUS_SWAP_USED" != - -a "$STATUS_SWAP_TOTAL" != -

# ── the library's two ends of the format ─────────────────────────────────────
prc=0; devbox_status_parse "$(printf '%s\n' "$proto $fp $now" "host ok 0 0 40 0 3 0 0.10 16 1 2 0 0")" || prc=$?
assert_eq "2" "$prc" "a reply with no end record is incomplete"
assert_eq "$proto $fp" "$STATUS_PROTOCOL $STATUS_LIB" "  and its handshake fields are still read"
assert_eq "1" "$(devbox_status_parse "$(printf '%s\n' "$proto $fp $now" "run 1.2 me s 1 2 3 4 5 6 7 8 9 running" "end")"; echo $?)" \
  "a reply with no host record is not a status reply"
assert_eq "1" "$(devbox_status_parse "$(printf '%s\n' "$proto $fp $now" "host ok 0 0 40 0 3 0 0.10 16 1 2 0 0" "ticket 1 me s;id 1 1 1 1 -" "end")"; echo $?)" \
  "a word outside its shape is not a status reply"
assert_eq "2" "$(devbox_status_parse ""; echo $?)" "an empty answer, from a host that refuses the verb, is incomplete"
esc=$'\033'
prc=0; devbox_status_parse "$(printf '%s\n' "9${esc}[2J $fp${esc}]0;x $now" "end")" || prc=$?
assert_eq "9[2J $fp]0;x" "$STATUS_PROTOCOL $STATUS_LIB" \
  "the handshake fields keep no escape byte, because a refusal prints them before any shape check"
prc=0; devbox_status_parse "$(printf '%s\n' "$proto $fp $now" \
  "host degraded 5 0 40 0 3 0 0.10 16 1 2 0 0 disk ${esc}[31m93%" \
  "run 1.2 me s 1 2 3 4 5 6 7 8 9 stopping ran ${esc}[2Jtoo long" "end")" || prc=$?
assert_eq "0" "$prc" "a reply whose reasons hold escape bytes still parses"
assert_eq "disk [31m93%|ran [2Jtoo long" "$STATUS_HEALTH_REASON|${STATUS_RUN_REASON[0]-}" \
  "the health and stop reasons keep no escape byte"
assert_eq "ticket 1 other - 16 - 9 - -" "$(devbox_status_line ticket 1 "" 'a b' 16 'x;y' 9 - -)" \
  "the builder sends - for a word outside its shape, and other for an owner it cannot name"
assert_eq "1" "$(devbox_status_line ticket 1 2 2>/dev/null; echo $?)" \
  "the builder refuses a word count that does not fit the kind"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
