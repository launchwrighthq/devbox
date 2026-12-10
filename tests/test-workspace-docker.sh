#!/bin/bash
# The docker feature on the HOST side: the runtime flag and the second volume
# devbox-runner gives a workspace, the collectors that remove that volume, and
# server/install.sh's sysbox-ce step. tests/test-workspace-features.sh holds the
# image side, and tests/test-reconcile.sh holds dockerd and containerd as
# furniture.
#
# The design rejects the host's docker socket, which gives every workspace
# root on the host, and --privileged. A workspace's own dockerd therefore runs
# under sysbox-runc, which only a host with sysbox-ce installed has. So two
# properties carry the whole design, and both are driven here: a host whose
# feature list names no docker starts every workspace exactly as before, and a
# host that cannot run Sysbox is refused before install.sh changes anything.
#
# Hermetic. docker, ssh, scp, sleep, df and every program the sysbox-ce script
# runs on the host are stubs first on PATH. The runner is driven as a copy with
# its absolute host paths moved into one mktemp -d, on
# tests/test-workspace-memory.sh's rule.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/locks"
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ devbox-runner ═══════════════════════════════════════════════════════════
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
CONFIG="$TMP/etc-config"
LOCKS="$TMP/locks"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
  -e "s#/run/devbox-rescue-continue#$TMP/rescue-continue#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the copy under test reads no real /etc/devbox/config" grep -q "/etc/devbox/config" "$RUNNER"
assert_fail "and takes no real lock" grep -q "/run/devbox-locks" "$RUNNER"

# The fake docker logs every call and answers from FAKE_* variables:
#   FAKE_EXISTS        0 when ws-* already exists (plain `inspect`)
#   FAKE_RUNTIME       what `inspect -f {{.HostConfig.Runtime}}` prints
#   FAKE_HAS_SCRIPT    the exit of `exec <c> test -x .../devbox-dockerd`
#   FAKE_CIMG          what `inspect -f {{.Image}} <c>` prints, the container's image id
#   FAKE_IMG_ID        what `image inspect -f {{.Id}} <image>` prints, $IMAGE's id
#   FAKE_DOCKERD_UP    the exit of `exec <c> pgrep -x dockerd`
#   FAKE_INFO_RC       the exit of `exec <c> docker info`
#   FAKE_VOLUMES       the volumes `volume inspect <name>` finds
#   FAKE_PS            what `ps -a` lists, one name per line
#   FAKE_PASSWD_UID    what `exec <c> stat -c %u /etc/passwd` prints, 0 when unset
#   FAKE_STAT_RC       the exit of that exec
#   FAKE_RUNNING       what `inspect -f {{.State.Running}}` prints, true when unset
#   FAKE_RM_RC         the exit of `rm -f <c>`
# `exec -i` reads stdin, the way the real psql does. The runner pipes its role SQL
# into it under pipefail, so a fake that exits unread made printf hit a broken pipe
# whenever the fake won the race, and the run failed as a rolled-back role
# transaction on a loaded machine only.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  "exec -i "*) cat >/dev/null; exit 0 ;;
  "exec "*" stat -c %u /etc/passwd") printf '%s\n' "${FAKE_PASSWD_UID-0}"; exit "${FAKE_STAT_RC:-0}" ;;
  "inspect -f {{.State.Running}} "*) printf '%s\n' "${FAKE_RUNNING-true}"; exit 0 ;;
  "rm -f "*) exit "${FAKE_RM_RC:-0}" ;;
  "inspect -f {{.HostConfig.Runtime}} "*) printf '%s\n' "${FAKE_RUNTIME-}"; exit 0 ;;
  "inspect -f {{.Id}} "*) exit 1 ;;
  "inspect -f {{.Image}} "*) printf '%s\n' "${FAKE_CIMG-}"; exit 0 ;;
  "image inspect -f {{.Id}} "*) printf '%s\n' "${FAKE_IMG_ID-}"; exit 0 ;;
  "inspect "*) exit "${FAKE_EXISTS:-1}" ;;
  "exec "*" test -x /usr/local/sbin/devbox-dockerd") exit "${FAKE_HAS_SCRIPT:-0}" ;;
  "exec "*" pgrep -x dockerd") exit "${FAKE_DOCKERD_UP:-0}" ;;
  "exec "*" docker info") exit "${FAKE_INFO_RC:-0}" ;;
  "exec "*" pgrep "*) exit 0 ;;
  "volume inspect -f "*) exit 1 ;;
  "volume inspect "*)
    case " ${FAKE_VOLUMES-} " in *" ${!#} "*) exit 0 ;; esac
    exit 1 ;;
  "volume ls"*) printf '%s' "${FAKE_VOLUME_LS-}"; exit 0 ;;
  "ps -a"*) printf '%s' "${FAKE_PS-}"; exit 0 ;;
esac
exit 0
STUB
# The runner's 30-second wait for dockerd sleeps a second a round. A stub sleep
# keeps the case where dockerd never answers from costing this file 30 seconds.
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/docker" "$TMP/bin/sleep"
export DOCKER_LOG="$TMP/docker.log"

SLUG="laptop-dockfeat-main-a1b2c3"
MACHINE_ID="0123456789abcdef0123456789abcdef"
run_out=""; run_err=""; run_rc=0
run_runner() {
  : >"$DOCKER_LOG"
  run_out="$(env PATH="$TMP/bin:$PATH" bash "$RUNNER" "$@" 2>"$TMP/run.err")"
  run_rc=$?
  run_err="$(cat "$TMP/run.err")"
  return 0
}
created_with() { grep '^run -d' "$DOCKER_LOG" | head -1; }
logged() { grep -qxF -- "$1" "$DOCKER_LOG"; }

# ── a host whose feature list names no docker ────────────────────────────────
#
# Exactly the workspace it created before the feature existed. A host without
# sysbox-ce has no sysbox-runc runtime, and a flag that leaked here would make
# every `docker run` on it fail.
printf 'DEVBOX_FEATURES="node redis"\n' >"$CONFIG"
FAKE_EXISTS=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes on a host without the docker feature"
assert_ok "and creates the workspace" test -n "$(created_with)"
assert_fail "with no runtime flag" contains "--runtime" "$(created_with)"
assert_fail "and no docker volume" contains "ws-$SLUG-docker" "$(created_with)"
assert_fail "and never asks the workspace about a dockerd" grep -q 'devbox-dockerd\|pgrep -x dockerd' "$DOCKER_LOG"

# A feature whose NAME contains docker is not the docker feature.
printf 'DEVBOX_FEATURES="docker-lint node"\n' >"$CONFIG"
FAKE_EXISTS=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_fail "a feature named docker-lint is not the docker feature" contains "--runtime" "$(created_with)"

# ── a host whose feature list names docker ───────────────────────────────────
printf 'DEVBOX_FEATURES="node redis docker"\n' >"$CONFIG"
FAKE_EXISTS=1 FAKE_RUNTIME=sysbox-runc run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes on a host with the docker feature"
assert_ok "the new workspace starts under sysbox-runc" contains "--runtime=sysbox-runc" "$(created_with)"
assert_ok "with its own volume at /var/lib/docker, named for its slug" \
  contains "-v ws-$SLUG-docker:/var/lib/docker" "$(created_with)"
assert_ok "beside the home volume it always had" contains "-v ws-$SLUG-home:/home/dev" "$(created_with)"
assert_ok "and the runner waits for the daemon to answer" logged "exec ws-$SLUG docker info"
assert_eq "1" "$(printf '%s\n' "$run_out" | wc -l | tr -d ' ')" \
  "stdout still carries exactly one line, which devbox-verify reads as the DSN"
assert_ok "and that line is the DSN" contains "postgresql" "$run_out"
# ensure-workspace writes the idle CPU limit and memory.high into the container
# it created, and this docker stub gives no container id, so each limit names
# its own line. Those two lines are the limit's business, asserted in
# tests/test-workspace-limits.sh; this case is about dockerd. With no pid the
# kernel forward keeps the socat forwarders and says so on one line, which
# tests/test-workspace-forward.sh asserts, and the redis-server stays where it
# is with one line, which tests/test-workspace-redis.sh asserts.
assert_eq "" "$(printf '%s\n' "$run_err" | sed -e '/^devbox-runner: no \(CPU\|soft memory\) limit for /d' \
    -e '/ keeps its socat forwarders, with no kernel forward: /d' \
    -e '/^devbox-runner: warning: the redis-server of .* stays where the kernel may swap it out: /d')" \
  "a healthy dockerd adds no line to stderr"

# A daemon that died since the workspace started is started again, through the
# same script the entry point runs, so it gets the argv reconcile expects.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_DOCKERD_UP=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes when dockerd had died"
assert_ok "and starts it again, detached" logged "exec -d ws-$SLUG /usr/local/sbin/devbox-dockerd"
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_DOCKERD_UP=0 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_fail "a running dockerd is never started twice" grep -q 'exec -d .*devbox-dockerd' "$DOCKER_LOG"

# Each miss is a warning and never an exit, because every workspace on the host
# passes through this block and most projects never run docker.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_INFO_RC=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "a dockerd that never answers does not fail ensure-workspace"
assert_ok "it warns, naming the 30 seconds and the log" contains "did not answer within 30s" "$run_err"
assert_ok "and the DSN is still printed" contains "postgresql" "$run_out"
assert_eq "30" "$(grep -c "^exec ws-$SLUG docker info$" "$DOCKER_LOG")" "after asking 30 times"

FAKE_EXISTS=0 FAKE_RUNTIME=runc run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "a workspace created before the feature still comes up"
assert_ok "and the warning says it runs under runc and how to re-create it" \
  contains "runs under 'runc', not sysbox-runc" "$run_err"
assert_ok "naming the container to remove" contains "docker rm -f ws-$SLUG" "$run_err"
assert_fail "and no dockerd is started in it" grep -q 'exec -d .*devbox-dockerd' "$DOCKER_LOG"

# The case every live workspace is in after the first deploy with the feature:
# the deploy rebuilt $IMAGE WITH docker, and the container still runs the image
# it was created from, under runc. The warning blamed $IMAGE and named no fix.
FAKE_EXISTS=0 FAKE_HAS_SCRIPT=1 FAKE_RUNTIME=runc FAKE_CIMG=sha256:old FAKE_IMG_ID=sha256:new \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "a workspace from an image older than the configured one still comes up"
assert_ok "and the warning says it was created from an older image" \
  contains "ws-$SLUG was created from an older image than" "$run_err"
assert_ok "naming the container to remove" contains "docker rm -f ws-$SLUG" "$run_err"
assert_fail "and never blames the image the deploy just rebuilt" \
  contains "was built without the docker feature" "$run_err"

FAKE_EXISTS=0 FAKE_HAS_SCRIPT=1 FAKE_CIMG=sha256:same FAKE_IMG_ID=sha256:same \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "a workspace whose image lacks the feature still comes up"
assert_ok "and the warning says the image was built without it" \
  contains "was built without the docker feature" "$run_err"
assert_fail "and asks for no container removal, which would not help" contains "docker rm -f" "$run_err"

FAKE_EXISTS=0 FAKE_HAS_SCRIPT=1 FAKE_CIMG="" FAKE_IMG_ID="" run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "a workspace whose image docker will not name still comes up"
assert_ok "and the warning says the image could not be compared" \
  contains "docker would not say which image it runs" "$run_err"
assert_fail "and claims neither cause" contains "was built without the docker feature" "$run_err"

# ── a workspace the reboot broke is created again ────────────────────────────
#
# MEASURED: after a host reboot, docker restarted the existing sysbox-runc
# workspaces, and in most of them /etc/passwd and /etc/sudo.conf belonged to
# uid 65534 inside. sudo refused to run, so every `cgroup=nested` step failed
# in 0 seconds, until the container was removed and created again over its home
# volume. ensure-workspace now does that removal itself, and the four cases
# below hold which containers it touches.
line_of() { grep -nxF -- "$1" "$DOCKER_LOG" | head -1 | cut -d: -f1; }
removed_before_created() {
  local rm_at run_at
  rm_at="$(line_of "rm -f ws-$SLUG")"
  run_at="$(grep -n '^run -d' "$DOCKER_LOG" | head -1 | cut -d: -f1)"
  [ -n "$rm_at" ] && [ -n "$run_at" ] && [ "$rm_at" -lt "$run_at" ]
}
printf 'DEVBOX_FEATURES="node redis docker"\n' >"$CONFIG"

# A sound workspace is reused, and asked one question.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_PASSWD_UID=0 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace reuses a running workspace whose root owns /etc/passwd"
assert_eq "1" "$(grep -cxF "exec ws-$SLUG stat -c %u /etc/passwd" "$DOCKER_LOG")" \
  "after one docker exec of stat"
assert_fail "and never removes it" logged "rm -f ws-$SLUG"
assert_eq "" "$(created_with)" "and never creates it again"
assert_fail "and prints no broken-workspace warning" contains "is broken" "$run_err"

# The incident: the owner is nobody, uid 65534.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_PASSWD_UID=65534 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes over a workspace whose /etc/passwd root does not own"
assert_ok "the warning names the container and the uid it found" \
  contains "devbox-runner: warning: ws-$SLUG is broken: root inside it does not own /etc/passwd, which stat reports as uid '65534'" "$run_err"
assert_ok "and says it is created again with its volumes kept" \
  contains "It is removed and created again from devbox-workspace-base:latest; its volumes, with the checkout, stay." "$run_err"
assert_ok "the container is removed, then created" removed_before_created
assert_ok "over the same home volume" contains "-v ws-$SLUG-home:/home/dev" "$(created_with)"
assert_ok "and the same docker volume, under sysbox-runc" \
  contains "--runtime=sysbox-runc -v ws-$SLUG-docker:/var/lib/docker" "$(created_with)"
assert_fail "no volume is removed" grep -q '^volume rm' "$DOCKER_LOG"
assert_eq "1" "$(printf '%s\n' "$run_out" | wc -l | tr -d ' ')" \
  "stdout still carries exactly one line"
assert_ok "and that line is the DSN" contains "postgresql" "$run_out"

# A stopped container: the exec fails, and the inspect after it names why.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_STAT_RC=1 FAKE_RUNNING=false \
  FAKE_PASSWD_UID="Error response from daemon: container is not running" \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes over a stopped workspace"
assert_ok "the warning says it is not running" \
  contains "devbox-runner: warning: ws-$SLUG is broken: it is not running." "$run_err"
assert_ok "and it is removed, then created" removed_before_created

# A running container that refuses the exec is no workspace a gate can use.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_STAT_RC=126 FAKE_RUNNING=true \
  FAKE_PASSWD_UID="OCI runtime exec failed" run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace completes over a running workspace that refuses an exec"
assert_ok "the warning quotes docker's answer" \
  contains "it is running and refused 'docker exec stat' (OCI runtime exec failed)" "$run_err"
assert_ok "and it is removed, then created" removed_before_created

# A missing container takes the create path, with no question and no warning.
FAKE_EXISTS=1 FAKE_RUNTIME=sysbox-runc run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace creates a missing workspace"
assert_ok "with docker run" test -n "$(created_with)"
assert_fail "without asking it about /etc/passwd" grep -q 'stat -c %u /etc/passwd' "$DOCKER_LOG"
assert_fail "without removing anything" grep -q '^rm -f' "$DOCKER_LOG"
assert_fail "and with no broken-workspace warning" contains "is broken" "$run_err"

# A removal docker refuses ends the call, and never creates over the old one.
FAKE_EXISTS=0 FAKE_RUNTIME=sysbox-runc FAKE_PASSWD_UID=65534 FAKE_RM_RC=1 \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "1" "$run_rc" "a broken workspace docker will not remove fails ensure-workspace"
assert_ok "the line names the container to remove by hand" \
  contains "docker could not remove the broken ws-$SLUG" "$run_err"
assert_eq "" "$(created_with)" "and nothing is created"
assert_eq "" "$run_out" "and no DSN is printed"

# ── gc removes the docker volume with the workspace ──────────────────────────
#
# The inner images live in ws-<slug>-docker, so a gc that removed only the home
# volume would leave the larger of the two behind for good.
GONE="laptop-dockfeat-gone-d4e5f6"
KEEP="laptop-dockfeat-keep-a7b8c9"
FAKE_PS="ws-$GONE"$'\n'"ws-$KEEP"$'\n' FAKE_VOLUMES="ws-$GONE-docker ws-$KEEP-docker" \
  run_runner gc "$MACHINE_ID" "$KEEP"
assert_eq "0" "$run_rc" "gc completes"
assert_ok "gc removes the docker volume of the workspace it removes" logged "volume rm ws-$GONE-docker"
assert_ok "beside its home volume" logged "volume rm ws-$GONE-home"
assert_fail "and never the docker volume of a workspace it keeps" grep -q "volume rm ws-$KEEP" "$DOCKER_LOG"
FAKE_PS="ws-$GONE"$'\n'"ws-$KEEP"$'\n' FAKE_VOLUMES="" run_runner gc "$MACHINE_ID" "$KEEP"
assert_eq "0" "$run_rc" "gc completes for a workspace that never had a docker volume"
assert_fail "and asks docker to remove no docker volume it does not have" \
  grep -q "volume rm ws-$GONE-docker" "$DOCKER_LOG"

# ── gc-volumes removes an orphaned docker volume ─────────────────────────────
#
# A container removed by a path gc did not drive leaves both volumes behind.
# The age floor applies to the docker volume exactly as to the home one.
OLD_TIME="$(date -u -d '@'"$(( $(date +%s) - 100 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
NEW_TIME="$(date -u -d '@'"$(( $(date +%s) - 2 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "volume ls") printf '%s\n' ws-old-docker ws-old-home ws-young-docker ws-dockerish-cache; exit 0 ;;
  "volume inspect")
    case "${!#}" in
      ws-young-docker) printf '%s\n' "$NEW_TIME" ;;
      *) printf '%s\n' "$OLD_TIME" ;;
    esac
    exit 0 ;;
  "container inspect") exit 1 ;;
esac
printf '%s\n' "$*" >>"$DOCKER_LOG"
exit 0
STUB
chmod +x "$TMP/bin/docker"
OLD_TIME="$OLD_TIME" NEW_TIME="$NEW_TIME" run_runner gc-volumes
assert_eq "0" "$run_rc" "gc-volumes completes"
assert_ok "gc-volumes removes an orphaned docker volume past the floor" logged "volume rm ws-old-docker"
assert_ok "and the home volume beside it" logged "volume rm ws-old-home"
assert_fail "and keeps a docker volume under the floor" grep -q "volume rm ws-young-docker" "$DOCKER_LOG"
assert_fail "and never a volume ensure-workspace did not name" grep -q "volume rm ws-dockerish-cache" "$DOCKER_LOG"
assert_ok "and counts both in its summary" contains "gc-volumes: removed 2" "$run_out"

# ── gc-rescue frees the docker volume of the workspace it evicts ─────────────
#
# Tier 2 ranks live workspaces by their home volume. An eviction that removed
# only that one left the inner images on the full disk the pass exists to free.
# Two live workspaces and DEVBOX_RESCUE_KEEP_RECENT=1, so exactly the older one
# is evicted; the disk never reaches the target, so the pass then stops.
mkdir -p "$TMP/dockerroot"
printf 'DEVBOX_RESCUE_KEEP_RECENT=1\n' >"$CONFIG"
cat >"$TMP/bin/df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 95000000 5000000 95%% /\n'
STUB
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  "info -f "*) printf '%s\n' "$FAKE_DOCKER_ROOT"; exit 0 ;;
  "volume ls -q --filter dangling=true") exit 0 ;;
  "volume ls -q") printf '%s\n' ws-older-home ws-older-docker ws-newer-home ws-newer-docker; exit 0 ;;
  "image ls"*) exit 0 ;;
  "volume inspect -f "*) exit 1 ;;
  "volume inspect "*) exit 0 ;;
  "container inspect "*) exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/df" "$TMP/bin/docker"
: >"$LOCKS/older.lock"; touch -d '@'"$(( $(date +%s) - 7200 ))" "$LOCKS/older.lock"
: >"$LOCKS/newer.lock"
FAKE_DOCKER_ROOT="$TMP/dockerroot" run_runner gc-rescue
assert_ok "gc-rescue evicts the least recently used workspace" logged "rm -f ws-older"
assert_ok "removes its home volume" logged "volume rm ws-older-home"
assert_ok "and its docker volume with it" logged "volume rm ws-older-docker"
assert_fail "and touches neither volume of the workspace it protects" grep -q "volume rm ws-newer" "$DOCKER_LOG"

# ── gc-rescue counts a removal that failed ───────────────────────────────────
#
# The removals run in a subshell called as `( ... ) || rc=$?`, where set -e is
# off, so rc is the status of its LAST command. When the docker-volume block
# became that command, a failed `docker volume rm ws-<slug>-home` was counted
# as removed or evicted, and no FAILED line was printed. This stub fails
# `volume rm` for each name in FAKE_RM_FAIL.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  "info -f "*) printf '%s\n' "$FAKE_DOCKER_ROOT"; exit 0 ;;
  "volume ls -q --filter dangling=true") printf '%s\n' ${FAKE_DANGLING-}; exit 0 ;;
  "volume ls -q") printf '%s\n' ${FAKE_ALL-}; exit 0 ;;
  "image ls"*) exit 0 ;;
  "volume inspect -f "*) exit 1 ;;
  "volume inspect "*)
    case " ${FAKE_ALL-} " in *" ${!#} "*) exit 0 ;; esac
    exit 1 ;;
  "volume rm "*)
    case " ${FAKE_RM_FAIL-} " in *" ${!#} "*) exit 1 ;; esac
    exit 0 ;;
  "container inspect "*) exit "${FAKE_CONTAINER_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
# Each pass above opened <slug>.create of the workspace it evicted, which
# resets that file's mtime, and the runner ranks by the newer of .lock and
# .create. So the ranking starts again from the .lock files alone, as on a host
# where the evicted workspace is gone.
rank_locks() {
  rm -f "$LOCKS"/*.create
  touch -d '@'"$(( $(date +%s) - 7200 ))" "$LOCKS/older.lock"; touch "$LOCKS/newer.lock"
}

FAKE_DOCKER_ROOT="$TMP/dockerroot" FAKE_DANGLING="ws-orph-home" FAKE_ALL="ws-orph-home" \
  FAKE_CONTAINER_RC=1 FAKE_RM_FAIL="ws-orph-home" run_runner gc-rescue
assert_ok "an orphan whose volume rm fails is named as FAILED" contains "FAILED to remove ws-orph-home" "$run_err"
assert_fail "and is never reported as removed" contains "removed ws-orph-home" "$run_out"
assert_ok "the summary counts it as failed" contains "skipped 0 held by a gate, 1 failed" "$run_out"
assert_ok "and reclaims nothing" contains "reclaimed 0 volumes with no container" "$run_out"

rank_locks
FAKE_DOCKER_ROOT="$TMP/dockerroot" FAKE_ALL="ws-older-home ws-newer-home" \
  FAKE_RM_FAIL="ws-older-home" run_runner gc-rescue
assert_ok "an eviction whose home volume rm fails is named as FAILED" contains "FAILED to remove ws-older-home" "$run_err"
assert_ok "and the summary counts no eviction and one failure" \
  contains "evicted 0, skipped 0 held by a gate, 1 failed" "$run_out"

rank_locks
FAKE_DOCKER_ROOT="$TMP/dockerroot" FAKE_ALL="ws-older-home ws-older-docker ws-newer-home" \
  FAKE_RM_FAIL="ws-older-docker" run_runner gc-rescue
assert_ok "an eviction whose docker volume rm fails names that volume" \
  contains "FAILED to remove ws-older-docker after evicting ws-older-home" "$run_err"
assert_ok "and counts the eviction, which did happen, and the failure" \
  contains "evicted 1, skipped 0 held by a gate, 1 failed" "$run_out"

# ═══ server/install.sh: the sysbox-ce step ═══════════════════════════════════
#
# The fake ssh answers the sysbox-ce script by its mode, and records the script
# itself so the cases further down can replay it against stub host programs.
REMOTE_DIR="$TMP/remote"
mkdir -p "$REMOTE_DIR" "$TMP/ibin"
export REMOTE_DIR
cat >"$TMP/ibin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"bash -s -- check "*)
    cat >"$REMOTE_DIR/sysbox.sh"
    [ -z "${FAKE_CHECK_ERR-}" ] || printf '%s\n' "$FAKE_CHECK_ERR" >&2
    printf '%s\n' "${FAKE_CHECK_OUT-sysbox-ce absent -}"
    exit "${FAKE_CHECK_RC:-0}" ;;
  *"bash -s -- install "*)
    cat >/dev/null
    exit "${FAKE_INSTALL_RC:-0}" ;;
  *"cap %s"*) printf 'cap \njobs 3\ntotal 67108864\n' ;;
  *"bash -s"*) cat >/dev/null ;;
esac
exit 0
FAKE
printf '#!/bin/bash\nexit 0\n' >"$TMP/ibin/scp"
chmod +x "$TMP/ibin/ssh" "$TMP/ibin/scp"
export SSH_LOG="$TMP/ssh.log"

inst_out=""; inst_rc=0
run_install() {
  : >"$SSH_LOG"
  inst_out="$(env PATH="$TMP/ibin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)"
  inst_rc=$?
  return 0
}
line_no() { grep -n -m1 -F -- "$1" "$SSH_LOG" | cut -d: -f1; }

# ── the plan ─────────────────────────────────────────────────────────────────
run_install --dry-run --workspace-image fixture-workspace:latest --features "node redis" box
assert_eq "0" "$inst_rc" "the dry run completes without the docker feature"
assert_ok "and says sysbox-ce is not needed" contains "would not install sysbox-ce: the feature list names no docker" "$inst_out"
assert_fail "without asking the host about Sysbox at all" grep -q 'bash -s -- check' "$SSH_LOG"

run_install --dry-run --workspace-image fixture-workspace:latest --features "node docker" box
assert_eq "0" "$inst_rc" "the dry run completes with the docker feature on a host Sysbox supports"
assert_ok "and plans the pinned package, checked by its sha256" \
  contains "would install sysbox-ce 0.7.1 from https://github.com/nestybox/sysbox/releases/download/v0.7.1/sysbox-ce_0.7.1.linux_amd64.deb, only if its sha256 is 9d6d5484f980d0a17f86c492c1262015c2afb66280bdb97215b79fde6a0261c5" "$inst_out"
assert_ok "the check sends the pin and the kernel floor as arguments" \
  grep -qF 'bash -s -- check 0.7.1 9d6d5484f980d0a17f86c492c1262015c2afb66280bdb97215b79fde6a0261c5 https://github.com/nestybox/sysbox/releases/download/v0.7.1/sysbox-ce_0.7.1.linux_amd64.deb 5.19' "$SSH_LOG"

assert_ok "and plans the two daemon.json keys the package's config script needs first" \
  contains 'would add "bip": "172.20.0.1/16" and "default-address-pools" 172.25.0.0/16 size 24 to /etc/docker/daemon.json where it names neither, keeping every other key' "$inst_out" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_fail "and runs nothing on the host but the check" grep -q 'bash -s -- install' "$SSH_LOG"

FAKE_CHECK_OUT="sysbox-ce pinned 0.7.1.linux" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
assert_ok "a host that has the pin is left unchanged" contains "would leave sysbox-ce 0.7.1.linux unchanged" "$inst_out"
assert_fail "and its daemon.json too" contains "would add \"bip\"" "$inst_out"

FAKE_CHECK_OUT="sysbox-ce unconfigured 0.7.1.linux" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "0" "$inst_rc" "the dry run accepts a pin a previous run left unconfigured"
assert_ok "and plans to finish it" \
  contains "would finish configuring sysbox-ce 0.7.1.linux, which a previous run left unconfigured, with 'dpkg --configure sysbox-ce'" "$inst_out"
assert_ok "after the two daemon.json keys" contains 'would add "bip"' "$inst_out"
assert_fail "and changes nothing on the host" grep -q 'bash -s -- install' "$SSH_LOG"

FAKE_CHECK_RC=3 FAKE_CHECK_ERR="install.sh: this host cannot run sysbox-ce 0.7.1, which the docker feature needs: kernel 5.10.0 is older than 5.19" \
  FAKE_CHECK_OUT="" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "2" "$inst_rc" "the dry run refuses a host Sysbox cannot run on, with exit 2"
assert_ok "and passes the host's reason through" contains "kernel 5.10.0 is older than 5.19" "$inst_out"

FAKE_CHECK_OUT="sysbox-ce other 0.6.7.linux" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "2" "$inst_rc" "another sysbox-ce version already installed is refused"
assert_ok "and the refusal says why install.sh will not upgrade it" \
  contains "Upgrading removes every workspace container first" "$inst_out"

FAKE_CHECK_OUT="something else entirely" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "1" "$inst_rc" "an answer the check does not know is a failure, never a pass"

# ── the real run ─────────────────────────────────────────────────────────────
run_install --workspace-image fixture-workspace:latest --features "node docker" box
assert_eq "0" "$inst_rc" "a full install with the docker feature completes against the fake host"
c="$(line_no 'bash -s -- check ')"
d="$(line_no 'apt-get install -y -qq docker.io')"
i="$(line_no 'bash -s -- install ')"
n="$(line_no 'docker network create devbox')"
assert_ok "the host is checked before docker is installed" test "${c:-0}" -gt 0 -a "${c:-0}" -lt "${d:-0}"
assert_ok "sysbox-ce is installed after docker" test "${i:-0}" -gt "${d:-0}"
assert_ok "and before the devbox network is created" test "${i:-0}" -lt "${n:-0}"

FAKE_CHECK_RC=3 FAKE_CHECK_OUT="" run_install --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "2" "$inst_rc" "a host Sysbox cannot run on is refused on the real run too"
assert_fail "before docker is installed on it" grep -q 'apt-get install -y -qq docker.io' "$SSH_LOG"
assert_ok "the check is the last thing install.sh asked of the host" contains "bash -s -- check " "$(tail -n1 "$SSH_LOG")"
assert_fail "and the install mode never runs" grep -q 'bash -s -- install' "$SSH_LOG"

FAKE_INSTALL_RC=1 run_install --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "1" "$inst_rc" "an install that fails on the host fails install.sh"
assert_ok "and says what cannot work now" contains "no workspace there can start under sysbox-runc" "$inst_out"
assert_fail "and the devbox network step is never reached" grep -q 'docker network create devbox' "$SSH_LOG"

FAKE_INSTALL_RC=5 run_install --workspace-image fixture-workspace:latest --features "docker" box
assert_eq "2" "$inst_rc" "a daemon.json the host refuses to edit is a refusal, exit 2"

run_install --workspace-image fixture-workspace:latest --features "node redis" box
assert_eq "0" "$inst_rc" "a full install without the docker feature completes"
assert_ok "and reports sysbox-ce as not needed" contains "not needed: the feature list names no docker" "$inst_out"
assert_fail "and sends no sysbox-ce script" grep -q 'bash -s -- \(check\|install\)' "$SSH_LOG"

# ── the script on the host, replayed against stub programs ───────────────────
#
# The exact text install.sh sent, run locally with every host program it calls
# stubbed and the systemd directory moved into the fixture. sha256sum is the
# real one, so the checksum check is the real check.
FAKE_CHECK_OUT="sysbox-ce absent -" run_install --dry-run --workspace-image fixture-workspace:latest --features "docker" box
SCRIPT="$REMOTE_DIR/sysbox.sh"
# The dollar expression is script source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "install.sh's sysbox-ce script was captured" grep -q 'mode="\$1"' "$SCRIPT"
H="$TMP/host"
mkdir -p "$H/bin" "$H/run-systemd"
mkdir -p "$H/etc-docker"
sed -e "s#/run/systemd/system#$H/run-systemd#" -e "s#/etc/docker/daemon.json#$H/etc-docker/daemon.json#" \
  "$SCRIPT" >"$H/sysbox.sh"
assert_fail "the replayed copy reads no real systemd directory" grep -q '/run/systemd/system' "$H/sysbox.sh"
assert_fail "and no real /etc/docker/daemon.json" grep -q '/etc/docker/daemon.json' "$H/sysbox.sh"
DAEMON="$H/etc-docker/daemon.json"
export HOST_LOG="$H/log" DAEMON
# jq is the real one, because the step under test is a jq merge. ip answers
# H_ROUTES for the one subnet named in H_ROUTES_FOR. apt-get and dpkg record
# whether daemon.json held the two lines sysbox-ce's config script greps for at
# the moment the package's scripts would have run, with that script's own
# patterns, so the order of the write and the install is checked, not assumed.
for t in systemctl dpkg dpkg-query apt-get uname docker curl ip; do
  cat >"$H/bin/$t" <<'STUB'
#!/bin/bash
printf '%s %s\n' "${0##*/}" "$*" >>"$HOST_LOG"
config_script_passes() {
  [ -f "$DAEMON" ] && grep -Eq '^[ ]+"bip": "[0-9.]+.*"' "$DAEMON" && grep -Eq '^[ ]+"default-address-pools"' "$DAEMON"
}
case "${0##*/} $*" in
  "apt-get install -y -qq "*.deb|"dpkg --configure sysbox-ce")
    if config_script_passes; then echo "config script: passes" >>"$HOST_LOG"; else echo "config script: refuses" >>"$HOST_LOG"; fi ;;
  "dpkg-query -W -f \${Status} sysbox-ce")
    [ -n "${H_HAVE-}" ] || exit 1; printf '%s' "${H_STATUS:-install ok installed}"; exit 0 ;;
  "ip -4 route show "*)
    [ "${*: -1}" != "${H_ROUTES_FOR:-none}" ] || printf '%s\n' "$H_ROUTES"; exit 0 ;;
esac
case "${0##*/} $1" in
  "uname -r") echo "${H_KERNEL:-6.12.57+deb13-amd64}" ;;
  "dpkg --print-architecture") echo "${H_ARCH:-amd64}" ;;
  "dpkg-query -W") [ -n "${H_HAVE-}" ] || exit 1; printf '%s' "$H_HAVE" ;;
  "systemctl is-active") exit "${H_ACTIVE_RC:-0}" ;;
  "docker version") echo "${H_DOCKER:-26.1.5+dfsg1}" ;;
  "docker info")
    if [ -n "${H_RUNTIMES-}" ]; then echo "$H_RUNTIMES"; else echo '{"runc":{},"sysbox-runc":{"path":"/usr/bin/sysbox-runc"}}'; fi ;;
  "curl -fsSL")
    while [ "$#" -gt 0 ]; do [ "$1" = -o ] && { printf 'fixture sysbox-ce package\n' >"$2"; break; }; shift; done ;;
esac
exit 0
STUB
  chmod +x "$H/bin/$t"
done
GOOD_SUM="$(printf 'fixture sysbox-ce package\n' | sha256sum | cut -d' ' -f1)"
URL="https://example.invalid/sysbox-ce.deb"
h_out=""; h_rc=0
host_run() {  # $1 the mode, $2 the sha256 to pin; the H_* variables shape the host
  : >"$HOST_LOG"
  # H_DAEMON is daemon.json's text before the run. Unset, there is no file,
  # which is the state of a host that never had sysbox-ce.
  if [ -n "${H_DAEMON+set}" ]; then printf '%s\n' "$H_DAEMON" >"$DAEMON"; else rm -f "$DAEMON"; fi
  h_out="$(env PATH="$H/bin:$PATH" bash -s -- "$1" 0.7.1 "$2" "$URL" 5.19 <"$H/sysbox.sh" 2>&1)"
  h_rc=$?
  return 0
}
installed_deb() { grep -q '^apt-get install -y -qq .*/sysbox-ce.deb$' "$HOST_LOG"; }

host_run check "$GOOD_SUM"
assert_eq "0" "$h_rc" "the check passes a Debian 13 host with kernel 6.12 and docker.io 26"
assert_eq "sysbox-ce absent -" "$h_out" "and reports the package absent"
assert_fail "and installs nothing" installed_deb

host_run install "$GOOD_SUM"
assert_eq "0" "$h_rc" "the install completes on that host"
assert_ok "and installs the downloaded package by its path" installed_deb
assert_ok "after installing jq, the package's Pre-Depends" grep -q '^apt-get install -y -qq jq$' "$HOST_LOG"
assert_ok "and proves docker lists the runtime" contains "docker lists the sysbox-runc runtime" "$h_out"

host_run install "$(printf '0%.0s' $(seq 64))"
assert_eq "1" "$h_rc" "a download whose sha256 is not the pin fails the install"
assert_ok "and says so" contains "does not have the pinned sha256" "$h_out"
assert_fail "and the package is never installed" installed_deb

H_HAVE="0.7.1.linux" host_run install "$GOOD_SUM"
assert_eq "0" "$h_rc" "a host that has the pin completes"
assert_ok "and reports it unchanged" contains "sysbox-ce 0.7.1.linux (unchanged)" "$h_out"
assert_fail "without downloading anything" grep -q '^curl' "$HOST_LOG"

H_HAVE="0.6.7.linux" host_run check "$GOOD_SUM"
assert_eq "sysbox-ce other 0.6.7.linux" "$h_out" "the check names another installed version"
H_HAVE="0.6.7.linux" host_run install "$GOOD_SUM"
assert_eq "4" "$h_rc" "and the install refuses it with exit 4"
assert_fail "without touching the package" grep -q '^apt-get' "$HOST_LOG"

# Each host Sysbox cannot run on is exit 3, from the check, before any change.
H_KERNEL="5.10.0-28-amd64" host_run check "$GOOD_SUM"
assert_eq "3" "$h_rc" "a kernel older than 5.19 is refused"
assert_ok "naming the kernel and the floor" contains "kernel 5.10.0-28-amd64 is older than 5.19" "$h_out"
H_KERNEL="5.19.0-1-amd64" host_run check "$GOOD_SUM"
assert_eq "0" "$h_rc" "kernel 5.19 itself is accepted"
H_ARCH="arm64" host_run check "$GOOD_SUM"
assert_eq "3" "$h_rc" "an arm64 host is refused, because the pin and its sha256 are amd64"
rmdir "$H/run-systemd"
host_run check "$GOOD_SUM"
assert_eq "3" "$h_rc" "a host without systemd running is refused"
mkdir -p "$H/run-systemd"
# Docker 29.5 and later: a host with a later docker 29 was refused,
# and the operator turned time namespaces off by hand. The install does it now.
H_DOCKER="29.5.0" host_run check "$GOOD_SUM"
assert_eq "0" "$h_rc" "docker 29.5 with time namespaces on passes the check"
assert_ok "and the check names the upstream issue and what the install will do" \
  contains "issue 1011): the install turns time-namespaces off" "$h_out"
assert_fail "and the check changes nothing" test -e "$DAEMON"
assert_fail "and restarts nothing" grep -q '^systemctl restart docker' "$HOST_LOG"
H_DOCKER="29.5.0" H_DAEMON='{"features": {"time-namespaces": false}}' host_run check "$GOOD_SUM"
assert_eq "0" "$h_rc" "docker 29.5 with time namespaces turned off in daemon.json passes"
assert_fail "and the check says nothing about them" contains "issue 1011" "$h_out"
H_DOCKER="29.6.0" H_DAEMON='{"features": {"time-namespaces": true}}' host_run check "$GOOD_SUM"
assert_eq "3" "$h_rc" "a daemon.json that turns time namespaces on is the operator's choice, and is refused"
assert_ok "naming the key" contains "turns time-namespaces on" "$h_out"
H_DOCKER="29.6.0" H_DAEMON='{"log-driver": "journald"}' H_HAVE="0.7.1.linux" host_run install "$GOOD_SUM"
assert_eq "0" "$h_rc" "the install on docker 29.6 completes"
assert_eq "false" "$(jq -c '.features."time-namespaces"' "$DAEMON")" "and turns time namespaces off in daemon.json"
assert_eq '"journald"' "$(jq -c '."log-driver"' "$DAEMON")" "keeping the keys already there"
assert_ok "and restarts docker, where the key takes effect" grep -q '^systemctl restart docker$' "$HOST_LOG"
assert_ok "and says so" contains "turned time-namespaces off in $DAEMON" "$h_out"
H_DOCKER="29.6.0" H_DAEMON='{"features": {"time-namespaces": false}}' H_HAVE="0.7.1.linux" host_run install "$GOOD_SUM"
assert_fail "an install where the key is already off restarts nothing" grep -q '^systemctl restart docker' "$HOST_LOG"
H_DOCKER="29.6.0" H_DAEMON='not json' H_HAVE="0.7.1.linux" host_run install "$GOOD_SUM"
assert_eq "5" "$h_rc" "a daemon.json that is not one JSON object is not edited, exit 5"
assert_fail "and docker is not restarted" grep -q '^systemctl restart docker' "$HOST_LOG"
H_DOCKER="29.4.3" host_run check "$GOOD_SUM"
assert_eq "0" "$h_rc" "docker 29.4.3 passes, the last version the issue reporters had working"
assert_fail "the refusals installed nothing" installed_deb

# What install proves after the package lands.
H_ACTIVE_RC=3 host_run install "$GOOD_SUM"
assert_eq "1" "$h_rc" "an inactive sysbox service fails the install"
assert_ok "and names the service" contains "the sysbox service is not active" "$h_out"
H_RUNTIMES='{"runc":{}}' host_run install "$GOOD_SUM"
assert_eq "1" "$h_rc" "a docker that does not list sysbox-runc fails the install"
assert_ok "and says what then fails" contains "a workspace that asks for it fails to start" "$h_out"

# ── daemon.json's bip and address pools, written before the package ──────────
#
# MEASURED on a test host: sysbox-ce's config script exited 1 with
# "The Sysbox installer requires a docker service restart to configure network
# parameters, but it cannot proceed due to existing Docker containers." on a
# host whose daemon.json named no bip and no pools, and devbox-postgres and
# devbox-rabbitmq exist on every provisioned devbox.
daemon_q() { jq -c "$1" "$DAEMON"; }
config_script() { grep -F "config script:" "$HOST_LOG"; }

host_run install "$GOOD_SUM"
assert_eq '"172.20.0.1/16"' "$(daemon_q .bip)" "a host with no daemon.json gets the bip the package itself writes" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq '[{"base":"172.25.0.0/16","size":24}]' "$(daemon_q '.["default-address-pools"]')" "and its address pool" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "config script: passes" "$(config_script)" "both are on disk, indented, before the package's scripts run"
assert_ok "and the install output says what was added" \
  contains "added bip 172.20.0.1/16 and default-address-pools 172.25.0.0/16 size 24 to $DAEMON" "$h_out" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "644" "$(stat -c %a "$DAEMON")" "a new daemon.json is readable, as docker's own is"
assert_eq "" "$(find "$H/etc-docker" -name 'daemon.json.devbox.*')" "and no temp file is left beside it"

H_DAEMON='{"log-driver": "journald", "runtimes": {"other": {"path": "/usr/bin/other"}}, "features": {"time-namespaces": false}}' \
  host_run install "$GOOD_SUM"
assert_eq "0" "$h_rc" "a daemon.json with keys of its own is merged into"
assert_eq '"journald"' "$(daemon_q '."log-driver"')" "and its other keys are kept"
assert_eq '{"other":{"path":"/usr/bin/other"}}' "$(daemon_q .runtimes)" "including its runtimes"
assert_eq "false" "$(daemon_q '.features."time-namespaces"')" "and its features"
assert_eq '"172.20.0.1/16"' "$(daemon_q .bip)" "while the bip is added" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)

H_DAEMON='{"bip": "198.51.100.1/24", "default-address-pools": [{"base": "203.0.113.0/24", "size": 26}]}' \
  host_run install "$GOOD_SUM"
assert_eq '"198.51.100.1/24"' "$(daemon_q .bip)" "an operator's own bip is never overwritten"
assert_eq '[{"base":"203.0.113.0/24","size":26}]' "$(daemon_q '.["default-address-pools"]')" "nor an operator's own pool"
assert_eq "config script: passes" "$(config_script)" "and a one-line file is rewritten indented, because the config script greps for indented lines"
assert_fail "and nothing is said to be added" contains "added" "$h_out"

H_DAEMON='{"bip": "198.51.100.1/24"}' host_run install "$GOOD_SUM"
assert_eq '"198.51.100.1/24"' "$(daemon_q .bip)" "an operator's bip stays when only the pool is missing"
assert_ok "and only the pool is added" contains "added default-address-pools 172.25.0.0/16 size 24 to" "$h_out" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)

kept="$(printf '{\n    "bip": "172.20.0.1/16",\n    "default-address-pools": [{"base": "172.25.0.0/16", "size": 24}]\n}')" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
H_DAEMON="$kept" host_run install "$GOOD_SUM"
assert_eq "$kept" "$(cat "$DAEMON")" "a daemon.json that already passes the config script is not rewritten at all"
assert_ok "and the output says it is unchanged" contains "already names bip and default-address-pools (unchanged)" "$h_out"

H_DAEMON='{"bip": "172.20.0.1/16",' host_run install "$GOOD_SUM" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "5" "$h_rc" "a daemon.json that does not parse is refused with exit 5"
assert_ok "and the refusal says why and what to do" contains "is not one JSON object, so install.sh does not rewrite it" "$h_out"
assert_eq '{"bip": "172.20.0.1/16",' "$(cat "$DAEMON")" "and the file is left exactly as it was" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_fail "and the package is never installed" installed_deb

H_DAEMON='["bip"]' host_run install "$GOOD_SUM"
assert_eq "5" "$h_rc" "valid JSON that is not an object is refused too"

H_ROUTES_FOR=172.20.0.0/16 H_ROUTES="172.20.0.0/16 dev br-0a1b2c3d4e5f proto kernel scope link src 172.20.0.1" host_run install "$GOOD_SUM" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "5" "$h_rc" "a bip on a subnet another interface routes is refused, the check the postinst would have made"
assert_ok "naming the route" contains "br-0a1b2c3d4e5f" "$h_out"
assert_fail "and daemon.json is not written" test -e "$DAEMON"
H_ROUTES_FOR=172.20.0.0/16 H_ROUTES="172.20.0.0/16 dev docker0 proto kernel scope link src 172.20.0.1" host_run install "$GOOD_SUM" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "0" "$h_rc" "docker0's own route is no overlap, because docker0 is the bridge a bip moves"
H_ROUTES_FOR=172.25.0.0/16 H_ROUTES="172.16.0.0/12 dev wg0 scope link" host_run install "$GOOD_SUM" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
assert_eq "5" "$h_rc" "a route that covers the pool is refused"

H_HAVE="0.7.1.linux" H_DAEMON='{"log-driver": "journald"}' host_run install "$GOOD_SUM"
assert_eq '{"log-driver":"journald"}' "$(daemon_q .)" "a configured pinned package leaves daemon.json alone"

# The state that failed install left a test host in. dpkg reported the pinned version, so the
# version check alone called it installed.
H_HAVE="0.7.1.linux" H_STATUS="install ok half-configured" host_run check "$GOOD_SUM"
assert_eq "sysbox-ce unconfigured 0.7.1.linux" "$h_out" "the check reports a half-configured pin as unconfigured"
H_HAVE="0.7.1.linux" H_STATUS="install ok half-configured" host_run install "$GOOD_SUM"
assert_eq "0" "$h_rc" "the install finishes a half-configured package"
assert_ok "with dpkg --configure sysbox-ce" grep -qx 'dpkg --configure sysbox-ce' "$HOST_LOG"
assert_eq "config script: passes" "$(config_script)" "after writing the two keys"
assert_ok "and says so" contains "configured sysbox-ce 0.7.1.linux, which a previous run left unconfigured" "$h_out"
assert_fail "without downloading the package again" grep -q '^curl' "$HOST_LOG"

# A dry run asks only the check. It writes nothing on the host.
H_HAVE="0.7.1.linux" H_STATUS="install ok half-configured" H_DAEMON='{"log-driver": "journald"}' host_run check "$GOOD_SUM"
assert_eq '{"log-driver": "journald"}' "$(cat "$DAEMON")" "the check leaves daemon.json byte for byte as it was"
assert_fail "and configures nothing" grep -q '^dpkg --configure\|^apt-get' "$HOST_LOG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
