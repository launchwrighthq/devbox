#!/bin/bash
# server/install.sh's gate-account steps, driven whole and replayed.
#
# install.sh owns the account devbox-gate, the sudoers line that lets it run
# gate-root, and the sshd drop-in that gives it a password login through
# devbox-gate alone. Two of those three can lock an operator out of a remote VPS:
# a sudoers file with a syntax error stops every sudo on the host, and an sshd
# config that fails `sshd -t` stops the next sshd from starting. So the cases
# below do not grep the script text. They REPLAY each script install.sh sends,
# against a copy of /etc under one mktemp -d, with sshd, visudo and systemctl
# stubbed, and assert what lands on disk and what is put back.
#
# Hermetic. A fake ssh records every script install.sh pipes to `bash -s`, a
# fake scp copies nothing, and nothing here runs as root.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

mkdir -p "$TMP/bin" "$TMP/remote"
SSH_LOG="$TMP/ssh.log"
SSH_N="$TMP/ssh.n"
REMOTE_DIR="$TMP/remote"
SCP_LOG="$TMP/scp.log"
export SSH_LOG SSH_N REMOTE_DIR SCP_LOG
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"cap %s"*) printf 'cap \njobs 3\ntotal 67108864\n' ;;
  *"ControlPath=none"*)
    # The proof script arrives on stdin; proof.txt, not *.in, so sent_script
    # never takes it for one of the install's own scripts.
    cat >"$REMOTE_DIR/proof.txt"
    # FAKE_FRESH_REFUSALS is a file that holds how many logins sshd still
    # refuses, as it does while it re-executes after a reload.
    if [ -n "${FAKE_FRESH_REFUSALS:-}" ] && [ "$(cat "$FAKE_FRESH_REFUSALS")" -gt 0 ]; then
      echo $(( $(cat "$FAKE_FRESH_REFUSALS") - 1 )) >"$FAKE_FRESH_REFUSALS"
      echo "ssh: connect to host box port 22: Connection refused" >&2
      exit 255
    fi
    exit "${FAKE_FRESH_RC:-0}" ;;
  *"restart 'devbox-watchdog.service'"*) exit "${FAKE_WATCHDOG_RC:-0}" ;;
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    cat >"$REMOTE_DIR/$n.in" ;;
esac
exit 0
FAKE
cat >"$TMP/bin/scp" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SCP_LOG"
exit 0
FAKE
chmod +x "$TMP/bin/ssh" "$TMP/bin/scp"

inst_out=""; inst_rc=0
run_install() {
  : >"$SSH_LOG"; : >"$SCP_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  inst_out="$(env PATH="$TMP/bin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)"
  inst_rc=$?
  return 0
}
# The one script install.sh sent that contains $1, or nothing.
sent_script() {
  local f
  for f in "$REMOTE_DIR"/*.in; do
    [ -f "$f" ] && grep -qF -- "$1" "$f" && { cat "$f"; return 0; }
  done
  return 1
}

# ── the plan names every gate step ───────────────────────────────────────────
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "the dry run completes"
for line in "would deploy server/bin/devbox-gate to /usr/local/bin/devbox-gate" \
            "would deploy server/libexec/gate-root to /usr/local/libexec/devbox/gate-root" \
            "would create the system user devbox-gate" \
            "would write /etc/sudoers.d/devbox-gate allowing devbox-gate exactly /usr/local/libexec/devbox/gate-root, checked with visudo -cf first" \
            "would write /etc/ssh/authorized_keys.d/root (root:root 0644, its directory root:root 0755)" \
            "refuse with nothing changed when neither file holds a key for root" \
            "would write /etc/ssh/sshd_config.d/10-devbox.conf" \
            "AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u .ssh/authorized_keys" \
            "disarm it with a fresh root login whose key /etc/ssh/authorized_keys.d/root holds"; do
  assert_ok "the plan says: $line" contains "$line" "$inst_out"
done

# ── a full install sends the three scripts and deploys both programs ─────────
run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "a full install completes against the fake host"
assert_ok "devbox-gate is copied to /usr/local/bin" grep -q '/usr/local/bin/devbox-gate.tmp' "$SCP_LOG"
assert_ok "gate-root is copied to /usr/local/libexec/devbox" \
  grep -q '/usr/local/libexec/devbox/gate-root.tmp' "$SCP_LOG"
assert_ok "sudo is installed when absent" \
  grep -q 'command -v sudo.*apt-get install -y -qq util-linux rsync sudo nftables' "$SSH_LOG"
# The gate's sync runs its receiver in the workspace container, so the host
# needs neither rrsync nor the python3 it runs on.
assert_fail "and neither rrsync nor python3 is a host prerequisite any more" \
  grep -q 'rrsync\|python3' "$SSH_LOG"
ACCOUNT="$(sent_script 'useradd')"
SUDOERS="$(sent_script 'visudo -cf')"
SSHD="$(sent_script '10-devbox.conf')"
KEYS="$(sent_script 'home=/root/.ssh/authorized_keys')"
PROOF="$(cat "$REMOTE_DIR/proof.txt")"
assert_ok "the account script was sent" test -n "$ACCOUNT"
assert_ok "the sudoers script was sent" test -n "$SUDOERS"
assert_ok "the sshd script was sent" test -n "$SSHD"
assert_ok "the root-keys script was sent" test -n "$KEYS"
keys_n="$(grep -lF 'home=/root/.ssh/authorized_keys' "$REMOTE_DIR"/*.in)"; keys_n="${keys_n##*/}"
sshd_n="$(grep -lF '10-devbox.conf' "$REMOTE_DIR"/*.in)"; sshd_n="${sshd_n##*/}"
assert_ok "and it runs before the drop-in is written, so a refusal stops the install first" \
  test "${keys_n%.in}" -lt "${sshd_n%.in}"
# The proof after the reload is a NEW login. An operator's multiplexed
# connection authenticated before the reload, so it proves nothing.
FRESH="$(grep -F 'ControlPath=none' "$SSH_LOG")"
assert_ok "a fresh root login follows the reload, with no ControlMaster" \
  contains "-o ControlMaster=no -o ControlPath=none -o BatchMode=yes" "$FRESH"
assert_ok "and that login runs the proof script on stdin" contains "box bash -s" "$FRESH"
# shellcheck disable=SC2016  # $u is text of the remote script under test
assert_ok "and that login disarms the rollback" contains 'systemctl stop "$u.timer"' "$PROOF"
HEALTH="$(sent_script 'read -r t _ </run/devbox/health')"
assert_ok "the install waits for a fresh health line from the watchdog" test -n "$HEALTH"
assert_ok "and says so on green" contains "its health line is fresh" "$inst_out"

FAKE_FRESH_RC=255 run_install --workspace-image fixture-workspace:latest box
assert_eq "1" "$inst_rc" "a fresh root login that fails after the reload stops the install"
assert_eq "1" "$(grep -c 'ControlPath=none' "$SSH_LOG")" "and a failure that is no refused connection is not tried again"
assert_ok "and names the rollback that repairs the host" \
  contains "The timer puts the previous /etc/ssh/sshd_config.d/10-devbox.conf back within 120s" "$inst_out"

# sshd closes its port while it re-executes after the reload, and on a busy host
# the login came inside that second.
printf '1\n' >"$TMP/refusals"
FAKE_FRESH_REFUSALS="$TMP/refusals" run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$inst_rc" "a login refused once while sshd restarts is tried again, and the install completes"
assert_eq "2" "$(grep -c 'ControlPath=none' "$SSH_LOG")" "with exactly one more login"

# A watchdog that does not start is a host that takes no gate, so the install
# fails. The timers and the report still run, so the operator sees the rest.
FAKE_WATCHDOG_RC=1 run_install --workspace-image fixture-workspace:latest box
assert_eq "1" "$inst_rc" "a watchdog that systemd will not start fails the install"
assert_ok "and names the unit and its journal" \
  contains "systemd on box would not start devbox-watchdog.service" "$inst_out"
assert_ok "on the last line" contains "provision: FAILED: systemd on box would not start" "$(tail -n1 <<<"$inst_out")"
assert_fail "and never reports green" contains "provision: green" "$inst_out"
assert_ok "the timers are still deployed" contains "==> the scheduled timers" "$inst_out"

# ── replaying them against a copy of /etc ────────────────────────────────────
#
# Paths are moved under $TMP/root, and these stubs stand in for the programs
# that need root or a real sshd. Each records its argv.
ROOTFS="$TMP/root"
mkdir -p "$TMP/sbin"
export STUB_LOG="$TMP/stub.log" ROLLBACK_CMD="$TMP/rollback.cmd"
for t in sshd visudo systemctl systemd-run useradd usermod passwd id chown; do
  cat >"$TMP/sbin/$t" <<'STUB'
#!/bin/bash
printf '%s %s\n' "${0##*/}" "$*" >>"$STUB_LOG"
case "${0##*/}" in
  sshd) exit "${FAKE_SSHD_RC:-0}" ;;
  # The rollback is armed, never run: the command after the options is kept
  # in ROLLBACK_CMD, so a case can run it as the timer would.
  systemd-run)
    while [ "$#" -gt 0 ] && [ "${1#--}" != "$1" ]; do shift; done
    printf '%q ' "$@" >"$ROLLBACK_CMD" ;;
  visudo) exit "${FAKE_VISUDO_RC:-0}" ;;
  id) exit "${FAKE_ID_RC:-1}" ;;
esac
exit 0
STUB
  chmod +x "$TMP/sbin/$t"
done
replay() {  # $1 the script text, then its arguments; prints its output, returns its status
  local script="$TMP/replay.sh" text="$1"
  shift
  printf '%s\n' "$text" | sed -e "s#/root/\.ssh#$ROOTFS/root/.ssh#g" -e "s#/etc/ssh#$ROOTFS/etc/ssh#g" -e "s#/etc/sudoers.d#$ROOTFS/etc/sudoers.d#g" \
    -e "s#/var/lib/devbox-gate#$ROOTFS/var/lib/devbox-gate#g" -e "s#/run/devbox#$ROOTFS/run/devbox#g" >"$script"
  : >"$STUB_LOG"; rm -f "$ROLLBACK_CMD"
  PATH="$TMP/sbin:$PATH" bash -s -- "$@" <"$script" 2>&1
}
# What the rollback timer runs when it fires, with the same stubs.
fire_rollback() { : >"$STUB_LOG"; PATH="$TMP/sbin:$PATH" bash -c "$(cat "$ROLLBACK_CMD")" 2>&1; }
fresh_etc() {  # $1 the Include line sshd_config carries, or nothing
  rm -rf "$ROOTFS"
  mkdir -p "$ROOTFS/etc/ssh" "$ROOTFS/etc/sudoers.d"
  { [ -z "${1-}" ] || printf '%s\n' "$1"; printf 'Port 22\n'; } >"$ROOTFS/etc/ssh/sshd_config"
}
INCLUDE="Include $ROOTFS/etc/ssh/sshd_config.d/*.conf"
DROPIN="$ROOTFS/etc/ssh/sshd_config.d/10-devbox.conf"

# The drop-in, written and tested and reloaded.
fresh_etc "$INCLUDE"
out="$(replay "$SSHD" 120)"; rc=$?
assert_eq "0" "$rc" "the sshd script succeeds when sshd -t passes"
assert_ok "and writes the drop-in" test -f "$DROPIN"
conf="$(grep -v '^#' "$DROPIN")"
assert_eq "PasswordAuthentication no" "$(head -n1 <<<"$conf")" \
  "the drop-in turns password logins off for every account first"
for line in "PermitRootLogin prohibit-password" "Match User devbox-gate" "    MaxAuthTries 3" \
            "Match User root" "    ExposeAuthInfo yes" \
            "    PasswordAuthentication yes" "    ForceCommand /usr/local/bin/devbox-gate" "    PermitTTY no" \
            "    DisableForwarding yes" "    PermitTunnel no"; do
  assert_ok "the drop-in carries: $line" grep -qxF "$line" <<<"$conf"
done
# AllowStreamLocalForwarding defaults to yes. A drop-in that switched off TCP,
# agent and X11 one by one left it on, and the gate password could then forward
# a host unix socket with -N, where ForceCommand never runs. DisableForwarding
# is the one keyword that covers every kind, so no per-kind switch may stand in
# for it.
assert_fail "and no per-kind forwarding switch stands in for DisableForwarding" \
  grep -qE 'AllowTcpForwarding|AllowAgentForwarding|X11Forwarding|AllowStreamLocalForwarding' <<<"$conf"
# A Match block runs to the end of the whole configuration, and this file is
# read first, so without this line every later keyword would bind to
# devbox-gate alone.
assert_eq "Match all" "$(tail -n1 <<<"$conf")" "the drop-in closes its Match block with Match all"
# This file is read first, so a global MaxAuthTries bound root too, and OpenSSH
# counts each refused public key as one failure. An operator whose agent
# offered three other keys first was locked out after the reload.
assert_eq "" "$(sed '/^Match /,$d' <<<"$conf" | grep MaxAuthTries)" \
  "MaxAuthTries binds devbox-gate alone, never root: no line of it before the Match block"
# MEASURED: most tickets in one host's queue belonged to clients that
# had exited tens of minutes earlier. A connection whose client stopped
# answering stays open for as long as the host's own sshd_config lets it, so
# the gate account's block ends it in 15 s times 4.
match_block="$(sed -n '/^Match User devbox-gate$/,/^Match all$/p' <<<"$conf")"
for line in "    ClientAliveInterval 15" "    ClientAliveCountMax 4"; do
  assert_ok "D3: the devbox-gate block carries: $line" grep -qxF "$line" <<<"$match_block"
done
assert_eq "" "$(sed '/^Match /,$d' <<<"$conf" | grep ClientAlive)" \
  "D3: the client-alive check binds devbox-gate alone: no line of it before the Match block"
# The incident: an rsync with --delete mirrored a checkout over /root, removed
# /root/.ssh and gave /root to uid 1000, and sshd refused root's key from then
# on. The root-owned copy is read first, before the home file, for every account.
assert_eq "AuthorizedKeysFile $ROOTFS/etc/ssh/authorized_keys.d/%u .ssh/authorized_keys" \
  "$(sed '/^Match /,$d' <<<"$conf" | grep '^AuthorizedKeysFile')" \
  "the drop-in names the root-owned key file first, then the home file, outside every Match block"
# The gate account logs in with its password alone. A key file must never give
# it a key, wherever one appears.
assert_ok "the devbox-gate block reads no key file at all" grep -qxF "    AuthorizedKeysFile none" <<<"$match_block"
root_block="$(sed -n '/^Match User root$/,/^Match /p' <<<"$conf")"
assert_eq "    ExposeAuthInfo yes" "$(sed -n 2p <<<"$root_block")" \
  "ExposeAuthInfo binds root alone, for the proof login"
assert_eq "" "$(sed '/^Match /,$d' <<<"$conf" | grep ExposeAuthInfo)" \
  "and no line of it binds every account"
assert_ok "sshd -t ran" grep -q '^sshd -t' "$STUB_LOG"
assert_ok "and ssh was reloaded after it" grep -q '^systemctl reload ssh' "$STUB_LOG"
# sshd -t checks syntax only. A rollback is armed BEFORE the reload, so a
# drop-in that passes it and still refuses the operator puts itself back.
arm_line="$(grep -n '^systemd-run' "$STUB_LOG" | cut -d: -f1)"
reload_line="$(grep -n '^systemctl reload' "$STUB_LOG" | head -n1 | cut -d: -f1)"
assert_ok "a rollback timer is armed" grep -q '^systemd-run --quiet --unit=devbox-sshd-rollback --on-active=120 ' "$STUB_LOG"
assert_ok "before ssh is reloaded" test "${arm_line:-99}" -lt "${reload_line:-0}"
out="$(fire_rollback)"
assert_fail "on a first install, the rollback removes the drop-in" test -e "$DROPIN"
assert_ok "and reloads ssh" grep -q '^systemctl reload ssh' "$STUB_LOG"

# An update keeps the previous drop-in where sshd does not read it, and the
# rollback puts it back.
fresh_etc "$INCLUDE"
mkdir -p "$(dirname "$DROPIN")"
printf '# the drop-in that works today\n' >"$DROPIN"
out="$(replay "$SSHD" 120)"; rc=$?
assert_eq "0" "$rc" "an update succeeds when sshd -t passes"
assert_ok "and the previous drop-in is kept under a name sshd does not read" \
  grep -qxF '# the drop-in that works today' "$ROOTFS/etc/ssh/sshd_config.d/.10-devbox.conf.prev"
out="$(fire_rollback)"
assert_eq "# the drop-in that works today" "$(cat "$DROPIN")" "the rollback of an update puts the previous drop-in back"

# A host with no systemd-run cannot arm the rollback, so nothing is written.
fresh_etc "$INCLUDE"
out="$(replay "${SSHD//systemd-run/systemd-run-absent-fixture}" 120)"; rc=$?
assert_eq "1" "$rc" "a host with no systemd-run is refused"
assert_fail "and no drop-in is written" test -e "$DROPIN"
assert_fail "and ssh is never reloaded" grep -q '^systemctl reload' "$STUB_LOG"

# sshd -t fails on a first install: the drop-in is removed and the install stops.
fresh_etc "$INCLUDE"
out="$(FAKE_SSHD_RC=255 replay "$SSHD" 120)"; rc=$?
assert_eq "1" "$rc" "a drop-in that fails sshd -t stops the install with exit 1"
assert_fail "and it is removed" test -e "$DROPIN"
assert_fail "and ssh is never reloaded" grep -q '^systemctl reload' "$STUB_LOG"
assert_fail "and no rollback is armed" grep -q '^systemd-run' "$STUB_LOG"
assert_ok "and the operator is told" contains "sshd -t refused the configuration" "$out"

# sshd -t fails on a host that already had a working drop-in: that one is put back.
fresh_etc "$INCLUDE"
mkdir -p "$(dirname "$DROPIN")"
printf '# the drop-in that works today\n' >"$DROPIN"
out="$(FAKE_SSHD_RC=255 replay "$SSHD" 120)"; rc=$?
assert_eq "1" "$rc" "a failing update stops the install too"
assert_eq "# the drop-in that works today" "$(cat "$DROPIN")" "and the previous drop-in is put back as it was"

# No Include of sshd_config.d: the file would never be read, so nothing is written.
fresh_etc ""
out="$(replay "$SSHD" 120)"; rc=$?
assert_eq "1" "$rc" "an sshd_config with no Include of sshd_config.d is refused"
assert_fail "and no drop-in is written" test -e "$DROPIN"
assert_ok "and the refusal names the missing line" contains "has no 'Include /etc/ssh/sshd_config.d/*.conf'" \
  "${out//$ROOTFS/}"
assert_fail "and sshd is never touched" grep -q '^sshd\|^systemctl' "$STUB_LOG"

# --local sends the same script with a second argument 0. No root login over
# ssh reaches a rented VM, so an armed timer would put the drop-in back 120 s
# after the reload and take the gate account's password login with it.
fresh_etc "$INCLUDE"
mkdir -p "$(dirname "$DROPIN")"
printf '# the drop-in of an earlier install\n' >"$DROPIN"
out="$(replay "$SSHD" 120 0)"; rc=$?
assert_eq "0" "$rc" "the unarmed sshd script succeeds when sshd -t passes"
assert_ok "and writes the new drop-in" grep -qxF "    ForceCommand /usr/local/bin/devbox-gate" "$DROPIN"
assert_ok "sshd -t ran" grep -q '^sshd -t' "$STUB_LOG"
assert_ok "and ssh was reloaded" grep -q '^systemctl reload ssh' "$STUB_LOG"
assert_fail "but no rollback timer was armed" grep -q '^systemd-run' "$STUB_LOG"
assert_fail "and no copy is left for a rollback that never comes" \
  test -e "$ROOTFS/etc/ssh/sshd_config.d/.10-devbox.conf.prev"
assert_ok "and it says so" contains "no rollback armed" "$out"

fresh_etc "$INCLUDE"
out="$(replay "${SSHD//systemd-run/systemd-run-absent-fixture}" 120 0)"; rc=$?
assert_eq "0" "$rc" "the unarmed script needs no systemd-run"

fresh_etc "$INCLUDE"
out="$(FAKE_SSHD_RC=255 replay "$SSHD" 120 0)"; rc=$?
assert_eq "1" "$rc" "the unarmed script still stops on a drop-in that fails sshd -t"
assert_fail "and removes it" test -e "$DROPIN"
assert_fail "and never reloads ssh" grep -q '^systemctl reload' "$STUB_LOG"

# ── root's keys, outside root's home ─────────────────────────────────────────
#
# The incident: `rsync -a --delete <checkout>/ <host>:/root/<dir>/../`, a target
# a test runner computed from the basename of a path that ended in `/..`,
# mirrored a checkout over /root. /root/.ssh was deleted, /root went to uid
# 1000, and sshd refused root's key on every new login. These cases replay the
# step that keeps a root-owned copy in /etc/ssh/authorized_keys.d/root.
KEYDIR="$ROOTFS/etc/ssh/authorized_keys.d"
HOMEKEYS="$ROOTFS/root/.ssh/authorized_keys"
KEY_A="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA operator-a"
KEY_B="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB operator-b"
KEY_C='from="192.0.2.10",no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC ci'
home_keys() { mkdir -p "${HOMEKEYS%/*}"; printf '%s' "$1" >"$HOMEKEYS"; }

# Written from /root/.ssh/authorized_keys: key lines only, a CRLF line cleaned.
fresh_etc "$INCLUDE"
home_keys "# root's keys"$'\n'"$KEY_A"$'\r\n\n'"$KEY_B"$'\n'
out="$(replay "$KEYS")"; rc=$?
assert_eq "0" "$rc" "the root-keys script succeeds when /root/.ssh/authorized_keys holds a key"
assert_eq "$KEY_A"$'\n'"$KEY_B" "$(cat "$KEYDIR/root")" \
  "the copy holds the key lines of /root/.ssh/authorized_keys, no comment, no blank, no carriage return"
assert_eq "644" "$(stat -c %a "$KEYDIR/root")" "the copy is mode 0644"
assert_eq "755" "$(stat -c %a "$KEYDIR")" "its directory is mode 0755"
assert_ok "the directory is given to root:root" grep -qxF "chown root:root $KEYDIR" "$STUB_LOG"
assert_ok "the file is given to root:root before it is moved into place" \
  grep -q "^chown root:root $KEYDIR/\.root\." "$STUB_LOG"
assert_eq "root" "$(ls -A "$KEYDIR")" \
  "the directory holds the file root and nothing else: no devbox-gate file, no temporary file left"
assert_ok "and the install says how many keys root has" contains "holds 2 key(s) for root" "$out"

# /root wiped after the install: the copy stays, and a reinstall keeps it whole.
rm -rf "$ROOTFS/root"
assert_eq "$KEY_A"$'\n'"$KEY_B" "$(cat "$KEYDIR/root")" \
  "a /root wiped after the install leaves /etc/ssh/authorized_keys.d/root in place"
out="$(replay "$KEYS")"; rc=$?
assert_eq "0" "$rc" "a reinstall after /root was wiped succeeds from the copy alone"
assert_eq "$KEY_A"$'\n'"$KEY_B" "$(cat "$KEYDIR/root")" "and keeps every key: the copy is never emptied"

# An existing copy is merged, never replaced: its keys first, each key once.
fresh_etc "$INCLUDE"
mkdir -p "$KEYDIR"
printf '%s\n%s\n' "$KEY_C" "$KEY_A" >"$KEYDIR/root"
home_keys "$KEY_A"$'\n'"$KEY_B"$'\n'
out="$(replay "$KEYS")"; rc=$?
assert_eq "0" "$rc" "the root-keys script succeeds over an existing copy"
assert_eq "$KEY_C"$'\n'"$KEY_A"$'\n'"$KEY_B" "$(cat "$KEYDIR/root")" \
  "an existing copy is merged: its keys kept, the new key of /root/.ssh added, the shared key once"

# A key only /root/.ssh/authorized_keys holds, such as a CI deploy key added
# there by hand after the host's first keys, reaches the copy, and a reinstall
# never drops a key from the copy, whatever the home file still holds.
KEY_CI="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyCIDeployDDDDDDDDDDDDDDDDDDDDDD deploy-ci"
fresh_etc "$INCLUDE"
mkdir -p "$KEYDIR"
printf '%s\n%s\n' "$KEY_A" "$KEY_B" >"$KEYDIR/root"
home_keys "$KEY_A"$'\n'"$KEY_B"$'\n'"$KEY_CI"$'\n'
out="$(replay "$KEYS")"; rc=$?
assert_eq "0" "$rc" "the root-keys script succeeds when the home file holds a key the copy lacks"
assert_eq "$KEY_A"$'\n'"$KEY_B"$'\n'"$KEY_CI" "$(cat "$KEYDIR/root")" \
  "a key only /root/.ssh/authorized_keys holds, a CI key, ends up in the copy"
home_keys "$KEY_A"$'\n'
out="$(replay "$KEYS")"; rc=$?
assert_eq "0" "$rc" "a reinstall whose home file lost two keys succeeds"
assert_eq "$KEY_A"$'\n'"$KEY_B"$'\n'"$KEY_CI" "$(cat "$KEYDIR/root")" \
  "and drops no key from the copy: the CI key and the other key stay"

# No key anywhere: refused, nothing written.
fresh_etc "$INCLUDE"
out="$(replay "$KEYS")"; rc=$?
assert_eq "1" "$rc" "no key for root anywhere is refused"
assert_ok "and the refusal says where it looked" contains "root has no key in $HOMEKEYS or $KEYDIR/root" "$out"
assert_fail "and nothing is created" test -e "$KEYDIR"
assert_eq "" "$(cat "$STUB_LOG")" "and nothing is changed: no chown ran"
fresh_etc "$INCLUDE"
mkdir -p "$KEYDIR"
: >"$KEYDIR/root"
chmod 0600 "$KEYDIR/root"
home_keys "# only a comment"$'\n\n'
out="$(replay "$KEYS")"; rc=$?
assert_eq "1" "$rc" "a comment-only home file and an empty copy are refused too"
assert_eq "600" "$(stat -c %a "$KEYDIR/root")" "and the copy is left exactly as it was"
assert_eq "root" "$(ls -A "$KEYDIR")" "with no temporary file beside it"

# A symlink would make sshd read a file this install does not own.
fresh_etc "$INCLUDE"
mkdir -p "$KEYDIR"
home_keys "$KEY_A"$'\n'
ln -s "$HOMEKEYS" "$KEYDIR/root"
out="$(replay "$KEYS")"; rc=$?
assert_eq "1" "$rc" "a symlink at /etc/ssh/authorized_keys.d/root is refused"
assert_ok "and stays a symlink" test -L "$KEYDIR/root"

# ── the proof login ──────────────────────────────────────────────────────────
#
# The fresh login after the reload disarms the rollback only when the key sshd
# accepted, which ExposeAuthInfo writes to $SSH_USER_AUTH, is in the copy.
PREV="$ROOTFS/etc/ssh/sshd_config.d/.10-devbox.conf.prev"
proof_fixture() {  # $1 the key line SSH_USER_AUTH names, or nothing for no file
  fresh_etc "$INCLUDE"
  mkdir -p "$KEYDIR" "${PREV%/*}"
  printf '%s\n%s\n' "$KEY_A" "$KEY_C" >"$KEYDIR/root"
  printf '# the drop-in that works today\n' >"$PREV"
  rm -f "$TMP/user-auth"
  [ -z "$1" ] || printf 'publickey %s\n' "$1" >"$TMP/user-auth"
}
blob() { awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^ssh-/) { print $i, $(i + 1); exit } }' <<<"$1"; }
proof_fixture "$(blob "$KEY_A")"
out="$(SSH_USER_AUTH="$TMP/user-auth" replay "$PROOF")"; rc=$?
assert_eq "0" "$rc" "the proof passes when the login's key is in the copy"
assert_ok "and stops the rollback timer" grep -qxF 'systemctl stop devbox-sshd-rollback.timer' "$STUB_LOG"
assert_fail "and removes the previous drop-in" test -e "$PREV"
proof_fixture "$(blob "$KEY_C")"
out="$(SSH_USER_AUTH="$TMP/user-auth" replay "$PROOF")"; rc=$?
assert_eq "0" "$rc" "a key line with options in the copy passes too"
proof_fixture "$(blob "$KEY_B")"
out="$(SSH_USER_AUTH="$TMP/user-auth" replay "$PROOF")"; rc=$?
assert_eq "1" "$rc" "a login whose key only /root/.ssh holds fails the proof"
assert_ok "and says so" contains "is not in $KEYDIR/root" "$out"
assert_fail "and leaves the rollback armed" grep -q '^systemctl stop' "$STUB_LOG"
assert_ok "and the previous drop-in in place for it" test -e "$PREV"
proof_fixture ""
out="$(SSH_USER_AUTH="$TMP/user-auth" replay "$PROOF")"; rc=$?
assert_eq "1" "$rc" "a login that names no key fails the proof"
assert_fail "and leaves the rollback armed" grep -q '^systemctl stop' "$STUB_LOG"
proof_fixture "$(blob "$KEY_A")"
out="$(unset SSH_USER_AUTH; replay "$PROOF")"; rc=$?
assert_eq "1" "$rc" "a login with no SSH_USER_AUTH at all fails the proof"

# The sudoers line, checked by visudo before it is moved into place.
fresh_etc "$INCLUDE"
out="$(replay "$SUDOERS")"; rc=$?
assert_eq "0" "$rc" "the sudoers script succeeds when visudo accepts the line"
assert_eq "devbox-gate ALL=(root) NOPASSWD: /usr/local/libexec/devbox/gate-root" \
  "$(cat "$ROOTFS/etc/sudoers.d/devbox-gate")" "the sudoers file allows exactly gate-root, and nothing else"
assert_eq "440" "$(stat -c %a "$ROOTFS/etc/sudoers.d/devbox-gate")" "and is mode 0440"
assert_ok "visudo checked the temporary file, not the final one" grep -q "^visudo -cf $ROOTFS/etc/sudoers.d/\.devbox-gate\." "$STUB_LOG"
fresh_etc "$INCLUDE"
out="$(FAKE_VISUDO_RC=1 replay "$SUDOERS")"; rc=$?
assert_eq "1" "$rc" "a line visudo refuses stops the install"
assert_fail "and no sudoers file is installed" test -e "$ROOTFS/etc/sudoers.d/devbox-gate"
assert_eq "" "$(ls -A "$ROOTFS/etc/sudoers.d")" "and no temporary file is left for sudo to read"

# The account: created with devbox-gate as its shell and a locked password, or,
# when it exists, kept with its password.
fresh_etc "$INCLUDE"
out="$(FAKE_ID_RC=1 replay "$ACCOUNT")"; rc=$?
assert_eq "0" "$rc" "the account script succeeds on a fresh host"
assert_ok "useradd makes a system user whose shell is the dispatcher" \
  grep -q '^useradd --system --shell /usr/local/bin/devbox-gate ' "$STUB_LOG"
assert_ok "and its password is locked until the operator sets one" grep -q '^passwd -l devbox-gate' "$STUB_LOG"
assert_ok "its home exists and is empty" test -d "$ROOTFS/var/lib/devbox-gate"
out="$(FAKE_ID_RC=0 replay "$ACCOUNT")"; rc=$?
assert_ok "an existing account gets the dispatcher as its shell again" \
  grep -q '^usermod --shell /usr/local/bin/devbox-gate ' "$STUB_LOG"
assert_fail "and keeps its password: a reinstall must not lock out every client" \
  grep -q '^passwd' "$STUB_LOG"
# nologin would refuse the ForceCommand before devbox-gate starts.
assert_fail "the account is never given nologin" contains "nologin --" "$ACCOUNT"

# The health wait, against a health file under the copy. A client skips a host
# whose line is older than 90 seconds, so the install asks the same of it.
fresh_etc "$INCLUDE"
mkdir -p "$ROOTFS/run/devbox"
printf '%s ok\n' "$(date +%s)" >"$ROOTFS/run/devbox/health"
out="$(replay "$HEALTH" 0)"; rc=$?
assert_eq "0" "$rc" "a health line from this minute passes the wait"
printf '%s ok\n' "$(( $(date +%s) - 91 ))" >"$ROOTFS/run/devbox/health"
out="$(replay "$HEALTH" 0)"; rc=$?
assert_eq "1" "$rc" "a health line older than 90 seconds fails it"
rm -f "$ROOTFS/run/devbox/health"
out="$(replay "$HEALTH" 0)"; rc=$?
assert_eq "1" "$rc" "and so does no health line at all"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
