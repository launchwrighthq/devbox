#!/bin/bash
# The host part that server/install.sh does not own: fail2ban and, on a host the
# internet reaches, a firewall.
#
# infra/deploy runs it as root on the target, over the operator's ssh, as
#   ssh <host> 'bash -s -- --firewall=0|1 --ssh-port=<N>' <infra/bootstrap.sh
# so it never exists as a file on the host. The gate account, its sudoers line
# and the sshd drop-in are server/install.sh's, so every host that script
# installs can take a gate.
#
# Idempotent. A file is rewritten only when its content changed, and a service
# restarts only then, or when it is not running.
#
# DEVBOX_BOOTSTRAP_ROOT prefixes every path this file writes. A test points it
# at a scratch directory; on a host it is unset.
#
# --ssh-port is the port the operator's ssh reached this host on, which
# infra/deploy reads with `ssh -G`. It has no default. The firewall accepts that
# port and the jail bans on it. A firewall that accepted only 22 on a host whose
# sshd listens on 2222 kept the session that loaded it, through the established
# rule, and dropped every later operator ssh, deploy.sh step and client gate.
#
# Exit: 0 done, 1 a step failed, 2 a usage error.
set -euo pipefail

usage() { echo "usage: bootstrap.sh --firewall=0|1 --ssh-port=<1-65535>" >&2; }
step() { printf '==> bootstrap: %s\n' "$*"; }
fail() { echo "bootstrap.sh: $*" >&2; exit 1; }

# Write $2 to the file $1 when its content differs. Returns 0 when it wrote.
write_if_changed() {
  local file="$1" text="$2"
  if [ -f "$file" ] && [ "$(cat "$file")" = "$text" ]; then
    return 1
  fi
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$text" >"$file.new"
  mv -f "$file.new" "$file"
  return 0
}

# Everything that runs is inside main, and main is called on the last line.
# bash reads a script on a pipe one command at a time, so apt-get, dpkg and
# systemctl inherit the unread rest of this file as their stdin. A dpkg conffile
# prompt then reads lines of the script as its answers, bash reaches EOF, and the
# run exits 0 with no firewall installed, which infra/deploy reports as success.
# bash parses the whole function before it runs the call, so nothing is left
# unread. The body is not indented, so the multi-line rule texts below keep the
# bytes the tests compare.
main() {
FIREWALL=""
SSH_PORT=""
for a in "$@"; do
  case "$a" in
    --firewall=0|--firewall=1) FIREWALL="${a#--firewall=}" ;;
    --ssh-port=*) SSH_PORT="${a#--ssh-port=}" ;;
    *) echo "bootstrap.sh: unknown argument '$a'" >&2; usage; exit 2 ;;
  esac
done
[ -n "$FIREWALL" ] || { usage; exit 2; }
# infra/deploy applies the same rule. The value goes into a firewall rule and a
# jail, so a whole number from 1 to 65535 with no leading zero, and nothing else.
if ! [[ "$SSH_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$SSH_PORT" -gt 65535 ]; then
  echo "bootstrap.sh: refusing --ssh-port '$SSH_PORT': it is a whole number from 1 to 65535" >&2
  usage
  exit 2
fi
[ "$(id -u)" = 0 ] || { echo "bootstrap.sh: run it as root" >&2; exit 2; }

R="${DEVBOX_BOOTSTRAP_ROOT:-}"
JAIL="$R/etc/fail2ban/jail.d/devbox-sshd.local" # publish-audit: allow (a fail2ban jail file name, not a host)
NFT_FILE=/etc/devbox/nftables.nft
NFT_FAMILY=inet
NFT_NAME=devbox_firewall
NFT_TABLE="$NFT_FAMILY $NFT_NAME"
UNIT=devbox-firewall.service
UNIT_FILE="$R/etc/systemd/system/$UNIT"

# ── packages ─────────────────────────────────────────────────────────────────
#
# python3-systemd is the journal backend below. Debian 12 and later write no
# /var/log/auth.log by default, and fail2ban's sshd jail on its default backend
# then fails to start for want of a log file.
command -v apt-get >/dev/null 2>&1 || fail "this host has no apt-get; bootstrap.sh supports Debian and Ubuntu only"
missing=()
for p in fail2ban python3-systemd nftables; do
  dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
done
if [ "${#missing[@]}" -gt 0 ]; then
  step "installing ${missing[*]}"
  # DEBIAN_FRONTEND=noninteractive does not stop dpkg's conffile prompt. A
  # fail2ban left in the rc state with an edited jail.conf prompts on its
  # reinstall. confdef and confold keep the edited file without a question, and
  # stdin is /dev/null, so no prompt can wait on the operator's ssh.
  DEBIAN_FRONTEND=noninteractive apt-get update -qq </dev/null || fail "apt-get update failed"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    "${missing[@]}" </dev/null || fail "apt-get install ${missing[*]} failed"
fi

# ── fail2ban ─────────────────────────────────────────────────────────────────
#
# The sshd jail: 5 failures in 10 minutes ban the address for 1 hour.
# With a 32-character random gate password, guessing is not the risk. The jail
# keeps bot noise out of the auth log. The filter is the one the distribution
# ships with its own OpenSSH, so it matches the log lines that OpenSSH writes.
# nftables-multiport bans in fail2ban's own table, which never touches Docker's
# rules or the devbox table below. `port` is the ssh port, because the jail's
# default is 22 and a ban on 22 does not stop a bot on 2222.
#
# A refused gate password is not counted. Between `infra/deploy --all` and the
# .devbox.env update, every run with the old password fails one login per
# target. Five runs in 10 minutes, which an agent loop makes in minutes, banned
# the laptop's address for an hour. The ban rejects the connection, so the
# client reported the target unreachable (exit 3, or 67 under strict mode, which
# a driver may retry) and never "the gate password was refused" (75), which
# docs/reference.md promises. Behind a shared NAT one developer also banned every other one and
# the operator's root ssh. The pattern is anchored at the start of the message,
# after the filter's prefregex strips the syslog prefix, so a bot that puts the
# text in a user name ("Failed password for invalid user Failed password for
# devbox-gate from ...") is still counted. fail2ban-regex, with the
# distribution's sshd filter, ignores the gate line and still counts root,
# invalid users and that crafted name.
#
# A rented VM runs this before server/install.sh creates the gate account, and the
# client's readiness wait tries the gate password every few seconds meanwhile. sshd logs
# each try as "Invalid user devbox-gate" and "Failed password for invalid user
# devbox-gate", which the first pattern did not ignore, and the VM banned the client's
# address for an hour, MEASURED. Those two lines of the exact user devbox-gate are ignored
# too. The pattern ends at the port, so a user name that carries " from <address> port"
# still counts, and fail2ban-regex with the distribution's filter shows it.
JAIL_TEXT="# Written by infra/bootstrap.sh. A local edit is replaced on the next deploy.
[sshd]
enabled = true
backend = systemd
banaction = nftables-multiport
port = $SSH_PORT
maxretry = 5
findtime = 10m
bantime = 1h
ignoreregex = ^(?:Failed \\S+ for (?:invalid user )?devbox-gate|[iI]nvalid user devbox-gate) from <HOST> port \\d+(?: ssh2)?\\s*\$"
step "fail2ban sshd jail on port $SSH_PORT: 5 failures in 10 minutes, ban 1 hour, refused gate passwords not counted"
jail_changed=0
write_if_changed "$JAIL" "$JAIL_TEXT" && jail_changed=1
# A jail fail2ban cannot parse leaves the host with no jail at all after the
# restart, so the configuration is tested before anything restarts.
fail2ban-client --test >/dev/null || fail "fail2ban-client --test refused the configuration, $JAIL included"
systemctl enable --quiet fail2ban || fail "systemctl enable fail2ban failed"
if [ "$jail_changed" = 1 ] || ! systemctl is-active --quiet fail2ban; then
  systemctl restart fail2ban || fail "systemctl restart fail2ban failed"
fi
# The server needs a moment after a restart before it answers.
ok=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if fail2ban-client status sshd >/dev/null 2>&1; then ok=1; break; fi
  sleep 1
done
[ "$ok" = 1 ] || fail "fail2ban runs no sshd jail after the restart"
if [ "$jail_changed" = 1 ]; then echo "    written and restarted"; else echo "    unchanged"; fi

# ── the firewall ─────────────────────────────────────────────────────────────
#
# A table of its own, never /etc/nftables.conf. Debian's and Ubuntu's
# nftables.conf opens with `flush ruleset`, so enabling nftables.service would
# delete Docker's NAT and filter rules at every boot and every reload, and every
# container would lose its network until dockerd restarted. This file flushes
# only its own table: it creates the table, deletes it, and builds it again in
# one `nft -f` transaction, so a second run replaces the table instead of
# adding duplicate rules.
#
# The input chain drops what it does not accept. Traffic from a Docker bridge is
# accepted: docker0, and br-<id> for every user network, the devbox network
# included. A forwarded packet to or from a container takes the forward hook,
# which this table leaves to Docker.
NFT_TEXT="# Written by infra/bootstrap.sh. Loaded by $UNIT.
table $NFT_TABLE
delete table $NFT_TABLE
table $NFT_TABLE {
	chain input {
		type filter hook input priority 0; policy drop;
		iifname \"lo\" accept
		ct state established,related accept
		ct state invalid drop
		meta l4proto { icmp, ipv6-icmp } accept
		tcp dport $SSH_PORT accept
		iifname \"docker0\" accept
		iifname \"br-*\" accept
	}
}"
# Before network-pre.target, so the policy is in place before any interface
# comes up after a reboot.
UNIT_TEXT="# Written by infra/bootstrap.sh.
[Unit]
Description=devbox input firewall (nftables table $NFT_TABLE)
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_FILE
ExecReload=/usr/sbin/nft -f $NFT_FILE
ExecStop=/usr/sbin/nft delete table $NFT_TABLE

[Install]
WantedBy=sysinit.target"

if [ "$FIREWALL" = 1 ]; then
  step "firewall: nftables table $NFT_TABLE, input policy drop, ssh on $SSH_PORT/tcp"
  changed=0
  write_if_changed "$R$NFT_FILE" "$NFT_TEXT" && changed=1
  # A file nft cannot load leaves the old table in place at the restart below,
  # or no table on a first run. Checked first, so the run fails here instead.
  nft -c -f "$R$NFT_FILE" || fail "nft -c refused $NFT_FILE"
  if write_if_changed "$UNIT_FILE" "$UNIT_TEXT"; then
    changed=1
    systemctl daemon-reload || fail "systemctl daemon-reload failed"
  fi
  systemctl enable --quiet "$UNIT" || fail "systemctl enable $UNIT failed"
  # The established rule keeps this ssh session through the swap.
  if [ "$changed" = 1 ] || ! nft list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1; then
    systemctl restart "$UNIT" || fail "systemctl restart $UNIT failed"
    echo "    loaded"
  else
    echo "    unchanged"
  fi
  nft list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1 || fail "the table $NFT_TABLE is not loaded after the restart"
else
  # DEVBOX_FIREWALL=0 removes what an earlier run with 1 installed, so the key
  # says what the host runs.
  step "firewall: none (DEVBOX_FIREWALL=0)"
  if [ -f "$UNIT_FILE" ]; then
    systemctl disable --now --quiet "$UNIT" || fail "systemctl disable --now $UNIT failed"
    rm -f "$UNIT_FILE"
    systemctl daemon-reload || fail "systemctl daemon-reload failed"
    echo "    removed $UNIT"
  fi
  rm -f "$R$NFT_FILE"
  if nft list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1; then
    nft delete table "$NFT_FAMILY" "$NFT_NAME" || fail "nft delete table $NFT_TABLE failed"
    echo "    removed the table $NFT_TABLE"
  fi
fi
}

main "$@"
