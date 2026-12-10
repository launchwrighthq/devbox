#!/bin/bash
# infra/ci-ssh, the deploy workflow's ssh setup, run against a scratch directory.
#
# It writes the deploy key, an ssh config and a known_hosts for the targets a run
# deploys, and decides whether the runner joins the VPN. The property that
# matters most: a target with no recorded host key is refused by name, never
# skipped, because a runner with no recorded key could only trust whatever
# answered its address, and would send it the gate password.
#
# infra/ci-ssh resolves its checkout from beside itself, so the copy under test
# runs out of a fake checkout, and reads its targets from a fixture deployment
# directory that DEVBOX_DEPLOY_DIR names. The real ssh reads the config it
# writes with -G, which opens no connection.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
D="$TMP/deployment"
mkdir -p "$T/infra" "$T/client/libexec" "$D/targets"
cp "$REPO/infra/ci-ssh" "$REPO/infra/read.sh" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$T/client/libexec/"
export DEVBOX_DEPLOY_DIR="$D"

target() { local name="$1"; shift; printf '%s\n' "$@" >"$D/targets/$name.env"; }
# The classifier's own inputs: a VPN address, which a runner reaches only
# through a VPN, and the first address past the CGNAT range.
VPN_CI=100.96.0.10  # a CGNAT address the classifier tests; publish-audit: allow (a fixture, not a node)
OUTSIDE_CI=100.128.0.1  # the first address past the CGNAT range
KEYLINE="ssh-ed25519 $GATE_STUB_HOSTKEY"
OTHERLINE="ssh-ed25519 $GATE_STUB_OTHER_HOSTKEY"
target lan1 'DEVBOX_DEPLOY_HOST=lan1-box' 'DEVBOX_FIREWALL=0' "DEVBOX_CI_ADDRESS=$VPN_CI" \
  "DEVBOX_HOST_KEY=\"$KEYLINE\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
target pub1 'DEVBOX_DEPLOY_HOST=root@203.0.113.30' 'DEVBOX_FIREWALL=1' 'DEVBOX_CI_ADDRESS=203.0.113.30' \
  "DEVBOX_HOST_KEY=\"$OTHERLINE\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_OTHER_PIN"
target nokey1 'DEVBOX_DEPLOY_HOST=nokey1-box' 'DEVBOX_FIREWALL=1' 'DEVBOX_CI_ADDRESS=203.0.113.40'

# A real OpenSSH private key, made for this run.
ssh-keygen -q -t ed25519 -N '' -C ci-ssh-test -f "$TMP/deploy_key" >/dev/null 2>&1
KEY_B64="$(base64 -w0 <"$TMP/deploy_key")"

out=""; err=""; rc=0
# $1 the ssh directory, $2 the target list; the key on stdin from $KEY_IN.
run() {
  out="$(printf '%s' "$KEY_IN" | bash "$T/infra/ci-ssh" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
empty_dir() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }
fresh() { rm -rf "$TMP/ssh"; }

# ── a target with no recorded host key is refused, by name ───────────────────
KEY_IN="$KEY_B64"
fresh
run "$TMP/ssh" all
assert_eq "2" "$rc" "all, with one target that records no host key, exits 2"
assert_ok "and the refusal names that target" contains "refusing the target nokey1" "$err"
assert_ok "and says it records no DEVBOX_HOST_KEY" contains "records no DEVBOX_HOST_KEY" "$err"
assert_ok "and nothing was written" empty_dir "$TMP/ssh"
assert_fail "and it printed no targets line, so the workflow cannot go on" contains "targets=" "$out"

# ── the files ────────────────────────────────────────────────────────────────
fresh
run "$TMP/ssh" lan1,pub1
assert_eq "0" "$rc" "two targets with recorded keys exit 0"
assert_ok "the targets line names both, in the order given" has_line "targets=lan1 pub1" "$out"
assert_ok "a target at a VPN address makes the runner join the VPN" has_line "vpn=true" "$out"
assert_eq "600" "$(stat -c %a "$TMP/ssh/devbox_deploy_key")" "the key is mode 0600"
assert_eq "600" "$(stat -c %a "$TMP/ssh/config")" "the config is mode 0600"
assert_eq "600" "$(stat -c %a "$TMP/ssh/known_hosts")" "the known_hosts is mode 0600"
assert_ok "the key is the deploy key, decoded" cmp -s "$TMP/deploy_key" "$TMP/ssh/devbox_deploy_key"
assert_eq "$(printf 'devbox-lan1 %s\ndevbox-pub1 %s' "$KEYLINE" "$OTHERLINE")" "$(cat "$TMP/ssh/known_hosts")" \
  "known_hosts holds each target's recorded key under its own alias, and nothing else"
assert_fail "the key is in no output" contains "$KEY_B64" "$out$err"

# What ssh itself makes of the config. -G opens no connection.
g="$(ssh -G -F "$TMP/ssh/config" lan1-box 2>&1)"
assert_ok "ssh dials lan1-box at its CI address" has_line "hostname $VPN_CI" "$g"
assert_ok "as root" has_line "user root" "$g"
assert_ok "with the deploy key alone" has_line "identityfile $TMP/ssh/devbox_deploy_key" "$g"
assert_ok "with strict host key checking" has_line "stricthostkeychecking true" "$g"
assert_ok "against the target's own known_hosts entry" has_line "hostkeyalias devbox-lan1" "$g"
assert_ok "with no global known_hosts" has_line "globalknownhostsfile /dev/null" "$g"
g="$(ssh -G -F "$TMP/ssh/config" root@203.0.113.30 2>&1)"
assert_ok "a root@<address> deploy host matches its address" has_line "hostkeyalias devbox-pub1" "$g"

fresh
run "$TMP/ssh" pub1
assert_eq "0" "$rc" "one public target exits 0"
assert_ok "and the runner joins no VPN for it" has_line "vpn=false" "$out"
for ci in 10.1.2.3 172.16.0.9 192.168.1.5 100.127.255.1; do  # the private and CGNAT ranges; publish-audit: allow (classifier inputs, not hosts)
  target priv1 'DEVBOX_DEPLOY_HOST=priv1-box' 'DEVBOX_FIREWALL=0' "DEVBOX_CI_ADDRESS=$ci" \
    "DEVBOX_HOST_KEY=\"$KEYLINE\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
  fresh
  run "$TMP/ssh" priv1
  assert_ok "a CI address of $ci joins the VPN" has_line "vpn=true" "$out"
done
target priv1 'DEVBOX_DEPLOY_HOST=priv1-box' 'DEVBOX_FIREWALL=0' "DEVBOX_CI_ADDRESS=$OUTSIDE_CI" \
  "DEVBOX_HOST_KEY=\"$KEYLINE\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
fresh
run "$TMP/ssh" priv1
assert_ok "$OUTSIDE_CI, outside the CGNAT range, joins no VPN" has_line "vpn=false" "$out"
rm -f "$D/targets/priv1.env"

# ── refusals ─────────────────────────────────────────────────────────────────
for list in 'lan1 pub1' 'lan1,' 'LAN1' 'nosuch1' 'lan1,lan1'; do
  fresh
  run "$TMP/ssh" "$list"
  assert_eq "2" "$rc" "the target list '$list' exits 2"
  assert_ok "and nothing was written" empty_dir "$TMP/ssh"
done
target noci1 'DEVBOX_DEPLOY_HOST=noci1-box' 'DEVBOX_FIREWALL=0' \
  "DEVBOX_HOST_KEY=\"$KEYLINE\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
fresh
run "$TMP/ssh" noci1
assert_eq "2" "$rc" "a target with no DEVBOX_CI_ADDRESS exits 2"
assert_ok "and the refusal names the key" contains "sets no DEVBOX_CI_ADDRESS" "$err"
rm -f "$D/targets/noci1.env"

KEY_IN=""
fresh
run "$TMP/ssh" lan1
assert_eq "2" "$rc" "an empty deploy key exits 2"
assert_ok "and the refusal names the secret" contains "DEVBOX_DEPLOY_SSH_KEY reached this step empty" "$err"
assert_ok "and the command that pushes it" contains "Run ./deploy secrets" "$err"
assert_ok "and nothing was written" empty_dir "$TMP/ssh"
KEY_IN="not base64 at all!"
fresh
run "$TMP/ssh" lan1
assert_eq "2" "$rc" "a deploy key that is not base64 exits 2"
assert_fail "and no key file is left" test -e "$TMP/ssh/devbox_deploy_key"
KEY_IN="$(printf 'just some text\n' | base64 -w0)"
fresh
run "$TMP/ssh" lan1
assert_eq "2" "$rc" "base64 that is not an OpenSSH private key exits 2"
assert_fail "and no key file is left" test -e "$TMP/ssh/devbox_deploy_key"

KEY_IN="$KEY_B64"
fresh
mkdir -p "$TMP/ssh"
printf 'Host mine\n' >"$TMP/ssh/config"
run "$TMP/ssh" lan1
assert_eq "2" "$rc" "a directory that already holds a config exits 2"
assert_eq "Host mine" "$(cat "$TMP/ssh/config")" "and the config is unchanged"
fresh
run "ssh-relative" lan1
assert_eq "2" "$rc" "a relative ssh directory exits 2"
run "$TMP/ssh" lan1 extra
assert_eq "2" "$rc" "a third argument exits 2"

# ── the deployment directory ─────────────────────────────────────────────────
fresh
out="$(printf '%s' "$KEY_B64" | env -u DEVBOX_DEPLOY_DIR bash "$T/infra/ci-ssh" "$TMP/ssh" all 2>"$TMP/err")"; rc=$?
assert_eq "2" "$rc" "DEVBOX_DEPLOY_DIR unset exits 2"
assert_ok "and names the way to a deployment directory" \
  contains "run ./deploy in a deployment directory, or create one: infra/deploy init <dir>" "$(cat "$TMP/err")"
assert_ok "and nothing was written" empty_dir "$TMP/ssh"

# ── targets made from the template ───────────────────────────────────────────
#
# The workflow's default `all` over a deployment directory whose targets came
# from targets/example.env.example, with the lines the operator records. The
# example itself ends in .env.example, so `all` never reads it.
R="$TMP/fromtemplate"
mkdir -p "$R/targets"
cp "$REPO/infra/template/targets/example.env.example" "$R/targets/"
for t in "vps1 203.0.113.10 $KEYLINE $GATE_STUB_PIN" "lan1 $VPN_CI $OTHERLINE $GATE_STUB_OTHER_PIN"; do
  read -r name ci kt kb pin <<<"$t"
  sed -e "s|^DEVBOX_DEPLOY_HOST=\$|DEVBOX_DEPLOY_HOST=root@$ci|" \
    -e "s|^# DEVBOX_CI_ADDRESS=.*|DEVBOX_CI_ADDRESS=$ci|" \
    -e "s|^# DEVBOX_HOST_KEY=.*|DEVBOX_HOST_KEY=\"$kt $kb\"|" \
    -e "s|^# DEVBOX_HOST_KEY_PIN=.*|DEVBOX_HOST_KEY_PIN=$pin|" \
    "$R/targets/example.env.example" >"$R/targets/$name.env"
done
fresh
out="$(printf '%s' "$KEY_B64" | DEVBOX_DEPLOY_DIR="$R" bash "$T/infra/ci-ssh" "$TMP/ssh" all 2>"$TMP/err")"; rc=$?
assert_eq "0" "$rc" "all, over targets made from the template's example, exits 0"
assert_ok "and names both, never the example" has_line "targets=lan1 vps1" "$out"
assert_ok "and joins the VPN for the one at a VPN address" has_line "vpn=true" "$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
