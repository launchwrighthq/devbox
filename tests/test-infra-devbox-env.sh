#!/bin/bash
# infra/devbox-env, behind `infra/deploy client-env`, which writes a consumer
# checkout's .devbox.env.
#
# It reads each target's gate address and pin from the targets/ of a fixture
# deployment directory, and the gate password through the reader infra/deploy
# uses, keeps what the file holds and the client reads, and drops the keys of
# an older client by name. Every written file is loaded back
# here with the client's own devbox_env_load, so a file this program writes is a
# file the client accepts. No value may ever be printed.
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
cp "$REPO/infra/devbox-env" "$REPO/infra/read.sh" "$REPO/infra/deploy" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$REPO/client/libexec/devbox-env-write" "$T/client/libexec/"
cp "$REPO/infra/template/.env.example" "$D/"
export DEVBOX_DEPLOY_DIR="$D"

target() { local name="$1"; shift; printf '%s\n' "$@" >"$D/targets/$name.env"; }
target lan1 'DEVBOX_DEPLOY_HOST=lan1-box' 'DEVBOX_FIREWALL=0' 'DEVBOX_GATE_ADDRESS=192.0.2.10' \
  'DEVBOX_CI_ADDRESS=198.51.100.10' "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
target cloud1 'DEVBOX_DEPLOY_HOST=root@198.51.100.20' 'DEVBOX_FIREWALL=1' 'DEVBOX_GATE_ADDRESS=198.51.100.20:2222' \
  "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_OTHER_HOSTKEY\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_OTHER_PIN"
target nopin1 'DEVBOX_DEPLOY_HOST=' 'DEVBOX_FIREWALL=1' 'DEVBOX_GATE_ADDRESS=203.0.113.30'

# A password that holds a dollar, a backtick and a quote: an older client
# sourced .devbox.env, and such a password broke the run or ran as code. It
# opens with a quote, so .env.production holds it inside a pair of single
# quotes, which the parser strips.
# shellcheck disable=SC2016  # the dollar and the backtick are the test: nothing may expand them
PW='"Zq8$gate`Test'"'"'PasswordNeverPrinted0123456789'
printf "# Gate\nDEVBOX_GATE_PASSWORD='%s'\n" "$PW" >"$D/.env.production"
chmod 600 "$D/.env.production"
RUNPOD='rp-key-NeverPrinted-0001'

C="$TMP/consumer"
mkdir -p "$C"
git -C "$C" init -q
printf '.devbox.env\n' >"$C/.gitignore"
F="$C/.devbox.env"
devbox_env() { rm -f "$F"; printf '%s\n' "$@" >"$F"; chmod 600 "$F"; }

out=""; err=""; rc=0
run() {
  out="$(bash "$T/infra/devbox-env" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
no_value_in() { ! grep -qF -e "Zq8" -e "$RUNPOD" -e "hunter2" <<<"$1"; }
# The client's loader, in a fresh shell, prints KEY=value for the keys asked.
client_reads() {
  local file="$1"; shift
  bash -c 'set -euo pipefail; . "$1"; shift; f="$1"; shift; devbox_env_load "$f"; for k in "$@"; do printf "%s=%s\n" "$k" "${!k-}"; done' \
    _ "$REPO/client/libexec/devbox-config" "$file" "$@"
}

# ── an older client's file becomes a current one ─────────────────────────────
devbox_env 'DEVBOX_HOST=lan1-box' 'DEVBOX_ENABLED=1' 'DEVBOX_BACKEND=runpod' 'DEVBOX_GC_HOST=lan1-box' \
  "RUNPOD_KEY=$RUNPOD" 'DEVBOX_RUNPOD_CPUS=8' 'DEVBOX_MAX_QUEUE_WAIT=600'
run "$C" --targets lan1,cloud1
assert_eq "0" "$rc" "an older client's file with --targets lan1,cloud1 exits 0"
assert_eq "600" "$(stat -c %a "$F")" "the file is mode 0600"
for key in DEVBOX_HOST DEVBOX_ENABLED DEVBOX_BACKEND DEVBOX_GC_HOST; do
  assert_ok "$key is dropped, by name" contains "dropped: $key (a key of an older client)" "$out"
  assert_fail "and is gone from the file" grep -q "^$key=" "$F"
done
assert_ok "the kept keys are named" has_line "kept: RUNPOD_KEY DEVBOX_RUNPOD_CPUS DEVBOX_MAX_QUEUE_WAIT" "$out"
assert_ok "no value is printed" no_value_in "$out$err"
expected="# Targets
DEVBOX_TARGETS=lan1,cloud1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_CLOUD1=198.51.100.20:2222
DEVBOX_TARGET_CLOUD1_HOSTKEY=$GATE_STUB_OTHER_PIN
DEVBOX_GATE_PASSWORD='$PW'

# Rented
RUNPOD_KEY=$RUNPOD
DEVBOX_RUNPOD_CPUS=8

# Queue
DEVBOX_MAX_QUEUE_WAIT=600"
assert_eq "$expected" "$(cat "$F")" "the file holds the blocks Targets, Rented and Queue, in order"
assert_eq "DEVBOX_GATE_PASSWORD=$PW" "$(client_reads "$F" DEVBOX_GATE_PASSWORD)" \
  "the client reads back the gate password exactly, quote, dollar and backtick included"
assert_eq "DEVBOX_TARGET_CLOUD1_HOSTKEY=$GATE_STUB_OTHER_PIN" "$(client_reads "$F" DEVBOX_TARGET_CLOUD1_HOSTKEY)" \
  "and each pin"
assert_eq "" "$(find "$C" -maxdepth 1 -name '.devbox.env.*')" "no temporary file is left beside it"

# ── a second run keeps the file's own target list ────────────────────────────
before="$(cat "$F")"
run "$C"
assert_eq "0" "$rc" "a run with no --targets exits 0"
assert_eq "$before" "$(cat "$F")" "and writes the same file, from the file's own DEVBOX_TARGETS"
run "$C" --targets lan1
assert_eq "0" "$rc" "--targets lan1 exits 0"
assert_ok "and drops the unselected target's lines by name" \
  contains "dropped: DEVBOX_TARGET_CLOUD1 (the target cloud1 is not selected)" "$out"
assert_ok "its pin too" contains "dropped: DEVBOX_TARGET_CLOUD1_HOSTKEY (the target cloud1 is not selected)" "$out"
assert_eq "DEVBOX_TARGETS=lan1" "$(client_reads "$F" DEVBOX_TARGETS)" "and the client reads one target"

# ── refusals leave the file unchanged ────────────────────────────────────────
before="$(cat "$F")"
run "$C" --targets lan1,nopin1
assert_eq "2" "$rc" "a target with no pin exits 2"
assert_ok "and the refusal names it" contains "refusing the target nopin1" "$err"
assert_ok "and names the pin key" contains "records no DEVBOX_HOST_KEY_PIN" "$err"
assert_eq "$before" "$(cat "$F")" "and the file is unchanged"
rm -f "$F"
run "$C"
assert_eq "2" "$rc" "no file and no --targets means every target, and nopin1 is refused"
assert_fail "and no file was written" test -e "$F"
run "$C" --targets nosuch1
assert_eq "2" "$rc" "an unknown target exits 2"

devbox_env 'DEVBOX_TARGETS=lan1' 'hunter2 is the password'
before="$(cat "$F")"
run "$C" --targets lan1
assert_eq "2" "$rc" "a line that is not KEY=value exits 2"
assert_ok "and the refusal names its line number" contains ".devbox.env:2 is not KEY=value" "$err"
assert_ok "and never its text" no_value_in "$out$err"
assert_eq "$before" "$(cat "$F")" "and the file is unchanged"
devbox_env "RUNPOD_KEY=\"$RUNPOD"
run "$C" --targets lan1
assert_eq "2" "$rc" "a quote that is not closed exits 2"
assert_ok "and the refusal names the line" contains ".devbox.env:1" "$err"
assert_ok "and never the value" no_value_in "$out$err"
devbox_env 'DEVBOX_FROBNICATE=1'
run "$C" --targets lan1
assert_eq "2" "$rc" "a key the client does not read exits 2"
assert_ok "and the refusal names the key" contains "sets DEVBOX_FROBNICATE, which devbox does not read" "$err"
devbox_env 'DEVBOX_RUNPOD_SECONDS=600'
run "$C" --targets lan1
assert_eq "2" "$rc" "a removed key with a replacement exits 2"
assert_ok "and the refusal names the replacement" contains "Write DEVBOX_RUNPOD_IDLE_SECONDS" "$err"
devbox_env 'PATH=/nowhere' 'IFS=x' 'DEVBOX_TARGETS=lan1'
run "$C"
assert_eq "2" "$rc" "a file that sets PATH and IFS is refused for the unknown key"
assert_ok "by name, with the program's own PATH intact" contains "sets PATH, which devbox does not read" "$err"

# ── rentals: devbox rent writes them, a gate never rents ─────────────────────
devbox_env "RUNPOD_KEY=$RUNPOD"
before="$(cat "$F")"
run "$C" --targets lan1 --rent runpod
assert_eq "2" "$rc" "--rent is refused with exit 2"
assert_ok "and the refusal names devbox rent up" contains "Run 'devbox rent up <provider>'" "$err"
assert_eq "$before" "$(cat "$F")" "and the file is unchanged"
devbox_env 'DEVBOX_RENT=runpod' "RUNPOD_KEY=$RUNPOD"
run "$C" --targets lan1
assert_eq "0" "$rc" "a file that still sets DEVBOX_RENT is rewritten"
assert_ok "and DEVBOX_RENT is dropped, by name" contains "dropped: DEVBOX_RENT (a key of an older client)" "$out"
assert_fail "and is gone from the file" grep -q '^DEVBOX_RENT=' "$F"
# Every provider key devbox rent reads, and every queue key, is kept. The
# DigitalOcean keys, DEVBOX_AFFINITY_GRACE and DEVBOX_REJOIN_SECONDS were in
# no block, so a file with one was refused on read-back.
devbox_env "DIGITALOCEAN_TOKEN=do-token-NeverPrinted" 'DEVBOX_DIGITALOCEAN_SIZE=c-8' 'DEVBOX_DIGITALOCEAN_REGION=lon1' \
  'DEVBOX_DIGITALOCEAN_IDLE_SECONDS=600' 'DEVBOX_AFFINITY_GRACE=30' 'DEVBOX_REJOIN_SECONDS=20'
run "$C" --targets lan1
assert_eq "0" "$rc" "a file with the DigitalOcean and the queue keys is rewritten"
assert_eq "DEVBOX_DIGITALOCEAN_REGION=lon1
DEVBOX_REJOIN_SECONDS=20" "$(client_reads "$F" DEVBOX_DIGITALOCEAN_REGION DEVBOX_REJOIN_SECONDS)" "and keeps them"
assert_fail "and prints no token" contains "do-token-NeverPrinted" "$out$err"

# A VM that `devbox rent up` wrote has a password of its own and no targets/
# file. It stays, after the deployed targets, with its three lines.
VMPW='vm-pw-NeverPrinted-hunter2'
devbox_env 'DEVBOX_TARGETS=do1,lan1' 'DEVBOX_TARGET_DO1=203.0.113.7' "DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_OTHER_PIN" \
  "DEVBOX_TARGET_DO1_PASSWORD=$VMPW" 'DEVBOX_TARGET_LAN1=192.0.2.10' "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" \
  'DEVBOX_GATE_PASSWORD=old'
run "$C"
assert_eq "0" "$rc" "a file with a rented VM is rewritten from its own deployed targets"
assert_eq "DEVBOX_TARGETS=lan1,do1
DEVBOX_TARGET_DO1_PASSWORD=$VMPW
DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_OTHER_PIN" "$(client_reads "$F" DEVBOX_TARGETS DEVBOX_TARGET_DO1_PASSWORD DEVBOX_TARGET_DO1_HOSTKEY)" \
  "and the VM stays after the deployed targets, with its password and pin"
assert_ok "its keys are named as kept" contains "DEVBOX_TARGET_DO1_PASSWORD" "$(grep '^kept:' <<<"$out")"
assert_ok "and no value is printed" no_value_in "$out$err"
run "$C" --targets lan1,cloud1
assert_eq "DEVBOX_TARGETS=lan1,cloud1,do1" "$(client_reads "$F" DEVBOX_TARGETS)" "--targets replaces the deployed targets alone"
target do1 'DEVBOX_DEPLOY_HOST=do1-box' 'DEVBOX_FIREWALL=0' 'DEVBOX_GATE_ADDRESS=192.0.2.40' \
  "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
before="$(cat "$F")"
run "$C" --targets lan1,do1
assert_eq "2" "$rc" "a deployed target named like a rented VM of the file exits 2"
assert_ok "and the refusal names devbox rent down" contains "devbox rent down do1" "$err"
assert_eq "$before" "$(cat "$F")" "and the file is unchanged"
rm -f "$D/targets/do1.env"

# ── through infra/deploy client-env, and the deployment directory ────────────
rm -f "$F"
out="$(bash "$T/infra/deploy" client-env "$C" --targets lan1 2>"$TMP/err")"; rc=$?
assert_eq "0" "$rc" "infra/deploy client-env writes the file"
assert_eq "DEVBOX_TARGETS=lan1" "$(client_reads "$F" DEVBOX_TARGETS)" "and the client reads it"
rm -f "$F"
out="$(env -u DEVBOX_DEPLOY_DIR bash "$T/infra/devbox-env" "$C" --targets lan1 2>"$TMP/err")"; rc=$?
assert_eq "2" "$rc" "DEVBOX_DEPLOY_DIR unset exits 2"
assert_ok "and names the way to a deployment directory" \
  contains "run ./deploy in a deployment directory, or create one: infra/deploy init <dir>" "$(cat "$TMP/err")"
assert_fail "and no file was written" test -e "$F"

# ── the checkout ─────────────────────────────────────────────────────────────
printf '' >"$C/.gitignore"
rm -f "$F"
run "$C" --targets lan1
assert_eq "2" "$rc" "a checkout whose git does not ignore .devbox.env exits 2"
assert_ok "and the refusal says the password would be committed" contains "the gate password would be committed" "$err"
assert_fail "and no file was written" test -e "$F"
printf '.devbox.env\n' >"$C/.gitignore"
mkdir -p "$TMP/plain"
run "$TMP/plain" --targets lan1
assert_eq "0" "$rc" "a directory that is not a git checkout exits 0"
assert_ok "and says the ignore check was skipped" contains "the ignore check was skipped" "$out"
ln -s "$TMP/plain/.devbox.env" "$F"
run "$C" --targets lan1
assert_eq "2" "$rc" "a .devbox.env that is a symlink exits 2"
rm -f "$F"
run "$TMP/nosuch" --targets lan1
assert_eq "2" "$rc" "a checkout that does not exist exits 2"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
