#!/bin/bash
# A rented VM as an ordinary target of .devbox.env: the gate reaches it with
# its own password, chooses it by the selection rules like a deployed target,
# and removes its lines once its provider reads it gone.
#
# The VM's gate password is DEVBOX_TARGET_<NAME>_PASSWORD. It must open its
# own target alone and never enter an argv: `ps aux` shows every argv to every
# user of the laptop. A fake ssh records each argv and the password that
# devbox-askpass hands it from ssh's environment, per address.
#
# A VM deletes itself when idle and leaves its lines behind, so every later
# gate probed a dead address. A fake curl plays the DigitalOcean API, and the
# cases prove that one unreachable rented target costs one GET, that a VM read
# gone loses its lines and its record while the gate runs on the other target,
# and that any other answer changes nothing. The addresses are from RFC 5737.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
command -v jq >/dev/null || { echo 'install jq to test the rented targets' >&2; exit 1; }
export DEVBOX_JOIN_QUIET_SECONDS=0
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
PROTO="$DEVBOX_PROTOCOL_VERSION"
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"

FLEET_PW=fixture-fleet-password
VM_PW=fixture-vm-only-password
TOKEN=dop_v1_fixtureDigitalOceanToken0123456789
LAN=lan-fixture
VM=203.0.113.7
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/lanes" "$TMP/api"
export FAKE_LANES="$TMP/lanes" FAKE_VERSION="$PROTO $FP"
SSH_LOG="$TMP/ssh.log"
PW_LOG="$TMP/pw.log"
API="$TMP/api"
export SSH_LOG PW_LOG API

# ── the fake ssh ─────────────────────────────────────────────────────────────
#
# Before the shared prelude: each master open asks devbox-askpass for the
# password, as ssh does through SSH_ASKPASS, and logs `<address> <password>`.
# The rest is the fake gate account of tests/lib.sh.
{
  printf '#!/bin/bash\n'
  cat <<'PRE'
printf '%s\n' "$*" >>"$SSH_LOG"
case " $* " in *" -f -N "*)
  for _a in "$@"; do case "$_a" in devbox-gate@*) _h="${_a#devbox-gate@}" ;; esac; done
  printf '%s %s\n' "$_h" "$("$SSH_ASKPASS" 'password:' 2>/dev/null)" >>"$PW_LOG" ;;
esac
PRE
  gate_stub_prelude
  gate_stub_hold
  cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
  "ensure-workspace "*) printf 'postgresql://fixture:fixture@fixture/fixture\n' ;;
  "lock "*) _hold_lock ;;
  "run "*) _hold_run; cat >/dev/null; printf 'GATE RAN ON %s\n' "$GATE_HOST" ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"

# ── the fake DigitalOcean API ────────────────────────────────────────────────
#
# Every call is `<method> <path>` in $API/calls. GET /droplets/<id> answers the
# droplet, or 404 when $API/gone-<id> exists, or 500 when $API/broken exists.
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$API/argv"
method=GET; out=/dev/stdout; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --header) cat "${2#@}" >>"$API/headers"; shift 2 ;;
    --write-out|--connect-timeout|--max-time|--data-binary) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
path="${url#https://api.digitalocean.com/v2}"
printf '%s %s\n' "$method" "$path" >>"$API/calls"
if [ -e "$API/broken" ]; then printf '{"id":"server_error"}' >"$out"; printf 500; exit 0; fi
case "$method $path" in
  "GET /droplets/"*)
    id="${path#/droplets/}"
    if [ -e "$API/gone-$id" ]; then printf '{"id":"not_found"}' >"$out"; printf 404; exit 0; fi
    printf '{"droplet":{"id":%s,"status":"active"}}' "$id" >"$out"; printf 200 ;;
  *) printf '{"id":"unexpected_call"}' >"$out"; printf 500 ;;
esac
STUB
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync" "$TMP/bin/curl"

# ── the checkout, its targets and its rental ─────────────────────────────────
CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
CO="$(git -C "$CO" rev-parse --show-toplevel)"
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=rented-fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
ENV_FILE="$CO/.devbox.env"
STATE="$CO/.devbox/rented"
# lan1 is a deployed target with the fleet password; do1 is the VM that
# `devbox rent up digitalocean` wrote, with its own password and its record.
write_targets() {
  printf '%s\n' "DEVBOX_TARGETS=lan1,do1" "DEVBOX_TARGET_LAN1=$LAN" "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" \
    "DEVBOX_TARGET_DO1=$VM" "DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_TARGET_DO1_PASSWORD=$VM_PW" \
    "DEVBOX_GATE_PASSWORD=$FLEET_PW" "DIGITALOCEAN_TOKEN=$TOKEN" >"$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  rm -rf "$STATE"
  mkdir -p "$STATE/do1"
  printf '*\n' >"$STATE/.gitignore"
  jq -n --arg env "$ENV_FILE" \
    '{provider:"digitalocean",target:"do1",id:3001,ip:"203.0.113.7",name:"devbox-rented-fixture-do1-abcd",envFiles:[$env]}' \
    >"$STATE/do1/record.json"
}
verify() {
  : >"$SSH_LOG"; : >"$PW_LOG"; : >"$API/calls"
  rc=0
  out="$(cd "$CO" && umask 022 && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" DEVBOX_LOCK_WAIT=5 \
    bash "$REPO/client/libexec/devbox-verify" "$@" 2>&1)" || rc=$?
  rm -f "$TMP/run/devbox/unreachable-"*
}
pw_of() { awk -v h="$1" '$1 == h { print $2; exit }' "$PW_LOG"; }
no_password_in_argv() { ! grep -qF -e "$FLEET_PW" -e "$VM_PW" "$SSH_LOG"; }

echo "-- each target opens with its own password, and no argv holds one"
write_targets
FAKE_GRANT="$LAN:never" verify
assert_eq "0" "$rc" "a gate whose deployed target never grants runs on the rented VM"
assert_ok "chosen by the selection rules like any target" contains "GATE RAN ON $VM" "$out"
assert_eq "$VM_PW" "$(pw_of "$VM")" "the VM is opened with DEVBOX_TARGET_DO1_PASSWORD"
assert_eq "$FLEET_PW" "$(pw_of "$LAN")" "the deployed target with DEVBOX_GATE_PASSWORD"
assert_ok "no ssh argv holds either password" no_password_in_argv
assert_fail "and the output shows neither: not the VM's" contains "$VM_PW" "$out"
assert_fail "and not the fleet's" contains "$FLEET_PW" "$out"
assert_eq "" "$(cat "$API/calls")" "a target that answers costs no API call"

echo "-- a VM the provider reads gone loses its lines, and the gate goes on"
write_targets
touch "$API/gone-3001"
FAKE_UNREACHABLE="$VM" verify
assert_eq "0" "$rc" "an unreachable rented VM does not stop the gate"
assert_ok "the gate runs on the other target" contains "GATE RAN ON $LAN" "$out"
assert_ok "one line names the target, its VM gone and its lines removed" \
  contains "==> devbox: do1: its provider reads its rented VM gone, so its lines were removed from every .devbox.env that named it" "$out"
assert_eq "GET /droplets/3001" "$(cat "$API/calls")" "one provider read for the target, and no create"
assert_fail "the VM's lines are gone from .devbox.env" grep -q 'DO1' "$ENV_FILE"
assert_ok "and DEVBOX_TARGETS lists the other target alone" grep -qx 'DEVBOX_TARGETS=lan1' "$ENV_FILE"
assert_ok "the deployed target's lines stay" grep -qx "DEVBOX_TARGET_LAN1=$LAN" "$ENV_FILE"
assert_fail "and the VM's record is gone" test -e "$STATE/do1"
assert_fail "the token is in no curl argv" grep -qF "$TOKEN" "$API/argv"
rm -f "$API/gone-3001"

echo "-- a VM the provider reads alive, or a read that fails, changes nothing"
write_targets
FAKE_UNREACHABLE="$VM" verify
assert_eq "0" "$rc" "an unreachable VM that still lives: the gate runs on the other target"
assert_eq "GET /droplets/3001" "$(cat "$API/calls")" "after one provider read"
assert_ok "and its lines stay" grep -qx "DEVBOX_TARGET_DO1=$VM" "$ENV_FILE"
assert_ok "with its record" test -f "$STATE/do1/record.json"
assert_fail "and no line says it is gone" contains "rented VM gone" "$out"
touch "$API/broken"
FAKE_UNREACHABLE="$VM" verify
rm -f "$API/broken"
assert_eq "0" "$rc" "a provider read that fails does not stop the gate"
assert_ok "and the lines stay" grep -qx 'DEVBOX_TARGETS=lan1,do1' "$ENV_FILE"
assert_ok "with the record" test -f "$STATE/do1/record.json"

echo "-- a 404 under a token that did not rent the VM changes nothing"
# A token of another DigitalOcean team reads every droplet of this one as not
# found. The record keeps a print of the token that rented the VM.
write_targets
jq '.tokenPrint = "0000000000000000"' "$STATE/do1/record.json" >"$TMP/rec" && cat "$TMP/rec" >"$STATE/do1/record.json"
touch "$API/gone-3001"
FAKE_UNREACHABLE="$VM" verify
rm -f "$API/gone-3001"
assert_eq "0" "$rc" "the gate runs on the other target"
assert_eq "GET /droplets/3001" "$(cat "$API/calls")" "after one provider read"
assert_ok "and the VM's lines stay" grep -qx "DEVBOX_TARGET_DO1=$VM" "$ENV_FILE"
assert_ok "with its record" test -f "$STATE/do1/record.json"
assert_fail "and no line says it is gone" contains "rented VM gone" "$out"

echo "-- a VM another project rented with --into this one"
# The renter project A keeps the record and the token. This project's state
# folder holds a link to A's, and its .devbox.env no DigitalOcean token.
A="$TMP/renter"
mkdir -p "$A"
git -C "$A" init -q >/dev/null 2>&1
A="$(git -C "$A" rev-parse --show-toplevel)"
A_STATE="$A/.devbox/rented"
A_ENV="$A/.devbox.env"
A_TOKEN=dop_v1_fixtureRenterTeamToken0123456789
write_linked() {
  write_targets
  sed -i '/^DIGITALOCEAN_TOKEN=/d' "$ENV_FILE"
  rm -rf "$A_STATE"
  mkdir -p "$A_STATE/do1"
  printf '%s\n' "$A_STATE" >"$STATE/do1/link"
  rm -f "$STATE/do1/record.json"
  printf '%s\n' "DEVBOX_TARGETS=do1" "DEVBOX_TARGET_DO1=$VM" "DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN" \
    "DEVBOX_TARGET_DO1_PASSWORD=$VM_PW" "DIGITALOCEAN_TOKEN=$A_TOKEN" >"$A_ENV"
  jq -n --arg a "$A_ENV" --arg b "$ENV_FILE" --arg l "$STATE/do1" \
    '{provider:"digitalocean",target:"do1",id:3001,ip:"203.0.113.7",name:"devbox-rented-fixture-do1-abcd",envFiles:[$a,$b],links:[$l]}' \
    >"$A_STATE/do1/record.json"
}
write_linked
touch "$API/gone-3001"
: >"$API/headers"
FAKE_UNREACHABLE="$VM" verify
rm -f "$API/gone-3001"
assert_eq "0" "$rc" "an unreachable linked VM does not stop the gate"
assert_ok "the gate runs on the other target" contains "GATE RAN ON $LAN" "$out"
assert_eq "GET /droplets/3001" "$(cat "$API/calls")" "after one provider read"
assert_ok "with the token of the project that rented it" grep -qF "Bearer $A_TOKEN" "$API/headers"
assert_ok "and one line says the lines were removed" contains "==> devbox: do1: its provider reads its rented VM gone" "$out"
assert_fail "the VM's lines leave this project's file" grep -q 'DO1' "$ENV_FILE"
assert_fail "and the renter's file" grep -q 'DO1' "$A_ENV"
assert_fail "the renter's record is gone" test -e "$A_STATE/do1"
assert_fail "and so is this project's link" test -e "$STATE/do1"
assert_eq "600" "$(stat -c %a "$A_STATE/lock")" "the renter's lock, made by this gate under umask 022, is mode 0600"
assert_fail "the renter's token is in no curl argv" grep -qF "$A_TOKEN" "$API/argv"
assert_fail "and not in the output" contains "$A_TOKEN" "$out"

write_linked
FAKE_UNREACHABLE="$VM" verify
assert_eq "0" "$rc" "a linked VM that still lives: the gate runs on the other target"
assert_ok "and its lines stay" grep -qx "DEVBOX_TARGET_DO1=$VM" "$ENV_FILE"
assert_ok "with its link" test -f "$STATE/do1/link"

write_linked
rm -rf "${A_STATE:?}/do1"
FAKE_UNREACHABLE="$VM" verify
assert_eq "0" "$rc" "a link whose record is gone does not stop the gate"
assert_eq "" "$(cat "$API/calls")" "and costs no provider read"
assert_fail "the link is removed" test -e "$STATE/do1"
assert_ok "with one line" contains "==> devbox: do1: the rental that another project linked into this one is gone, so its link was removed" "$out"
assert_ok "and no line of .devbox.env changes" grep -qx "DEVBOX_TARGET_DO1=$VM" "$ENV_FILE"

echo "-- a deployed target costs no provider read"
write_targets
FAKE_UNREACHABLE="$LAN" verify
assert_eq "0" "$rc" "an unreachable deployed target: the gate runs on the rented VM"
assert_eq "" "$(cat "$API/calls")" "and no provider was read, because no record names it"

echo "-- a VM with no token to read it changes nothing"
write_targets
sed -i '/^DIGITALOCEAN_TOKEN=/d' "$ENV_FILE"
touch "$API/gone-3001"
FAKE_UNREACHABLE="$VM" verify
rm -f "$API/gone-3001"
assert_eq "0" "$rc" "an unreachable VM whose provider has no token here: the gate still runs"
assert_eq "" "$(cat "$API/calls")" "no provider read is made"
assert_ok "and its lines stay" grep -qx "DEVBOX_TARGET_DO1=$VM" "$ENV_FILE"

echo "-- a file of rented VMs alone needs no fleet password"
printf '%s\n' "DEVBOX_TARGETS=do1" "DEVBOX_TARGET_DO1=$VM" "DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN" \
  "DEVBOX_TARGET_DO1_PASSWORD=$VM_PW" >"$ENV_FILE"
verify
assert_eq "0" "$rc" "the gate runs"
assert_ok "on the VM" contains "GATE RAN ON $VM" "$out"
assert_eq "$VM_PW" "$(pw_of "$VM")" "with its own password"
assert_ok "and no argv holds it" no_password_in_argv

echo "-- a refused VM password names the VM's own key"
write_targets
FAKE_REFUSE="$VM" verify --target do1
assert_eq "3" "$rc" "a refused password of a forced VM exits 3"
assert_ok "and the repair names DEVBOX_TARGET_DO1_PASSWORD" \
  contains "Set the current DEVBOX_TARGET_DO1_PASSWORD in $ENV_FILE" "$out"

echo "-- the repair of a refused password names the target's own key"
# shellcheck source=client/libexec/devbox-config
source "$REPO/client/libexec/devbox-config"
# shellcheck source=client/libexec/devbox-transport
source "$REPO/client/libexec/devbox-transport"
# shellcheck source=client/libexec/devbox-targets
source "$REPO/client/libexec/devbox-targets"
write_targets
# shellcheck disable=SC2034  # read by devbox_env_load
DEVBOX_ENV_KEEP=()
devbox_env_load "$ENV_FILE"
assert_eq "DEVBOX_TARGET_DO1_PASSWORD" "$(devbox_target_password_key do1)" "a VM's repair is its own key"
assert_eq "DEVBOX_GATE_PASSWORD" "$(devbox_target_password_key lan1)" "a deployed target's is the fleet key"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
