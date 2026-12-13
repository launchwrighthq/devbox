#!/bin/bash
# deploy.sh's refusals, run as a real process.
#
# Every case here is refused BEFORE the first ssh, which is what makes this file
# hermetic: it opens no connection, runs no docker and writes nothing outside one
# mktemp -d. An `ssh` that records being called sits first on PATH throughout, and
# the last assertion proves it was never reached, so a future edit that moves a
# check after the connection fails this file rather than starting to need a host.
#
# deploy.sh addresses its payloads from beside itself, so the copy under test runs
# out of a fake checkout: a base, two feature fragments and stubs for the three
# programs it calls. That is also the list of what deploy.sh needs from a
# checkout, written down where a change to it has to be noticed.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
mkdir -p "$T/server/bin" "$T/server/workspace/features" "$T/bin"
cp "$REPO/deploy.sh" "$T/deploy.sh"
# The three programs deploy.sh runs. None of them is reached by any case here:
# every one is refused first, and a stub that exits 99 makes that loud rather
# than silent if it ever stops being true.
for f in "$T/server/install.sh" "$T/server/bin/devbox-image-check" "$T/server/workspace/render.sh"; do
  printf '#!/bin/bash\nexit 99\n' >"$f"
  chmod +x "$f"
done
# The real key tool: deploy.sh builds its build-arg string with it before the
# first connection, and a stub there would refuse every case for that reason.
cp "$REPO/server/workspace/image-key.sh" "$T/server/workspace/image-key.sh"
printf 'FROM debian:trixie-slim\n' >"$T/server/workspace/Dockerfile.base"
printf '# a fragment with no build argument\nRUN true\n' >"$T/server/workspace/features/alpha.Dockerfile"
printf '# a fragment with no build argument\nRUN true\n' >"$T/server/workspace/features/beta.Dockerfile"

# An ssh that records the attempt instead of making it. No case below may reach
# it, and the last assertion is what says so.
cat >"$T/bin/ssh" <<'STUB'
#!/bin/bash
echo "$*" >>"$DEVBOX_TEST_SSH_LOG"
exit 255
STUB
chmod +x "$T/bin/ssh"
SSH_LOG="$TMP/ssh-calls"
: >"$SSH_LOG"

out=""; err=""; rc=0
# The config is written per case and always at the same path, so a refusal
# message can be matched without the path being part of the expectation.
CONF="$TMP/deploy.conf"
deploy() {
  printf '%s\n' "$@" >"$CONF"
  out="$(PATH="$T/bin:$PATH" DEVBOX_TEST_SSH_LOG="$SSH_LOG" \
        bash "$T/deploy.sh" --config "$CONF" --dry-run 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the arguments ────────────────────────────────────────────────────────────
out="$(bash "$T/deploy.sh" 2>"$TMP/err")"; rc=$?; err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "no --config exits 2"
assert_ok "no --config prints the usage on stderr" contains "usage: deploy.sh --config" "$err"
# A deployer scripts this command, so anything on stdout is data to whoever
# wrapped it. A diagnostic belongs on stderr even when it is the whole answer,
# which is the rule tests/test-cli-dispatch.sh already holds the client to.
assert_eq "" "$out" "no --config writes nothing to stdout"

out="$(bash "$T/deploy.sh" --config "$CONF" some-host 2>"$TMP/err")"; rc=$?; err="$(cat "$TMP/err")"
# server/install.sh takes its host as a positional, so this is the typo an
# operator's shell history invites. Ignoring it would deploy the machine the
# config names while the operator reads back the host they typed.
assert_eq "2" "$rc" "a positional argument exits 2"
assert_ok "a positional argument is named back" contains "unexpected argument 'some-host'" "$err"

out="$(bash "$T/deploy.sh" --config "$TMP/no-such-file" 2>"$TMP/err")"; rc=$?; err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "an unreadable config exits 2"
assert_ok "an unreadable config is named" contains "cannot read config file" "$err"
assert_eq "" "$out" "an unreadable config writes nothing to stdout"

# ── the config ───────────────────────────────────────────────────────────────
deploy '# a config with no host in it'
assert_eq "2" "$rc" "a config with no DEVBOX_DEPLOY_HOST exits 2"
assert_ok "the missing key is named" contains "sets no DEVBOX_DEPLOY_HOST" "$err"

# The config is sourced in a subshell and only the expected keys come back, so a
# stray line cannot set a variable deploy.sh uses for something else. HOST is the
# variable DEVBOX_DEPLOY_HOST lands in: if the file could reach it, this config
# would have a host and the run would carry on to the ssh below.
deploy 'HOST=somewhere' 'ASSUME_YES=1' 'DRY_RUN=0'
assert_eq "2" "$rc" "a config that sets deploy.sh's own variables still has no host"
assert_ok "the stray assignment did not become the host" contains "sets no DEVBOX_DEPLOY_HOST" "$err"

deploy "DEVBOX_DEPLOY_HOST='-oProxyCommand=id'"
# ssh reads a leading dash as an option, and -oProxyCommand= runs a command on
# the laptop before any connection is attempted.
assert_eq "2" "$rc" "a host starting with a dash is refused"
assert_ok "the host refusal says why a dash is refused" contains "ssh reads as an option" "$err"

deploy 'DEVBOX_DEPLOY_HOST=box' "DEVBOX_WORKSPACE_IMAGE='img;id'"
assert_eq "2" "$rc" "an image name outside the Docker reference character set is refused"

deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_TOTAL_TOKENS=40cores'
assert_eq "2" "$rc" "a DEVBOX_TOTAL_TOKENS that is not an integer is refused"

# ── the feature list ─────────────────────────────────────────────────────────
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha ../../etc/passwd"'
assert_eq "2" "$rc" "a feature name that walks out of the manifest is refused"

deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha gamma"'
assert_eq "2" "$rc" "an unknown feature exits 2"
assert_ok "an unknown feature is named" contains "unknown feature 'gamma'" "$err"
# A message that names the bad feature without naming the good ones sends the
# reader into the features directory to find out.
assert_ok "an unknown feature lists what the checkout carries" contains "carries: alpha beta" "$err"
assert_fail "the refusal itself stays off stdout, where a caller reads data" \
  contains "unknown feature" "$out"

deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha beta alpha"'
assert_eq "2" "$rc" "a feature named twice exits 2, rather than rendering its fragment twice"

deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_EXTRA_DOCKERFILE=/nowhere/extra.Dockerfile'
assert_eq "2" "$rc" "a DEVBOX_EXTRA_DOCKERFILE that cannot be read is refused before the build"

# ── the build arguments, read out of the fragments ───────────────────────────
#
# An unset build argument expands to an empty string inside the build, which
# turns a pin into whatever the distribution ships that day. The fragment refuses
# that minutes into a build on the host; deploy.sh refuses it before the ssh.
printf 'ARG DEVBOX_ALPHA_VERSION\nRUN true\n' >"$T/server/workspace/features/alpha.Dockerfile"
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
assert_eq "2" "$rc" "a required build argument with no value in the config is refused"
assert_ok "the refusal names the feature and the key" contains "feature alpha requires the build argument DEVBOX_ALPHA_VERSION" "$err"

deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_ALPHA_VERSION="1.0 && id"'
assert_eq "2" "$rc" "a build argument holding a space and a shell operator is refused"

# A pin for a feature this deployment does not select is ignored rather than sent
# to a build with no ARG to receive it. This is the one case that passes every
# check and reaches the ssh, where the stub refuses the connection: exit 3 is
# deploy.sh's "the host is unreachable", so it is the proof that nothing in the
# config stopped the run.
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="beta"' 'DEVBOX_ALPHA_VERSION=1.0'
assert_eq "3" "$rc" "a pin for an unselected feature is ignored, and the run reaches the host"

# The config key IS the argument's name, so an argument named anything else can
# never be filled. Refused by name rather than left to fail as an empty string.
printf 'ARG SOME_VERSION\nRUN true\n' >"$T/server/workspace/features/alpha.Dockerfile"
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
assert_eq "2" "$rc" "a defaultless ARG that is not DEVBOX_-named is refused"

# Left alone, this argument would take the value of a key that means something
# else, and the build would be handed the feature list as a version string.
printf 'ARG DEVBOX_FEATURES\nRUN true\n' >"$T/server/workspace/features/alpha.Dockerfile"
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
assert_eq "2" "$rc" "an ARG that collides with a deployment key is refused"

# ── the firewall key ─────────────────────────────────────────────────────────
#
# infra/deploy reads DEVBOX_FIREWALL, and deploy.sh names it too. Any other
# DEVBOX_ key deploy.sh does not know is a possible build pin, and dropped when no
# fragment asks for it, so a firewall value deploy.sh did not know would vanish.
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="beta"' 'DEVBOX_FIREWALL=yes'
assert_eq "2" "$rc" "DEVBOX_FIREWALL other than 0 or 1 exits 2"
assert_ok "and the refusal names the key and the rule" contains "refusing DEVBOX_FIREWALL 'yes'" "$err"
printf 'ARG DEVBOX_FIREWALL\nRUN true\n' >"$T/server/workspace/features/gamma.Dockerfile"
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="gamma"' 'DEVBOX_FIREWALL=1'
assert_eq "2" "$rc" "a fragment ARG named DEVBOX_FIREWALL is refused as a deployment key"
assert_ok "by name" contains "declares ARG DEVBOX_FIREWALL, which is already a deployment key" "$err"
rm -f "$T/server/workspace/features/gamma.Dockerfile"

# ── the host keys of the late-binding queue ──────────────────────────────────
#
# Each reaches a root shell on the host through /etc/devbox/config, so each is
# refused here, before the first ssh, by the class server/install.sh checks it
# with. A refusal that came from install.sh instead would arrive many ssh calls
# later, which is the hours class's own recorded incident.
for bad in 'DEVBOX_HOLD_PREP_SECONDS=0900' 'DEVBOX_HOLD_PREP_SECONDS=0' 'DEVBOX_IDLE_CPUS=1.5' 'DEVBOX_IDLE_CPUS=10000' \
           'DEVBOX_CPU_LIMIT=2' 'DEVBOX_CPU_LIMIT=yes' 'DEVBOX_MEMORY_HEADROOM=12gb' \
           'DEVBOX_WORKSPACE_MEMORY_HIGH=0' 'DEVBOX_WORKSPACE_MEMORY_HIGH=2048g' \
           'DEVBOX_HEALTH_SWAP_MAX_PCT=5' 'DEVBOX_HEALTH_SWAP_MAX_PCT=050' \
           'DEVBOX_HEALTH_DISK_MAX_PCT=101' 'DEVBOX_HEALTH_DISK_MAX_PCT=095' 'DEVBOX_HEALTH_DISK_MAX_PCT=0' \
           'DEVBOX_SWAP_SIZE=16gb' "DEVBOX_SWAP_SIZE='16g;id'" 'DEVBOX_SWAP_SIZE=2048g'; do
  deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="beta"' "$bad"
  assert_eq "2" "$rc" "$bad is refused"
  assert_ok "and the refusal names the key" contains "refusing ${bad%%=*} '" "$err"
done
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="beta"' 'DEVBOX_WORKSPACE_MEMORY=16g' 'DEVBOX_WORKSPACE_MEMORY_HIGH=17g'
assert_eq "2" "$rc" "a soft memory limit above the workspace cap is refused"
assert_ok "and the refusal says why" contains "a soft limit above the kill limit never throttles anything" "$err"

# ── the checkout ─────────────────────────────────────────────────────────────
rm -f "$T/server/workspace/render.sh"
deploy 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="beta"'
assert_eq "2" "$rc" "a checkout with no render.sh is refused"
assert_ok "the missing payload is named by path" contains "server/workspace/render.sh" "$err"

# ── nothing above opened a connection ────────────────────────────────────────
#
# One ssh is expected, from the single case that is meant to get that far. Every
# other case is a refusal, and a refusal that reached a host would mean deploy.sh
# had started talking to a machine before it had finished reading its own config.
assert_eq "1" "$(grep -c . "$SSH_LOG")" \
  "exactly one case reached ssh, and it is the one that was supposed to"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
