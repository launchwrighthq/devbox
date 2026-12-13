#!/bin/bash
# server/install.sh --local: the install of a rented VM, on the VM itself.
#
# A rented VM installs its own server half at boot, as root, and no ssh from a
# laptop reaches it as root. An install that still called ssh or scp would fail
# on every rental, and the boot would delete the server it was building. So ssh
# and scp here are programs that record their argv and FAIL, and the local
# shell install.sh runs each step in is a fake bash that records the command
# string and answers as the fake host of tests/test-gate-install.sh does.
#
# Hermetic. Nothing here runs as root, no step runs for real, and no network.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

mkdir -p "$TMP/bin" "$TMP/state/in"
ST="$TMP/state"
SSH_LOG="$TMP/ssh.log"
SCP_LOG="$TMP/scp.log"
export SSH_LOG SCP_LOG
for t in ssh scp; do
  cat >"$TMP/bin/$t" <<'FAKE'
#!/bin/bash
log=SSH_LOG; [ "${0##*/}" = scp ] && log=SCP_LOG
printf '%s\n' "$*" >>"${!log}"
echo "${0##*/}: this test allows no ${0##*/}" >&2
exit 255
FAKE
done
# install.sh checks for root with id -u. FAKE_UID plays a user who is not root.
cat >"$TMP/bin/id" <<'FAKE'
#!/bin/bash
[ "${1:-}" = -u ] && { printf '%s\n' "${FAKE_UID:-0}"; exit 0; }
exec /usr/bin/id "$@"
FAKE
# The local shell starts under env -i, as an ssh session starts clean, so the
# fake reads its state directory from its own text and its switches from files
# there: image.absent makes the image absent, pull.rc is the pull's exit.
{
  printf '#!/bin/bash\n'
  printf 'st=%q\n' "$ST"
  cat <<'FAKE'
[ "${1:-}" = -c ] || exec /bin/bash "$@"
cmd="$2"
printf '%s\n' "$cmd" >>"$st/local.log"
# What the step's environment holds, so a case can see the clean start.
env | grep '^DEVBOX_' >>"$st/env.log"
case "$cmd" in
  *"cap %s"*) printf 'cap \njobs 3\ntotal 67108864\n' ;;
  "docker image inspect '"*) [ ! -e "$st/image.absent" ] || exit 1 ;;
  "docker pull '"*) exit "$(cat "$st/pull.rc" 2>/dev/null || echo 0)" ;;
  "bash -s -- check "*) cat >/dev/null; echo "sysbox-ce absent -" ;;
  bash\ -s*)
    n=$(( $(cat "$st/n") + 1 ))
    printf '%s' "$n" >"$st/n"
    cat >"$st/in/$n.in" ;;
esac
exit 0
FAKE
} >"$TMP/bin/bash"
chmod +x "$TMP/bin/ssh" "$TMP/bin/scp" "$TMP/bin/id" "$TMP/bin/bash"

inst_out=""; inst_err=""; inst_rc=0; llog=""
run_install() {
  : >"$SSH_LOG"; : >"$SCP_LOG"; : >"$ST/local.log"; : >"$ST/env.log"; printf '0' >"$ST/n"
  rm -f "$ST"/in/*
  inst_out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DOCKER_VERSION=99.0.0 /bin/bash "$REPO/server/install.sh" "$@" 2>"$TMP/err")"
  inst_rc=$?
  inst_err="$(cat "$TMP/err")"
  llog="$(cat "$ST/local.log")"
  return 0
}
no_ssh_or_scp() { [ ! -s "$SSH_LOG" ] && [ ! -s "$SCP_LOG" ]; }
sent_script() {  # the one script sent through `bash -s` that contains $1
  local f
  for f in "$ST"/in/*.in; do
    [ -f "$f" ] && grep -qF -- "$1" "$f" && { cat "$f"; return 0; }
  done
  return 1
}
# The line number of the first local command that contains $1, or 0.
line_of() { local n; n="$(grep -nF -- "$1" "$ST/local.log" | head -n1)"; printf '%s' "${n%%:*}"; }

DIGEST_IMG="ghcr.io/example/devbox-workspace@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

# ── a host beside --local is refused ─────────────────────────────────────────
run_install --local --workspace-image fixture-workspace:latest box
assert_eq "2" "$inst_rc" "--local with a host argument exits 2"
assert_ok "and names both" contains "install.sh: --local installs on this machine, and a host (box) was given too" "$inst_err"
assert_ok "before anything ran" no_ssh_or_scp
assert_eq "" "$llog" "and before any local step"

run_install box --workspace-image fixture-workspace:latest --local
assert_eq "2" "$inst_rc" "the host before --local is refused the same way"

FAKE_UID=1000 run_install --local --workspace-image fixture-workspace:latest
assert_eq "2" "$inst_rc" "--local as a user other than root exits 2"
assert_ok "and says it needs root" contains "install.sh: --local runs every step on this machine and needs root" "$inst_err"
assert_eq "" "$llog" "before any local step"

# ── a full install with ssh and scp failing ──────────────────────────────────
run_install --local --workspace-image fixture-workspace:latest
assert_eq "0" "$inst_rc" "--local installs to green with ssh and scp failing"
assert_ok "and says green" contains "provision: green" "$inst_out"
assert_ok "with no ssh and no scp" no_ssh_or_scp
assert_ok "every step ran through the local shell" contains "docker network inspect devbox" "$llog"
assert_ok "the one scp became a local cp to the same temp path" \
  grep -qE "^cp -- .*/server/bin/devbox-gate '/usr/local/bin/devbox-gate\.tmp\.[0-9]+'$" "$ST/local.log"
assert_ok "and the same rename puts it in place" \
  grep -qE "^chmod '[0-7]+' '/usr/local/bin/devbox-gate\.tmp\.[0-9]+' && mv -f" "$ST/local.log"
assert_fail "the root authorized-keys merge is skipped" sent_script 'home=/root/.ssh/authorized_keys'
assert_ok "and the output says why" contains "/etc/ssh/authorized_keys.d/root not written: --local" "$inst_out"
assert_ok "the sshd drop-in is still sent, with no rollback armed" contains "bash -s -- 120 0" "$llog"
assert_ok "and it is the drop-in script" sent_script '10-devbox.conf'
assert_fail "no proof login runs" grep -q 'ControlPath=none' "$ST/local.log"
assert_fail "and no pull, for a reference that is no digest" grep -q '^docker pull' "$ST/local.log"
# The caller exports the image's build pins for devbox-image-check. A step that
# sources /etc/devbox/config must not read one of them as the host's record.
assert_eq "" "$(cat "$ST/env.log")" "no DEVBOX_ key of the caller reaches a step"

# ── the digest reference is pulled when absent ──────────────────────────────
touch "$ST/image.absent"
run_install --local --workspace-image "$DIGEST_IMG"
assert_eq "0" "$inst_rc" "an absent digest reference is pulled and the install goes on"
assert_ok "the pull names the reference" grep -qxF "docker pull '$DIGEST_IMG'" "$ST/local.log"
docker_n="$(line_of 'command -v docker >/dev/null ||')"
pull_n="$(line_of "docker pull '$DIGEST_IMG'")"
present_n="$(line_of "bash -s '$DIGEST_IMG'")"
assert_ok "after the docker install step" test "${docker_n:-0}" -gt 0 -a "${pull_n:-0}" -gt "${docker_n:-0}"
assert_ok "and before the image presence check" test "${present_n:-0}" -gt "${pull_n:-0}"
assert_ok "with no ssh and no scp" no_ssh_or_scp

printf '7\n' >"$ST/pull.rc"
run_install --local --workspace-image "$DIGEST_IMG"
assert_eq "1" "$inst_rc" "a failed pull fails the install with exit 1"
assert_ok "and names the reference" contains "install.sh: docker pull $DIGEST_IMG failed" "$inst_err"
assert_fail "and stops before the next step" grep -q 'docker network inspect devbox' "$ST/local.log"
rm -f "$ST/pull.rc" "$ST/image.absent"

run_install --local --workspace-image "$DIGEST_IMG"
assert_eq "0" "$inst_rc" "a digest reference already present installs"
assert_fail "with no pull" grep -q '^docker pull' "$ST/local.log"
assert_ok "and says it is present" contains "$DIGEST_IMG is already present" "$inst_out"

run_install --dry-run --local --workspace-image "$DIGEST_IMG"
assert_eq "0" "$inst_rc" "the dry run of --local completes"
assert_ok "and plans the pull" contains "would pull $DIGEST_IMG with docker pull when it is not present" "$inst_out"
assert_ok "and no root-keys write" contains "would not write /etc/ssh/authorized_keys.d/root: --local" "$inst_out"
assert_ok "and no rollback" contains "reload ssh with no rollback armed" "$inst_out"
assert_fail "and runs no pull" grep -q '^docker pull' "$ST/local.log"

# ── sysbox-ce still installs when the features name docker ───────────────────
run_install --local --workspace-image "$DIGEST_IMG" --features "docker"
assert_eq "0" "$inst_rc" "--local with the docker feature installs"
assert_ok "the sysbox-ce check ran through the local shell" grep -q '^bash -s -- check ' "$ST/local.log"
assert_ok "and so did its install" grep -q '^bash -s -- install ' "$ST/local.log"
assert_ok "with no ssh and no scp" no_ssh_or_scp

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
