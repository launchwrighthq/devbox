#!/bin/bash
# `devbox-pool run` stops the work its `docker exec` started when the run is cut
# short, and changes nothing when the run finishes.
#
# MEASURED once: a client gave up, `devbox-pool run` released its grant and its
# `docker exec` client died, but docker does not stop what an exec started. A
# hung test run kept running for hours, holding many GiB with no grant, and the
# pool's memory admission admitted 0 jobs while agents queued for hours.
#
# The victims are REAL processes started by a fake docker, so a stop is proved by
# a pid that is gone, and a process left alone by a pid that is still there. The
# fake docker runs the gate as a separate process and waits for it, the way
# dockerd's exec outlives a killed `docker exec` client.
set -uo pipefail
# The GitHub Actions runner starts every job with SIGPIPE ignored, and a child
# inherits an ignored signal. bash can neither trap nor reset a signal that was
# ignored when it started, so the pool under test never saw the SIGPIPE case's
# `kill -PIPE`, kept its hung gate, and this file hung until the 120s limit. Run
# once more with the default disposition. A host's sshd starts the real pool
# with it already.
if (( 0x$(awk '/^SigIgn:/ { print $2 }' "/proc/$$/status") & (1 << 12) )); then
  exec env --default-signal=PIPE bash "${BASH_SOURCE[0]}" "$@"
fi
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
# Every pid a case starts is listed here, so a case that fails half way does not
# leave a `sleep 300` behind holding this file's stdout open for run-tests.sh.
VICTIMS="$TMP/victims"
: >"$VICTIMS"
cleanup() {
  local p
  while read -r p; do
    [[ "$p" =~ ^[0-9]+$ ]] && kill -KILL "$p" 2>/dev/null
  done <"$VICTIMS"
  rm -rf "$TMP"
}
trap cleanup EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ the fixture ═════════════════════════════════════════════════════════════
#
# The pool is run from a copy whose one cgroup read points at $CG, because a
# laptop's processes sit in no docker scope. /proc/<pid>/environ is NOT
# redirected: the marker is read from the real processes this file starts.
FAKE="$TMP/fake"
CG="$TMP/cgroup"
T="$TMP/t"
POOL="$TMP/pool"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$CG" "$T" "$POOL"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
# The literal is the source text being rewritten, not an expansion.
# shellcheck disable=SC2016
sed -e 's#"/proc/$p/cgroup"#"'"$CG"'/$p"#' "$REPO/server/bin/devbox-pool" >"$FAKE/server/bin/devbox-pool"
POOL_BIN="$FAKE/server/bin/devbox-pool"
# shellcheck disable=SC2016
assert_eq "1" "$(grep -cF '"/proc/$p/cgroup"' "$REPO/server/bin/devbox-pool")" \
  "devbox-pool confirms a marked pid against /proc/<pid>/cgroup in exactly one place"
assert_eq "1" "$(grep -cF "\"$CG/" "$POOL_BIN")" \
  "and the test copy reads that one place from the fixture, so no case runs against the host's cgroups"

FAKE_ID="$(printf 'c%.0s' $(seq 64))"
DOCKER_LOG="$TMP/docker.log"
: >"$DOCKER_LOG"

# The fake docker. `inspect` answers FAKE_ID. `exec` exports each `-e NAME=value`
# the way docker hands it to the process, then runs the command as a CHILD and
# waits, so killing this client leaves the gate running. It records any TERM it
# gets, because the pool must stop the work and leave the client to end on its
# own. The marker sits in its ARGV, as on a real host, and never in its
# /proc/<pid>/environ: an `export` changes what a child inherits, not what the
# kernel recorded at exec. The DECOY in the gate is the marked process outside a
# container that proves the cgroup check.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "${1-}" in
  inspect) printf '%s\n' "$FAKE_ID"; exit 0 ;;
  exec)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -e) case "${2-}" in *=*) export "${2?}" ;; esac; shift 2 ;;
        -u|-w|--env-file) shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    # The shared Postgres is never reached from here. The watchdog cases below
    # run devbox-runner, which pipes SQL to `docker exec -i devbox-postgres
    # psql`, and this stub would otherwise run whatever psql the laptop has.
    [ "${1-}" != devbox-postgres ] || exit 1
    shift
    echo "$$" >"$T/client"
    trap 'echo TERM >>"$T/client-signals"' TERM
    "$@" <&0 &
    child=$!
    while :; do
      wait "$child"; rc=$?
      kill -0 "$child" 2>/dev/null || exit "$rc"
    done ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"

# The gate. It puts itself and its worker in the fake container's cgroup, and
# starts a DECOY that carries the marker but sits in no container.
GATE="$TMP/gate.sh"
cat >"$GATE" <<'GATE'
#!/bin/bash
cg() { printf '0::/system.slice/docker-%s.scope\n' "$FAKE_ID" >"$CG/$1"; }
cg "$$"
echo "$$" >"$T/gate"
case "$1" in
  stdin) eval "$(cat)"; exit 0 ;;
  finish)
    sleep 300 </dev/null >/dev/null 2>&1 &
    cg "$!"; echo "$!" >"$T/worker"
    exit 0 ;;
  hang) sleep 300 </dev/null >/dev/null 2>&1 & ;;
  stubborn) bash -c 'trap "" TERM; while :; do sleep 0.1; done' </dev/null >/dev/null 2>&1 & ;;
  # The client's hooks script exports DEVBOX_RUN_ID, the client's own run id,
  # before it execs the step runner, so every step process carries that value.
  hooks) export DEVBOX_RUN_ID=0123456789abcdef.4242; exec bash "$0" hang ;;
esac
w=$!
cg "$w"
sleep 300 </dev/null >/dev/null 2>&1 &
echo "$!" >"$T/decoy"
echo "$w" >"$T/worker"
wait "$w"
GATE

POOL_ENV=()
pool_env() {
  PENV=(PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_TOTAL_TOKENS=32
    DEVBOX_MAX_JOBS=4 DEVBOX_MIN_WAIT=0 DEVBOX_POOL_POLL=1
    DOCKER_LOG="$DOCKER_LOG" FAKE_ID="$FAKE_ID" CG="$CG" T="$T"
    ${POOL_ENV[@]+"${POOL_ENV[@]}"})
}
pool() { pool_env; env "${PENV[@]}" bash "$POOL_BIN" "$@"; }
# A hung run in the background, its pid in PPOOL. `pool ... &` would fork a
# subshell for the function, and $! would be that subshell rather than the pool:
# a signal sent there kills the subshell, and the pool then sees its PARENT
# vanish, which is a different case below. Here `env` is the backgrounded simple
# command and it execs the pool, so $! is the pool itself.
pool_start() {
  pool_env
  env "${PENV[@]}" bash "$POOL_BIN" run "$@" </dev/null >"$TMP/out" 2>"$TMP/err" &
  PPOOL=$!
  echo "$PPOOL" >>"$VICTIMS"
}
GATE_ARGV=(docker exec -i -u dev ws-demo bash "$GATE")

reset_case() {
  local p
  for p in "$T"/gate "$T"/worker "$T"/decoy "$T"/client; do
    [ -r "$p" ] && cat "$p" >>"$VICTIMS"
  done
  rm -f "$T"/* "$CG"/* "$TMP/out" "$TMP/err"
  : >"$DOCKER_LOG"
  POOL_ENV=()
}
# Waits up to ten seconds for a file to hold a pid, and records it as a victim.
wait_file() {
  local i=0
  while [ ! -s "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$1" ] && cat "$1" >>"$VICTIMS"
}
# Gone means no process, or a zombie its new parent has not reaped yet: a zombie
# holds no memory and runs nothing.
gone() {
  local i=0 state
  while [ "$i" -lt 30 ]; do
    kill -0 "$1" 2>/dev/null || return 0
    state="$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)"
    [ "$state" = Z ] && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}
alive() { kill -0 "$1" 2>/dev/null && [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ]; }
grants() { find "$POOL/grants" -type f 2>/dev/null | wc -l | tr -d ' '; }
samples() { grep -c . "$POOL/history/$1" 2>/dev/null || echo 0; }

# ═══ the marker: injected once, right after `exec` ═══════════════════════════
reset_case
rc=0
pool run --label finish-slug 4 1 -- "${GATE_ARGV[@]}" finish </dev/null >"$TMP/out" 2>"$TMP/err" || rc=$?
wait_file "$T/worker"
assert_eq "0" "$rc" "a gate that finishes hands back its own status"
line="$(grep '^exec ' "$DOCKER_LOG")"
assert_eq "1" "$(grep -o 'DEVBOX_POOL_RUN_ID=' <<<"$line" | wc -l | tr -d ' ')" \
  "the docker exec carries the run marker exactly once"
assert_ok "as one -e right after exec, ahead of the caller's own flags, and the rest of the argv unchanged" \
  grep -qxE "exec -e DEVBOX_POOL_RUN_ID=[0-9]+\.t?[0-9]+ -i -u dev ws-demo bash $GATE finish" <<<"$line"

# ═══ a normal finish is exactly what it was ══════════════════════════════════
assert_eq "1" "$(samples finish-slug)" "a finished run still records one duration sample"
assert_eq "0" "$(grants)" "and releases its grant"
# The grant asks docker about the container before the exec, to write its CPU
# limit: its id, and whether it runs when no cgroup directory is found. A stop
# would ask again, after the exec.
assert_eq "exec" "$(sed -n '/^exec /,$p' "$DOCKER_LOG" | cut -d' ' -f1 | tr '\n' ' ' | sed 's/ $//')" \
  "and asks docker nothing after the exec: nothing is stopped on a finish"
assert_fail "and nothing but inspect before it" grep -qvE '^(inspect|exec) ' "$DOCKER_LOG"
assert_ok "a marked process the gate left running after a normal finish is left alone, as before" \
  alive "$(cat "$T/worker")"

# ═══ stdin still reaches the gate ════════════════════════════════════════════
#
# The client pipes the gate's script on stdin for `eval "$(cat)"`. A background
# command gets /dev/null for stdin unless it redirects its own, so a lost `<&0`
# would make every gate run an empty script and pass.
reset_case
out="$(pool run 4 1 -- "${GATE_ARGV[@]}" stdin 2>/dev/null <<<'echo STDIN-REACHED')"
assert_eq "STDIN-REACHED" "$out" "the script piped on stdin reaches the gate through docker exec"

# ═══ a signal mid-run stops the work, then releases ══════════════════════════
#
# Each case: start a hung gate, signal the pool, and check the pool's status, the
# gate and its worker gone, the decoy and the docker client untouched, the grant
# released and no duration recorded.
signal_case() {
  local sig="$1" want_rc="$2" ppid rc=0
  reset_case
  # Job control for INT alone: without it, bash starts a background command with
  # SIGINT ignored, and a signal ignored at entry cannot be trapped.
  [ "$sig" = INT ] && set -m
  pool_start --label "sig-$sig" 4 1 -- "${GATE_ARGV[@]}" hang
  ppid=$PPOOL
  [ "$sig" = INT ] && set +m
  wait_file "$T/worker"; wait_file "$T/decoy"; wait_file "$T/client"
  kill -"$sig" "$ppid"
  wait "$ppid"; rc=$?
  assert_eq "$want_rc" "$rc" "SIG$sig to the pool mid-run exits $want_rc"
  assert_ok "SIG$sig: the gate's worker inside the container is stopped" gone "$(cat "$T/worker")"
  assert_ok "SIG$sig: and the gate itself" gone "$(cat "$T/gate")"
  assert_ok "SIG$sig: a marked process outside the container is never signalled" alive "$(cat "$T/decoy")"
  assert_fail "SIG$sig: and the docker client is left to end on its own" test -e "$T/client-signals"
  assert_eq "0" "$(grants)" "SIG$sig: the grant is released"
  assert_eq "0" "$(samples "sig-$sig")" "SIG$sig: and no duration is recorded"
  assert_ok "SIG$sig: stderr says what was stopped and where" \
    grep -qE "SIG$sig.*2 process\(es\).*ws-demo" "$TMP/err"
}
signal_case TERM 143
signal_case INT 130
signal_case HUP 129
signal_case PIPE 141

# ═══ a gate that exports a DEVBOX_RUN_ID of its own is still stopped ═════════
#
# MEASURED once: the client's hooks script exports DEVBOX_RUN_ID, its own run
# id, in the workspace. The pool's marker had the same name, so every step
# process carried the client's value, the stop found no process, and a
# cancelled gate ran on with no grant until reconcile's orphan rule stopped it
# half an hour later.
reset_case
pool_start --label hooks 4 1 -- "${GATE_ARGV[@]}" hooks
wait_file "$T/worker"; wait_file "$T/decoy"; wait_file "$T/client"
kill -TERM "$PPOOL"
wait "$PPOOL"; rc=$?
assert_eq "143" "$rc" "a gate with its own DEVBOX_RUN_ID: SIGTERM to the pool exits 143"
assert_ok "and the gate's worker inside the container is stopped" gone "$(cat "$T/worker")"
assert_ok "and the gate itself" gone "$(cat "$T/gate")"
assert_ok "and a marked process outside the container is never signalled" alive "$(cat "$T/decoy")"
assert_ok "and stderr says 2 process(es) were stopped" grep -qE "SIGTERM.*2 process\(es\).*ws-demo" "$TMP/err"

# ═══ the docker client dies and the pool is never signalled ══════════════════
#
# A dropped ssh most often reaches the host this way: the `docker exec` client
# dies of SIGPIPE on its next write, and the pool sees a status of 128 or above.
reset_case
pool_start --label client-died 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"; wait_file "$T/client"
kill -KILL "$(cat "$T/client")"
wait "$ppid"; rc=$?
assert_eq "137" "$rc" "a docker client killed mid-run hands back its status"
assert_ok "and the work it started inside the container is stopped" gone "$(cat "$T/worker")"
assert_ok "the gate too" gone "$(cat "$T/gate")"
assert_eq "0" "$(grants)" "the grant is released"
assert_eq "0" "$(samples client-died)" "and no duration is recorded"

# ═══ the ssh session vanishes and nothing is signalled at all ════════════════
#
# No tty, so a dropped client sends the pool no signal, and a hung gate writes
# nothing that would SIGPIPE its docker client. The pool's parent is what
# disappears. The subshell below stands in for sshd's session process: it lives
# until the gate is up, then exits.
reset_case
(
  pool_start --label parent-gone 4 1 -- "${GATE_ARGV[@]}" hang
  echo "$PPOOL" >"$T/pool"
  wait_file "$T/worker"
)
wait_file "$T/pool"
ppid="$(cat "$T/pool")"
i=0
while kill -0 "$ppid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
assert_fail "a pool whose parent is gone ends within a few polls" kill -0 "$ppid"
assert_ok "and stops the work its docker exec started" gone "$(cat "$T/worker")"
assert_eq "0" "$(grants)" "and releases the grant"
assert_ok "and says the ssh session is gone" grep -q "ssh session is gone" "$TMP/err"

# ═══ over the gate account, the session is not the pool's parent ═════════════
#
# gate-root starts the pool under sudo, and sudo outlives the ssh session it
# came from, so the parent never vanishes. gate-root names the session process
# in DEVBOX_POOL_WATCH_PID instead. The sleep below stands in for that session:
# the pool's real parent, this test, stays alive throughout.
reset_case
sleep 300 >/dev/null 2>&1 &
session=$!
echo "$session" >>"$VICTIMS"
POOL_ENV=(DEVBOX_POOL_WATCH_PID="$session")
pool_start --label session-gone 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"
kill "$session"; wait "$session" 2>/dev/null
i=0
while kill -0 "$ppid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
assert_fail "a pool whose named session is gone ends, though its parent lives" kill -0 "$ppid"
assert_ok "and stops the work its docker exec started" gone "$(cat "$T/worker")"
assert_eq "0" "$(grants)" "and releases the grant"
assert_ok "and says the ssh session is gone" grep -q "ssh session is gone" "$TMP/err"

# ═══ work that ignores TERM gets KILL after the grace ════════════════════════
reset_case
POOL_ENV=(DEVBOX_POOL_KILL_GRACE_SECONDS=1)
pool_start 4 1 -- "${GATE_ARGV[@]}" stubborn
ppid=$PPOOL
wait_file "$T/worker"
kill -TERM "$ppid"
wait "$ppid"; rc=$?
assert_eq "143" "$rc" "a run whose work ignores TERM still exits 143"
assert_ok "and that work is KILLed once the grace is over" gone "$(cat "$T/worker")"
assert_ok "and stderr counts the KILL" grep -q "KILL to 1 still running at the end of a 1s grace" "$TMP/err"

reset_case
POOL_ENV=(DEVBOX_POOL_KILL_GRACE_SECONDS=1x)
rc=0
pool run 4 1 -- true >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "a grace that is not a number is refused rather than read as no grace"

# ═══ a container id docker will not give is never guessed ════════════════════
reset_case
POOL_ENV=(FAKE_ID=not-an-id)
pool_start 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"
kill -TERM "$ppid"
wait "$ppid"; rc=$?
assert_eq "143" "$rc" "with no container id the run still exits 143"
assert_ok "but nothing is stopped, because no pid can be checked against a cgroup" alive "$(cat "$T/worker")"
assert_ok "and stderr says the work is NOT stopped" grep -q "NOT stopped" "$TMP/err"
assert_eq "0" "$(grants)" "and the grant is still released"

# ═══ commands that are not a docker exec are unchanged ═══════════════════════
reset_case
# The literal $0 and $@ belong to the inner bash.
# shellcheck disable=SC2016
out="$(pool run 4 1 -- bash -c 'printf "%s|" "$0" "$@"; env | grep -c DEVBOX_POOL_RUN_ID' exec -e x 2>/dev/null)"
assert_eq "exec|-e|x|0" "$out" "a wrapped command that is not docker keeps its argv and gets no marker"

reset_case
pool run 4 1 -- docker ps -a >/dev/null 2>&1
assert_eq "ps -a" "$(cat "$DOCKER_LOG")" "a docker command that is not exec gets no marker either"

reset_case
err="$(pool run 4 1 -- docker exec --frobnicate ws-demo true 2>&1 >/dev/null)"
assert_fail "a docker exec with a flag this pool does not know gets no marker" grep -q DEVBOX_POOL_RUN_ID "$DOCKER_LOG"
assert_ok "and the run says its work will not be stopped" contains "NOT stopped if this run is cut short" "$err"

# ═══ the watchdog stops a gate ═══════════════════════════════════════════════
#
# The stall case, reproduced with the stub gate above: one gate past its
# wall-clock limit and one that does no work, each stopped by `devbox-runner
# watchdog` within two passes. The watchdog does not signal the gate. It calls
# `devbox-pool stop`, which writes the reason and sends this run TERM, so the
# stop is the marker kill this file already holds: the worker gone, the decoy
# alive, the grant released. The run then exits 79 and prints the reason, which
# the client maps to its exit 10.
#
# The runner is a copy whose host paths point into the fixture, and /proc is
# NOT redirected: the watchdog reads the real pool process, its start time and
# its argv. Every pass also runs reconcile, which must touch no file of this
# laptop's /run.
WD="$TMP/wd"
SYSFS="$TMP/sysfs"
ETC="$TMP/etc"
mkdir -p "$WD" "$SYSFS/system.slice/docker-$FAKE_ID.scope" "$ETC/devbox" "$TMP/runstate"
sed -e "s#/etc/devbox#$ETC/devbox#g" \
    -e "s#/run/devbox-pool#$POOL#g" \
    -e "s#/run/devbox-locks#$TMP/runstate/locks#g" \
    -e "s#/run/devbox-dsn#$TMP/runstate/dsn#g" \
    -e "s#/run/devbox-env#$TMP/runstate/env#g" \
    -e "s#/run/devbox-broker-health#$TMP/runstate/broker-health#g" \
    -e "s#/run/devbox-rescue-continue#$TMP/runstate/rescue-continue#g" \
    -e "s#/run/devbox-vhost-idle#$TMP/runstate/vhost-idle#g" \
    -e "s#/sys/fs/cgroup#$SYSFS#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER_BIN="$FAKE/server/bin/devbox-runner"
assert_fail "the runner copy reads no path under this laptop's /run" grep -qE '"/run/devbox-|/run/devbox-(pool|locks|dsn|env)' "$RUNNER_BIN"
# The watchdog finds devbox-pool on PATH, as on a host.
cat >"$TMP/bin/devbox-pool" <<STUB
#!/bin/bash
exec bash "$POOL_BIN" "\$@"
STUB
chmod +x "$TMP/bin/devbox-pool"
cpu_usec() { printf 'usage_usec %s\nuser_usec 0\nsystem_usec 0\n' "$1" >"$SYSFS/system.slice/docker-$FAKE_ID.scope/cpu.stat"; }
WD_ENV=()
watchdog() {
  pool_env
  env "${PENV[@]}" DEVBOX_WATCHDOG_DIR="$WD" DEVBOX_WATCHDOG_INTERVAL_SECONDS=1 \
    DEVBOX_WATCHDOG_PASSES="${1:-2}" ${WD_ENV[@]+"${WD_ENV[@]}"} \
    bash "$RUNNER_BIN" watchdog >"$TMP/wd.out" 2>&1
}

# ── the wall clock: a gate past its DEVBOX_GATE_MAX_SECONDS ──────────────────
reset_case
cpu_usec 1000
pool_start --label wall-clock --max-seconds 1 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"; wait_file "$T/decoy"
assert_eq "max-seconds 1" "$(sed -n 2p "$POOL/meta/$ppid")" \
  "the pool records the wall-clock limit on the meta file's second line"
read -r m_st m_epoch m_label <"$POOL/meta/$ppid"
assert_eq "wall-clock" "$m_label" "and the first line still reads as start time, epoch and label"
assert_ok "  with a start time and an epoch a first-line reader still parses" \
  test -n "$m_st" -a -n "$m_epoch"
sleep 1
watchdog 2
wait "$ppid"; rc=$?
assert_eq "79" "$rc" "the watchdog stops a gate past its limit within two passes, and the run exits 79"
assert_ok "the run prints the reason on stderr, in the line the client reads" \
  grep -qE "devbox-pool: the watchdog stopped this gate: it ran [0-9]+s, past its DEVBOX_GATE_MAX_SECONDS of 1s" "$TMP/err"
assert_fail "and never the cancel line, which only a stop --cancel prints" grep -q "cancel" "$TMP/err"
assert_ok "the gate's worker is stopped by the marker kill" gone "$(cat "$T/worker")"
assert_ok "and the gate itself" gone "$(cat "$T/gate")"
assert_ok "a marked process outside the container is never signalled" alive "$(cat "$T/decoy")"
assert_eq "0" "$(grants)" "the grant is released"
assert_eq "0" "$(samples wall-clock)" "and a stopped run records no duration"
assert_eq "" "$(ls -A "$POOL/stopped")" "the run removed the reason file it read"
assert_ok "the watchdog's journal names the stop and its reason" \
  grep -q "watchdog: stopped the gate in ws-demo (pid $ppid): it ran" "$TMP/wd.out"

# ── no progress: a gate whose workspace uses no CPU ──────────────────────────
reset_case
cpu_usec 5000
pool_start --label stalled --max-seconds 3600 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"; wait_file "$T/decoy"
WD_ENV=(DEVBOX_GATE_STALL_SECONDS=1)
watchdog 2
WD_ENV=()
wait "$ppid"; rc=$?
assert_eq "79" "$rc" "a gate whose workspace used no CPU for DEVBOX_GATE_STALL_SECONDS is stopped within two passes"
assert_ok "and the reason names the stall rule" \
  grep -qE "the watchdog stopped this gate: its workspace used under 5% of one core for [0-9]+s, past DEVBOX_GATE_STALL_SECONDS of 1s" "$TMP/err"
assert_ok "the stalled gate's worker is stopped" gone "$(cat "$T/worker")"
assert_eq "0" "$(grants)" "and its grant is released"
watchdog 1
assert_eq "" "$(ls -A "$WD/cpu")" "the next pass forgets the CPU record of a run that ended"

# ── a gate that works is left alone ──────────────────────────────────────────
#
# The same stall limit, and a workspace whose CPU counter climbs by a full core
# between passes. Nothing may be stopped.
reset_case
cpu_usec 0
pool_start --label busy --max-seconds 3600 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"
( u=0; while kill -0 "$ppid" 2>/dev/null; do u=$((u + 300000)); cpu_usec "$u"; sleep 0.2; done ) &
burner=$!
echo "$burner" >>"$VICTIMS"
WD_ENV=(DEVBOX_GATE_STALL_SECONDS=1)
watchdog 3
WD_ENV=()
assert_ok "a gate that burns CPU is not stopped by the stall rule" alive "$(cat "$T/worker")"
assert_ok "and its run is still there" kill -0 "$ppid"
assert_eq "1" "$(grants)" "with its grant held"
kill -TERM "$ppid"; wait "$ppid"; rc=$?
assert_eq "143" "$rc" "a TERM that the watchdog did not send is still exit 143, with no reason to print"
assert_fail "and it prints no watchdog reason" grep -q "the watchdog stopped" "$TMP/err"
kill "$burner" 2>/dev/null; wait "$burner" 2>/dev/null

# ── a CPU the watchdog cannot read is said, once ─────────────────────────────
#
# A host on the cgroupfs driver or on cgroup v1 has no cpu.stat where
# workspace_cpu_usec reads it. The stall rule then judges no gate, and in
# silence the journal looked like a host whose every gate was busy.
reset_case
rm -f "$SYSFS/system.slice/docker-$FAKE_ID.scope/cpu.stat"
pool_start --label unreadable --max-seconds 3600 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"
WD_ENV=(DEVBOX_GATE_STALL_SECONDS=1)
watchdog 3
assert_eq "1" "$(grep -c "watchdog: cannot read the CPU of ws-demo (pid $ppid), so the stall rule does not judge this gate" "$TMP/wd.out")" \
  "a CPU that cannot be read is named in the journal once, not on every pass"
assert_ok "and the gate is not stopped on a reading that failed" alive "$(cat "$T/worker")"
assert_eq "1" "$(grants)" "with its grant held"
assert_eq "1" "$(find "$WD/cpu" -name '*.unreadable' | grep -c .)" "the marker that remembers it is kept beside the samples"
watchdog 1
assert_fail "a later run of the watchdog does not say it again" grep -q "cannot read the CPU" "$TMP/wd.out"
cpu_usec 1000
watchdog 1
assert_eq "" "$(find "$WD/cpu" -name '*.unreadable')" "a reading that succeeds clears the marker"
rm -f "$SYSFS/system.slice/docker-$FAKE_ID.scope/cpu.stat"
watchdog 1
assert_ok "so a reading that fails again is said again" grep -q "cannot read the CPU of ws-demo (pid $ppid)" "$TMP/wd.out"
WD_ENV=()
kill -TERM "$ppid"; wait "$ppid"
watchdog 1
assert_eq "" "$(ls -A "$WD/cpu")" "the next pass forgets the marker of a run that ended"

# ── a stop that does not take effect ─────────────────────────────────────────
#
# A run whose command is not a docker exec runs it in the foreground, and bash
# runs no TERM trap until that command ends. A hung gate never ends, so the
# watchdog's TERM never becomes a stop. The watchdog skipped any run with a
# reason file, and only the run's own release removed one, so such a gate was
# out of its sight for good while the journal said it had been stopped. With a
# 1-second pool grace and 1-second passes, a reason older than 3 seconds is a
# stop that did not take effect.
reset_case
# shellcheck disable=SC2016  # $$ and $T expand in the gate's own bash, which is the point
pool_start --label deaf --max-seconds 1 4 1 -- bash -c 'echo "$$" >"$T/gate"; while :; do sleep 0.2; done' ws-demo
ppid=$PPOOL
wait_file "$T/gate"
sleep 1
POOL_ENV=(DEVBOX_POOL_KILL_GRACE_SECONDS=1)
watchdog 6
POOL_ENV=()
assert_ok "a run that ignores the TERM is still running" kill -0 "$ppid"
assert_ok "the watchdog stopped it on its first pass" \
  grep -q "watchdog: stopped the gate in ws-demo (pid $ppid): it ran" "$TMP/wd.out"
assert_ok "and once the reason outlived the grace by two passes, the journal says the stop did not take effect" \
  grep -qE "watchdog: the stop of the gate in ws-demo \(pid $ppid\) did not take effect: it still holds its grant [0-9]+s after the watchdog stopped it \(it ran [0-9]+s, past its DEVBOX_GATE_MAX_SECONDS of 1s\), so the rules judge it again" "$TMP/wd.out"
assert_ok "and the rule then stops it again, rather than skipping it for good" \
  test "$(grep -c "watchdog: stopped the gate in ws-demo (pid $ppid)" "$TMP/wd.out")" -ge 2
kill -KILL "$(cat "$T/gate")" 2>/dev/null
wait "$ppid"
rm -f "$POOL"/stopped/*

# ── devbox-pool stop checks the identity it is given ─────────────────────────
reset_case
pool_start --label ident 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"
read -r m_st _ <"$POOL/meta/$ppid"
rc=0; out="$(pool stop "$ppid" "$((m_st + 1))" "a reason" 2>&1)" || rc=$?
assert_eq "1" "$rc" "stop refuses a pid whose start time is not the one it was given"
assert_ok "  and says the run is not the one the watchdog read" contains "is not the run the watchdog read" "$out"
assert_ok "  and the run is untouched" kill -0 "$ppid"
assert_eq "" "$(ls -A "$POOL/stopped")" "  and no reason file is left for a later run to read"
rc=0; pool stop "$ppid" "$m_st" >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "stop with no reason is a usage error"
rc=0; pool stop "$ppid" "$m_st" "$(printf 'two\nlines\033[31m')" >/dev/null 2>&1 || rc=$?
wait "$ppid"
assert_eq "0" "$rc" "stop with the right identity sends the run TERM"
assert_fail "and a control character in the reason never reaches the client's terminal" \
  grep -q $'\033' "$TMP/err"
rc=0; pool run --max-seconds 0 4 1 -- true >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "the pool refuses a wall-clock limit of zero"

# ── the cancel verb's stop is a cancel, never the watchdog's ─────────────────
#
# MEASURED: a client that a SIGTERM stopped sent the cancel verb for its own
# gate, and its terminal then read that the watchdog stopped the gate and that
# a newer gate cancelled it. gate-root now calls `stop --cancel`. The run says
# a cancel stopped it, and still prints the line a client that predates the
# cancel line maps to its exit 14, after the new one.
reset_case
pool_start --label cancelled 4 1 -- "${GATE_ARGV[@]}" hang
ppid=$PPOOL
wait_file "$T/worker"; wait_file "$T/decoy"
read -r m_st _ <"$POOL/meta/$ppid"
rc=0; pool stop --cancel "$ppid" "$m_st" >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "stop --cancel with no reason is a usage error"
rc=0; out="$(pool stop --cancel "$ppid" "$m_st" "cancelled from this checkout" 2>&1)" || rc=$?
assert_eq "0" "$rc" "stop --cancel with the right identity sends the run TERM"
wait "$ppid"; prc=$?
assert_eq "79" "$prc" "a cancelled run exits 79, the code a client of either kind reads"
assert_eq "$(printf '%s\n' "devbox-pool: the cancel verb stopped this gate: cancelled from this checkout" \
  "devbox-pool: the watchdog stopped this gate: cancelled by a newer gate of this checkout")" \
  "$(grep '^devbox-pool: the [a-z ]* stopped this gate: ' "$TMP/err")" \
  "the run prints the cancel line, then the exact line an older client maps to 14"
assert_ok "the cancelled gate's worker is stopped by the marker kill" gone "$(cat "$T/worker")"
assert_ok "and a marked process outside the container is never signalled" alive "$(cat "$T/decoy")"
assert_eq "0" "$(grants)" "the cancelled run's grant is released"
assert_eq "" "$(ls -A "$POOL/stopped")" "and its reason file is gone"

# The reason file `devbox-runner status` and the watchdog read mid-stop: the
# reason first, the kind second. A run whose command is not a docker exec takes
# its TERM only once that command ends, so the file is still there to read
# while the gate runs.
reset_case
# shellcheck disable=SC2016  # $$ and $T expand in the gate's own bash, which is the point
pool_start --label kindfile 4 1 -- bash -c 'echo "$$" >"$T/gate"; while :; do sleep 0.2; done' ws-demo
ppid=$PPOOL
wait_file "$T/gate"
read -r m_st _ <"$POOL/meta/$ppid"
pool stop --cancel "$ppid" "$m_st" "cancelled from this checkout" >/dev/null 2>&1
assert_eq "$(printf 'cancelled from this checkout\ncancel')" "$(cat "$POOL/stopped/$ppid.$m_st" 2>/dev/null)" \
  "a cancel's reason file holds the reason, then the kind, so its first line is still the reason"
kill -KILL "$(cat "$T/gate")" 2>/dev/null
wait "$ppid"
rm -f "$POOL"/stopped/*

# ═══ which container a docker exec names ═════════════════════════════════════
container() {
  bash -c "$(awk '/^_docker_exec_container\(\) \{/,/^\}/' "$POOL_BIN")"'
    _docker_exec_container "$@"' _ "$@"
}
# The literal `eval "$(cat)"` is the client's gate entry, copied as the client
# sends it. It is one argv word under test and must not expand here.
# shellcheck disable=SC2016
assert_eq "ws-laptop-app-main-a1b2c3" \
  "$(container -i -u dev -w /home/dev/app --env-file /run/devbox-dsn-x-1-2.env \
     -e DEVBOX_TOKENS -e PYTEST_WORKERS ws-laptop-app-main-a1b2c3 bash -lc 'eval "$(cat)"')" \
  "the argv the client sends names its workspace"
assert_eq "ws-a" "$(container -it ws-a sh)" "a cluster of boolean short flags"
assert_eq "ws-b" "$(container -udev ws-b sh)" "a short flag with its value in the same word"
assert_eq "ws-c" "$(container -iu dev ws-c sh)" "a value flag at the end of a cluster takes the next word"
assert_eq "ws-d" "$(container --user=dev --env X=1 --privileged ws-d sh)" "long flags in both spellings"
assert_eq "ws-e" "$(container -- ws-e sh)" "the name after --"
assert_fail "an unknown flag is refused, since it may take a value" container --frobnicate x ws-f sh
assert_fail "a value flag with no value is refused" container -i -e
assert_fail "a name docker would refuse is refused" container -i 'bad;name' sh

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
