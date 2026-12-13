#!/bin/bash
# infra/deploy driven against hosts that do not exist.
#
# A fake ssh and a fake deploy.sh record every argv, in one ordered log, and
# every stdin a remote command was handed, in a file per command. So this file
# can assert the order of the steps, and the one property that matters most: the gate password reaches the host on the stdin of
# chpasswd and NEVER an argv, on either machine, and never the environment of
# deploy.sh.
#
# infra/deploy resolves its checkout from beside itself, so the copy under test
# runs out of a fake checkout. It reads every target and secret from a fixture
# deployment directory, which DEVBOX_DEPLOY_DIR names, as ./deploy sets it.
# bootstrap.sh is the real one, because the fake ssh records what it was sent;
# the template's .env.example and the data parser are the real ones too.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
mkdir -p "$T/infra" "$T/client/libexec" "$TMP/bin" "$TMP/stdin" "$TMP/deployment/targets"
cp "$REPO/infra/deploy" "$REPO/infra/bootstrap.sh" "$REPO/infra/read.sh" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$T/client/libexec/"
D="$(cd "$TMP/deployment" && pwd -P)"
cp "$REPO/infra/template/.env.example" "$D/"

EVENTS="$TMP/events.log"
STDIN_DIR="$TMP/stdin"
DEPLOY_ENV="$TMP/deploy.env"
export EVENTS STDIN_DIR DEPLOY_ENV GATE_STUB_HOSTKEY

# ── the fake host ────────────────────────────────────────────────────────────
#
# The host is the first word after the -o pairs, and the remote command is the
# rest. A host named in FAKE_DOWN does not answer.
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
printf 'ssh %s\n' "$*" >>"$EVENTS"
args=("$@"); i=0; G=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    -o) i=$((i + 2)) ;;
    -G) G=1; i=$((i + 1)) ;;
    *) break ;;
  esac
done
host="${args[$i]}"
cmd="${args[*]:$((i + 1))}"
if [ "$G" = 1 ]; then
  printf 'user root\nhostname %s\nport %s\n' "${FAKE_G_HOSTNAME:-${host#*@}}" "${FAKE_G_PORT:-22}"
  exit 0
fi
case " ${FAKE_DOWN-} " in *" $host "*)
  echo "ssh: connect to host $host port 22: Connection timed out" >&2; exit 255 ;;
esac
case "$cmd" in
  true) exit 0 ;;
  "bash -s -- --firewall="*) cat >"$STDIN_DIR/bootstrap.$host"; exit "${FAKE_BOOT_RC:-0}" ;;
  *chpasswd*) cat >"$STDIN_DIR/chpasswd.$host"; exit 0 ;;
  *alert-url.new*) cat >"$STDIN_DIR/alert.$host"; exit 0 ;;
  "rm -f /etc/devbox/alert-url") exit 0 ;;
  # A fingerprint of the real shape, 43 characters after SHA256:, different
  # per host. FAKE_FP replaces it, as a host whose ssh-keygen printed another
  # shape would.
  "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
    echo "256 ${FAKE_FP:-SHA256:$(printf '%s' "$host" | sha256sum | cut -c1-43)} root@$host (ED25519)"; exit 0 ;;
  # The public key line infra/deploy prints for the target file to record.
  "cut -d\" \" -f1,2 /etc/ssh/ssh_host_ed25519_key.pub")
    echo "ssh-ed25519 $GATE_STUB_HOSTKEY"; exit 0 ;;
  # The three calls the real deploy.sh makes on a dry run, for the last
  # section: the memory and core probe, the docker check, and the workspace
  # query, which arrives on stdin and answers a host with no image yet.
  *MemTotal*) printf 'mem 33554432\ncores 8\n'; exit 0 ;;
  "command -v docker >/dev/null 2>&1") exit 0 ;;
  "bash -s '"*) cat >/dev/null; printf 'tag none\ntags \nrecorded \n'; exit 0 ;;
esac
echo "fake ssh: unexpected command [$cmd]" >&2
exit 99
STUB
cat >"$T/deploy.sh" <<'STUB'
#!/bin/bash
printf 'deploy.sh %s\n' "$*" >>"$EVENTS"
env >>"$DEPLOY_ENV"
if [ -n "${FAKE_DEPLOY_SLEEP:-}" ]; then
  echo "deploy.sh start" >>"$EVENTS"
  sleep "$FAKE_DEPLOY_SLEEP"
  echo "deploy.sh end" >>"$EVENTS"
fi
case "$*" in *"${FAKE_DEPLOY_FAIL_ON:-no such target}"*) exit "${FAKE_DEPLOY_RC:-1}" ;; esac
exit 0
STUB
chmod +x "$TMP/bin/ssh" "$T/deploy.sh"

target() { local name="$1"; shift; printf '%s\n' "$@" >"$D/targets/$name.env"; }
target lan1 'DEVBOX_DEPLOY_HOST=lan1-box' 'DEVBOX_FIREWALL=0' 'DEVBOX_FEATURES="alpha"'
target cloud1 'DEVBOX_DEPLOY_HOST=root@cloud1.invalid' 'DEVBOX_FIREWALL=1'
target blank1 'DEVBOX_DEPLOY_HOST=' 'DEVBOX_FIREWALL=1'

PW='Zq8LgateTestPasswordNeverInAnArgv0123456789'
URL='https://alerts.invalid/devbox-alerts-topic-secret'
ENV_FILE="$D/.env.production"
envfile() { rm -f "$ENV_FILE"; printf '%s\n' "$@" >"$ENV_FILE"; chmod 600 "$ENV_FILE"; }
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' "DEVBOX_ALERT_URL=$URL"

out=""; err=""; rc=0; events=""
run() {
  : >"$EVENTS"; : >"$DEPLOY_ENV"; rm -f "$STDIN_DIR"/*
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$D" bash "$T/infra/deploy" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  events="$(cat "$EVENTS")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
has_line() { grep -qxF -- "$1" <<<"$2"; }
nothing_ran() { [ ! -s "$EVENTS" ]; }
# install.sh asked for anything but its read-only dry run.
install_beyond_dry_run() { grep '^install\.sh ' "$EVENTS" | grep -qv -- --dry-run; }
# The line number of the first event that holds $1, or 0.
at() { grep -nF -- "$1" "$EVENTS" | head -1 | cut -d: -f1 || true; }
before() { local a b; a="$(at "$1")"; b="$(at "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }

# ── the deployment directory ─────────────────────────────────────────────────
#
# devbox holds no target and no secret, so every command but init reads the
# directory DEVBOX_DEPLOY_DIR names, and refuses to guess one.
HINT="run ./deploy in a deployment directory, or create one: infra/deploy init <dir>"
for cmd in lan1 --all secrets client-env; do
  : >"$EVENTS"
  out="$(env -u DEVBOX_DEPLOY_DIR PATH="$TMP/bin:$PATH" bash "$T/infra/deploy" "$cmd" 2>"$TMP/err")"; rc=$?
  err="$(cat "$TMP/err")"
  assert_eq "2" "$rc" "infra/deploy $cmd with DEVBOX_DEPLOY_DIR unset exits 2"
  assert_ok "and names the way to a deployment directory" contains "DEVBOX_DEPLOY_DIR is not set. $HINT" "$err"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$TMP/nosuch" bash "$T/infra/deploy" "$cmd" 2>"$TMP/err")"; rc=$?
  err="$(cat "$TMP/err")"
  assert_eq "2" "$rc" "infra/deploy $cmd with DEVBOX_DEPLOY_DIR naming no directory exits 2"
  assert_ok "and names the path, and the way to a deployment directory" \
    contains "DEVBOX_DEPLOY_DIR names $TMP/nosuch, which is not a directory. $HINT" "$err"
done
: >"$TMP/a-file"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$TMP/a-file" bash "$T/infra/deploy" lan1 2>"$TMP/err")"; rc=$?
assert_eq "2" "$rc" "DEVBOX_DEPLOY_DIR naming a file exits 2"
assert_ok "and no refusal above reached a host or deploy.sh" nothing_ran
out="$(env -u DEVBOX_DEPLOY_DIR bash "$T/infra/deploy" --help 2>&1)"; rc=$?
assert_eq "0" "$rc" "--help needs no deployment directory"
assert_ok "and names every command" contains "infra/deploy secrets [--dry-run]" "$out"
assert_fail "and no longer names the Hetzner snapshot build, which a rented server replaced" \
  contains "snapshot" "$out"

# ── usage refusals, before any host ──────────────────────────────────────────
run
assert_eq "2" "$rc" "no target and no --all exits 2"
run nosuch
assert_eq "2" "$rc" "an unknown target exits 2"
assert_ok "and the refusal lists the targets there are" contains "Targets: blank1 cloud1 lan1" "$err"
assert_ok "and names the deployment directory's targets" contains "no $D/targets/nosuch.env" "$err"
run LAN1
assert_eq "2" "$rc" "a target name outside [a-z0-9]+ exits 2"
run ../lan1
assert_eq "2" "$rc" "a path as a target name exits 2"
run lan1 lan1
assert_eq "2" "$rc" "a target named twice exits 2"
run --all lan1
assert_eq "2" "$rc" "--all with a target name exits 2"
run --bogus lan1
assert_eq "2" "$rc" "an unknown option exits 2"
run --init-env
assert_eq "2" "$rc" "--init-env is gone, replaced by init, and exits 2"
target init 'DEVBOX_DEPLOY_HOST=init-box' 'DEVBOX_FIREWALL=0'
run --all
assert_eq "2" "$rc" "a target named like a command exits 2"
assert_ok "and the refusal says why" contains "refusing the target 'init': it is a command of infra/deploy" "$err"
rm -f "$D/targets/init.env"
# The snapshot build is gone, so its old command word is a target name like any
# other, and the name rule refuses it before anything reads .env.production.
for args in "hetzner-snapshot" "hetzner-snapshot --dry-run"; do
  # shellcheck disable=SC2086  # the words of $args are separate arguments
  run $args
  assert_eq "2" "$rc" "infra/deploy $args exits 2, as an unknown target"
  assert_ok "and the refusal is the target name rule" \
    contains "refusing the target 'hetzner-snapshot': a target name is [a-z0-9]+" "$err"
done
assert_ok "and no refusal above reached a host or deploy.sh" nothing_ran

# ── .env.production refusals ─────────────────────────────────────────────────
rm -f "$ENV_FILE"
run lan1
assert_eq "2" "$rc" "a missing .env.production exits 2"
assert_ok "and the refusal names the file in the deployment directory" contains "no $D/.env.production" "$err"
assert_ok "and names init" contains "infra/deploy init writes one" "$err"
envfile '# Gate' 'DEVBOX_GATE_PASSWORD=shortButSecret123'  # gitleaks:allow
run lan1
assert_eq "2" "$rc" "a gate password under 32 characters exits 2"
assert_ok "and the refusal counts its characters" contains "has 17 characters" "$err"
assert_fail "without printing it" contains "shortButSecret123" "$out$err"
envfile '# Gate' 'DEVBOX_GATE_PASSWORD='
run lan1
assert_eq "2" "$rc" "an empty gate password exits 2"
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" 'DEVBOX_GATE_PASSWROD=typo'
run lan1
assert_eq "2" "$rc" "a key the master does not hold exits 2"
assert_ok "and the refusal names the key" contains "unknown key DEVBOX_GATE_PASSWROD" "$err"
# The deployment directory's .env.example is its own master, and an operator may
# add a block of their own to it. Its keys are then keys of .env.production.
cp "$D/.env.example" "$TMP/master.orig"
printf '\n# Extra\nOPERATOR_EXTRA_KEY=\n' >>"$D/.env.example"
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Extra' 'OPERATOR_EXTRA_KEY=x'
FAKE_G_HOSTNAME=192.0.2.10 run lan1
assert_eq "0" "$rc" "a key of a block the operator added to the master is accepted"
cp "$TMP/master.orig" "$D/.env.example"
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' 'DEVBOX_ALERT_URL=http://alerts.invalid/x'
run lan1
assert_eq "2" "$rc" "an alert URL that is not https exits 2, as the watchdog would refuse it"
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW"
chmod 644 "$ENV_FILE"
run lan1
assert_eq "2" "$rc" "a .env.production other users can read exits 2"
assert_ok "and the refusal says chmod 600" contains "chmod 600" "$err"
assert_ok "and no refusal of .env.production reached a host" nothing_ran

# ── a full run ───────────────────────────────────────────────────────────────
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' "DEVBOX_ALERT_URL=$URL"
# Exported by the operator's shell: the parser must not let either stand in
# for the file, and neither may reach deploy.sh.
export DEVBOX_GATE_PASSWORD="exportedValueThatMustNotBeUsed0123456789" DEVBOX_DEPLOY_HOST=exported-host
FAKE_G_HOSTNAME=192.0.2.10 run lan1
unset DEVBOX_GATE_PASSWORD DEVBOX_DEPLOY_HOST
assert_eq "0" "$rc" "a full run of one target exits 0"
assert_ok "it proves ssh with the operator's key first" \
  has_line "ssh -o BatchMode=yes -o ConnectTimeout=10 lan1-box true" "$events"
assert_ok "then runs bootstrap.sh with the target's firewall value and its ssh port" \
  has_line "ssh -o BatchMode=yes -o ConnectTimeout=10 lan1-box bash -s -- --firewall=0 --ssh-port=22" "$events"
assert_ok "bootstrap.sh crosses on stdin, as the file the checkout holds" \
  cmp -s "$T/infra/bootstrap.sh" "$STDIN_DIR/bootstrap.lan1-box"
assert_ok "deploy.sh gets the target file as its config" \
  has_line "deploy.sh --config $D/targets/lan1.env" "$events"
assert_ok "bootstrap runs before deploy.sh" before "--firewall=0" "deploy.sh"
assert_ok "deploy.sh runs before the password, because install.sh creates the account" \
  before "deploy.sh" "chpasswd"
assert_eq "devbox-gate:$PW" "$(cat "$STDIN_DIR/chpasswd.lan1-box" 2>/dev/null)" \
  "chpasswd reads devbox-gate:<the file's password> on stdin"
assert_eq "$URL" "$(cat "$STDIN_DIR/alert.lan1-box" 2>/dev/null)" \
  "the alert URL crosses on stdin too"
LAN1_PIN="SHA256:$(printf '%s' lan1-box | sha256sum | cut -c1-43)"
assert_ok "the fingerprint is printed" contains "256 $LAN1_PIN root@lan1-box (ED25519)" "$out"
assert_ok "the .devbox.env line names the address ssh resolves the alias to" \
  has_line "    DEVBOX_TARGET_LAN1=192.0.2.10" "$out"
# The pin a client needs before its first contact, ready to paste, read over the
# operator's root ssh. ssh-keyscan trusts whatever answers, which is the attack
# the pin exists to stop, so it is never the source.
assert_ok "the pin line follows it, ready to paste" has_line "    DEVBOX_TARGET_LAN1_HOSTKEY=$LAN1_PIN" "$out"
assert_ok "and the pin was read with ssh-keygen over the operator's root ssh" \
  has_line "ssh -o BatchMode=yes -o ConnectTimeout=10 lan1-box ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub" "$events"
assert_fail "and never with ssh-keyscan" contains "ssh-keyscan" "$events"

# ── the password never travels in an argv ────────────────────────────────────
assert_fail "the gate password is in no argv of ssh or deploy.sh" contains "$PW" "$events"
assert_fail "and in no remote command text" grep -qF "$PW" "$EVENTS"
assert_fail "the alert URL is in no argv either" contains "$URL" "$events"
assert_fail "the gate password is not in deploy.sh's environment" grep -qF "$PW" "$DEPLOY_ENV"
assert_fail "no DEVBOX_GATE_PASSWORD reaches deploy.sh's environment, the exported one included" \
  grep -q '^DEVBOX_GATE_PASSWORD=' "$DEPLOY_ENV"
assert_fail "the gate password is never printed" contains "$PW" "$out$err"
assert_fail "the exported password was not the one set" \
  grep -qF "exportedValueThatMustNotBeUsed" "$STDIN_DIR/chpasswd.lan1-box"

# ── the pin is checked before it is printed ──────────────────────────────────
FAKE_FP="SHA256:tooShort" run lan1
assert_eq "1" "$rc" "a fingerprint that is not SHA256:<43 characters> fails the target"
assert_ok "and the refusal names what ssh-keygen printed" contains "printed '256 SHA256:tooShort root@lan1-box (ED25519)'" "$err"
assert_fail "and no pin line is printed" contains "_HOSTKEY=" "$out"
run lan1

# ── the target file's own rules ──────────────────────────────────────────────
run blank1
assert_eq "2" "$rc" "a target with an empty DEVBOX_DEPLOY_HOST exits 2"
assert_ok "and the refusal says to set it" contains "sets no DEVBOX_DEPLOY_HOST. Set it" "$err"
assert_ok "and nothing reached a host" nothing_ran
# A file with NO line for a key. An empty line would replace an exported value
# on its own, so only these cases fail when infra/deploy stops unsetting every
# DEVBOX_ name before it sources the file.
target nofw1 'DEVBOX_DEPLOY_HOST=nofw1-box'
DEVBOX_FIREWALL=0 run nofw1
assert_eq "2" "$rc" "a target file with no DEVBOX_FIREWALL exits 2, with DEVBOX_FIREWALL=0 exported, so a public host never comes up open"
assert_ok "and the refusal names the key" contains "sets no DEVBOX_FIREWALL" "$err"
assert_ok "and nothing reached a host" nothing_ran
target nofw1 'DEVBOX_FIREWALL=1'
DEVBOX_DEPLOY_HOST=exported-host run nofw1
assert_eq "2" "$rc" "a target file with no DEVBOX_DEPLOY_HOST line exits 2, with DEVBOX_DEPLOY_HOST exported"
assert_ok "and the refusal names the key" contains "sets no DEVBOX_DEPLOY_HOST" "$err"
assert_ok "and the exported host was never dialled" nothing_ran
target nofw1 'DEVBOX_DEPLOY_HOST=nofw1-box' 'DEVBOX_FIREWALL=yes'
run nofw1
assert_eq "2" "$rc" "DEVBOX_FIREWALL other than 0 or 1 exits 2"
target nofw1 'DEVBOX_DEPLOY_HOST=-oProxyCommand=touch' 'DEVBOX_FIREWALL=0'
run nofw1
assert_eq "2" "$rc" "a host that ssh would read as an option exits 2"
assert_ok "and it never reached ssh" nothing_ran
rm -f "$D/targets/nofw1.env"

# ── the keys infra/ reads, and a key nothing reads ───────────────────────────
#
# deploy.sh drops a DEVBOX_ key no selected fragment declares, because it cannot
# tell a typo from a pin for a feature a target leaves out. infra/deploy reads
# the target file first and refuses a key that no reader takes, by name.
target typo1 'DEVBOX_DEPLOY_HOST=typo1-box' 'DEVBOX_FIREWALL=0' 'DEVBOX_HOST_KEY_PNI=SHA256:x'
run typo1
assert_eq "2" "$rc" "a target file with a key nothing reads exits 2"
assert_ok "and the refusal names the key" contains "sets DEVBOX_HOST_KEY_PNI, which neither infra/, deploy.sh nor a fragment" "$err"
assert_ok "and nothing reached a host" nothing_ran
rm -f "$D/targets/typo1.env"

# The four keys the deploy workflow and infra/devbox-env read. Each value is
# checked when the file is read, so a bad one never reaches CI's ssh config or
# a developer's .devbox.env.
keyed() { target keyed1 'DEVBOX_DEPLOY_HOST=keyed1-box' 'DEVBOX_FIREWALL=1' "$@"; }
for bad in 'DEVBOX_GATE_ADDRESS=root@192.0.2.20' 'DEVBOX_GATE_ADDRESS="192.0.2.20 x"' \
           'DEVBOX_CI_ADDRESS=300.1.1.1' 'DEVBOX_CI_ADDRESS=keyed1.example' \
           "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY root@keyed1\"" \
           'DEVBOX_HOST_KEY_PIN=SHA256:short'; do
  keyed "$bad"
  run keyed1
  assert_eq "2" "$rc" "a target file with $bad exits 2"
  assert_ok "and nothing reached a host" nothing_ran
done
keyed "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\""
run keyed1
assert_eq "2" "$rc" "a key line with no pin beside it exits 2"
assert_ok "and the refusal asks for both lines" contains "sets DEVBOX_HOST_KEY and no DEVBOX_HOST_KEY_PIN" "$err"
keyed "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
run keyed1
assert_eq "2" "$rc" "a pin with no key line beside it exits 2"
keyed "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_OTHER_PIN"
run keyed1
assert_eq "2" "$rc" "a key line and a pin of two different keys exit 2"
assert_ok "and the refusal names both fingerprints" \
  contains "has the fingerprint $GATE_STUB_PIN, and DEVBOX_HOST_KEY_PIN says $GATE_STUB_OTHER_PIN" "$err"
assert_ok "and nothing reached a host" nothing_ran

keyed 'DEVBOX_GATE_ADDRESS=192.0.2.20' 'DEVBOX_CI_ADDRESS=198.51.100.20' \
  "DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\"" "DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN"
FAKE_G_HOSTNAME=198.51.100.20 FAKE_FP="$GATE_STUB_PIN" run keyed1
assert_eq "0" "$rc" "a target file with all four keys deploys"
assert_ok "the .devbox.env line names DEVBOX_GATE_ADDRESS, not the address ssh -G resolves" \
  has_line "    DEVBOX_TARGET_KEYED1=192.0.2.20" "$out"
assert_ok "the run says the host shows the recorded pin" contains "the pin matches DEVBOX_HOST_KEY_PIN" "$out"
FAKE_FP="$GATE_STUB_OTHER_PIN" run keyed1
assert_eq "1" "$rc" "a host whose key is not the recorded one fails the target"
assert_ok "and the refusal names both fingerprints" \
  contains "shows the ed25519 key $GATE_STUB_OTHER_PIN, and $D/targets/keyed1.env records $GATE_STUB_PIN" "$err"
assert_fail "and no .devbox.env pin line is printed" contains "_HOSTKEY=" "$out"
keyed 'DEVBOX_GATE_ADDRESS=192.0.2.20'
FAKE_FP="$GATE_STUB_PIN" run keyed1
assert_eq "0" "$rc" "a target file with no recorded key deploys"
assert_ok "and the run prints the key line to record" has_line "    DEVBOX_HOST_KEY=\"ssh-ed25519 $GATE_STUB_HOSTKEY\"" "$out"
assert_ok "and the pin line beside it" has_line "    DEVBOX_HOST_KEY_PIN=$GATE_STUB_PIN" "$out"
assert_ok "read over the operator's root ssh, never with ssh-keyscan" \
  contains "keyed1-box cut -d\" \" -f1,2 /etc/ssh/ssh_host_ed25519_key.pub" "$events"
# The two printed lines, pasted into the file, are a pair the reader accepts.
keyed 'DEVBOX_GATE_ADDRESS=192.0.2.20' "$(sed -n 's/^    \(DEVBOX_HOST_KEY=.*\)$/\1/p' <<<"$out")" \
  "$(sed -n 's/^    \(DEVBOX_HOST_KEY_PIN=.*\)$/\1/p' <<<"$out")"
FAKE_FP="$GATE_STUB_PIN" run keyed1
assert_eq "0" "$rc" "the two lines it printed, recorded in the file, are accepted"
assert_ok "and match the host" contains "the pin matches DEVBOX_HOST_KEY_PIN" "$out"
rm -f "$D/targets/keyed1.env"

# infra/read.sh names every key deploy.sh reads, so the refusal above can never
# take a key deploy.sh learns. deploy.sh's list is its one read of the config.
deploy_sh_keys="$(grep -oE "^  printf 'DEVBOX_[A-Z_]+=" "$REPO/deploy.sh" | sed -E "s/^  printf '//; s/=$//" | sort -u)"
infra_keys="$(ROOT="$REPO" bash -c '. "$ROOT/infra/read.sh"; printf "%s\n" $INFRA_TARGET_KEYS $INFRA_DEPLOY_SH_KEYS' | sort -u)"
assert_ok "deploy.sh's key list was read, so the comparison below is about something" \
  test "$(grep -c . <<<"$deploy_sh_keys")" -ge 10
missing="$(comm -23 <(printf '%s\n' "$deploy_sh_keys") <(printf '%s\n' "$infra_keys"))"
assert_eq "" "$missing" "every key deploy.sh reads is a key infra/read.sh accepts"

# ── dry run ──────────────────────────────────────────────────────────────────
run cloud1 --dry-run
assert_eq "0" "$rc" "a dry run exits 0"
assert_ok "deploy.sh gets --dry-run" has_line "deploy.sh --config $D/targets/cloud1.env --dry-run" "$events"
# The busy wait of the gate-overload spec, D6: a key deploy.sh reads, so a
# target file may set it, 0 included.
target busy1 'DEVBOX_DEPLOY_HOST=root@busy1.invalid' 'DEVBOX_FIREWALL=1' 'DEVBOX_ADMIT_BUSY_DELAY=0'
run busy1 --dry-run
assert_eq "0" "$rc" "a target file that sets DEVBOX_ADMIT_BUSY_DELAY=0 is accepted"
rm -f "$D/targets/busy1.env"
run cloud1 --dry-run
assert_fail "bootstrap.sh is not run" contains "bash -s" "$events"
assert_fail "no password is set" contains "chpasswd" "$events"
assert_fail "no alert URL is written" contains "alert-url" "$events"
assert_ok "the plan names the firewall" contains "nftables input policy" "$out"
assert_ok "and says what it would set" contains "would set it from" "$out"
assert_fail "the dry run never prints the password" contains "$PW" "$out$err"
run cloud1 --yes
assert_ok "--yes reaches deploy.sh" has_line "deploy.sh --config $D/targets/cloud1.env --yes" "$events"
assert_ok "bootstrap.sh gets --firewall=1 for a target that sets it" \
  contains "bash -s -- --firewall=1" "$events"
FAKE_G_HOSTNAME=2001:db8::5 FAKE_G_PORT=2222 run cloud1
assert_eq "0" "$rc" "a target whose ssh port is 2222 deploys"
assert_ok "a port other than 22 is written address:port, an IPv6 address in brackets" \
  contains "DEVBOX_TARGET_CLOUD1=[2001:db8::5]:2222" "$out"
# A firewall that accepts only 22 on that host keeps the session that loads it
# and drops every later ssh, so bootstrap.sh must get the port ssh resolved.
assert_ok "bootstrap.sh gets the port ssh -G resolves, so the firewall accepts it" \
  contains "bash -s -- --firewall=1 --ssh-port=2222" "$events"
FAKE_G_PORT=2222 run cloud1 --dry-run
assert_ok "a dry run names that port in the firewall plan" contains "accepts ssh on 2222/tcp" "$out"
for bad in 0 65536 022 '22;reboot'; do
  FAKE_G_PORT="$bad" run cloud1
  assert_eq "2" "$rc" "an ssh port of '$bad' from ssh -G exits 2"
  assert_fail "and bootstrap.sh never ran with it" contains "bash -s" "$events"
done

# ── deploy.sh fails, so the password is not set ──────────────────────────────
FAKE_DEPLOY_FAIL_ON=lan1 FAKE_DEPLOY_RC=4 run lan1
assert_eq "4" "$rc" "deploy.sh's exit 4 (needs --yes) is the target's exit"
assert_fail "and no password is set on an install that did not run" contains "chpasswd" "$events"
assert_ok "the message says so" contains "the gate password and the alert URL were not set" "$err"

# ── an empty alert URL removes the file ──────────────────────────────────────
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' 'DEVBOX_ALERT_URL='
run lan1
assert_eq "0" "$rc" "a run with no alert URL exits 0"
assert_ok "and it removes an alert URL an earlier deploy wrote" \
  has_line "ssh -o BatchMode=yes -o ConnectTimeout=10 lan1-box rm -f /etc/devbox/alert-url" "$events"

# ── --all ────────────────────────────────────────────────────────────────────
FAKE_DOWN=root@cloud1.invalid run --all
assert_eq "2" "$rc" "--all exits with the first failed target's code, in file order"
assert_ok "and names every failed target with its code" \
  contains "2 of 3 target(s) failed: blank1 (exit 2), cloud1 (exit 3)" "$err"
assert_ok "a failed target does not stop the next one" \
  has_line "deploy.sh --config $D/targets/lan1.env" "$events"
assert_ok "an unreachable host is named with the ssh-copy-id step" contains "ssh-copy-id" "$err"
rm -f "$D/targets/blank1.env"
run --all
assert_eq "0" "$rc" "--all with every target healthy exits 0"
assert_ok "and it ran every target" contains "done: cloud1 lan1" "$out"
assert_eq "==> done: cloud1 lan1" "$(tail -n 1 <<<"$out")" \
  "and its last line is the done line, with no snapshot refresh after it"
assert_fail "no line of the deploy names a snapshot, because a rented server installs its own server half" \
  contains "snapshot" "$out$err"

# Hosts one after another took the sum of their deploys, so the targets deploy at once.
FAKE_DEPLOY_SLEEP=1 run --all
assert_eq "0" "$rc" "--all with two slow targets exits 0"
assert_eq "deploy.sh start
deploy.sh start
deploy.sh end
deploy.sh end" "$(grep -E '^deploy\.sh (start|end)$' <<<"$events")" \
  "both targets start their deploy.sh before either ends"
first_cloud="$(grep -n '^==> cloud1: ' <<<"$out" | head -1 | cut -d: -f1)"
first_lan="$(grep -n '^==> lan1: ' <<<"$out" | head -1 | cut -d: -f1)"
last_cloud="$(grep -n '^==> cloud1: ' <<<"$out" | tail -1 | cut -d: -f1)"
assert_ok "and each target's log is one block, in file order" \
  test -n "$first_cloud" -a -n "$first_lan" -a "$last_cloud" -lt "$first_lan"
target blank1 'DEVBOX_DEPLOY_HOST=' 'DEVBOX_FIREWALL=1'

# ── through a symlink ────────────────────────────────────────────────────────
ln -s "$T/infra/deploy" "$TMP/deploy-link"
: >"$EVENTS"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$D" bash "$TMP/deploy-link" lan1 2>&1)"; rc=$?
assert_eq "0" "$rc" "infra/deploy reached through a symlink still finds its checkout"

# ── the template's target file, through the real deploy.sh ──────────────────
#
# The stub deploy.sh above exits 0 for any argument, so none of deploy.sh's
# checks reached a target file there: the build-arg class of a pin, the
# workspaces and rescue rules, the DEVBOX_FIREWALL rule, a fragment ARG that
# collides with a key. A file deploy.sh refuses would pass. So here the real
# deploy.sh runs --dry-run on targets made from the template's example file,
# with the real workspace manifest and render.sh, against the fake ssh.
# install.sh and devbox-image-check are stubs, as in test-deploy.sh. The example
# as init copies it names no host, and is refused by name; with a host set, it
# passes the same dry run, so an operator who fills in one key has a target.
cp "$REPO/deploy.sh" "$T/deploy.sh"
mkdir -p "$T/server/bin"
cp -R "$REPO/server/workspace" "$T/server/"
cat >"$T/server/install.sh" <<'STUB'
#!/bin/bash
printf 'install.sh %s\n' "$*" >>"$EVENTS"
case " $* " in
  *" --dry-run "*)
    printf 'dry run: nothing is changed on that host\n'
    printf '    workspace image: devbox-workspace-base:latest (fresh host, nothing to adopt)\n'
    exit 0 ;;
esac
echo "fake install.sh: only a dry run is expected here" >&2
exit 99
STUB
cat >"$T/server/bin/devbox-image-check" <<'STUB'
#!/bin/bash
echo "fake devbox-image-check: a dry run never runs it" >&2
exit 99
STUB
chmod +x "$T/server/install.sh" "$T/server/bin/devbox-image-check"
rm -f "$D/targets/"*.env
envfile '# Gate' "DEVBOX_GATE_PASSWORD=$PW"
EXAMPLE="$REPO/infra/template/targets/example.env.example"

cp "$EXAMPLE" "$D/targets/vps1.env"
run vps1 --dry-run
assert_eq "2" "$rc" "the template's example target, with no host yet, is refused"
assert_ok "by name" contains "sets no DEVBOX_DEPLOY_HOST" "$err"
sed 's/^DEVBOX_DEPLOY_HOST=$/DEVBOX_DEPLOY_HOST=root@203.0.113.10/' "$EXAMPLE" >"$D/targets/vps1.env"
sed -e 's/^DEVBOX_DEPLOY_HOST=$/DEVBOX_DEPLOY_HOST=root@192.0.2.10/' -e 's/^DEVBOX_FIREWALL=1$/DEVBOX_FIREWALL=0/' \
  "$EXAMPLE" >"$D/targets/lan1.env"
assert_ok "the two fixture targets differ from the example in the host line and the firewall alone" \
  test "$(diff "$EXAMPLE" "$D/targets/lan1.env" | grep -c '^>')" -eq 2
for name in lan1 vps1; do
  run "$name" --dry-run
  assert_eq "0" "$rc" "the real deploy.sh --dry-run accepts targets/$name.env, made from the template's example"
  assert_ok "and it rendered the image and reached the plan" contains "nothing on " "$out"
  assert_ok "and install.sh was asked for its dry run" grep -q '^install\.sh .*--dry-run' "$EVENTS"
  assert_fail "and for nothing else" install_beyond_dry_run
  assert_fail "and no build reached the host" grep -qE '^ssh .*(docker build|mktemp)' "$EVENTS"
done
run --all --dry-run
assert_eq "0" "$rc" "--all over the two targets exits 0"
assert_ok "and the example file is no target of --all" contains "done: lan1 vps1" "$out"

# The template documents every key a target file may hold: each key infra/
# and deploy.sh read, and each DEVBOX_ build argument a fragment declares.
fragment_keys="$(awk 'toupper($1) == "ARG" { n = $2; sub(/=.*/, "", n); print n }' \
  "$REPO/server/workspace/Dockerfile.base" "$REPO/server/workspace/features/"*.Dockerfile | grep '^DEVBOX_' | sort -u)"
for key in $infra_keys $fragment_keys; do
  assert_ok "targets/example.env.example documents $key" grep -qE "^(# )?$key=" "$EXAMPLE"
done

# The real deploy.sh refuses what the stub let through: a bad build pin.
sed -e 's/^DEVBOX_DEPLOY_HOST=$/DEVBOX_DEPLOY_HOST=root@203.0.113.10/' \
  -e 's/^DEVBOX_FEATURES=.*/DEVBOX_FEATURES="postgres-client ffmpeg"/' \
  -e 's/^# DEVBOX_FFMPEG_VERSION=.*/DEVBOX_FFMPEG_VERSION="1.0 --target=x"/' "$EXAMPLE" >"$D/targets/badpin1.env"
assert_ok "the bad pin reached the fixture" grep -q '^DEVBOX_FFMPEG_VERSION="1.0 --target=x"$' "$D/targets/badpin1.env"
run badpin1 --dry-run
assert_eq "2" "$rc" "the real deploy.sh refuses a target file whose build pin breaks its class"
assert_ok "and names the pin" contains "DEVBOX_FFMPEG_VERSION" "$err"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
