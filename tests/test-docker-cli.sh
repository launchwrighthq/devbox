#!/bin/bash
# server/install.sh and deploy.sh: the docker command, not only the daemon.
#
# Debian 13's docker.io runs dockerd and only recommends docker-cli, which holds
# /usr/bin/docker. An image with APT::Install-Recommends "false" got a running
# daemon and no client, and deploy.sh then stopped with "docker is installed but
# does not answer". Both programs send one constant line that installs
# docker-cli by name when docker.io left no docker command. This file holds the
# two copies equal and replays the line against stub host programs.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# ── one line in two files ────────────────────────────────────────────────────
INSTALL_LINE="$(grep -m1 '^DOCKER_REMOTE=' "$REPO/server/install.sh")"
DEPLOY_LINE="$(grep -m1 '^DOCKER_REMOTE=' "$REPO/deploy.sh")"
assert_ok "server/install.sh carries the docker line" test -n "$INSTALL_LINE"
assert_eq "$INSTALL_LINE" "$DEPLOY_LINE" "deploy.sh carries the same line, byte for byte"
REMOTE="$(bash -c "$INSTALL_LINE"'; printf %s "$DOCKER_REMOTE"')"

# ── the line on a host, replayed against stub programs ───────────────────────
#
# PATH holds the stubs, bash and chmod alone, so this laptop's own docker cannot
# answer for the host's. The apt-get stub installs what FAKE_DOCKER_IO_CLI says
# docker.io brings: 1 is Debian 12, whose docker.io carries the client, and 0 is
# Debian 13 with recommends off.
HOSTBIN="$TMP/hostbin"
mkdir -p "$HOSTBIN"
# chmod too: the stub's new docker must be executable for has_docker, and bash's
# `command -v` reports a file in PATH that is not.
for tool in bash chmod; do ln -s "$(command -v "$tool")" "$HOSTBIN/$tool"; done
cat >"$HOSTBIN/apt-get" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$APT_LOG"
[ -z "${FAKE_APT_RC-}" ] || exit "$FAKE_APT_RC"
make_docker() { printf '#!/bin/bash\nexit 0\n' >"$HOSTBIN/docker"; chmod +x "$HOSTBIN/docker"; }
case "$*" in
  "install -y -qq docker.io") [ "${FAKE_DOCKER_IO_CLI:-0}" = 1 ] && make_docker ;;
  "install -y -qq docker-cli") make_docker ;;
esac
exit 0
STUB
chmod +x "$HOSTBIN/apt-get"
export APT_LOG="$TMP/apt.log" HOSTBIN
host_rc=0
on_host() {
  : >"$APT_LOG"
  host_rc=0
  env -i PATH="$HOSTBIN" APT_LOG="$APT_LOG" HOSTBIN="$HOSTBIN" \
    ${FAKE_APT_RC:+FAKE_APT_RC=$FAKE_APT_RC} ${FAKE_DOCKER_IO_CLI:+FAKE_DOCKER_IO_CLI=$FAKE_DOCKER_IO_CLI} \
    "$HOSTBIN/bash" -c "$REMOTE" >/dev/null 2>&1 || host_rc=$?
}
has_docker() { [ -x "$HOSTBIN/docker" ]; }
assert_fail "the replay finds no docker of this laptop" env -i PATH="$HOSTBIN" "$HOSTBIN/bash" -c 'command -v docker'

FAKE_DOCKER_IO_CLI=0 on_host
assert_eq 0 "$host_rc" "Debian 13 with recommends off: the line succeeds"
assert_eq "update -qq
install -y -qq docker.io
install -y -qq docker-cli" "$(cat "$APT_LOG")" "and installs docker-cli by name after docker.io"
assert_ok "and the docker command exists afterwards" has_docker

FAKE_DOCKER_IO_CLI=0 on_host
assert_eq 0 "$host_rc" "a host with the docker command: the line succeeds"
assert_eq "" "$(cat "$APT_LOG")" "and installs nothing"

rm -f "$HOSTBIN/docker"
FAKE_DOCKER_IO_CLI=1 on_host
assert_eq 0 "$host_rc" "Debian 12, whose docker.io carries the client: the line succeeds"
assert_eq "update -qq
install -y -qq docker.io" "$(cat "$APT_LOG")" "and never asks for docker-cli, a package Debian 12 does not have"
assert_ok "and the docker command exists afterwards" has_docker

rm -f "$HOSTBIN/docker"
FAKE_APT_RC=100 on_host
assert_fail "an apt-get that fails makes the line fail" test "$host_rc" -eq 0
assert_fail "and leaves no docker command" has_docker

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
