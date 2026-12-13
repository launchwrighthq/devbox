#!/bin/bash
# devbox-image-check --local: every probe is a docker run on this machine.
#
# A rented VM checks the image it pulled at boot, as root, and no root login
# over ssh reaches it. A probe that still went through ssh would fail on every
# rental, and the boot would delete the server it had just installed. So ssh
# here is a program that records its argv and fails, and docker is a program
# that records its argv and answers as the image would.
#
# Hermetic. The manifest is a fixture under one mktemp -d, no real docker runs,
# and no network.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
CHECK="$REPO/server/bin/devbox-image-check"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

SSH_LOG="$TMP/ssh.log"
DOCKER_LOG="$TMP/docker.log"
export SSH_LOG DOCKER_LOG
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
echo "ssh: this test allows no ssh" >&2
exit 255
FAKE
# FAKE_MISSING names one tool the image lacks, so a FAIL can be seen to come
# from the local docker run and not from a refusal before it.
cat >"$TMP/bin/docker" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  *"command -v ${FAKE_MISSING:-none-missing}"*) exit 1 ;;
  *"tool --version"*) printf 'tool 1.2.3\n' ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh" "$TMP/bin/docker"

FDIR="$TMP/manifest/features"
mkdir -p "$FDIR"
printf 'socat\n/usr/bin/env\n' >"$TMP/manifest/base.probe"
printf 'psql\n' >"$FDIR/good.probe"
# shellcheck disable=SC2016  # the literal ${DEVBOX_...} is the probe token under test
printf 'tool=${DEVBOX_TOOL_VERSION}\n' >"$FDIR/pinned.probe"

IMG="ghcr.io/example/devbox-workspace@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
out=""; err=""; rc=0; dlog=""; slog=""
run_check() {
  : >"$SSH_LOG"; : >"$DOCKER_LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$FDIR" DEVBOX_TOOL_VERSION=1.2.3 \
    bash "$CHECK" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  dlog="$(cat "$DOCKER_LOG")"
  slog="$(cat "$SSH_LOG")"
  return 0
}

# ── every probe runs locally ─────────────────────────────────────────────────
run_check --local "$IMG" good pinned
assert_eq "0" "$rc" "--local passes when every probe passes in a local docker run"
assert_eq "" "$slog" "and no ssh ran"
assert_ok "the base's tool probe ran as a local docker run" contains "run --rm $IMG sh -c command -v socat" "$dlog"
assert_ok "the base's path probe too" contains "run --rm $IMG test -e /usr/bin/env" "$dlog"
assert_ok "and the feature's probe" contains "run --rm $IMG sh -c command -v psql" "$dlog"
assert_ok "and the pinned probe, with the pin from the environment" contains 'tool reports "tool 1.2.3", matching the pin 1.2.3' "$out"
assert_eq "4" "$(grep -c '' "$DOCKER_LOG")" "one docker run per probe"
assert_ok "the report names this machine as the host" contains "checking $IMG on $(uname -n)" "$out"

# ── a missing tool is a FAIL from the local run ──────────────────────────────
FAKE_MISSING=psql run_check --local "$IMG" good
assert_eq "1" "$rc" "a tool the local image lacks fails the check"
assert_ok "and names the tool" contains "FAIL psql is not installed" "$out"
assert_eq "" "$slog" "and still no ssh ran"

# ── the image comes from the environment when no argument names it ──────────
: >"$SSH_LOG"; : >"$DOCKER_LOG"
env PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$FDIR" DEVBOX_WORKSPACE_IMAGE="$IMG" DEVBOX_FEATURES=good \
  bash "$CHECK" --local >/dev/null 2>&1
rc=$?
assert_eq "0" "$rc" "--local alone takes the image and the features from the environment"
assert_ok "and runs the probes against that image" grep -qF "run --rm $IMG sh -c command -v psql" "$DOCKER_LOG"

# ── the validators still stand before any local docker run ──────────────────
run_check --local 'img;id' good
assert_eq "2" "$rc" "--local refuses an image name with a shell metacharacter"
assert_ok "and names it" contains "refusing image name 'img;id'" "$err"
assert_eq "" "$dlog" "and no docker run started"

# ── without --local, nothing changed ─────────────────────────────────────────
run_check fake-host "$IMG" good
assert_eq "1" "$rc" "a host argument still sends every probe over ssh, which fails here"
assert_ok "through ssh to that host" contains "-o BatchMode=yes fake-host docker run --rm $IMG" "$slog"
assert_eq "" "$dlog" "and no local docker run happened"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
