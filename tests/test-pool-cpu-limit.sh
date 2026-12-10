#!/bin/bash
# A grant is a CPU limit (spec D7, section 6).
#
# MEASURED: every workspace container on one host read `max` in its cpu.max. A
# gate used up to nearly twice its granted tokens in cores, and a host with a
# full pool ran at a load average of about twice its core count. The pool now
# writes the granted tokens into the container's cpu.max at the grant and
# DEVBOX_IDLE_CPUS back at the release.
#
# The cgroup is a fixture tree under DEVBOX_CGROUP_ROOT, which the library's
# container_cgroup_dir reads at each call, and docker is a fake that knows the
# containers this file creates.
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
CG="$TMP/cgroup"
KNOWN="$TMP/containers"
LOG="$TMP/docker.log"
mkdir -p "$TMP/bin" "$POOL" "$CG" "$KNOWN"

# `inspect -f {{.Id}} <name>` answers the id of a container this file made, and
# fails for any other, as docker does. `inspect -f {{.State.Running}} <id>`
# answers true for such an id, and false for one $TMP/stopped lists. `exec`
# drops its flags and execs the command, so the command's parent is the pool.
# $TMP/start-on-inspect, when it names a cgroup directory, starts the container
# at the moment the pool asks whether it runs: the directory appears and the id
# leaves $TMP/stopped before the answer, once.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOG"
case "${1-}" in
  inspect)
    if [ "${3-}" = '{{.State.Running}}' ]; then
      cat "$KNOWN"/* 2>/dev/null | grep -qxF "${4-}" || { echo "Error: No such object: ${4-}" >&2; exit 1; }
      if [ -s "$OUT/start-on-inspect" ]; then
        d="$(cat "$OUT/start-on-inspect")"
        mkdir -p "$d"; printf 'max 100000\n' >"$d/cpu.max"; printf '100\n' >"$d/cpu.weight"
        rm -f "$OUT/stopped" "$OUT/start-on-inspect"
      fi
      if grep -qxF "$4" "$OUT/stopped" 2>/dev/null; then echo false; else echo true; fi
      exit 0
    fi
    [ -r "$KNOWN/${4-}" ] || { echo "Error: No such object: ${4-}" >&2; exit 1; }
    cat "$KNOWN/$4"; exit 0 ;;
  exec)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -e|-u|-w|--env-file) shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    shift
    exec "$@" ;;
esac
exit 1
STUB
chmod +x "$TMP/bin/docker"

IDA="$(printf 'a%.0s' $(seq 64))"
IDB="$(printf 'b%.0s' $(seq 64))"
DIRA="$CG/system.slice/docker-$IDA.scope"

# A container docker knows, with a cgroup at the idle limit. $3 is the layout:
# systemd (default) or cgroupfs.
#
# The cgroup is built aside and renamed into place, then docker learns the
# container, because a held pool polls while a case calls this. The kernel
# shows a cgroup with its files, and docker says running only once the cgroup
# exists. With a bare mkdir before the cpu.max write, and that window widened
# to 1.5 s, a poll inside it read a cgroup with no cpu.max and printed a false
# "no CPU limit" line.
mk_container() {
  local name="$1" id="$2" dir stage="$TMP/stage"
  if [ "${3:-systemd}" = cgroupfs ]; then dir="$CG/docker/$id"; else dir="$CG/system.slice/docker-$id.scope"; fi
  rm -rf "$stage"
  mkdir -p "$stage" "${dir%/*}"
  printf 'max 100000\n' >"$stage/cpu.max"
  printf '100\n' >"$stage/cpu.weight"
  mv "$stage" "$dir"
  printf '%s\n' "$id" >"$TMP/known.new"
  mv "$TMP/known.new" "$KNOWN/$name"
}
reset_case() {
  rm -rf "${CG:?}"/* "${KNOWN:?}"/* "${POOL:?}"/* "$TMP/during" "$TMP/err" "$TMP/out" "$TMP/in" "$TMP/stopped" "$TMP/start-on-inspect"
  : >"$LOG"
  EXTRA=()
}
limit() { printf '%s|%s' "$(cat "$1/cpu.max" 2>/dev/null)" "$(cat "$1/cpu.weight" 2>/dev/null)"; }

EXTRA=()
penv() {
  PENV=(PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_TOTAL_TOKENS=128 DEVBOX_MAX_JOBS=4
    DEVBOX_MIN_WAIT=0 DEVBOX_POOL_POLL=1 DEVBOX_CGROUP_ROOT="$CG" DEVBOX_CPU_LIMIT=1
    LOG="$LOG" KNOWN="$KNOWN" OUT="$TMP" ${EXTRA[@]+"${EXTRA[@]}"})
}
# A plain run of `docker exec ... <name>` whose gate records the limit it runs
# under and its grant's meta file. $1 the container, $2 want, $3 the gate's rc.
# shellcheck disable=SC2016  # the gate's own shell expands these, inside the workspace
GATE='cat "$CGDIR/cpu.max" "$CGDIR/cpu.weight" >"$OUT/during" 2>/dev/null; cat "$DEVBOX_POOL_DIR/meta/$PPID" >"$OUT/meta" 2>/dev/null; exit "$GATE_RC"'
plain() {
  penv
  RC=0
  env "${PENV[@]}" CGDIR="${CGDIR:-$DIRA}" GATE_RC="${3:-0}" bash "$POOL_BIN" run --label lab "$2" 1 -- \
    docker exec -i -u dev "$1" bash -c "$GATE" </dev/null >"$TMP/out" 2>"$TMP/err" || RC=$?
}

# ═══ the grant and the release (D7) ══════════════════════════════════════════
reset_case
mk_container ws-a "$IDA"
plain ws-a 8
assert_eq "0" "$RC" "a limited gate hands back its own status"
assert_eq "800000 100000
800" "$(cat "$TMP/during")" "from the grant, cpu.max allows the 8 granted tokens in cores, and cpu.weight is 100 per token"
assert_eq "100000 100000|100" "$(limit "$DIRA")" "after the release, the idle limit of DEVBOX_IDLE_CPUS=1 is back"
assert_ok "the grant's meta names the container" grep -qx "container ws-a" "$TMP/meta"
assert_ok "and the id the limit went to, which _reap reads with no docker call" grep -qx "container-id $IDA" "$TMP/meta"
assert_fail "and no line says the limit is missing" grep -q 'no CPU limit' "$TMP/err"

reset_case
mk_container ws-a "$IDA"
EXTRA=(DEVBOX_IDLE_CPUS=2)
plain ws-a 4
assert_eq "200000 100000|100" "$(limit "$DIRA")" "DEVBOX_IDLE_CPUS=2 is the idle limit after the release"

reset_case
mk_container ws-a "$IDA"
plain ws-a 120
assert_eq "12000000 100000
10000" "$(cat "$TMP/during")" "a grant of 120 tokens is 120 cores, and cpu.weight stops at its ceiling of 10000"

reset_case
mk_container ws-b "$IDB" cgroupfs
CGDIR="$CG/docker/$IDB" plain ws-b 6
assert_eq "600000 100000
600" "$(cat "$TMP/during")" "a cgroupfs layout gets its limit through the same library lookup"

# ═══ DEVBOX_CPU_LIMIT=0 leaves every limit at max (R17) ══════════════════════
#
# Off used to write nothing, so a workspace kept the idle limit its last release
# wrote, and every gate of a host whose operator turned the limit off ran at
# DEVBOX_IDLE_CPUS cores. Off writes `max` at the grant now.
reset_case
mk_container ws-a "$IDA"
EXTRA=(DEVBOX_CPU_LIMIT=0)
plain ws-a 8
assert_eq "max 100000
100" "$(cat "$TMP/during")" "with the key at 0 a fresh container runs its gate with no quota"
assert_eq "max 100000|100" "$(limit "$DIRA")" "and nothing is written back at the release"
assert_fail "and nothing is said: it is the operator's choice" grep -q 'no CPU limit' "$TMP/err"
reset_case
mk_container ws-a "$IDA"
printf '100000 100000\n' >"$DIRA/cpu.max"
EXTRA=(DEVBOX_CPU_LIMIT=0)
plain ws-a 8
assert_eq "max 100000
100" "$(cat "$TMP/during")" "with the key at 0 a container a release left at the idle limit runs its gate at max"
assert_eq "max 100000|100" "$(limit "$DIRA")" "  and stays at max after the release"
assert_fail "  and no container-id goes to meta: the reaper has no limit to put back" grep -q '^container-id' "$TMP/meta"
reset_case
EXTRA=(DEVBOX_CPU_LIMIT=0)
plain ws-gone 8 0
assert_eq "0" "$RC" "with the key at 0 a container docker does not know still runs the gate"
assert_fail "  and nothing is said" grep -q 'no CPU limit' "$TMP/err"

# ═══ a limit that cannot be set (R18) ════════════════════════════════════════
# The line names the lane's slug, ws-<slug>'s, and never the history label.
one_line() { grep -c "^devbox-pool: no CPU limit for ${ONE:-a}: $1\$" "$TMP/err"; }

reset_case
mk_container ws-a "$IDA"
rm -f "$DIRA/cpu.max"
plain ws-a 8 3
assert_eq "3" "$RC" "a container with no cpu.max runs the gate, which keeps its own exit code"
assert_eq "1" "$(one_line "$DIRA has no cpu.max, so the cpu controller is not enabled there")" \
  "and prints its line once, naming the cgroup directory"

reset_case
mk_container ws-a "$IDA"
rm -f "$DIRA/cpu.max"
mkdir "$DIRA/cpu.max"
plain ws-a 8 0
assert_eq "0" "$RC" "a cpu.max the kernel will not take still runs the gate"
assert_eq "1" "$(one_line "cannot write $DIRA/cpu.max")" "and says which file refused, once for the grant and the release"

reset_case
plain ws-gone 8 0
assert_eq "0" "$RC" "a container docker does not know still runs the gate"
assert_eq "1" "$(ONE=gone one_line "docker knows no container ws-gone")" "and names the container"
assert_fail "and never the history label" grep -q 'no CPU limit for lab' "$TMP/err"

reset_case
printf '%s\n' "$IDA" >"$KNOWN/ws-a"
plain ws-a 8 0
assert_eq "1" "$(one_line "no cgroup v2 directory for container ${IDA:0:12}, so this host has no cgroup v2 or docker keeps that container's cgroup elsewhere")" \
  "a host whose cgroup the lookup cannot find for a running container says so"

# ═══ a dead holder's limit returns to idle (R16, the pool's part) ════════════
dead_pid() { sleep 0 & local p=$!; wait "$p"; echo "$p"; }
reset_case
mk_container ws-a "$IDA"
mkdir -p "$POOL/grants" "$POOL/meta"
printf '800000 100000\n' >"$DIRA/cpu.max"; printf '800\n' >"$DIRA/cpu.weight"
d="$(dead_pid)"
echo 8 >"$POOL/grants/$d"
printf '1 %s lab\ncontainer ws-a\ncontainer-id %s\n' "$(date +%s)" "$IDA" >"$POOL/meta/$d"
penv; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>"$TMP/err"
assert_fail "a grant whose holder is gone is reaped" test -e "$POOL/grants/$d"
assert_eq "100000 100000|100" "$(limit "$DIRA")" "and its container's raised limit is back at idle"
assert_fail "with no docker call under the pool lock" grep -q . "$LOG"
assert_eq "" "$(cat "$TMP/err")" "and nothing printed into another caller's output"

printf '800000 100000\n' >"$DIRA/cpu.max"; printf '800\n' >"$DIRA/cpu.weight"
d="$(dead_pid)"
printf '1 %s lab\ncontainer-id %s\n' "$(date +%s)" "$IDA" >"$POOL/meta/$d"
penv; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>&1
assert_eq "100000 100000|100" "$(limit "$DIRA")" "a meta file whose grant is already gone restores the limit too"

sleep 300 &
live=$!
PIDS+=("$live")
printf '800000 100000\n' >"$DIRA/cpu.max"; printf '800\n' >"$DIRA/cpu.weight"
echo 8 >"$POOL/grants/$live"
printf '1 %s lab\ncontainer-id %s\n' "$(date +%s)" "$IDA" >"$POOL/meta/$live"
d="$(dead_pid)"
echo 8 >"$POOL/grants/$d"
printf '1 %s lab\ncontainer-id %s\n' "$(date +%s)" "$IDA" >"$POOL/meta/$d"
penv; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>&1
assert_fail "the dead holder is reaped" test -e "$POOL/grants/$d"
assert_eq "800000 100000|800" "$(limit "$DIRA")" "and a container another live grant names keeps that grant's limit"
rm -f "$POOL/grants/$live" "$POOL/meta/$live"

d="$(dead_pid)"
echo 8 >"$POOL/grants/$d"
printf '1 %s lab\ncontainer-id %s\n' "$(date +%s)" "$IDA" >"$POOL/meta/$d"
EXTRA=(DEVBOX_CPU_LIMIT=0)
penv; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>&1
EXTRA=()
assert_eq "800000 100000|800" "$(limit "$DIRA")" "with DEVBOX_CPU_LIMIT=0 the reaper writes nothing either"

# ═══ hold mode ═══════════════════════════════════════════════════════════════
#
# A held run's stdin is a FIFO held open on fd 7, so a case decides when `go`
# or `abort` arrives. $P is the pool's own pid.
start_hold() {
  local name="$1"; shift
  rm -f "$TMP/in" "$TMP/err"
  mkfifo "$TMP/in"
  penv
  env "${PENV[@]}" CGDIR="$DIRA" GATE_RC=0 bash "$POOL_BIN" run --hold --label lab "$@" -- \
    docker exec -i -u dev "$name" bash -c "$GATE" <"$TMP/in" >"$TMP/out" 2>"$TMP/err" &
  P=$!
  PIDS+=("$P")
  exec 7>"$TMP/in"
}
# Polls the command in "$@" every 0.1 s until it succeeds or $1 seconds of real
# time pass. A count of 40 tries was about 4 s on an idle machine, under four
# polls of the pool's 1 s period, and both a try and a poll slow down with the
# machine's load.
wait_until() {
  local end=$((SECONDS + $1)); shift
  while :; do
    "$@" && return 0
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.1
  done
}
held() { grep -q '^devbox-pool: held ' "$TMP/err" 2>/dev/null; }
limit_is() { [ "$(limit "$DIRA")" = "$1" ]; }
# The pool asked docker whether the container runs at least $1 times.
running_asks() { [ "$(grep -c 'State.Running' "$LOG")" -ge "$1" ]; }
finish() { RC=0; wait "$P" 2>/dev/null || RC=$?; exec 7>&- 2>/dev/null; }

# A cold lane: no container at the grant. ensure-workspace creates it during
# the preparation, which runs under the grant, so the limit follows it there.
reset_case
start_hold ws-a 8 1
wait_until 30 held
assert_fail "a held run on a lane with no container writes no limit yet" test -e "$DIRA/cpu.max"
assert_fail "and says nothing yet: the container may still come" grep -q 'no CPU limit' "$TMP/err"
mk_container ws-a "$IDA"
assert_ok "once ensure-workspace creates the container, the next poll gives it the grant's limit" \
  wait_until 30 limit_is "800000 100000|800"
# ensure-workspace writes the idle limit right after it creates a container. A
# poll that came between the two must not leave the setup at the idle limit.
printf '100000 100000\n' >"$DIRA/cpu.max"; printf '100\n' >"$DIRA/cpu.weight"
assert_ok "and a limit written back to idle during the preparation is raised again" \
  wait_until 30 limit_is "800000 100000|800"
printf 'go\n0\n' >&7
exec 7>&-
finish
assert_eq "800000 100000
800" "$(cat "$TMP/during")" "the gate runs under the grant's limit"
assert_eq "100000 100000|100" "$(limit "$DIRA")" "and the release restores idle"

reset_case
mk_container ws-a "$IDA"
start_hold ws-a 8 1
wait_until 30 held
assert_eq "800000 100000|800" "$(limit "$DIRA")" "a warm lane gets the limit at the grant"
printf 'abort\n' >&7
finish
assert_eq "0" "$RC" "an abort exits 0"
assert_eq "100000 100000|100" "$(limit "$DIRA")" "and restores the idle limit (R1)"

reset_case
mk_container ws-a "$IDA"
EXTRA=(DEVBOX_HOLD_PREP_SECONDS=2)
start_hold ws-a 8 1
wait_until 30 held
finish
assert_eq "80" "$RC" "a prep limit that ran out exits 80"
assert_eq "100000 100000|100" "$(limit "$DIRA")" "and restores the idle limit (D5)"

reset_case
start_hold ws-a 8 1
wait_until 30 held
printf 'go\n0\n' >&7
exec 7>&-
finish
assert_eq "0" "$RC" "a container that never came still runs the gate after go"
assert_eq "1" "$(grep -c '^devbox-pool: no CPU limit for a: docker knows no container ws-a$' "$TMP/err")" \
  "and its line is printed once, at go"

# A container docker has created and not yet started has no cgroup directory
# for a moment. Read as permanent, that moment ended every later try, printed a
# false line and left the release no limit to put back.
reset_case
printf '%s\n' "$IDA" >"$KNOWN/ws-a"
printf '%s\n' "$IDA" >"$TMP/stopped"
start_hold ws-a 8 1
wait_until 30 held
# Once at the grant and once in a hold poll: a fixed sleep of 2 s could end
# before any hold poll on a loaded machine, and the check below then proved
# nothing.
assert_ok "a held run asks again whether a container that is not running yet runs" wait_until 30 running_asks 2
assert_fail "a held run whose container is not running yet says nothing" grep -q 'no CPU limit' "$TMP/err"
mk_container ws-a "$IDA"
rm -f "$TMP/stopped"
assert_ok "once it runs, the next poll gives it the grant's limit" wait_until 30 limit_is "800000 100000|800"
printf 'go\n0\n' >&7
exec 7>&-
finish
assert_eq "100000 100000|100" "$(limit "$DIRA")" "and the release puts the idle limit back"
assert_fail "with no false line on the way" grep -q 'no CPU limit' "$TMP/err"

# The pool looks up the cgroup directory, then asks docker whether the
# container runs. A container that started between the two answered "running"
# with no directory found, so the pool read a host with no cgroup v2: under a
# load average of one to two times the core count, about one run in five of the
# case above printed that false line, never raised the limit and left the
# release nothing to put back.
reset_case
printf '%s\n' "$IDA" >"$KNOWN/ws-a"
printf '%s\n' "$IDA" >"$TMP/stopped"
printf '%s\n' "$DIRA" >"$TMP/start-on-inspect"
start_hold ws-a 8 1
wait_until 30 held
assert_fail "a container that starts between the lookup and the state check is started now" test -e "$TMP/start-on-inspect"
assert_eq "800000 100000|800" "$(limit "$DIRA")" "  and gets the grant's limit from that same poll"
printf 'go\n0\n' >&7
exec 7>&-
finish
assert_eq "100000 100000|100" "$(limit "$DIRA")" "  and the release puts the idle limit back"
assert_fail "  with no false line" grep -q 'no CPU limit' "$TMP/err"

# ═══ the two keys are checked where they are read ════════════════════════════
reset_case
EXTRA=(DEVBOX_CPU_LIMIT=yes)
penv; rc=0; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>"$TMP/err" || rc=$?
assert_eq "2" "$rc" "a DEVBOX_CPU_LIMIT that is not 0 or 1 is refused with exit 2"
assert_ok "naming the key" grep -q "DEVBOX_CPU_LIMIT must be 1" "$TMP/err"
EXTRA=(DEVBOX_IDLE_CPUS=0)
penv; rc=0; env "${PENV[@]}" bash "$POOL_BIN" status >/dev/null 2>"$TMP/err" || rc=$?
assert_eq "2" "$rc" "a DEVBOX_IDLE_CPUS of 0 is refused with exit 2"
assert_ok "naming the key" grep -q "DEVBOX_IDLE_CPUS must be a positive whole number of cores" "$TMP/err"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
