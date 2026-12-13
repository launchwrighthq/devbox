#!/bin/bash
# DEVBOX_PG_MAX_CONNECTIONS, followed through the two files that carry it.
#
# MEASURED on a shared devbox: the shared devbox-postgres container ran out of
# connections at the default max_connections of 100. Every remote gate needing
# Postgres then failed with "FATAL: remaining connection slots are reserved for
# roles with the SUPERUSER attribute". One gate at a high token count held most
# of them, and concurrent gates can ask for more than the default allows: the
# pool bounds CPU tokens and job count and knows nothing about a connection
# count, so it oversubscribed the database without ever noticing. Developers
# read the failure as the devbox being broken and ran the gate locally, putting
# the load this project exists to keep off laptops right back onto one. A live
# `ALTER SYSTEM SET max_connections = 300` and a restart fix one host; this key
# makes the fix survive a re-provision and reach hosts the live fix never
# touched.
#
# Two properties, one per file:
#   install.sh  takes both --pg-max-connections spellings, refuses a value
#               with a leading zero or that is not a positive integer, and
#               applies the resolved cap through ONE of two paths: `docker
#               run -c max_connections=` when devbox-postgres does not exist
#               yet, or `ALTER SYSTEM SET max_connections =` when it does.
#               The second path is THE HARD PART: `docker run` sits behind
#               `if ! docker inspect devbox-postgres`, so on a host that
#               already runs the container it never executes, and a value
#               passed only there would be a key that looks effective and is
#               not, the same defect DEVBOX_TOTAL_TOKENS was for a whole
#               release.
#   deploy.sh   passes the key through, or passes nothing when unset, on the
#               rule every other instance value in that file follows.
#
# Hermetic. A fake ssh and a fake scp sit first on PATH and RECORD what they
# are handed, because "refused" means refused BEFORE the value crossed, and
# "not restarted" means no restart command was ever sent, and only a
# recorder can tell those apart. Nothing here opens a connection, starts a
# container, or writes outside one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ install.sh: the file that applies the key ═══════════════════════════════
#
# Driven whole, against a fake ssh, a fake scp and a fake chown, because the
# choice between the two application paths is the last decision of a
# provision and a shortcut past the rest would test a path no operator takes.
# Every remote command is recorded, so "never restarted" and "never ran
# docker run" are read out of the recorder rather than assumed.
SSH_LOG="$TMP/ssh.log"
SSH_N="$TMP/ssh.n"
REMOTE_DIR="$TMP/remote"
mkdir -p "$REMOTE_DIR"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  # The three read-backs this run needs before it decides anything, told
  # apart by the key each one sources. Each answers as a host with no
  # recorded image or feature list, so --workspace-image below is what
  # decides the image, and the option or fixture under test is what decides
  # the rest.
  *DEVBOX_WORKSPACE_IMAGE*) printf '' ;;
  *DEVBOX_FEATURES*) printf '' ;;
  *DEVBOX_WORKSPACE_MEMORY*) printf '' ;;
  *DEVBOX_MAX_GRANT_SECONDS*) printf '' ;;
  *DEVBOX_TOTAL_TOKENS*) printf '' ;;
  *DEVBOX_MAX_JOBS*) printf '' ;;
  *DEVBOX_PG_MAX_CONNECTIONS*) printf '%s' "${FAKE_HOST_PG-}" ;;
  # devbox-postgres exists only when this fixture says so. `docker inspect`
  # is the one call that decides which of the two application paths runs.
  *"docker inspect devbox-postgres"*) [ "${FAKE_PG_EXISTS:-0}" = 1 ] && exit 0 || exit 1 ;;
  # Every script install.sh sends on stdin, kept whole beside the command
  # string that runs it, so the config write can be replayed exactly as the
  # remote shell runs it.
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    printf '%s' "${*: -1}" >"$REMOTE_DIR/$n.cmd"
    cat >"$REMOTE_DIR/$n.in" ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/scp"
chmod +x "$TMP/bin/scp"
# The replayed config write runs `chown root:root` on its temp file, which no
# test may do. Stubbed to a no-op so the rest of that script, which is the
# part under test, runs as written.
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/chown"
chmod +x "$TMP/bin/chown"

inst_out=""; inst_err=""; inst_rc=0
FAKE_HOST_PG=""
FAKE_PG_EXISTS="0"
run_install() {
  : >"$SSH_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  inst_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$SSH_LOG" SSH_N="$SSH_N" \
    REMOTE_DIR="$REMOTE_DIR" FAKE_HOST_PG="$FAKE_HOST_PG" \
    FAKE_PG_EXISTS="$FAKE_PG_EXISTS" \
    bash "$REPO/server/install.sh" "$@" 2>"$TMP/inst.err")"
  inst_rc=$?
  inst_err="$(cat "$TMP/inst.err")"
  return 0
}
# The two docker commands that decide whether the cap is live or pending, and
# only those. Each line of SSH_LOG is the whole remote command AS SENT, ssh
# options and host included, since that is what "$*" is inside the fake ssh
# above, so these are unanchored: the command of interest sits at the end of
# the line, after `... box `. restart_call is written to miss the `--restart
# unless-stopped` flag docker run itself carries, which is not a restart
# command at all: `docker restart` is a literal invocation of that verb.
docker_run_call() { grep 'docker run -d --name devbox-postgres' "$SSH_LOG"; }
alter_system_call() { grep 'ALTER SYSTEM SET max_connections' "$SSH_LOG"; }
restart_call() { grep -E '(^| )docker restart( |$)' "$SSH_LOG"; }
# The log's CONTENT, for `contains`, which takes two strings: passing
# "$SSH_LOG" itself to `contains` would search the file's PATH for the
# pattern, which is not this file's path and would pass every "nothing
# reached docker" assertion no matter what the fixture actually sent.
ssh_log() { cat "$SSH_LOG" 2>/dev/null; }

# Replays the remote script that writes /etc/devbox/config, exactly as the
# remote shell runs it, the way tests/test-workspace-memory.sh does for its
# own key: a grep over the script text passes on a write that lands in the
# wrong file, or that a filters line strips straight back out; running it
# produces the file a host would actually keep.
replay_config_write() {
  local n cmd script
  rm -rf "${TMP:?}/etc"; mkdir -p "$TMP/etc"
  for n in "$REMOTE_DIR"/*.in; do
    [ -f "$n" ] || continue
    grep -q 'mv -f .*/config$' "$n" || continue
    script="$TMP/replay.sh"
    sed "s#/etc/devbox#$TMP/etc#g" "$n" >"$script"
    cmd="$(cat "${n%.in}.cmd")"
    ( PATH="$TMP/bin:$PATH" bash -c "$cmd" <"$script" ) || return 1
    return 0
  done
  return 1
}
written_config() { cat "$TMP/etc/config" 2>/dev/null; }

# ── a fresh host: docker run is the path, and it carries the cap ────────────
FAKE_PG_EXISTS="0"
run_install --workspace-image fixture-workspace:latest --pg-max-connections 500 box
assert_eq "0" "$inst_rc" "install.sh accepts --pg-max-connections as two words"
assert_ok "the provision reports itself green" contains "provision: green" "$inst_out"
assert_ok "docker run is the path taken on a host with no devbox-postgres yet" \
  contains "max_connections=500" "$(docker_run_call)"
assert_ok "and it runs the image that ships the vector extension" \
  contains "pgvector/pgvector:pg16 -c" "$(docker_run_call)"
assert_fail "and ALTER SYSTEM is never sent on this path" \
  contains "ALTER SYSTEM" "$(ssh_log)"
assert_ok "the run reports the cap as live now" \
  contains "live now" "$inst_out"
assert_ok "the config write reached the host and could be replayed" replay_config_write
assert_ok "the file it wrote records the cap" \
  contains "DEVBOX_PG_MAX_CONNECTIONS=500" "$(written_config)"

run_install --workspace-image fixture-workspace:latest --pg-max-connections=500 box
assert_eq "0" "$inst_rc" "install.sh accepts the --pg-max-connections=value spelling too"
assert_ok "and applies it through docker run again" contains "max_connections=500" "$(docker_run_call)"

# ── no option and no recorded value: the 300 default, unlike the five keys
# above it in server/install.sh, is WRITTEN rather than left unrecorded ──────
#
# pgvector/pgvector:pg16's own factory default is 100, the exact ceiling the
# incident measured, so recording nothing here would leave a fresh host ready
# to repeat it the first day three gates land on it together.
FAKE_HOST_PG=""
FAKE_PG_EXISTS="0"
run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "install.sh completes with no --pg-max-connections at all"
assert_ok "a fresh host still gets a real cap, not postgres's factory 100" \
  contains "max_connections=300" "$(docker_run_call)"
assert_ok "the config write reached the host and could be replayed" replay_config_write
assert_ok "and it records the 300 default, unlike the other six keys' silence" \
  contains "DEVBOX_PG_MAX_CONNECTIONS=300" "$(written_config)"

# ── a host that already records a cap keeps it ───────────────────────────────
#
# A routine re-provision must never quietly move a live box's cap, the rule
# resolve_workspace_image was written for and every resolver in this file
# follows.
FAKE_HOST_PG="450"
FAKE_PG_EXISTS="0"
run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "install.sh completes against a host that already records a cap"
assert_ok "the run applies the value it adopted rather than the 300 default" \
  contains "max_connections=450" "$(docker_run_call)"
assert_ok "and reports it as adopted rather than as a new default" \
  contains "already set in /etc/devbox/config" "$inst_out"

# ── THE HARD PART: devbox-postgres already exists ────────────────────────────
#
# `docker run` sits behind `if ! docker inspect devbox-postgres`, so on a host
# where the container already exists it never runs, and a value passed only
# there would be a key that looks effective and is not: the same class of
# defect DEVBOX_TOTAL_TOKENS was for a whole release, this repository's own
# recorded incident. ALTER SYSTEM SET is the path that must run instead, and
# this script must never restart the container itself: a deployment run must
# not drop the connections of a gate using the database right now just
# because a re-provision happened to run.
FAKE_HOST_PG=""
FAKE_PG_EXISTS="1"
run_install --workspace-image fixture-workspace:latest --pg-max-connections 500 box
assert_eq "0" "$inst_rc" "install.sh completes against a host that already runs devbox-postgres"
assert_fail "docker run is NEVER sent on this path" \
  contains "docker run -d --name devbox-postgres" "$(ssh_log)"
assert_ok "ALTER SYSTEM SET is sent instead, carrying the resolved cap" \
  contains "ALTER SYSTEM SET max_connections = 500" "$(alter_system_call)"
assert_fail "and this run never restarts the container itself" restart_call
assert_ok "the operator is told the value is PENDING, not live" \
  contains "PENDING" "$inst_out"
assert_ok "and told restarting now would drop a running gate's connections" \
  contains "drop every connection a running gate holds" "$inst_out"
assert_ok "the config write still records the resolved cap" replay_config_write
assert_ok "so a later restart, whenever an operator chooses one, applies 500" \
  contains "DEVBOX_PG_MAX_CONNECTIONS=500" "$(written_config)"

# ── dry run matches run, on both paths ───────────────────────────────────────
FAKE_HOST_PG=""
FAKE_PG_EXISTS="0"
dry_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$SSH_LOG" SSH_N="$SSH_N" \
  REMOTE_DIR="$REMOTE_DIR" FAKE_HOST_PG="$FAKE_HOST_PG" FAKE_PG_EXISTS="$FAKE_PG_EXISTS" \
  bash "$REPO/server/install.sh" --dry-run --workspace-image fixture-workspace:latest \
  --pg-max-connections 500 box 2>&1)"
run_install --workspace-image fixture-workspace:latest --pg-max-connections 500 box
assert_ok "the dry run on a fresh host says it would create devbox-postgres" \
  contains "would create devbox-postgres" "$dry_out"
assert_ok "and the real run on that same fresh host did exactly that" \
  contains "live now" "$inst_out"

FAKE_PG_EXISTS="1"
dry_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$SSH_LOG" SSH_N="$SSH_N" \
  REMOTE_DIR="$REMOTE_DIR" FAKE_HOST_PG="$FAKE_HOST_PG" FAKE_PG_EXISTS="$FAKE_PG_EXISTS" \
  bash "$REPO/server/install.sh" --dry-run --workspace-image fixture-workspace:latest \
  --pg-max-connections 500 box 2>&1)"
run_install --workspace-image fixture-workspace:latest --pg-max-connections 500 box
assert_ok "the dry run on a host that already runs devbox-postgres says ALTER SYSTEM" \
  contains "would apply ALTER SYSTEM SET max_connections" "$dry_out"
assert_ok "and the real run on that same host really sent it, not docker run" \
  contains "ALTER SYSTEM SET max_connections = 500" "$(alter_system_call)"

# ── a cap with a leading zero ────────────────────────────────────────────────
#
# _require_positive_int's own rule in server/bin/devbox-pool: bash arithmetic
# reads 0500 as octal 320, so a typo here would not fail, it would silently
# record a smaller cap than the one an operator typed. Refused before either
# docker command below ever sees it.
FAKE_HOST_PG=""
FAKE_PG_EXISTS="0"
run_install --workspace-image fixture-workspace:latest --pg-max-connections 0500 box
assert_eq "2" "$inst_rc" "a cap with a leading zero is refused"
assert_ok "the refusal names the value" contains "0500" "$inst_err"
assert_ok "and states the rule, no leading zero" contains "no leading zero" "$inst_err"
assert_fail "and nothing reached the postgres section at all" \
  contains "docker run -d --name devbox-postgres" "$(ssh_log)"
assert_fail "the alter path was not reached either" \
  contains "ALTER SYSTEM" "$(ssh_log)"

# ── a cap that is not a number ────────────────────────────────────────────────
run_install --workspace-image fixture-workspace:latest --pg-max-connections nine box
assert_eq "2" "$inst_rc" "a word rather than a number is refused"
assert_fail "and nothing reached docker" contains "docker run" "$(ssh_log)"

# ── zero itself ───────────────────────────────────────────────────────────────
#
# max_connections=0 is not a smaller pool, it is a Postgres that accepts no
# connection at all, including the one this script itself needs to apply
# anything further. Refused with the rest.
run_install --workspace-image fixture-workspace:latest --pg-max-connections 0 box
assert_eq "2" "$inst_rc" "zero is refused"

# ── the option is discoverable ───────────────────────────────────────────────
usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
assert_ok "the usage line names --pg-max-connections" contains "--pg-max-connections" "$usage"

# ═══ deploy.sh: the file that carries it from the deployment ═════════════════
#
# Driven against a fake checkout, so the two programs that change a machine
# are stubs that record their argv. tests/test-deploy.sh covers the rest of
# this command; only the connection cap is asserted here.
T="$TMP/checkout"
mkdir -p "$T/server/bin" "$T/server/workspace/features"
cp "$REPO/deploy.sh" "$T/deploy.sh"
cp "$REPO/server/workspace/render.sh" "$T/server/workspace/render.sh"
# The real key tool too: deploy.sh builds its build-arg string and the image key with it.
cp "$REPO/server/workspace/image-key.sh" "$T/server/workspace/image-key.sh"
printf 'FROM debian:trixie-slim\nRUN true\n' >"$T/server/workspace/Dockerfile.base"
printf '# a fragment with no build argument\nRUN true\n' >"$T/server/workspace/features/alpha.Dockerfile"
printf 'alpha\n' >"$T/server/workspace/features/alpha.probe"

INSTALL_LOG="$TMP/install.log"
CHECK_LOG="$TMP/check.log"
DEPLOY_SSH_LOG="$TMP/deploy-ssh.log"
cat >"$TMP/bin/deploy-ssh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"bash -s"*)   cat >/dev/null; printf '%s\n' "${FAKE_WS_STATE-}"; exit 0 ;;
  *"mktemp -d"*) printf '/tmp/devbox-build.aB3xY9\n'; exit 0 ;;
  *"cat >"*)     cat >/dev/null; exit 0 ;;
esac
exit 0
STUB
# install.sh is asked twice on a full run: once with --dry-run, which is how
# deploy.sh reads back the resolved image name, and once for real. Both argv
# lines are recorded, because the cap has to travel on BOTH: the dry run's
# output is reprinted as this command's plan, and a plan made without the cap
# contradicts the run it is read to approve.
cat >"$T/server/install.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$INSTALL_LOG"
case " $* " in
  *" --dry-run "*)
    printf 'dry run: nothing is changed on that host\n'
    printf '    workspace image: fixture-workspace:latest (from --workspace-image)\n'
    exit 0 ;;
esac
exit 0
STUB
cat >"$T/server/bin/devbox-image-check" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$CHECK_LOG"
exit 0
STUB
chmod +x "$T/server/install.sh" "$T/server/bin/devbox-image-check"

CONF="$TMP/deploy.conf"
dep_out=""; dep_err=""; dep_rc=0
conf() { printf '%s\n' "$@" >"$CONF"; }
deploy() {
  : >"$INSTALL_LOG"; : >"$CHECK_LOG"; : >"$DEPLOY_SSH_LOG"
  cp "$TMP/bin/deploy-ssh" "$TMP/bin/ssh"
  dep_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$DEPLOY_SSH_LOG" \
    INSTALL_LOG="$INSTALL_LOG" CHECK_LOG="$CHECK_LOG" FAKE_WS_STATE='tag none' \
    bash "$T/deploy.sh" --config "$CONF" "$@" 2>"$TMP/dep.err")"
  dep_rc=$?
  dep_err="$(cat "$TMP/dep.err")"
  return 0
}
real_install_call() { grep -v -- '--dry-run' "$INSTALL_LOG"; }
dry_install_call()  { grep -- '--dry-run' "$INSTALL_LOG"; }

# ── the deployment sets a cap ────────────────────────────────────────────────
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_FEATURES="alpha"' 'DEVBOX_MAX_JOBS=3' 'DEVBOX_PG_MAX_CONNECTIONS=500'
deploy --yes
assert_eq "0" "$dep_rc" "a deployment that sets a connection cap completes"
assert_ok "the provisioning call carries the option" \
  contains "--pg-max-connections" "$(real_install_call)"
assert_ok "with the value the config gave it" \
  contains "--pg-max-connections 500" "$(real_install_call)"
assert_ok "the dry run that produces the printed plan carries it too" \
  contains "--pg-max-connections 500" "$(dry_install_call)"
assert_ok "and the operator is told which cap this run is applying" \
  contains "postgres: max_connections=500" "$dep_out"

# ── the deployment sets none ─────────────────────────────────────────────────
#
# NOTHING is passed. install.sh's own resolver is what supplies the 300
# default; a default spelled here as well would be a second copy of it to
# keep true.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_FEATURES="alpha"' 'DEVBOX_MAX_JOBS=3'
deploy --yes
assert_eq "0" "$dep_rc" "a deployment that sets no connection cap completes"
assert_fail "the provisioning call passes no --pg-max-connections at all" \
  contains "--pg-max-connections" "$(real_install_call)"
assert_fail "and the dry run passes none either, so the plan matches the run" \
  contains "--pg-max-connections" "$(dry_install_call)"
assert_ok "the provisioning call still happened" \
  contains "fixture-workspace:latest" "$(real_install_call)"
assert_ok "and the operator is told install.sh still applies a real cap" \
  contains "gets the 300 default" "$dep_out"

# ── a cap with a leading zero ────────────────────────────────────────────────
#
# The value crosses two machines to become an argument of a `docker run` and
# an `ALTER SYSTEM SET` that both run as root, so it is checked on the laptop
# that reads the config, before the first ssh.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_PG_MAX_CONNECTIONS=0500'
deploy --yes
assert_eq "2" "$dep_rc" "a connection cap with a leading zero exits 2"
assert_ok "the refusal names the key and the value" \
  contains "DEVBOX_PG_MAX_CONNECTIONS '0500'" "$dep_err"
assert_ok "and states the rule, no leading zero" contains "no leading zero" "$dep_err"
assert_eq "" "$(cat "$INSTALL_LOG")" "and install.sh was never asked to do anything"
assert_eq "" "$(cat "$DEPLOY_SSH_LOG")" "and nothing was contacted"

# ── a cap that is not a number ────────────────────────────────────────────────
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_PG_MAX_CONNECTIONS=nine'
deploy --yes
assert_eq "2" "$dep_rc" "a connection cap that is not a number is refused"
assert_eq "" "$(cat "$DEPLOY_SSH_LOG")" "and nothing was contacted"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
