#!/bin/bash
# The workspace's own Redis: that there is one per workspace, and that it is
# started with the four settings that make it safe to run beside two others.
#
# Postgres is one shared instance and the runner hands each workspace a role and
# a database out of it. Redis has no such boundary to hand out, and a shared one
# would be a second service to own: a container, a config key, a ceiling to
# arbitrate, a collector, and one tuning every project on the host then agrees
# on. So each workspace runs its own, and these cases hold the settings that
# make it safe to run three of them at once.
#
# The settings are read from the shipped source rather than driven, and that is
# a limit worth stating. What these cases hold is every DECISION the block
# encodes, and each one below is a setting whose loss is silent: an evicting
# policy drops jobs with nothing raised, a missing bind address publishes the
# server to the devbox network, and a launch that printed to stdout would
# corrupt the DSN ensure-workspace exists to return.
#
# The move out of swap is driven, on the harness of
# tests/test-workspace-limits.sh: a fake docker first on PATH, the cgroup tree
# and the /proc/<pid>/cmdline files as fixtures under one mktemp -d, and the
# runner as a copy whose host paths point there. MEASURED: one GET took 600 ms
# inside a workspace server whose pages sat in swap, and failed its test on the
# client's 500 ms timeout.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
RUNNER="$REPO/server/bin/devbox-runner"
FEATURES="$REPO/server/workspace/features"

contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# The block, from its guard to the `fi` that closes it, with comment lines
# dropped. Prose naming a policy must never satisfy a case below: this file's
# own subject is what the runner RUNS.
block="$(awk '
  /^  if docker exec .*command -v redis-server/ { inside = 1 }
  inside && $0 !~ /^[[:space:]]*#/ { print }
  inside && /^  fi$/ { exit }
' "$RUNNER")"

assert_ok "the runner carries a redis launch block" test -n "$block"

# ── it starts one only where the image carries one ───────────────────────────
#
# DEVBOX_FEATURES is the deployment's list, so a host that never asked for redis
# still has to bring a workspace up. The client refuses the gate of a project
# whose DEVBOX_REQUIRES names redis-server long before this point, so the guard
# costs a deployment nothing and hides nothing.
assert_ok "the launch is guarded on the binary the image may not carry" \
  contains 'command -v redis-server' "$block"

# THROUGH A SHELL, and this is the case that shipped broken. `command` is a
# shell builtin and `docker exec` runs a binary with no shell of its own, so
# `docker exec <c> command -v redis-server` exits 127 with "executable file not
# found" on an image that carries the binary. MEASURED once: the guard was false
# on every call and a freshly recreated workspace holding /usr/bin/redis-server
# started no server. A guard that can only ever be false is a feature that is
# never reached, and nothing else here could see it.
assert_ok "and that check runs through a shell, because command is a builtin" \
  contains "sh -c 'command -v redis-server'" "$block"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_fail "never as a direct exec, which exits 127 whatever the image carries" \
  contains 'exec "$container" command -v' "$block"

# ── the liveness guard ───────────────────────────────────────────────────────
#
# pgrep -x, matching the process NAME exactly, and two separate execs. The socat
# guard above it records what one `bash -c` costs: the wrapper shell's own argv
# carries the pattern, pgrep -f matches the wrapper itself, the guard reports
# "already running" on the first call and the server never starts at all.
assert_ok "the liveness guard matches the process name exactly" \
  contains 'pgrep -x redis-server' "$block"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the server is launched detached, by docker exec -d" \
  contains 'docker exec -d "$container" redis-server' "$block"
assert_fail "and the pgrep guard takes no wrapper shell, whose argv it would match" \
  contains 'sh -c' "$(printf '%s\n' "$block" | grep pgrep)"

# ── the four settings ────────────────────────────────────────────────────────
#
# noeviction is the load-bearing one. Under any allkeys-* policy the keys Redis
# drops to stay under maxmemory are JOBS, and neither Redis nor a client raises
# when it happens; a project's preflight may treat any other policy as fatal, so
# a workspace that started one would fail a gate that should pass.
assert_ok "the policy is noeviction, so a full server refuses a write" \
  contains '--maxmemory-policy noeviction' "$block"
assert_fail "and no evicting policy appears in the block at all" \
  contains 'allkeys' "$block"

# A ceiling, because the workspace's cgroup cap is enforced by the OOM killer
# and a gate killed there arrives with no name on it.
assert_ok "a memory ceiling bounds a runaway suite to a write that errors" \
  contains '--maxmemory 1gb' "$block"

# Persistence off, both ways. The queue dies with the run, and the only thing an
# RDB or an AOF could write to is the workspace volume gc later reclaims.
assert_ok "snapshotting is off" contains "--save ''" "$block"
assert_ok "and the append-only file with it" contains '--appendonly no' "$block"

# ── it stays inside the workspace ────────────────────────────────────────────
#
# The container is on the devbox network with every other workspace and the
# shared Postgres. A server bound to 0.0.0.0 there is reachable by the other two
# gates, which is the isolation this whole design exists to keep.
assert_ok "the server binds the loopback address" contains '--bind 127.0.0.1' "$block"
assert_fail "and never the wildcard, which the devbox network would carry" \
  contains '0.0.0.0' "$block"

# ── stdout belongs to the DSN ────────────────────────────────────────────────
#
# ensure-workspace's stdout is a contract: devbox-verify captures it verbatim as
# a Postgres connection string. Every other write in that function goes to
# stderr for this reason, and a launch that printed one line would corrupt the
# value on a workspace's first call.
assert_ok "the launch writes to stderr, so the DSN on stdout stays alone" \
  contains '>&2' "$block"

# ── the feature is whole ─────────────────────────────────────────────────────
#
# test-workspace-image.sh proves every fragment has a probe beside it. What is
# redis-specific is WHICH binaries that probe names: redis-cli comes from
# redis-tools, a second package, so the rule base.probe states does not cover it.
assert_ok "the probe names the server" \
  contains "redis-server" "$(grep -v '^#' "$FEATURES/redis.probe")"
assert_ok "and the client, which arrives from a package of its own" \
  contains "redis-cli" "$(grep -v '^#' "$FEATURES/redis.probe")"
assert_ok "the fragment installs the server package" \
  contains "redis-server" "$(grep -v '^#' "$FEATURES/redis.Dockerfile")"

# The fragment renders, in place, with the manifest it ships beside. A feature
# that cannot be rendered is a feature no deployment can ask for.
rendered="$(bash "$REPO/server/workspace/render.sh" "$FEATURES" \
  "$REPO/server/workspace/Dockerfile.base" redis 2>/dev/null)"
assert_ok "render.sh renders an image that carries the redis feature" \
  contains "apt-get install -y redis-server" "$rendered"

# ── the latency monitor, in both start lines ─────────────────────────────────
#
# The runner starts the server, and the client's services hook starts one where
# none runs. SLOWLOG times a command alone; the latency monitor names the class
# of the next stall, so both lines carry it or a restarted server records none.
assert_ok "the runner's start line turns the latency monitor on at 100 ms" \
  contains '--latency-monitor-threshold 100' "$block"
hook_line="$(awk '
  /^[[:space:]]*redis-server --bind 127.0.0.1 --port 6379/ { inside = 1 }
  inside { print }
  inside && !/\\$/ { exit }
' "$REPO/client/libexec/devbox-services")"
assert_ok "the services hook has its own start line" contains "--daemonize yes" "$hook_line"
assert_ok "  and it turns the latency monitor on at 100 ms too" \
  contains '--latency-monitor-threshold 100' "$hook_line"

# ═══ the move out of swap, driven ════════════════════════════════════════════
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
FAKE="$TMP/fake"
CONFIG="$TMP/etc-config"
CG="$TMP/cgroup"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$TMP/locks" "$TMP/proc"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
: >"$CONFIG"
# The dollar expressions are literal shell source the sed matches.
# shellcheck disable=SC2016
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$TMP/locks#g" \
    -e "s#/run/devbox-dsn#$TMP/dsn#g" -e "s#/run/devbox-env#$TMP/env#g" \
    -e "s#/sys/fs/cgroup#$CG#g" -e 's#"/proc/$p/cmdline"#"'"$TMP"'/proc/$p/cmdline"#g' \
    "$RUNNER" >"$FAKE/server/bin/devbox-runner"
COPY="$FAKE/server/bin/devbox-runner"
assert_fail "the copy reads no real /etc/devbox/config" grep -q "/etc/devbox/config" "$COPY"
assert_fail "and no real cgroup" grep -q "/sys/fs/cgroup" "$COPY"
assert_ok "and reads each process title from the fixture" grep -qF "\"$TMP/proc/\$p/cmdline\"" "$COPY"

SLUG=laptop-app-main-a1b2c3
WS="ws-$SLUG"
MID=0123456789abcdef
ID="$(printf 'a%.0s' {1..64})"
DIR="$CG/system.slice/docker-$ID.scope"
LEAF="$DIR/devbox-redis"
REDIS_PID=4321

# The fake docker. The workspace exists and root owns its /etc/passwd, so
# nothing is created. The image carries redis-server, `pgrep` answers
# FAKE_RUNNING (0 runs, 1 does not), and the forward's inspect gets no answer,
# so the forward keeps socat and warns, which tests/test-workspace-forward.sh
# asserts.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  "inspect -f {{.Id}} $WS") printf '%s\n' "$FAKE_ID"; exit 0 ;;
  "inspect -f "*) exit 1 ;;
  "exec $WS pgrep -x redis-server") exit "${FAKE_RUNNING:-0}" ;;
  "exec $WS stat -c %u /etc/passwd") printf '0\n'; exit 0 ;;
  "exec -i "*) cat >/dev/null; exit 0 ;;
esac
exit 0
STUB
# The fake sleep counts its calls, and on the first one the server that
# `docker exec -d` started appears in init.scope when FAKE_APPEAR is set: the
# retitle that lands after the exec returned.
cat >"$TMP/bin/sleep" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$SLEEP_LOG"
if [ -n "${FAKE_APPEAR-}" ] && [ "$(wc -l <"$SLEEP_LOG")" -eq 1 ]; then
  printf '%s\n' "$FAKE_APPEAR" >>"$INIT_PROCS"
fi
exit 0
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/sleep"
export DOCKER_LOG="$TMP/docker.log" SLEEP_LOG="$TMP/sleep.log" FAKE_ID="$ID" WS \
  INIT_PROCS="$DIR/init.scope/cgroup.procs"

# Process titles. 4321 is the workspace's server, 4400 a server a gate started
# on another port, 100 the container's CMD, 5555 a server in a container the
# workspace's own dockerd runs.
title() { mkdir -p "$TMP/proc/$1"; printf '%s\0' "$2" >"$TMP/proc/$1/cmdline"; }
title 100 'bash'
title "$REDIS_PID" 'redis-server 127.0.0.1:6379'
title 4400 'redis-server 127.0.0.1:6390'
title 5555 'redis-server 127.0.0.1:6379'

# The sysbox-runc layout: no process at the container cgroup's root, every one
# in the leaf init.scope, memory enabled for children, and the inner dockerd's
# containers deeper down.
leaf_layout() {
  rm -rf "$CG"
  mkdir -p "$DIR/init.scope" "$DIR/docker/inner"
  printf 'cpu io memory pids\n' >"$DIR/cgroup.subtree_control"
  : >"$DIR/cgroup.procs"
  printf '%s\n' 100 "$@" >"$INIT_PROCS"
  printf '5555\n' >"$DIR/docker/inner/cgroup.procs"
}

out=""; err=""; rc=0
ensure() {
  : >"$DOCKER_LOG"; : >"$SLEEP_LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$TMP/pool" \
    bash "$COPY" ensure-workspace "$SLUG" "$MID" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
}
swap_lines() { printf '%s\n' "$err" | grep -c 'stays where the kernel may swap it out' || :; }
swap_warned() {
  printf '%s\n' "$err" | grep -q "^devbox-runner: warning: the redis-server of $WS stays where the kernel may swap it out: .*$1"
}
dsn_only() { [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] && contains postgresql "$out"; }

# ── the leaf layout: the server moves, with swap off ─────────────────────────
leaf_layout 4400 "$REDIS_PID"
ensure
assert_eq "0" "$rc" "the leaf layout: ensure-workspace completes"
assert_ok "  and stdout carries the DSN alone" dsn_only
assert_eq "0" "$(swap_lines)" "  and says nothing about redis on stderr"
assert_eq "0" "$(cat "$LEAF/memory.swap.max" 2>/dev/null)" "  the leaf devbox-redis gets memory.swap.max 0"
assert_eq "$REDIS_PID" "$(cat "$LEAF/cgroup.procs" 2>/dev/null)" \
  "  and takes the pid titled redis-server 127.0.0.1:6379, not the gate's server on 6390"
assert_eq "" "$(cat "$SLEEP_LOG")" "  a running server is found at once, with no wait"
assert_fail "  and no second server is started" grep -q "^exec -d $WS redis-server" "$DOCKER_LOG"

# ── a second ensure-workspace: already moved ─────────────────────────────────
# The leaf lists one more pid than the server, so a write of the pid, which
# replaces a fixture file, would show. swap.max is reset, and is written again.
leaf_layout 4400
mkdir -p "$LEAF"
printf '%s\n7777\n' "$REDIS_PID" >"$LEAF/cgroup.procs"
printf 'max\n' >"$LEAF/memory.swap.max"
ensure
assert_eq "0" "$rc" "already moved: ensure-workspace completes"
assert_eq "0" "$(swap_lines)" "  and says nothing about redis"
assert_eq "$(printf '%s\n7777' "$REDIS_PID")" "$(cat "$LEAF/cgroup.procs")" "  the pid is not written again"
assert_eq "0" "$(cat "$LEAF/memory.swap.max")" "  and memory.swap.max is written back to 0"

# ── a server that appears after `docker exec -d` returned ────────────────────
leaf_layout
FAKE_RUNNING=1 FAKE_APPEAR="$REDIS_PID" ensure
assert_eq "0" "$rc" "a server started by this call: ensure-workspace completes"
assert_ok "  the start line carries the latency monitor" \
  grep -q "^exec -d $WS redis-server .*--latency-monitor-threshold 100" "$DOCKER_LOG"
assert_eq "0.5" "$(cat "$SLEEP_LOG")" "  the runner waited half a second, once, for it"
assert_eq "$REDIS_PID" "$(cat "$LEAF/cgroup.procs" 2>/dev/null)" "  and then moved it"
assert_eq "0" "$(swap_lines)" "  with nothing said"

# ── no server appears ────────────────────────────────────────────────────────
leaf_layout 4400
FAKE_RUNNING=1 ensure
assert_eq "0" "$rc" "no server appears: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with one warning naming the title it looked for" \
  swap_warned "no process titled 'redis-server 127.0.0.1:6379' appeared in .* within 5 s"
assert_eq "1" "$(swap_lines)" "  and one only"
assert_eq "9" "$(wc -l <"$SLEEP_LOG" | tr -d ' ')" "  after nine waits of half a second"
assert_fail "  the server in the inner dockerd's container is never taken, and no leaf is made" \
  test -e "$LEAF"

# ── the plain runc layout ────────────────────────────────────────────────────
rm -rf "$CG"
mkdir -p "$DIR"
: >"$DIR/cgroup.subtree_control"
printf '100\n%s\n' "$REDIS_PID" >"$DIR/cgroup.procs"
ensure
assert_eq "0" "$rc" "the runc layout: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with one warning naming the missing memory controller" \
  swap_warned "cgroup.subtree_control enables no memory controller for a child cgroup, the layout of plain runc"
assert_eq "1" "$(swap_lines)" "  and one only"
assert_fail "  no leaf is made" test -e "$LEAF"
assert_eq "$(printf '100\n%s' "$REDIS_PID")" "$(cat "$DIR/cgroup.procs")" "  and the server stays where it was"
assert_eq "" "$(cat "$SLEEP_LOG")" "  with no wait"

# ── a container with no cgroup directory ─────────────────────────────────────
rm -rf "$CG"
ensure
assert_eq "0" "$rc" "no cgroup directory: ensure-workspace still completes"
assert_ok "  with one warning naming where it looked" swap_warned "no cgroup v2 directory for $WS under $CG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
