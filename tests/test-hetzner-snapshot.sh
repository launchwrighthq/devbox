#!/bin/bash
# `infra/deploy hetzner-snapshot` driven against a Hetzner API and a build server
# that do not exist, with the template's hetzner/snapshot.env in a fixture
# deployment directory.
#
# A fake curl plays the API from a state directory, and a fake ssh and a fake
# deploy.sh play the build server. All three append to one ordered log, so this file
# asserts the order that matters: the older snapshots are deleted only after the new
# one is available, and a build that fails deletes its server and its ssh key and
# keeps every older snapshot. HCLOUD_TOKEN must never reach an argv.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
command -v jq >/dev/null || { echo 'install jq to test the Hetzner snapshot builder' >&2; exit 1; }

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

T="$TMP/checkout"
D="$TMP/deployment"
mkdir -p "$T/infra" "$T/client/libexec" "$TMP/bin" "$TMP/api" "$D/hetzner"
cp "$REPO/infra/deploy" "$REPO/infra/bootstrap.sh" "$REPO/infra/read.sh" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$REPO/client/libexec/devbox-rented" "$T/client/libexec/"
cp "$REPO/infra/template/.env.example" "$D/"
TOKEN=fixtureHcloudToken0123456789
(umask 077; printf 'HCLOUD_TOKEN=%s\n' "$TOKEN" >"$D/.env.production")
# The template leaves the build server to the operator. The fixture fills it in
# with values the tool's own rental defaults use.
sed -e 's/^HCLOUD_BUILD_SERVER_TYPE=$/HCLOUD_BUILD_SERVER_TYPE=ccx43/' \
  -e 's/^HCLOUD_BUILD_LOCATION=$/HCLOUD_BUILD_LOCATION=nbg1/' \
  "$REPO/infra/template/hetzner/snapshot.env" >"$D/hetzner/snapshot.env"
# The build server the fixture names, read the way infra/deploy reads it.
BUILD="$(bash -c 'set -eu; . "$1"; printf "%s in %s" "$HCLOUD_BUILD_SERVER_TYPE" "$HCLOUD_BUILD_LOCATION"' _ "$D/hetzner/snapshot.env")"

EVENTS="$TMP/events.log"
ARGV_LOG="$TMP/argv.log"
SSH_ARGV_LOG="$TMP/ssh-argv.log"
API="$TMP/api"
export EVENTS ARGV_LOG SSH_ARGV_LOG API

# ── the fake API ─────────────────────────────────────────────────────────────
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$ARGV_LOG"
method=GET; out=/dev/stdout; body=""; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --header) cat "${2#@}" >>"$API/headers"; shift 2 ;;
    --data-binary) body="$(cat "${2#@}")"; shift 2 ;;
    --write-out|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
path="${url#https://api.hetzner.cloud/v1}"
printf 'api %s %s\n' "$method" "${path%%\?*}" >>"$EVENTS"
code=200
answer() { printf '%s' "$1" >"$out"; }
case "$method $path" in
  "GET /images?"*)
    ids="$(cat "$API/images")"
    answer "$(jq -nc --arg ids "$ids" '{images: [$ids | split(" ")[] | select(. != "") | {id: tonumber, type: "snapshot", status: "available", labels: {devbox: "workspace"}}]}')" ;;
  "POST /ssh_keys") answer '{"ssh_key":{"id":501}}' ;;
  "POST /servers")
    jq -r .name <<<"$body" >"$API/server-name"
    printf '%s' "$body" >"$API/server-request"
    answer "$(jq -nc --arg name "$(cat "$API/server-name")" '{server: {id: 701, name: $name, public_net: {ipv4: {ip: "203.0.113.9"}}}}')" ;;
  "GET /servers/701")
    if [ -e "$API/server-deleted" ]; then code=404; answer '{"error":{"code":"not_found"}}'
    else
      status=running; [ ! -e "$API/server-off" ] || status=off
      answer "$(jq -nc --arg name "$(cat "$API/server-name")" --arg s "$status" '{server: {id: 701, name: $name, status: $s, labels: {devbox: "snapshot-build"}}}')"
    fi ;;
  "POST /servers/701/actions/shutdown") touch "$API/server-off"; answer '{"action":{"id":41}}' ;;
  "POST /servers/701/actions/create_image") printf ' 900' >>"$API/images"; answer '{"image":{"id":900},"action":{"id":42}}' ;;
  "GET /actions/42") answer '{"action":{"id":42,"status":"success"}}' ;;
  "DELETE /servers/701") touch "$API/server-deleted"; answer '{"action":{"id":43}}' ;;
  "GET /ssh_keys/501") if [ -e "$API/key-deleted" ]; then code=404; answer '{}'; else answer '{"ssh_key":{"id":501}}'; fi ;;
  "DELETE /ssh_keys/501") touch "$API/key-deleted"; code=204; : >"$out" ;;
  "DELETE /images/"*)
    id="${path#/images/}"
    ids=" $(cat "$API/images") "; ids="${ids/ $id / }"
    printf '%s' "$ids" >"$API/images"; answer '{}' ;;
  "GET /images/"*)
    id="${path#/images/}"
    case " $(cat "$API/images") " in *" $id "*) answer '{"image":{}}' ;; *) code=404; answer '{}' ;; esac ;;
  *) code=500; answer '{"error":{"code":"unexpected_call"}}' ;;
esac
printf '%s' "$code"
STUB

# ── the fake build server ────────────────────────────────────────────────────
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
# One line per call: a remote command of several lines is logged with \n.
all="$*"; printf '%s\n' "${all//$'\n'/\\n}" >>"$SSH_ARGV_LOG"
case " $* " in
  *" -G "*) printf 'user root\nhostname 203.0.113.9\nport 22\n'; exit 0 ;;
  *"cloud-init status --wait"*) exit 0 ;;
  *" true "|*" true") printf 'ssh true\n' >>"$EVENTS"; exit 0 ;;
  *"bash -s -- --firewall="*) cat >/dev/null; all="$*"; printf 'ssh bootstrap %s\n' "${all##*bash -s -- }" >>"$EVENTS"; exit 0 ;;
  *"cloud-init clean"*) printf 'ssh prepare\n' >>"$EVENTS"; exit 0 ;;
  *" deploy.sh-probe "*) exit 0 ;;
esac
echo "fake ssh: unexpected [$*]" >&2
exit 99
STUB
cat >"$T/deploy.sh" <<'STUB'
#!/bin/bash
printf 'deploy.sh %s %s\n' "$1" "${3-}" >>"$EVENTS"
# deploy.sh calls plain ssh, as the real one does; the wrapper must reach it.
ssh -o BatchMode=yes root@203.0.113.9 deploy.sh-probe || exit 98
for a in "$@"; do [ -f "$a" ] && grep -q '^DEVBOX_DEPLOY_HOST=root@203.0.113.9$' "$a" && printf 'deploy.sh host ok\n' >>"$EVENTS"; done
exit "${FAKE_DEPLOY_RC:-0}"
STUB
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh" "$T/deploy.sh"

reset_api() {
  rm -rf "$API"; mkdir -p "$API"
  printf '11 12' >"$API/images"
  : >"$EVENTS"; : >"$ARGV_LOG"; : >"$SSH_ARGV_LOG"
}
run() {
  rc=0
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$D" DEVBOX_HETZNER_POLL_SECONDS=0 bash "$T/infra/deploy" "$@" 2>&1)" || rc=$?
}
api_calls() { grep '^api ' "$EVENTS" | cut -d' ' -f2- ; }
# The wrapper puts -F first, so every ssh argv line starts with it.
SNAP_CONFIG_RE='/[^ ]*/ssh_config '

# ── refusals ─────────────────────────────────────────────────────────────────
reset_api
run hetzner-snapshot lan1
assert_eq 2 "$rc" "hetzner-snapshot beside a target name is refused"
run hetzner-snapshot --yes
assert_eq 2 "$rc" "hetzner-snapshot --yes is refused, because deploy.sh always gets --yes there"
(umask 077; printf 'HCLOUD_TOKEN=\n' >"$D/.env.production")
run hetzner-snapshot --dry-run
assert_eq 2 "$rc" "an empty HCLOUD_TOKEN is refused"
assert_ok "and the refusal names the key" contains "sets no HCLOUD_TOKEN" "$out"
assert_eq "" "$(api_calls)" "and no API call was made"
(umask 077; printf 'HCLOUD_TOKEN=%s\n' "$TOKEN" >"$D/.env.production")

# ── the template as shipped ──────────────────────────────────────────────────
# It names no build server, so an operator chooses one before the first build.
cp "$D/hetzner/snapshot.env" "$TMP/snapshot.filled"
cp "$REPO/infra/template/hetzner/snapshot.env" "$D/hetzner/snapshot.env"
reset_api
run hetzner-snapshot --dry-run
assert_eq 2 "$rc" "the template's empty build server type is refused"
assert_ok "and the refusal names the key" contains "sets no HCLOUD_BUILD_SERVER_TYPE" "$out"
assert_eq "" "$(api_calls)" "and no API call was made"
cp "$TMP/snapshot.filled" "$D/hetzner/snapshot.env"

# ── the dry run ──────────────────────────────────────────────────────────────
reset_api
run hetzner-snapshot --dry-run
assert_eq 0 "$rc" "the dry run exits 0"
assert_eq "GET /images" "$(api_calls)" "the dry run reads the snapshot list and nothing else"
assert_ok "the fixture names a build server" test -n "${BUILD#* in }"
assert_ok "it names the build server it would create" contains "$BUILD, from debian-13" "$out"
assert_ok "and the older snapshots it would delete" contains "would delete the older snapshots: 11 12" "$out"
assert_ok "and says that nothing changed" contains "dry run: nothing was created and nothing was deleted" "$out"
assert_fail "no ssh and no deploy.sh ran" grep -qE '^(ssh|deploy.sh)' "$EVENTS"
assert_fail "the token never reached an argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_eq "" "$(cat "$SSH_ARGV_LOG")" "and no ssh ran"
assert_ok "it reached curl in a header file" grep -qF "Bearer $TOKEN" "$API/headers"

# ── a full build ─────────────────────────────────────────────────────────────
reset_api
run hetzner-snapshot
assert_eq 0 "$rc" "a build exits 0"
assert_eq "GET /images
POST /ssh_keys
POST /servers
POST /servers/701/actions/shutdown
GET /servers/701
POST /servers/701/actions/create_image
GET /actions/42
GET /actions/42
DELETE /servers/701
GET /servers/701
DELETE /ssh_keys/501
GET /ssh_keys/501
DELETE /images/11
GET /images/11
DELETE /images/12
GET /images/12" "$(api_calls)" "the API calls run in order, each delete confirmed by a not-found read"
assert_eq "ssh true
ssh bootstrap --firewall=1 --ssh-port=22
deploy.sh --config --yes
deploy.sh host ok
ssh prepare" "$(grep -E '^(ssh|deploy.sh)' "$EVENTS")" "bootstrap.sh, then deploy.sh --yes on the build server, then the preparation"
assert_eq "debian-13 snapshot-build [501]" "$(jq -r '[.image, .labels.devbox, (.ssh_keys | tostring)] | join(" ")' "$API/server-request")" \
  "the build server starts from debian-13 with the registered key"
assert_ok "and its host key arrives in its user data" grep -q 'ed25519_private' "$API/server-request"
assert_eq "900" "$(tr -d ' ' <"$API/images")" "only the new snapshot is left"
assert_ok "and its id is printed" contains "done: snapshot 900" "$out"
# One line per ssh call. A call that skipped the wrapper would use the operator's
# own config and known_hosts against an address another server held before.
assert_ok "ssh ran, deploy.sh's own call among them" grep -q 'deploy.sh-probe' "$SSH_ARGV_LOG"
assert_eq "" "$(grep -v -- "^-F $SNAP_CONFIG_RE" "$SSH_ARGV_LOG" || true)" "every ssh carried the private ssh config"
assert_fail "the token never reached an argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$TOKEN" "$SSH_ARGV_LOG"

# ── a build that fails ───────────────────────────────────────────────────────
reset_api
FAKE_DEPLOY_RC=4 run hetzner-snapshot
assert_eq 4 "$rc" "a deploy.sh that fails ends the build with its code"
assert_fail "no snapshot is taken" grep -q 'create_image' "$EVENTS"
assert_ok "the build server is deleted" grep -q 'DELETE /servers/701' "$EVENTS"
assert_ok "and the ssh key" grep -q 'DELETE /ssh_keys/501' "$EVENTS"
assert_eq "11 12" "$(cat "$API/images")" "and every older snapshot is kept"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
