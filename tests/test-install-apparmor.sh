#!/bin/bash
# server/install.sh and deploy.sh: apparmor_parser on a kernel with AppArmor on.
#
# A Debian server with AppArmor on and no apparmor_parser failed `docker build`
# at its first RUN, because dockerd could not load its docker-default profile.
# Both programs send one constant line that installs the apparmor package there
# before docker is used. This file holds the two copies equal, replays the line
# against stub host programs, and proves install.sh sends it before docker.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── one line in two files ────────────────────────────────────────────────────
INSTALL_LINE="$(grep -m1 '^APPARMOR_REMOTE=' "$REPO/server/install.sh")"
DEPLOY_LINE="$(grep -m1 '^APPARMOR_REMOTE=' "$REPO/deploy.sh")"
assert_ok "server/install.sh carries the apparmor line" test -n "$INSTALL_LINE"
assert_eq "$INSTALL_LINE" "$DEPLOY_LINE" "deploy.sh carries the same line, byte for byte"
# The value, as install.sh's own shell reads it.
REMOTE="$(bash -c "$INSTALL_LINE"'; printf %s "$APPARMOR_REMOTE"')"
assert_ok "it reads the kernel's AppArmor switch" contains /sys/module/apparmor/parameters/enabled "$REMOTE"

# ── the line on a host, replayed against stub programs ───────────────────────
#
# The sysfs path moves into the fixture, and PATH holds the stubs and the
# directories of bash and cat alone, so this laptop's own apparmor_parser, in an
# sbin directory, cannot answer for the host's.
HOSTBIN="$TMP/hostbin"
mkdir -p "$HOSTBIN"
for tool in bash cat; do ln -s "$(command -v "$tool")" "$HOSTBIN/$tool"; done
cat >"$HOSTBIN/apt-get" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$APT_LOG"
[ -z "${FAKE_APT_RC-}" ] || exit "$FAKE_APT_RC"
case "$*" in
  "install -y -qq apparmor") printf '#!/bin/bash\nexit 0\n' >"$HOSTBIN/apparmor_parser"; chmod +x "$HOSTBIN/apparmor_parser" ;;
esac
exit 0
STUB
chmod +x "$HOSTBIN/apt-get"
export APT_LOG="$TMP/apt.log" HOSTBIN
ENABLED="$TMP/enabled"
REPLAY="${REMOTE//\/sys\/module\/apparmor\/parameters\/enabled/$ENABLED}"
host_out=""; host_rc=0
on_host() {
  : >"$APT_LOG"
  host_rc=0
  host_out="$(env -i PATH="$HOSTBIN" APT_LOG="$APT_LOG" HOSTBIN="$HOSTBIN" ${FAKE_APT_RC:+FAKE_APT_RC=$FAKE_APT_RC} \
    "$HOSTBIN/bash" -c "$REPLAY" 2>&1)" || host_rc=$?
}
assert_fail "the replay finds no apparmor_parser of this laptop" env -i PATH="$HOSTBIN" "$HOSTBIN/bash" -c 'command -v apparmor_parser'

printf 'Y\n' >"$ENABLED"
on_host
assert_eq 0 "$host_rc" "AppArmor on and no apparmor_parser: the line succeeds"
assert_eq "update -qq
install -y -qq apparmor" "$(cat "$APT_LOG")" "and installs the apparmor package"
assert_ok "and says so" contains "installed apparmor: the kernel has AppArmor on, and docker needs apparmor_parser to start a container" "$host_out"

on_host
assert_eq 0 "$host_rc" "the second run succeeds too"
assert_eq "" "$(cat "$APT_LOG")" "and installs nothing: the line is idempotent"
assert_ok "and says the parser is there" contains "apparmor_parser is already installed" "$host_out"

rm -f "$HOSTBIN/apparmor_parser"
printf 'N\n' >"$ENABLED"
on_host
assert_eq 0 "$host_rc" "AppArmor off: the line succeeds"
assert_eq "" "$(cat "$APT_LOG")" "and installs nothing"
assert_ok "and says it is not needed" contains "not needed: the kernel has AppArmor off" "$host_out"

rm -f "$ENABLED"
on_host
assert_eq "0 " "$host_rc $(cat "$APT_LOG")" "a kernel with no AppArmor module is AppArmor off"

printf 'Y\n' >"$ENABLED"
FAKE_APT_RC=100 on_host
assert_fail "an apt-get that fails fails the line" test "$host_rc" -eq 0
assert_fail "and claims no install" contains "installed apparmor" "$host_out"

# ── server/install.sh sends it before docker ─────────────────────────────────
mkdir -p "$TMP/ibin"
cat >"$TMP/ibin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *apparmor_parser*) exit "${FAKE_APPARMOR_RC:-0}" ;;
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
  inst_rc=0
  inst_out="$(env PATH="$TMP/ibin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)" || inst_rc=$?
}
line_no() { grep -n -m1 -F -- "$1" "$SSH_LOG" | cut -d: -f1; }

run_install --dry-run --workspace-image fixture-workspace:latest --features "node" box
assert_eq 0 "$inst_rc" "the dry run completes"
assert_ok "and names the apparmor step" \
  contains "would install apparmor first when the kernel has AppArmor on and apparmor_parser is missing" "$inst_out"
assert_fail "and sends it nowhere" grep -q apparmor_parser "$SSH_LOG"

run_install --workspace-image fixture-workspace:latest --features "node" box
assert_eq 0 "$inst_rc" "a full install completes against the fake host"
assert_ok "the install output names the step" contains "==> apparmor_parser, which docker needs on a kernel with AppArmor on" "$inst_out"
assert_eq "$REMOTE" "$(grep -m1 -F apparmor_parser "$SSH_LOG" | sed 's/^.* box //')" "the host receives the line as it stands"
a="$(line_no 'apt-get install -y -qq apparmor')"
d="$(line_no 'apt-get install -y -qq docker.io')"
assert_ok "before docker is installed" test "${a:-0}" -gt 0 -a "${a:-0}" -lt "${d:-0}"

FAKE_APPARMOR_RC=100 run_install --workspace-image fixture-workspace:latest --features "node" box
assert_eq 1 "$inst_rc" "an apparmor install that fails on the host fails install.sh"
assert_ok "and says what cannot work" contains "could not install apparmor on box, so docker cannot start a container there" "$inst_out"
assert_fail "and docker is never installed after it" grep -q 'apt-get install -y -qq docker.io' "$SSH_LOG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
