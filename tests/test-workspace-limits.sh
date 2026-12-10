#!/bin/bash
# The CPU limit and the soft memory limit of a workspace container, on the
# runner's side (docs/specs/2026-11-13-late-binding-queue-design.md sections 6
# and 7.3, rows A3, R16, R17 and R18).
#
# MEASURED before the limits existed: every workspace container on one host read
# `max` in cpu.max, and a gate used more cores than its granted tokens. A host with
# no swap ran out of RAM, and the kernel killed test workers in several
# workspaces. ensure-workspace now writes the idle CPU limit and memory.high into
# a container it creates, and reconcile writes them back where a dead holder or
# a re-created container left them.
#
# And the lock both share with gc. A protocol 3 run takes its lane with the
# `lock` verb, which holds <slug>.lock for the whole run, and only then calls
# ensure-workspace for that lane. ensure-workspace blocked on that same file,
# so it waited on its own run forever. It locks <slug>.create now, and every
# collector takes both.
#
# Hermetic. A fake docker sits first on PATH and records every call, the cgroup
# tree is a fixture under one mktemp -d (DEVBOX_CGROUP_ROOT), and the runner is
# a copy whose host paths point into that directory.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
LIVE=()
cleanup() {
  [ "${#LIVE[@]}" -eq 0 ] || kill "${LIVE[@]}" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the copy under test ──────────────────────────────────────────────────────
FAKE="$TMP/fake"
CONFIG="$TMP/etc-config"
LOCKS="$TMP/locks"
POOL="$TMP/pool"
CG="$TMP/cgroup"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$POOL/grants" "$POOL/meta" "$CG"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
    -e "s#/run/devbox-dsn#$TMP/dsn#g" -e "s#/run/devbox-env#$TMP/env#g" \
    -e "s#/sys/fs/cgroup#$CG#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the copy reads no real /etc/devbox/config" grep -q "/etc/devbox/config" "$RUNNER"
assert_fail "and takes no real lock" grep -q "/run/devbox-locks" "$RUNNER"
assert_fail "and reads no real cgroup" grep -q "/sys/fs/cgroup" "$RUNNER"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# $TMP/exists lists the containers docker has, `run -d --name` adds one, and
# `inspect -f {{.Id}}` answers the id $TMP/ids gives that name. `ps` lists every
# container as running, and `top` shows none of their processes, so reconcile's
# orphan check finds nothing. `exec <c> stat -c %u /etc/passwd` prints 0, so an
# existing workspace is a sound one that ensure-workspace keeps. Every other
# call succeeds and prints nothing.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in "exec "*" stat -c %u /etc/passwd") echo 0; exit 0 ;; esac
case "$1" in
  inspect)
    if [ "${2-}" = -f ]; then
      [ "$3" = '{{.Id}}' ] || exit 1
      grep -qxF "$4" "$FAKE_EXISTS" || exit 1
      awk -v n="$4" '$1 == n { print $2; found = 1 } END { exit !found }' "$FAKE_IDS"
      exit
    fi
    grep -qxF "$2" "$FAKE_EXISTS"
    exit ;;
  run)
    shift
    while [ "$#" -gt 0 ]; do
      [ "$1" = --name ] && { printf '%s\n' "$2" >>"$FAKE_EXISTS"; break; }
      shift
    done
    exit 0 ;;
  ps) cat "$FAKE_EXISTS"; exit 0 ;;
  # FAKE_TOP_HOOK runs at the orphan check, after reconcile read the grants:
  # a grant a run takes in that moment.
  top) [ -z "${FAKE_TOP_HOOK-}" ] || bash -c "$FAKE_TOP_HOOK"; printf 'PID ELAPSED COMMAND\n'; exit 0 ;;
esac
[ "${1-} ${2-}" != "exec -i" ] || cat >/dev/null
exit 0
STUB
chmod +x "$TMP/bin/docker"
export DOCKER_LOG="$TMP/docker.log" FAKE_EXISTS="$TMP/exists" FAKE_IDS="$TMP/ids"

SLUG=laptop-app-main-a1b2c3
WS="ws-$SLUG"
MID=0123456789abcdef
ID="$(printf 'a%.0s' {1..64})"
printf '%s %s\n' "$WS" "$ID" >"$FAKE_IDS"
DIR="$CG/system.slice/docker-$ID.scope"
# 16g less a tenth, cut to 64 KiB: what memory.high holds for the default cap.
HIGH_16G=15461842944

# A container docker has just created: no limit of any kind.
fresh_cgroup() {
  rm -rf "$CG"; mkdir -p "$DIR"
  printf 'max 100000\n' >"$DIR/cpu.max"
  printf '100\n' >"$DIR/cpu.weight"
  printf 'max\n' >"$DIR/memory.high"
}

out=""; err=""; rc=0
runner() {
  : >"$DOCKER_LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" ${ENVS[@]+"${ENVS[@]}"} \
    bash "$RUNNER" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
}
ensure() { : >"$FAKE_EXISTS"; runner ensure-workspace "$SLUG" "$MID"; }
# stderr less the kernel forward's warning. This docker stub gives no pid, so
# ensure-workspace keeps the socat forwarders and names why on one line, which
# tests/test-workspace-forward.sh asserts. Its fixture cgroup is not the leaf
# layout either, so the redis-server stays where it is with one line, which
# tests/test-workspace-redis.sh asserts. This file is about the limits.
err_but_forward() {
  printf '%s\n' "$err" | sed -e '/ keeps its socat forwarders, with no kernel forward: /d' \
    -e '/^devbox-runner: warning: the redis-server of .* stays where the kernel may swap it out: /d'
}
ENVS=()
: >"$CONFIG"

# ═══ ensure-workspace ════════════════════════════════════════════════════════
fresh_cgroup
ensure
assert_eq "0" "$rc" "ensure-workspace creates a workspace"
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "a new container starts at the idle CPU limit, one core"
assert_eq "100" "$(cat "$DIR/cpu.weight")" "  with the idle weight"
assert_eq "$HIGH_16G" "$(cat "$DIR/memory.high")" "memory.high is 90 % of the 16g cap, cut to 64 KiB"
assert_eq "" "$(err_but_forward)" "a host whose cgroup takes both limits prints nothing on stderr"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "stdout still carries one line"
assert_ok "and it is the DSN" contains "postgresql" "$out"
assert_ok "the limits were written before the first exec into the container" \
  test "$(grep -n "^inspect -f {{.Id}} $WS" "$DOCKER_LOG" | head -1 | cut -d: -f1)" \
    -lt "$(grep -n "^exec $WS true" "$DOCKER_LOG" | head -1 | cut -d: -f1)"

fresh_cgroup
printf 'DEVBOX_IDLE_CPUS=2\nDEVBOX_WORKSPACE_MEMORY=12g\n' >"$CONFIG"
ensure
assert_eq "200000 100000" "$(cat "$DIR/cpu.max")" "DEVBOX_IDLE_CPUS from /etc/devbox/config sets the idle limit"
assert_eq "11596398592" "$(cat "$DIR/memory.high")" "and memory.high follows the host's cap"
printf 'DEVBOX_WORKSPACE_MEMORY_HIGH=8g\n' >"$CONFIG"
fresh_cgroup
ensure
assert_eq "8589934592" "$(cat "$DIR/memory.high")" "DEVBOX_WORKSPACE_MEMORY_HIGH sets memory.high"
: >"$CONFIG"

# R17: the operator's off switch leaves cpu.max as docker made it.
fresh_cgroup
ENVS=(DEVBOX_CPU_LIMIT=0)
ensure
ENVS=()
assert_eq "max 100000" "$(cat "$DIR/cpu.max")" "with DEVBOX_CPU_LIMIT=0 no CPU limit is written"
assert_eq "$HIGH_16G" "$(cat "$DIR/memory.high")" "  and the soft memory limit still is"
assert_eq "" "$(err_but_forward)" "  and nothing is said: it is the operator's choice"

# The first run of a cold lane is granted before its container exists, so the
# pool could write no limit at the grant. The container gets the grant's.
sleep 300 &
G=$!
LIVE+=("$G")
printf '8\n' >"$POOL/grants/$G"
printf '1 %s %s\nmax-seconds 3600\ncontainer %s\n' "$(date +%s)" "$SLUG" "$WS" >"$POOL/meta/$G"
fresh_cgroup
ensure
assert_eq "800000 100000" "$(cat "$DIR/cpu.max")" "a container created under a live grant gets the grant's 8 cores"
assert_eq "800" "$(cat "$DIR/cpu.weight")" "  and a weight of 100 per token"
printf 'eight\n' >"$POOL/grants/$G"
fresh_cgroup
ensure
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "a grant file that is not a token count is no grant"
rm -f "$POOL/grants/$G" "$POOL/meta/$G"

# A container that exists already keeps what it has: reconcile owns those.
fresh_cgroup
printf '%s\n' "$WS" >"$FAKE_EXISTS"
runner ensure-workspace "$SLUG" "$MID"
assert_eq "0" "$rc" "ensure-workspace on an existing workspace"
assert_eq "max 100000" "$(cat "$DIR/cpu.max")" "  writes no limit into a container it did not create"

# R18: a limit that cannot be written is a line, never an exit.
rm -rf "$CG"; mkdir -p "$CG"
ensure
assert_eq "0" "$rc" "a container with no cgroup directory still comes up"
assert_ok "the CPU line names the workspace and the reason" \
  contains "devbox-runner: no CPU limit for $SLUG: no cgroup v2 directory for $WS under $CG" "$err"
assert_ok "the soft memory line does too" \
  contains "devbox-runner: no soft memory limit for $SLUG: no cgroup v2 directory for $WS under $CG" "$err"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "  and stdout still carries only the DSN"

if [ "$(id -u)" -ne 0 ]; then
  fresh_cgroup
  chmod 444 "$DIR/memory.high"
  ensure
  assert_eq "0" "$rc" "a memory.high that cannot be written does not stop ensure-workspace"
  assert_ok "  and its line names the file" \
    contains "devbox-runner: no soft memory limit for $SLUG: $DIR/memory.high could not be written" "$err"
  assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "  and the CPU limit beside it is still written"
  chmod 644 "$DIR/memory.high"
fi

fresh_cgroup
printf 'DEVBOX_CPU_LIMIT=yes\nDEVBOX_WORKSPACE_MEMORY_HIGH=lots\n' >"$CONFIG"
ensure
: >"$CONFIG"
assert_eq "0" "$rc" "a mistyped limit setting does not stop ensure-workspace"
assert_ok "  and the CPU line names DEVBOX_CPU_LIMIT" contains "no CPU limit for $SLUG: DEVBOX_CPU_LIMIT is 'yes'" "$err"
assert_ok "  and the memory line names DEVBOX_WORKSPACE_MEMORY_HIGH" \
  contains "no soft memory limit for $SLUG: DEVBOX_WORKSPACE_MEMORY_HIGH 'lots'" "$err"
assert_eq "max 100000" "$(cat "$DIR/cpu.max")" "  and nothing is written on a setting it cannot read"

# ═══ the lane lock and the create lock ═══════════════════════════════════════
#
# The run holds <slug>.lock, as gate-root's `lock` verb does, and calls
# ensure-workspace for that lane. Before the fix this waited forever.
mkdir -p "$LOCKS"
fresh_cgroup
( exec 9>"$LOCKS/$SLUG.lock"; flock 9; sleep 60 ) &
LOCKER=$!
LIVE+=("$LOCKER")
sleep 1
: >"$FAKE_EXISTS"; : >"$DOCKER_LOG"
rc=0
timeout 30 env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" bash "$RUNNER" ensure-workspace "$SLUG" "$MID" >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "ensure-workspace completes while its run holds the lane's lock"
kill "$LOCKER" 2>/dev/null; wait "$LOCKER" 2>/dev/null

# gc keeps off a workspace ensure-workspace is creating, whichever lock a caller
# took first.
( exec 9>"$LOCKS/$SLUG.create"; flock 9; sleep 60 ) &
LOCKER=$!
LIVE+=("$LOCKER")
sleep 1
printf '%s\nws-laptop-app-other-d4e5f6\n' "$WS" >"$FAKE_EXISTS"
runner gc "$MID" laptop-app-other-d4e5f6
assert_ok "gc skips a workspace whose create lock is held" \
  contains "skipping $WS: ensure-workspace is creating it" "$out"
assert_fail "  and removes nothing of it" grep -q "^rm -f $WS" "$DOCKER_LOG"
kill "$LOCKER" 2>/dev/null; wait "$LOCKER" 2>/dev/null

# ═══ reconcile restores the limits (check 6) ═════════════════════════════════
#
# R16: a dead holder's raised limit, and a container docker re-created after a
# reboot with no memory.high.
printf '%s\n' "$WS" >"$FAKE_EXISTS"
raised() {
  fresh_cgroup
  printf '800000 100000\n' >"$DIR/cpu.max"
  printf '800\n' >"$DIR/cpu.weight"
}
raised
runner reconcile
assert_eq "1" "$rc" "reconcile reports a raised CPU limit no grant names"
assert_ok "  naming the workspace and the value" \
  contains "limits    $WS: cpu.max reads '800000 100000' and no grant names it, above the idle limit of 1 core(s)" "$out"
assert_ok "  and a memory.high that differs" contains "limits    $WS: memory.high reads 'max', and this host sets $HIGH_16G" "$out"
assert_eq "800000 100000" "$(cat "$DIR/cpu.max")" "  and, reporting only, writes nothing"

runner reconcile --restore-limits
assert_eq "0" "$rc" "reconcile --restore-limits writes both back, and a limit it wrote is not a finding"
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "the idle CPU limit is back"
assert_eq "100" "$(cat "$DIR/cpu.weight")" "  with the idle weight"
assert_eq "$HIGH_16G" "$(cat "$DIR/memory.high")" "and memory.high is back"
assert_ok "  and the report says it restored them" contains "restored" "$out"
runner reconcile --restore-limits
assert_fail "a pass over limits that agree writes nothing" contains "limits    $WS" "$out"

raised
runner reconcile --reclaim
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "--reclaim restores the limits too"

# A live grant naming the workspace keeps its raised limit.
bash -c 'sleep 300; :' _ "$WS" </dev/null >/dev/null 2>&1 &
H=$!
LIVE+=("$H")
sleep 1
h_st="$(sed 's/.*) //' "/proc/$H/stat" | awk '{print $20}')"
printf '8\n' >"$POOL/grants/$H"
printf '%s %s %s\nmax-seconds 3600\ncontainer %s\ngo %s\n' "$h_st" "$(date +%s)" "$SLUG" "$WS" "$(date +%s)" >"$POOL/meta/$H"
raised
runner reconcile --restore-limits
assert_eq "800000 100000" "$(cat "$DIR/cpu.max")" "a workspace a live grant names keeps its granted limit"
assert_eq "$HIGH_16G" "$(cat "$DIR/memory.high")" "  and still gets its memory.high back"
kill "$H" 2>/dev/null; wait "$H" 2>/dev/null
runner reconcile --restore-limits
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "once its holder is dead, the idle limit comes back"
rm -f "$POOL/grants/$H" "$POOL/meta/$H"

# A grant taken after reconcile read the grants, and before check 6 writes:
# the write asks again under the pool lock and leaves the raised limit.
bash -c 'sleep 300; :' _ "$WS" </dev/null >/dev/null 2>&1 &
H=$!
LIVE+=("$H")
sleep 1
h_st="$(sed 's/.*) //' "/proc/$H/stat" | awk '{print $20}')"
raised
ENVS=(FAKE_TOP_HOOK="[ -e '$POOL/grants/$H' ] || { printf '8\n' >'$POOL/grants/$H'; printf '%s %s %s\ncontainer %s\n' '$h_st' \"\$(date +%s)\" '$SLUG' '$WS' >'$POOL/meta/$H'; }")
runner reconcile --restore-limits
ENVS=()
assert_ok "the grant appeared during the pass" test -e "$POOL/grants/$H"
assert_eq "800000 100000" "$(cat "$DIR/cpu.max")" \
  "a grant taken after the grants were read keeps its raised limit: check 6 asks again under the pool lock"
kill "$H" 2>/dev/null; wait "$H" 2>/dev/null
rm -f "$POOL/grants/$H" "$POOL/meta/$H"

# Off leaves every limit at max: a raised limit and an idle one both go to max.
raised
ENVS=(DEVBOX_CPU_LIMIT=0)
runner reconcile --restore-limits
ENVS=()
assert_eq "max 100000" "$(cat "$DIR/cpu.max")" "with DEVBOX_CPU_LIMIT=0 reconcile writes max over a raised limit"
assert_eq "100" "$(cat "$DIR/cpu.weight")" "  with the default weight"
fresh_cgroup
printf '100000 100000\n' >"$DIR/cpu.max"
ENVS=(DEVBOX_CPU_LIMIT=0)
runner reconcile
ENVS=()
assert_ok "reporting only, an idle limit left by a release is named" \
  contains "limits    $WS: cpu.max reads '100000 100000', and DEVBOX_CPU_LIMIT=0 leaves every limit at max" "$out"
ENVS=(DEVBOX_CPU_LIMIT=0)
runner reconcile --restore-limits
ENVS=()
assert_eq "max 100000" "$(cat "$DIR/cpu.max")" "  and --restore-limits writes max over it"
runner reconcile --restore-limits
assert_eq "100000 100000" "$(cat "$DIR/cpu.max")" "with the limit on again, the idle limit comes back"

rm -rf "$CG"; mkdir -p "$CG"
runner reconcile --restore-limits
assert_eq "0" "$rc" "a workspace with no cgroup directory is not a finding"
assert_ok "  and is counted as not checked" \
  contains "not checked: 1 workspace(s) with no cgroup v2 directory under $CG" "$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
