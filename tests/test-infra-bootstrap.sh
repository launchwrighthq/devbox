#!/bin/bash
# infra/bootstrap.sh run against a scratch root, with every system command a
# stub that records its argv.
#
# DEVBOX_BOOTSTRAP_ROOT prefixes every path the script writes, and id, dpkg,
# apt-get, systemctl, fail2ban-client and nft sit first on PATH. The fake nft
# keeps one file for "the table is loaded", so the cases can follow the table
# across runs. Nothing outside one mktemp -d is written, and no firewall rule is
# touched, except in the last case, which loads the ruleset into a network
# namespace of its own when this machine allows one.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
skip() { printf '  skip %s\n' "$1"; }

R="$TMP/root"
STATE="$TMP/state"
LOG="$TMP/calls.log"
mkdir -p "$R" "$STATE" "$TMP/bin"
export LOG STATE

# Each stub's body arrives on stdin, from a quoted heredoc, so it expands
# nothing here and reads its own environment when it runs.
stub() { { printf '#!/bin/bash\n'; cat; } >"$TMP/bin/$1"; chmod +x "$TMP/bin/$1"; }
stub id <<'S'
printf '%s\n' "${FAKE_UID:-0}"
S
stub dpkg <<'S'
case " ${FAKE_INSTALLED-} " in *" $2 "*) exit 0 ;; esac
exit 1
S
# FAKE_APT_READS_STDIN makes it read its stdin to EOF, as a dpkg conffile
# prompt does.
stub apt-get <<'S'
printf 'apt-get %s\n' "$*" >>"$LOG"
if [ "${FAKE_APT_READS_STDIN-}" = 1 ]; then cat >>"$STATE/apt-stdin"; fi
exit 0
S
stub fail2ban-client <<'S'
printf 'fail2ban-client %s\n' "$*" >>"$LOG"
case "$1" in --test) exit "${FAKE_F2B_TEST_RC:-0}" ;; esac
exit 0
S
stub systemctl <<'S'
printf 'systemctl %s\n' "$*" >>"$LOG"
case "$*" in
  "is-active --quiet fail2ban") exit "${FAKE_F2B_ACTIVE_RC:-0}" ;;
  "restart devbox-firewall.service") touch "$STATE/table" ;;
  *"disable --now"*devbox-firewall.service*) rm -f "$STATE/table" ;;
esac
exit 0
S
stub nft <<'S'
printf 'nft %s\n' "$*" >>"$LOG"
case "$*" in
  "list table inet devbox_firewall") [ -e "$STATE/table" ] ;;
  "delete table inet devbox_firewall") rm -f "$STATE/table" ;;
  *) exit 0 ;;
esac
S

out=""; err=""; rc=0; calls=""
boot() {
  : >"$LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_BOOTSTRAP_ROOT="$R" bash "$REPO/infra/bootstrap.sh" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  calls="$(cat "$LOG")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
has_line() { grep -qxF -- "$1" <<<"$2"; }
JAIL="$R/etc/fail2ban/jail.d/devbox-sshd.local" # publish-audit: allow (a fail2ban jail file name, not a host)
NFT="$R/etc/devbox/nftables.nft"
UNIT="$R/etc/systemd/system/devbox-firewall.service"

# ── usage ────────────────────────────────────────────────────────────────────
boot
assert_eq "2" "$rc" "no --firewall exits 2"
boot --firewall=2 --ssh-port=22
assert_eq "2" "$rc" "--firewall other than 0 or 1 exits 2"
boot --firewall=1
assert_eq "2" "$rc" "no --ssh-port exits 2, because the firewall must accept the port ssh uses"
for bad in 0 65536 022 '22 ' '22;reboot' ''; do
  boot --firewall=1 "--ssh-port=$bad"
  assert_eq "2" "$rc" "--ssh-port='$bad' exits 2"
  assert_eq "" "$(cat "$LOG")" "and ran no system command"
done
FAKE_UID=1000 boot --firewall=1 --ssh-port=22
assert_eq "2" "$rc" "a run that is not root exits 2"
assert_eq "" "$(cat "$LOG")" "and no refusal ran a system command"

# ── first run with the firewall, on a host that has none of the packages ─────
boot --firewall=1 --ssh-port=22
assert_eq "0" "$rc" "a first run with --firewall=1 exits 0"
assert_ok "it installs what is missing, keeping an edited conffile without a prompt" \
  has_line "apt-get install -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold fail2ban python3-systemd nftables" "$calls"
jail="$(cat "$JAIL" 2>/dev/null)"
assert_ok "the jail is the sshd jail" has_line "[sshd]" "$jail"
assert_ok "5 failures" has_line "maxretry = 5" "$jail"
assert_ok "in 10 minutes" has_line "findtime = 10m" "$jail"
assert_ok "ban 1 hour" has_line "bantime = 1h" "$jail"
assert_ok "on the ssh port bootstrap.sh was given" has_line "port = 22" "$jail"
# A refused gate password is not counted: five runs with the old password
# during a rotation banned the laptop, and the client reported the target
# unreachable instead of the refused password. Anchored at the start of the
# message, so a crafted user name that holds the text is still counted. A rented VM
# runs this before the gate account exists, and the client's readiness tries then log
# as an invalid user devbox-gate: those banned the client for an hour. The pattern ends
# at the port, so a user name that holds " from <address> port" is still counted.
assert_ok "a refused gate password, or a try before the gate account exists, is not counted" \
  has_line 'ignoreregex = ^(?:Failed \S+ for (?:invalid user )?devbox-gate|[iI]nvalid user devbox-gate) from <HOST> port \d+(?: ssh2)?\s*$' "$jail"
at() { grep -nxF -- "$1" "$LOG" | head -1 | cut -d: -f1 || true; }
before() { local a b; a="$(at "$1")"; b="$(at "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
assert_ok "fail2ban's configuration is tested before the restart" \
  before "fail2ban-client --test" "systemctl restart fail2ban"
assert_ok "fail2ban restarts for a new jail" has_line "systemctl restart fail2ban" "$calls"
nft="$(cat "$NFT" 2>/dev/null)"
assert_ok "the input chain drops what it does not accept" \
  contains "type filter hook input priority 0; policy drop;" "$nft"
for rule in 'iifname "lo" accept' 'ct state established,related accept' \
            'meta l4proto { icmp, ipv6-icmp } accept' 'tcp dport 22 accept' \
            'iifname "docker0" accept' 'iifname "br-*" accept'; do
  assert_ok "it accepts: $rule" contains "$rule" "$nft"
done
assert_fail "it never flushes the whole ruleset, which would delete Docker's rules" \
  contains "flush ruleset" "$nft"
assert_ok "it replaces its own table in one transaction" \
  contains $'table inet devbox_firewall\ndelete table inet devbox_firewall\ntable inet devbox_firewall {' "$nft"
assert_ok "nft checks the file before it is loaded" has_line "nft -c -f $NFT" "$calls"
unit="$(cat "$UNIT" 2>/dev/null)"
assert_ok "a unit of its own loads the table at boot" \
  has_line "ExecStart=/usr/sbin/nft -f /etc/devbox/nftables.nft" "$unit"
assert_ok "before the network comes up" has_line "Before=network-pre.target shutdown.target" "$unit"
assert_ok "the unit is enabled, so the table survives a reboot" \
  has_line "systemctl enable --quiet devbox-firewall.service" "$calls"
assert_ok "and started now" has_line "systemctl restart devbox-firewall.service" "$calls"
assert_fail "nftables.service, whose nftables.conf flushes the ruleset, is never enabled" \
  contains "nftables.service" "$calls"
assert_ok "the table is loaded" test -e "$STATE/table"

# ── a second run changes nothing ─────────────────────────────────────────────
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=1 --ssh-port=22
assert_eq "0" "$rc" "a second run exits 0"
assert_fail "it installs nothing" contains "apt-get" "$calls"
assert_fail "it does not restart fail2ban" contains "systemctl restart fail2ban" "$calls"
assert_fail "it does not reload the firewall" contains "restart devbox-firewall.service" "$calls"
assert_ok "and says so" contains "unchanged" "$out"
FAKE_INSTALLED="fail2ban python3-systemd nftables" FAKE_F2B_ACTIVE_RC=3 boot --firewall=1 --ssh-port=22
assert_ok "a fail2ban that is not running is started, with no change to its jail" \
  has_line "systemctl restart fail2ban" "$calls"
rm -f "$STATE/table"
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=1 --ssh-port=22
assert_ok "a table that is gone is loaded again, with no change to its file" \
  has_line "systemctl restart devbox-firewall.service" "$calls"

# ── a jail fail2ban refuses ──────────────────────────────────────────────────
rm -f "$JAIL"
FAKE_INSTALLED="fail2ban python3-systemd nftables" FAKE_F2B_TEST_RC=1 boot --firewall=1 --ssh-port=22
assert_eq "1" "$rc" "a configuration fail2ban-client --test refuses exits 1"
assert_fail "and fail2ban is not restarted onto it" contains "systemctl restart fail2ban" "$calls"
assert_ok "and the refusal names the jail file" contains "/devbox-sshd.local" "$err" # publish-audit: allow (a fail2ban jail file name, not a host)

# ── the firewall off again ───────────────────────────────────────────────────
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=0 --ssh-port=22
assert_eq "0" "$rc" "a run with --firewall=0 exits 0"
assert_ok "it stops and disables the unit an earlier run installed" \
  has_line "systemctl disable --now --quiet devbox-firewall.service" "$calls"
assert_ok "removes the unit" test ! -e "$UNIT"
assert_ok "and the ruleset file" test ! -e "$NFT"
assert_ok "and the table is gone" test ! -e "$STATE/table"
assert_ok "fail2ban stays" test -e "$JAIL"
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=0 --ssh-port=22
assert_eq "0" "$rc" "a second run with --firewall=0 exits 0"
assert_fail "and it touches no unit" contains "devbox-firewall.service" "$calls"

# ── another ssh port ─────────────────────────────────────────────────────────
#
# A firewall that accepted only 22 on a host whose sshd listens on 2222 kept the
# session that loaded it and dropped every later ssh.
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=1 --ssh-port=2222
assert_eq "0" "$rc" "a run with --ssh-port=2222 exits 0"
nft="$(cat "$NFT" 2>/dev/null)"
assert_ok "the firewall accepts that port" contains "tcp dport 2222 accept" "$nft"
assert_fail "and not 22 in its place" contains "tcp dport 22 accept" "$nft"
assert_ok "the jail bans on that port" has_line "port = 2222" "$(cat "$JAIL" 2>/dev/null)"
assert_ok "the changed table is loaded" has_line "systemctl restart devbox-firewall.service" "$calls"
assert_ok "and the changed jail restarts fail2ban" has_line "systemctl restart fail2ban" "$calls"

# ── on stdin, as infra/deploy sends it ───────────────────────────────────────
#
# infra/deploy runs `bash -s` with this file on stdin, and bash reads a pipe
# one command at a time. A command that reads stdin, as a dpkg conffile prompt
# does, ate the rest of the script, and bash exited 0 at EOF with no firewall.
R2="$TMP/root-stdin"
mkdir -p "$R2"
rm -f "$STATE/table" "$STATE/apt-stdin"
: >"$LOG"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_BOOTSTRAP_ROOT="$R2" FAKE_APT_READS_STDIN=1 \
  bash -s -- --firewall=1 --ssh-port=22 <"$REPO/infra/bootstrap.sh" 2>"$TMP/err")"
rc=$?
calls="$(cat "$LOG")"
assert_eq "0" "$rc" "bootstrap.sh on stdin, with an apt-get that reads stdin, exits 0"
assert_ok "apt-get ran" contains "apt-get install" "$calls"
assert_eq "" "$(cat "$STATE/apt-stdin" 2>/dev/null)" "and read no line of the script"
assert_ok "the firewall steps still ran: the file is checked" \
  has_line "nft -c -f $R2/etc/devbox/nftables.nft" "$calls"
assert_ok "and the table is loaded" has_line "systemctl restart devbox-firewall.service" "$calls"
assert_ok "and the jail is written" test -s "$R2/etc/fail2ban/jail.d/devbox-sshd.local" # publish-audit: allow (a fail2ban jail file name, not a host)

# ── the ruleset loads in a real nft, twice ───────────────────────────────────
#
# An unprivileged network namespace, when this machine has one and an nft.
# Loading twice proves the delete-and-recreate idiom gives one table, not two
# copies of every rule.
real_nft="$(PATH=/usr/sbin:/sbin:$PATH command -v nft || true)"
FAKE_INSTALLED="fail2ban python3-systemd nftables" boot --firewall=1 --ssh-port=22
if [ -n "$real_nft" ] && unshare -rn "$real_nft" list ruleset >/dev/null 2>&1; then
  cat >"$TMP/load-twice.sh" <<'S'
"$1" -f "$2" && "$1" -f "$2" && "$1" list ruleset
S
  listed="$(unshare -rn sh "$TMP/load-twice.sh" "$real_nft" "$NFT" 2>&1)"
  assert_eq "1" "$(grep -c 'tcp dport 22 accept' <<<"$listed")" \
    "a real nft loads the file twice and holds each rule once"
  assert_ok "with the policy drop" contains "policy drop;" "$listed"
else
  skip "no nft or no unprivileged network namespace here, so the ruleset is not loaded for real"
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
