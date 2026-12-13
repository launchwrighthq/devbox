#!/bin/bash
# DEVBOX_WORKSPACE_MEMORY, followed through the three files that carry it.
#
# The cap was the literal `--memory=16g` in devbox-runner, and that is an
# INSTANCE value: it is one box's RAM divided by that box's DEVBOX_MAX_JOBS,
# written into a file that is installed on any host. The rule it broke is that
# this half describes a KIND of machine and never one machine.
# The value belongs in /etc/devbox/config beside the image name and the feature
# list, and it gets there the way those two do: deploy.sh reads the deployment's
# config, install.sh writes the host's, devbox-runner reads it back.
#
# The number matters as well as the plumbing. The pool bounds CPU through
# DEVBOX_WANT_TOKENS and the cgroup bounds memory through this key; the two were
# set independently, and a gate that forked more pytest workers than a 16g
# container could hold was killed by the kernel with
# `constraint=CONSTRAINT_MEMCG`. tests/test-oom-report.sh covers what is said
# when that happens. This file covers the setting itself.
#
# Three properties, one per file:
#   devbox-runner  defaults to 16g, uses a recorded value, and refuses a
#                  malformed one BEFORE docker sees it
#   install.sh     takes both --workspace-memory spellings and writes the key
#   deploy.sh      passes the key through, and passes nothing when unset
#
# Hermetic. A fake `ssh`, a fake `scp` and a fake `docker` sit first on PATH and
# RECORD what they are handed, because "refused" means refused BEFORE the value
# crossed, and only a recorder can tell those apart. devbox-runner reads two
# absolute paths this file cannot own, so it is driven as a copy with those two
# paths redirected into the mktemp dir; the redirection is asserted rather than
# assumed. Nothing here opens a connection, starts a container, or writes
# outside one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ devbox-runner: the file that spends the value ═══════════════════════════
#
# The copy exists because two paths in this program are absolute and belong to a
# provisioned host: /etc/devbox/config, which a laptop that happens to have one
# would otherwise feed into every case below, and /run/devbox-locks, which no
# test may create. Both are redirected into the mktemp dir.
#
# The redirection is ASSERTED. A source that renamed either path would leave
# this half driving a program with no fixture behind it: /etc/devbox/config
# unreadable is a silent default, and that is the shape of green this repository
# exists to prevent.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
CONFIG="$TMP/etc-config"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$TMP/locks#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_ok "the copy under test reads the fixture config file, not the host's" \
  grep -q "$CONFIG" "$RUNNER"
assert_fail "and no real /etc/devbox/config read survives in it" \
  grep -q "/etc/devbox/config" "$RUNNER"
assert_ok "the copy takes its lock inside the fixture directory" \
  grep -q "$TMP/locks" "$RUNNER"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# One line per invocation, which is what the refusal cases read: a cap that was
# refused after `docker run` was sent is not a cap that was refused. `inspect`
# fails, because a workspace that already exists never reaches the `docker run`
# this file is about; every other verb succeeds silently, so the run gets past
# the readiness loop, the password file and the socat guard to its DSN.
# `exec -i` reads stdin, the way the real psql does. The runner pipes its role SQL
# into it under pipefail, so a fake that exits unread made printf hit a broken pipe
# whenever the fake won the race, and the run failed as a rolled-back role
# transaction on a loaded machine only.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$1" in
  inspect) exit 1 ;;
esac
[ "${1-} ${2-}" != "exec -i" ] || cat >/dev/null
exit 0
STUB
chmod +x "$TMP/bin/docker"
DOCKER_LOG="$TMP/docker.log"

SLUG="laptop-capfix-main-a1b2c3"
MACHINE_ID="0123456789abcdef0123456789abcdef"
run_out=""; run_err=""; run_rc=0
run_ensure() {
  : >"$DOCKER_LOG"
  run_out="$(env PATH="$TMP/bin:$PATH" DOCKER_LOG="$DOCKER_LOG" \
    bash "$RUNNER" ensure-workspace "$SLUG" "$MACHINE_ID" 2>"$TMP/run.err")"
  run_rc=$?
  run_err="$(cat "$TMP/run.err")"
  return 0
}
# The `docker run` that creates the workspace, and only that one. Read out of
# the recorder rather than predicted, so the assertion is about what docker was
# actually handed.
created_with() { grep '^run -d' "$DOCKER_LOG" | head -1; }
docker_saw_nothing() { [ ! -s "$DOCKER_LOG" ]; }
# The config file this host records. Written per case; removed for the case
# where the host has none at all.
write_config() { printf '%s\n' "$@" >"$CONFIG"; }
no_config() { rm -f "$CONFIG"; }

# ── a host that has never been redeployed ────────────────────────────────────
#
# The default IS the old literal, and that is the whole compatibility claim of
# this change: a devbox provisioned before the key existed keeps the cap it has
# always had, with no edit and no redeploy.
no_config
run_ensure
assert_eq "0" "$run_rc" "ensure-workspace completes with no config file at all"
assert_ok "a host that records nothing still gets the 16g cap it had before" \
  contains "--memory=16g" "$(created_with)"

# A config file that exists and simply does not carry the key is the same case,
# and it is a different code path: the file is sourced, and the key is absent
# from what it sets.
write_config 'DEVBOX_WORKSPACE_IMAGE=some-host-workspace:latest'
run_ensure
assert_eq "0" "$run_rc" "ensure-workspace completes with a config that omits the key"
assert_ok "a config without the key falls back to the same 16g" \
  contains "--memory=16g" "$(created_with)"
assert_ok "and the run really is reading that file: the image comes out of it too" \
  contains "some-host-workspace:latest" "$(created_with)"

# ── a host that records one ──────────────────────────────────────────────────
write_config 'DEVBOX_WORKSPACE_MEMORY=12g'
run_ensure
assert_eq "0" "$run_rc" "ensure-workspace completes with a recorded cap"
assert_ok "the recorded cap is what docker is given" \
  contains "--memory=12g" "$(created_with)"
assert_fail "and the old hardcoded 16g is gone from that command" \
  contains "--memory=16g" "$(created_with)"
# The cap did not disturb the verb's own contract. ensure-workspace's stdout
# carries the DSN and nothing else, which is what client/libexec/devbox-verify's
# `case "$DSN" in postgresql*)` shape check has to have something real to
# enforce: a diagnostic printed beside the new flag would corrupt that value on
# every workspace's first call.
assert_eq "1" "$(printf '%s\n' "$run_out" | wc -l | tr -d ' ')" \
  "ensure-workspace still prints exactly one line on stdout"
assert_ok "and that line is still the DSN" contains "postgresql" "$run_out"

# Docker's unit is a byte count with an optional k, m or g, so a host is free to
# record any of them. 16384m is 16g written the other way, which is what a
# deployment dividing a measured budget produces.
write_config 'DEVBOX_WORKSPACE_MEMORY=16384m'
run_ensure
assert_ok "a cap in megabytes is passed through as written" \
  contains "--memory=16384m" "$(created_with)"
write_config 'DEVBOX_WORKSPACE_MEMORY=17179869184'
run_ensure
assert_ok "a cap in bare bytes is passed through as written" \
  contains "--memory=17179869184" "$(created_with)"

# --memory-reservation is deliberately NOT this key. It is the soft floor the
# scheduler uses under pressure, the cap is the hard limit the kernel kills at,
# and only the second one is the number a deployment divides. A change that made
# one key set both would silently reserve 12g per workspace on a 32G box.
write_config 'DEVBOX_WORKSPACE_MEMORY=12g'
run_ensure
assert_ok "the soft reservation stays the literal 4g the file has always used" \
  contains "--memory-reservation=4g" "$(created_with)"

# ── a value that is not a size ───────────────────────────────────────────────
#
# The value is typed by hand into a file on the devbox and then interpolated
# into a `docker run` that runs as root. It gets the rule
# client/libexec/devbox-verify's require_safe_name follows, and the recorder is
# what proves the word "before": a refusal that arrived after the command was
# sent is not a refusal.
write_config 'DEVBOX_WORKSPACE_MEMORY="12g; id"'
run_ensure
assert_eq "2" "$run_rc" "a cap holding a shell metacharacter is refused"
assert_ok "and nothing at all reached docker" docker_saw_nothing
assert_ok "the refusal names the key" contains "DEVBOX_WORKSPACE_MEMORY" "$run_err"
assert_ok "and the value it refused" contains "12g; id" "$run_err"
assert_ok "and the file to go and fix" contains "$CONFIG" "$run_err"

# 16gb is the typo a person actually makes, and it is the one that proves this
# check is a real pattern rather than a metacharacter blocklist. Docker takes
# ONE unit letter; `gb` is not a unit and the daemon would refuse it minutes
# into a provision instead of here.
write_config 'DEVBOX_WORKSPACE_MEMORY=16gb'
run_ensure
assert_eq "2" "$run_rc" "16gb, a size docker does not accept, is refused"
assert_ok "and nothing reached docker" docker_saw_nothing

write_config 'DEVBOX_WORKSPACE_MEMORY=sixteen'
run_ensure
assert_eq "2" "$run_rc" "a word rather than a number is refused"
assert_ok "and nothing reached docker" docker_saw_nothing

# A unit with no number in front of it. `--memory=g` is not a smaller cap, it is
# an argument docker cannot parse, and a pattern that allowed it would allow the
# empty string with a suffix stuck on.
write_config 'DEVBOX_WORKSPACE_MEMORY=g'
run_ensure
assert_eq "2" "$run_rc" "a bare unit with no digits is refused"
assert_ok "and nothing reached docker" docker_saw_nothing

# A cap written with a space is two arguments, not one size.
write_config 'DEVBOX_WORKSPACE_MEMORY="16 g"'
run_ensure
assert_eq "2" "$run_rc" "a cap holding a space is refused"
assert_ok "and nothing reached docker" docker_saw_nothing

# An explicitly empty value. The key is present and says nothing, which is a
# line an operator half-edited. devbox-runner reads it with `:-`, the same
# expansion DEVBOX_WORKSPACE_IMAGE beside it uses, so an empty value takes the
# default rather than being named as the typo it probably is. What is asserted
# here is the half both readings agree on and the half that matters to the
# daemon: docker is never handed an empty --memory.
write_config 'DEVBOX_WORKSPACE_MEMORY='
run_ensure
assert_eq "0" "$run_rc" "an empty value does not abort the run"
assert_ok "and docker gets the default cap rather than an empty one" \
  contains "--memory=16g" "$(created_with)"

# ── the check belongs to the verb that spends the value ──────────────────────
#
# NOT to the read at the top of the file. A check there would refuse every verb,
# `version` included, and the client discards that verb's stderr and reports the
# server as missing or too old. A mistyped memory line would then reach a
# developer as "run 'devbox server install'", which is the misattribution this
# whole round of work exists to end.
write_config 'DEVBOX_WORKSPACE_MEMORY=16gb'
ver_out="$(env PATH="$TMP/bin:$PATH" DOCKER_LOG="$DOCKER_LOG" bash "$RUNNER" version 2>&1)"
ver_rc=$?
assert_eq "0" "$ver_rc" "the version handshake still answers on a host with a mistyped cap"
assert_ok "and answers with the protocol and a fingerprint, not a refusal" \
  grep -qE '^[0-9]+ [0-9a-f]{64}$' <<<"$ver_out"

# ═══ install.sh: the file that writes the key ════════════════════════════════
#
# Driven whole, against a fake ssh and a fake scp, because the write is the last
# step of a provision and a shortcut past the rest would test a path no operator
# takes. Every remote command is recorded WITH its stdin, so the config write can
# be replayed below rather than pattern-matched.
SSH_LOG="$TMP/ssh.log"
SSH_N="$TMP/ssh.n"
REMOTE_DIR="$TMP/remote"
mkdir -p "$REMOTE_DIR"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  # The three read-backs, told apart by the key each one sources rather than by
  # the whole command string. Each answers as a host that records nothing, so
  # every case below is a fresh box and the option under test is what decides.
  *DEVBOX_WORKSPACE_IMAGE*) printf '' ;;
  *DEVBOX_FEATURES*) printf '' ;;
  *"cap %s"*)
    printf 'cap %s\n' "${FAKE_HOST_CAP-}"
    printf 'jobs 3\ntotal 67108864\n' ;;
  # Every script install.sh sends on stdin, kept whole beside the command string
  # that runs it, so the config write can be replayed exactly as the remote shell
  # runs it. Draining stdin is not optional: an unread pipe closes under the
  # writer.
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    printf '%s' "${*: -1}" >"$REMOTE_DIR/$n.cmd"
    cat >"$REMOTE_DIR/$n.in" ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"
# scp is reached by deploy_file for the library, the probes and the three
# executables. It copies nothing here; the files it would carry are not what
# this file is about.
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/scp"
chmod +x "$TMP/bin/scp"
# The replayed config write runs `chown root:root` on its temp file, which no
# test may do. Stubbed to a no-op so the rest of that script, which is the part
# under test, runs as written.
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/chown"
chmod +x "$TMP/bin/chown"

inst_out=""; inst_err=""; inst_rc=0
HOST_CAP=""
run_install() {
  : >"$SSH_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  inst_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$SSH_LOG" SSH_N="$SSH_N" \
    REMOTE_DIR="$REMOTE_DIR" FAKE_HOST_CAP="$HOST_CAP" \
    bash "$REPO/server/install.sh" "$@" 2>"$TMP/inst.err")"
  inst_rc=$?
  inst_err="$(cat "$TMP/inst.err")"
  return 0
}

# Replays the remote script that writes /etc/devbox/config, exactly as the
# remote shell runs it: the recorded command string, with the recorded script on
# its stdin. The one edit is the directory, redirected into the mktemp dir,
# because this laptop owns no /etc/devbox.
#
# Replaying rather than grepping is the same decision tests/test-devbox-requires.sh
# makes about the probe script it renders. A `grep DEVBOX_WORKSPACE_MEMORY` over
# the script text passes on a write that is spelled correctly and lands in the
# wrong file, or that a `filters` line strips straight back out; running it
# produces the file devbox-runner will actually source.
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

# ── both spellings ───────────────────────────────────────────────────────────
#
# Two, because the two-word form is what an operator types and the `=` form is
# what a caller passing a possibly-empty value uses. --workspace-image and
# --features already carry both, and a third key that took only one would be a
# third rule to remember.
run_install --workspace-image fixture-workspace:latest --workspace-memory 12g box
assert_eq "0" "$inst_rc" "install.sh accepts --workspace-memory as two words"
assert_ok "the provision reports itself green" contains "provision: green" "$inst_out"
assert_ok "the config write reached the host and could be replayed" replay_config_write
assert_ok "the file it wrote records the cap" \
  contains "DEVBOX_WORKSPACE_MEMORY=12g" "$(written_config)"
assert_ok "beside the image, which the same write carries" \
  contains "DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest" "$(written_config)"

run_install --workspace-image fixture-workspace:latest --workspace-memory=12g box
assert_eq "0" "$inst_rc" "install.sh accepts the --workspace-memory=value spelling too"
assert_ok "the config write reached the host and could be replayed" replay_config_write
assert_ok "and writes the same key from it" \
  contains "DEVBOX_WORKSPACE_MEMORY=12g" "$(written_config)"

# ── the key devbox-runner then reads ─────────────────────────────────────────
#
# The two halves joined. install.sh writes the file, devbox-runner sources it,
# and this is the one assertion that proves the spelling agrees across the
# machine boundary: the file install.sh actually produced is handed to the
# program that spends the value.
cp "$TMP/etc/config" "$CONFIG"
run_ensure
assert_ok "the file install.sh wrote is the file devbox-runner caps from" \
  contains "--memory=12g" "$(created_with)"

# ── a provision that says nothing about the cap ──────────────────────────────
#
# No option and a host that records none. devbox-runner carries the default, in
# one place, and a number written here would be a second copy of it to keep true.
HOST_CAP=""
run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "install.sh completes with no --workspace-memory at all"
assert_ok "the config write still happened, for the image" replay_config_write
assert_fail "and it records no cap, so the runner's own default stands" \
  contains "DEVBOX_WORKSPACE_MEMORY" "$(written_config)"

# A host that already records one keeps it. A routine re-provision must never
# quietly move a live box's cap, which is the rule resolve_workspace_image was
# written for and the reason this key follows it.
HOST_CAP="12g"
run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "install.sh completes against a host that already records a cap"
assert_ok "the run reports the value it adopted rather than a new one" \
  contains "12g" "$inst_out"

# ── a cap that is not a size ─────────────────────────────────────────────────
#
# install.sh interpolates this value into a command that runs as root on another
# machine, so it is checked on this side too. devbox-runner checking its own
# config does not make this redundant: that check runs after the value has
# already been written to the host, and it refuses one verb rather than the
# provision that recorded it.
HOST_CAP=""
run_install --workspace-image fixture-workspace:latest --workspace-memory '12g; id' box
assert_eq "2" "$inst_rc" "a cap holding a shell metacharacter is refused"
assert_ok "the refusal names the value" contains "12g; id" "$inst_err"
assert_fail "and it never reached the host" grep -q '12g; id' "$SSH_LOG"

run_install --workspace-image fixture-workspace:latest --workspace-memory 16gb box
assert_eq "2" "$inst_rc" "16gb is refused here too, on the same rule the runner applies"
assert_fail "and it never reached the host" grep -q '16gb' "$SSH_LOG"

# ── the option is discoverable ───────────────────────────────────────────────
usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
assert_ok "the usage line names --workspace-memory" contains "--workspace-memory" "$usage"

# ═══ deploy.sh: the file that carries it from the deployment ═════════════════
#
# The deployment config is the one place a human writes this number, because it
# is the only file that also holds DEVBOX_MAX_JOBS: the cap times the job count
# is the budget, and 16g times 3 is 48G of a 64G box. deploy.sh's whole job for
# this key is to hand it to install.sh, or to hand over nothing at all.
#
# Driven against a fake checkout, so the two programs that change a machine are
# stubs that record their argv. tests/test-deploy.sh covers the rest of this
# command; only the cap is asserted here.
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
# install.sh is asked twice on a full run and for two different things: once with
# --dry-run, which is how deploy.sh reads back the resolved image name, and once
# for real. Both argv lines are recorded, because the cap has to travel on BOTH:
# the dry run's output is reprinted as this command's plan, and a plan made
# without the cap contradicts the run it is read to approve.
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
  # The fake ssh is installed under its real name only for this section, because
  # the install.sh half above needs a different one. Copied rather than switched
  # on an environment variable, so neither stub has to know about the other.
  cp "$TMP/bin/deploy-ssh" "$TMP/bin/ssh"
  dep_out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$DEPLOY_SSH_LOG" \
    INSTALL_LOG="$INSTALL_LOG" CHECK_LOG="$CHECK_LOG" FAKE_WS_STATE='tag none' \
    bash "$T/deploy.sh" --config "$CONF" "$@" 2>"$TMP/dep.err")"
  dep_rc=$?
  dep_err="$(cat "$TMP/dep.err")"
  return 0
}
# The provisioning call, which is every install.sh invocation that is not the
# read-only --dry-run one. Asserted apart from the dry run because only this one
# changes the host, and a key that travelled on the plan and not on the run is
# the exact failure this pair catches.
real_install_call() { grep -v -- '--dry-run' "$INSTALL_LOG"; }
dry_install_call()  { grep -- '--dry-run' "$INSTALL_LOG"; }

# ── the deployment sets a cap ────────────────────────────────────────────────
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_FEATURES="alpha"' 'DEVBOX_MAX_JOBS=3' 'DEVBOX_WORKSPACE_MEMORY=12g'
deploy --yes
assert_eq "0" "$dep_rc" "a deployment that sets a cap completes"
assert_ok "the provisioning call carries the option" \
  contains "--workspace-memory" "$(real_install_call)"
assert_ok "with the value the config gave it" \
  contains "--workspace-memory 12g" "$(real_install_call)"
assert_ok "the dry run that produces the printed plan carries it too" \
  contains "--workspace-memory 12g" "$(dry_install_call)"
assert_ok "and the operator is told which cap this run is applying" \
  contains "memory:   12g" "$dep_out"

# ── the deployment sets none ─────────────────────────────────────────────────
#
# NOTHING is passed. An empty --workspace-memory is a value install.sh refuses,
# and a default spelled here would be a second copy of devbox-runner's own: a
# deployment that says nothing must leave the host on the cap it already records.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_FEATURES="alpha"' 'DEVBOX_MAX_JOBS=3'
deploy --yes
assert_eq "0" "$dep_rc" "a deployment that sets no cap completes"
assert_fail "the provisioning call passes no --workspace-memory at all" \
  contains "--workspace-memory" "$(real_install_call)"
assert_fail "and the dry run passes none either, so the plan matches the run" \
  contains "--workspace-memory" "$(dry_install_call)"
assert_ok "the provisioning call still happened" \
  contains "fixture-workspace:latest" "$(real_install_call)"
assert_ok "and the operator is told the host keeps the cap it already records" \
  contains "not set, so box keeps the cap it already records" "$dep_out"

# ── a cap that would reach a remote root shell ───────────────────────────────
#
# The value crosses two machines to become an argument of a `docker run` that
# runs as root, so it is checked on the laptop that reads the config, before the
# first ssh. The recorders are what prove "before".
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  "DEVBOX_WORKSPACE_MEMORY='12g; id'"
deploy --yes
assert_eq "2" "$dep_rc" "a cap holding a shell metacharacter exits 2"
assert_ok "the refusal names the key and the value" \
  contains "DEVBOX_WORKSPACE_MEMORY '12g; id'" "$dep_err"
assert_ok "and the config file it came from" contains "$CONF" "$dep_err"
assert_eq "" "$(cat "$INSTALL_LOG")" "and install.sh was never asked to do anything"
assert_eq "" "$(cat "$DEPLOY_SSH_LOG")" "and nothing was contacted"

conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=fixture-workspace:latest' \
  'DEVBOX_WORKSPACE_MEMORY=16gb'
deploy --yes
assert_eq "2" "$dep_rc" "16gb is refused on this side too"
assert_eq "" "$(cat "$DEPLOY_SSH_LOG")" "and nothing was contacted"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
