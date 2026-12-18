#!/bin/bash
# The rented DigitalOcean droplet on the laptop: the rented-target core
# (client/libexec/devbox-rented) over the DigitalOcean adapter
# (client/libexec/devbox-provider-digitalocean), reached through the real
# `devbox rent`, against a DigitalOcean API and a droplet that do not exist.
#
# A fake curl plays the API from a state directory, and a fake ssh plays the
# droplet's gate account, so a whole run creates a droplet, waits for its
# address and its gate, writes it as a target into .devbox.env and deletes the
# droplet on `devbox rent down`. The cases prove what a person cannot see:
# DIGITALOCEAN_TOKEN never reaches an argv or the output, the create carries the
# devbox, project and owner tags and the release this client was built from, a
# size refused for capacity passes to the next size and every other refusal
# stops the rental, and a deletion is confirmed by a later not-found read.
#
# A rental needs DEVBOX_COMMIT and release.image beside the client's VERSION, so
# the cases run a client tree copied as the export lays it out, with fixture
# values in both. The droplet addresses are in 203.0.113.0/24, the range RFC 5737
# reserves for documentation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
command -v jq >/dev/null || { echo 'install jq to test the DigitalOcean provider' >&2; exit 1; }
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
PROTO="$DEVBOX_PROTOCOL_VERSION"
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"
# The owner hash the client tags a droplet with, computed here and never
# written into a fixture.
# shellcheck disable=SC2119  # no argument: it reads the default machine-id files, as the client does
OWNER="$(printf '%s' "$(devbox_machine_id)" | sha256sum | cut -c1-10)"
LABEL="$(devbox_machine_label)"

TOKEN=dop_v1_fixtureDigitalOceanToken0123456789
FLEET_PW=fixture-fleet-password-never-in-user-data
API="$TMP/api"
ARGV_LOG="$TMP/argv.log"
SSH_LOG="$TMP/ssh.log"
export API ARGV_LOG SSH_LOG
export FAKE_VERSION="$PROTO $FP"
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run"

# ── the client tree ──────────────────────────────────────────────────────────
TREE="$TMP/client-tree"
mkdir -p "$TREE/server/bin"
cp -R "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$TREE/"
cp "$REPO/server/bin/devbox-vm-runtime" "$REPO/server/bin/devbox-rented-idle" "$TREE/server/bin/"
read -r VER <"$REPO/VERSION"
SHA=0123456789abcdef0123456789abcdef01234567
IMAGE="ghcr.io/launchwrighthq/devbox-workspace@sha256:$(printf 'a%.0s' {1..64})"
IMAGE_KEY="$(printf 'b%.0s' {1..64})"
RELEASE_LINE="v$VER $SHA $IMAGE"
printf '%s\n' "$SHA" >"$TREE/DEVBOX_COMMIT"
printf '%s %s 7\n' "$IMAGE" "$IMAGE_KEY" >"$TREE/release.image"

# ── the fake API ─────────────────────────────────────────────────────────────
#
# Every call is `<method> <path>` in $API/calls, the DigitalOcean prefix taken
# off; a call to any other API keeps its whole URL. A droplet's id starts at
# 3001, and its address is 203.0.113.<id - 3000>.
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
path="${url#https://api.digitalocean.com/v2}"
printf '%s %s\n' "$method" "${path%%\?*}" >>"$API/calls"
answer() { printf '%s' "$1" >"$out"; }
if [ "$path" = "$url" ]; then answer '{"error":{"code":"unexpected_call"}}'; printf 500; exit 0; fi
if [ -e "$API/refuse-token" ]; then answer '{"id":"unauthorized","message":"secret detail"}'; printf 401; exit 0; fi
size_price() { case "$1" in c-8) echo 0.25 ;; *) echo 0.5 ;; esac; }
# $2 the status, active unless named. $API/fresh-<id> plays a droplet that has
# no address yet: its first read answers `new` with no network, as DigitalOcean
# answers in the seconds after a create.
droplet() {
  local ip="203.0.113.$(( $1 - 3000 ))" size status="${2:-active}" nets
  size="$(cat "$API/size-$1" 2>/dev/null || echo c-8)"
  nets="$(jq -nc --arg ip "$ip" '[{ip_address: "198.51.100.5", type: "private"}, {ip_address: $ip, type: "public"}]')"
  if [ "$status" = new ]; then nets='[]'; fi
  jq -nc --argjson id "$1" --arg name "$(cat "$API/name-$1")" --arg status "$status" --arg size "$size" \
    --argjson tags "$(cat "$API/tags-$1")" --argjson nets "$nets" --arg price "$(size_price "$size")" \
    '{droplet: {id: $id, name: $name, status: $status, tags: $tags, size_slug: $size,
      size: {slug: $size, price_hourly: ($price | tonumber)}, networks: {v4: $nets}}}'
}
code=200
case "$method $path" in
  "GET /sizes?per_page=200")
    answer '{"sizes":[{"slug":"s-1vcpu-1gb","disk":25},{"slug":"c-8","disk":100},{"slug":"c-16","disk":200}]}' ;;
  "POST /droplets")
    size="$(jq -r .size <<<"$body")"
    printf '%s\n' "$size" >>"$API/tried"
    # A size named in $API/unavailable answers as DigitalOcean is taken to
    # answer a size with no capacity in the region.
    if grep -qx "$size" "$API/unavailable" 2>/dev/null; then
      answer '{"id":"unprocessable_entity","message":"Size is not available in this region."}'; printf 422; exit 0
    fi
    if [ -e "$API/refuse-create" ]; then
      answer '{"id":"unprocessable_entity","message":"You specified an invalid image for Droplet creation: secret detail"}'; printf 422; exit 0
    fi
    id=$(( $(cat "$API/next" 2>/dev/null || echo 3000) + 1 )); echo "$id" >"$API/next"
    printf '%s' "$body" >"$API/request-$id.json"
    jq -r .name <<<"$body" >"$API/name-$id"
    jq -c .tags <<<"$body" >"$API/tags-$id"
    printf '%s' "$size" >"$API/size-$id"
    touch "$API/fresh-$id"
    code=202; answer "$(droplet "$id" new)" ;;
  "GET /droplets?tag_name=devbox%3Arented&per_page=200")
    found='[]'
    for f in "$API"/name-*; do
      [ -e "$f" ] || continue
      id="${f##*-}"
      [ ! -e "$API/deleted-$id" ] || continue
      found="$(jq -c --argjson d "$(droplet "$id" | jq -c .droplet)" '. + [$d]' <<<"$found")"
    done
    answer "{\"droplets\":$found}" ;;
  "GET /droplets/"*)
    id="${path#/droplets/}"
    if [ -e "$API/deleted-$id" ] || [ ! -e "$API/name-$id" ]; then code=404; answer '{"id":"not_found","message":"x"}'
    elif [ -e "$API/fresh-$id" ]; then rm -f "$API/fresh-$id"; answer "$(droplet "$id" new)"
    else answer "$(droplet "$id")"; fi ;;
  "DELETE /droplets/"*)
    id="${path#/droplets/}"
    [ -e "$API/stuck" ] || touch "$API/deleted-$id"
    code=204; answer '' ;;
  *) code=500; answer '{"id":"unexpected_call"}' ;;
esac
printf '%s' "$code"
STUB

# ── the fake droplet: the gate account of a deployed devbox ───────────────────
{
  printf '#!/bin/bash\n'
  cat <<'PRE'
[ -z "${SSH_LOG-}" ] || printf '%s\n' "$*" >>"$SSH_LOG"
case " $* " in *" -f -N "*) printf '%s\n' "${DEVBOX_GATE_PASSWORD-}" >>"$API/passwords" ;; esac
PRE
  gate_stub_prelude
  cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh"
gate_stub_keyscan "$TMP/bin"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
CO="$(git -C "$CO" rev-parse --show-toplevel)"
: >"$CO/.devbox/exclude"
# The client refuses to write a gate password into a file git would commit.
printf '.devbox.env\n' >"$CO/.gitignore"
printf 'DEVBOX_PROJECT=do-fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' \
  >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
STATE="$CO/.devbox/rented"
ENVF="$CO/.devbox.env"
write_env() { printf '%s\n' "$@" >"$ENVF"; }
reset_api() { rm -rf "$API" "$STATE"; mkdir -p "$API"; : >"$ARGV_LOG"; : >"$SSH_LOG"; }
devbox() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_DIGITALOCEAN_POLL_SECONDS=0 DEVBOX_DIGITALOCEAN_READY_SECONDS=30 bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
calls() { cat "$API/calls" 2>/dev/null; }
record() { jq -r "$1" "$STATE/do1/record.json" 2>/dev/null; }
env_value() { sed -n "s/^$1=//p" "$ENVF"; }

# ── names and defaults ───────────────────────────────────────────────────────
(
  # Not followed: the core's own locals would read as this file's variables
  # changed in a subshell, and the subshell is here to keep them apart.
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-rented"
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-provider-digitalocean"
  # shellcheck disable=SC2034  # read by rented_vm_name in the sourced core
  RENTED_PROJECT=do-fixture RENTED_TARGET=do1
  name="$(digitalocean_name)"
  assert_ok "a droplet name is devbox-<project>-<target>-<4 hex>" test "${name%-*}" = devbox-do-fixture-do1
  assert_ok "and passes the ownership check" digitalocean_owner_name "$name"
  assert_eq 'do' "$(digitalocean_short)" "the target word of a droplet is do"
  assert_ok "a droplet an older client named after the laptop is still a name of ours" \
    digitalocean_owner_name devbox-do-dev-lapt-0123456789-0123456789abcdef
  assert_fail "a Hetzner name is not a droplet name" digitalocean_owner_name devbox-p-hz1-abcd
  assert_eq "devbox-owner:dev-lapt-0123456789" "$(digitalocean_legacy_owner_tag devbox-do-dev-lapt-0123456789-0123456789abcdef)" \
    "an older droplet's owner tag is the laptop label and the machine hash of its name"
  assert_eq "devbox-project:a_b_-x" "$(digitalocean_tag "devbox-project:a.b+-x")" \
    "a character a DigitalOcean tag cannot hold becomes an underscore"
  assert_eq vm "$(digitalocean_mode)" "the DigitalOcean adapter declares the vm mode"
  unset DEVBOX_DIGITALOCEAN_SIZE DEVBOX_DIGITALOCEAN_REGION DEVBOX_DIGITALOCEAN_IDLE_SECONDS DEVBOX_DIGITALOCEAN_READY_SECONDS
  # shellcheck disable=SC2034  # read by digitalocean_settings in the sourced adapter, which the linter does not follow here
  DIGITALOCEAN_TOKEN="$TOKEN"
  digitalocean_settings
  assert_eq "c-8,c-16 lon1 7200 1260" "$RENTED_TYPES $RENTED_WHERE $RENTED_IDLE $RENTED_READY" \
    "the defaults: c-8 then c-16, in lon1, 7200 s idle, 1260 s to become ready"
  assert_eq 65536 "$(digitalocean_user_data_max)" "DigitalOcean's user-data limit is 64 KiB"
  assert_eq running "$(digitalocean_state '{"droplet":{"status":"active"}}')" "an active droplet runs"
  assert_eq starting "$(digitalocean_state '{"droplet":{"status":"new"}}')" "a new droplet is starting"
  assert_eq other "$(digitalocean_state '{"droplet":{"status":"off"}}')" "an off droplet is neither"
  assert_eq 203.0.113.9 "$(digitalocean_endpoint '{"droplet":{"networks":{"v4":[{"ip_address":"198.51.100.2","type":"private"},{"ip_address":"203.0.113.9","type":"public"}]}}}')" \
    "the endpoint is the public IPv4 address, never the private one"
  assert_ok "a droplet with this laptop's owner tag is ours" \
    digitalocean_owned "{\"droplet\":{\"name\":\"x\",\"tags\":[\"devbox:rented\",\"devbox-owner:$OWNER\"]}}" devbox-p-do1-abcd
  assert_fail "one with another owner tag is not" \
    digitalocean_owned '{"droplet":{"name":"devbox-p-do1-abcd","tags":["devbox:rented","devbox-owner:0000000000"]}}' devbox-p-do1-abcd
  printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED" >"$TMP/sub.counts"
)
read -r sub_run sub_failed <"$TMP/sub.counts"
TESTS_RUN=$((TESTS_RUN + sub_run)); TESTS_FAILED=$((TESTS_FAILED + sub_failed))

# ── devbox rent up digitalocean ──────────────────────────────────────────────
reset_api
write_env "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_GATE_PASSWORD=$FLEET_PW" DEVBOX_DIGITALOCEAN_IDLE_SECONDS=900
devbox rent up digitalocean
assert_eq 0 "$rc" "devbox rent up digitalocean makes one ready droplet"
assert_ok "as target do1" contains "do1: ==> DigitalOcean droplet 3001 at 203.0.113.1: ready as target do1" "$out"
assert_eq "GET /sizes
GET /sizes
POST /droplets
GET /droplets/3001
GET /droplets/3001" "$(calls | sed -n 1,5p)" \
  "the API is asked for each size's disk, for one droplet, then for the droplet until it has an address"
REQ="$API/request-3001.json"
assert_eq "debian-13-x64 c-8 lon1 false" "$(jq -r '[.image, .size, .region, .ipv6] | map(tostring) | join(" ")' "$REQ")" \
  "from DigitalOcean's debian-13-x64 image, with the first size of the default list and the default region"
assert_eq "devbox:rented devbox-project:do-fixture devbox-owner:$OWNER" "$(jq -r '.tags | join(" ")' "$REQ")" \
  "with the devbox tag, the project tag and the owner tag"
assert_ok "the name is devbox-<project>-<target>-<4 hex>" test "$(jq -r '.name | sub("-[0-9a-f]{4}$"; "")' "$REQ")" = devbox-do-fixture-do1
assert_fail "and neither the name nor a tag holds the laptop name" grep -qF "\"$LABEL" "$REQ"
assert_eq "c-8" "$(record .serverType)" "the record names the size that was created"
assert_eq "$RELEASE_LINE" "$(record .release)" "and the release the droplet installs"
assert_eq "0.25 USD" "$(record '"\(.hourly) \(.currency)"')" "the record keeps the hourly price of the create answer, in USD"
assert_ok "the run names the release it installs" \
  contains "==> DigitalOcean droplet 3001: c-8 in lon1, installing devbox v$VER, USD 0.25/hour" "$out"
UD="$(jq -r .user_data "$REQ")"
assert_ok "the user data is a cloud-config" test "${UD%%$'\n'*}" = "#cloud-config"
assert_ok "and fits the 64 KiB DigitalOcean accepts" test "$(printf '%s\n' "$UD" | wc -c)" -le 65536
CONFIG_JSON="$(sed 1d <<<"$UD")"
wf() { jq -r --arg path "$1" '.write_files[] | select(.path == $path) | '"${2:-.content}" <<<"$CONFIG_JSON"; }
assert_eq "digitalocean" "$(wf /etc/devbox/rented/provider)" "the provider word is digitalocean"
assert_eq "$RELEASE_LINE" "$(wf /etc/devbox/rented/release-line)" "the release line names the tag, the commit and the digest"
assert_eq "0600 root:root $TOKEN" "$(wf /etc/devbox/rented/token '.permissions + " " + .owner + " " + .content')" \
  "the token lands in a root-only file on the droplet"
assert_eq "900" "$(wf /etc/devbox/rented/idle-seconds)" "the idle time comes from DEVBOX_DIGITALOCEAN_IDLE_SECONDS"
assert_ok "the owner file names the rental" test "$(wf /etc/devbox/rented/owner)" = "$(record .name)"
wf /usr/local/libexec/devbox/devbox-vm-runtime | base64 -d | gunzip >"$TMP/ud-runtime"
assert_ok "the runtime in the user data is this client's devbox-vm-runtime" cmp -s "$TMP/ud-runtime" "$TREE/server/bin/devbox-vm-runtime"
assert_fail "the deployed targets' gate password is not in the request" grep -qF "$FLEET_PW" "$REQ"
assert_fail "no registry credential travels in the request" grep -qiE 'docker login|"auths"|ghp_|github_token|registry' "$REQ"
PW="$(env_value DEVBOX_TARGET_DO1_PASSWORD)"
assert_eq "devbox-gate:$PW" "$(wf /etc/devbox/rented/gate-password)" "the droplet's password is the one of its .devbox.env line"
assert_eq "$PW" "$(sort -u "$API/passwords")" "ssh logs in with the droplet's own password"
assert_eq "do1 203.0.113.1 $(record .hostKey)" \
  "$(env_value DEVBOX_TARGETS) $(env_value DEVBOX_TARGET_DO1) $(env_value DEVBOX_TARGET_DO1_HOSTKEY)" \
  ".devbox.env lists do1 at the droplet's public address, with the record's pin"
assert_fail "DIGITALOCEAN_TOKEN never reaches a curl argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$TOKEN" "$SSH_LOG"
assert_fail "or the output" contains "$TOKEN" "$out"
assert_fail "and the droplet's password never reaches the output" contains "$PW" "$out"
assert_ok "the token reaches curl in a header file" grep -qF "Bearer $TOKEN" "$API/headers"
assert_fail "the request does not stay on the laptop" test -e "$STATE/do1/request.json"
assert_fail "and neither does the user data" test -e "$STATE/do1/user-data"
assert_fail "nor the gate password" test -e "$STATE/do1/gate-password"
assert_eq "3001 203.0.113.1 false" "$(record '[.id, .ip, .deleted // false] | map(tostring) | join(" ")')" "the record names the droplet"

# ── status and down ──────────────────────────────────────────────────────────
: >"$API/calls"
devbox rent status
assert_eq 0 "$rc" "devbox rent status exits 0"
assert_ok "and names the droplet's target, state and address" \
  test -n "$(grep -E '^do1 +digitalocean +running +203\.0\.113\.1 ' <<<"$out")"
assert_eq "GET /droplets" "$(calls)" "from one list call"

# A droplet that does not carry this laptop's owner tag is not deleted.
printf '["devbox:rented","devbox-owner:0000000000"]\n' >"$API/tags-3001"
: >"$API/calls"
devbox rent down do1
assert_eq 1 "$rc" "a droplet without this laptop's owner tag is not deleted"
assert_ok "and the refusal says so" contains "does not carry this laptop's devbox marks; nothing deleted" "$out"
assert_fail "and no delete is sent" grep -q '^DELETE' "$API/calls"
assert_eq do1 "$(env_value DEVBOX_TARGETS)" "and its lines stay"
jq -c .tags "$REQ" >"$API/tags-3001"

: >"$API/calls"
devbox rent down do1
assert_eq 0 "$rc" "devbox rent down do1 exits 0"
assert_eq "GET /droplets/3001
DELETE /droplets/3001
GET /droplets/3001" "$(calls)" "an ownership read, the delete, then a not-found read"
assert_ok "and the run names the deletion" contains "==> DigitalOcean droplet deleted: 3001" "$out"
assert_fail "its folder is gone" test -e "$STATE/do1"
assert_eq "" "$(env_value DEVBOX_TARGETS)" "and so are its lines"

# ── the size list ────────────────────────────────────────────────────────────
# A 422 whose message names the size as unavailable passes the rental to the
# next size of the list.
reset_api
write_env "DIGITALOCEAN_TOKEN=$TOKEN"
printf 'c-8\n' >"$API/unavailable"
devbox rent up digitalocean
assert_eq 0 "$rc" "a size with no capacity passes the rental to the next size"
assert_eq "c-8
c-16" "$(cat "$API/tried")" "the default list is tried in its order"
assert_ok "the move is said in one line" \
  contains "==> DigitalOcean droplet type c-8 has no capacity in lon1 (HTTP 422, the size is unavailable); trying c-16" "$out"
assert_fail "with no error line from the API call" contains "HTTP 422 (unprocessable_entity)" "$out"
assert_eq "c-16 c-16 0.5" "$(jq -r .size "$API/request-3001.json") $(record '"\(.serverType) \(.hourly)"')" \
  "the droplet, the record and its price are the size that was created"
devbox rent down do1

# Every size refused for capacity: no droplet exists, and the API's answer is 1.
reset_api
printf 'c-8\nc-16\n' >"$API/unavailable"
devbox rent up digitalocean
assert_eq 1 "$rc" "a list whose every size has no capacity fails the run"
assert_ok "and names each size" \
  contains "devbox digitalocean: no type of DEVBOX_DIGITALOCEAN_SIZE could be created in lon1: c-8: no capacity in lon1; c-16: no capacity in lon1" "$out"
assert_fail "and no folder is left" test -e "$STATE/do1"

# Any other refusal of a create stops the rental, a 422 among them.
reset_api
printf 'c-8\n' >"$API/unavailable"
touch "$API/refuse-create"
devbox rent up digitalocean
assert_eq 1 "$rc" "a create refused for another reason stops the rental"
assert_ok "and names the API's answer" contains "devbox digitalocean: POST /droplets: HTTP 422 (unprocessable_entity)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "c-8
c-16" "$(cat "$API/tried")" "and tries no size after it"

# ── refusals ─────────────────────────────────────────────────────────────────
reset_api
touch "$API/refuse-token"
devbox rent up digitalocean
assert_eq 1 "$rc" "a token the API refuses fails the run"
assert_ok "and names the HTTP status and the error id" contains "devbox digitalocean: GET /sizes: HTTP 401 (unauthorized)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "GET /sizes" "$(calls)" "before any create"
assert_fail "the token never reaches a curl argv on a refusal either" grep -qF "$TOKEN" "$ARGV_LOG"

reset_api
write_env DEVBOX_TARGETS=lan1 DEVBOX_TARGET_LAN1=lan1.invalid "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW"
devbox rent up digitalocean
assert_eq 2 "$rc" "devbox rent up digitalocean with no DIGITALOCEAN_TOKEN is refused"
assert_ok "and the refusal names the key" contains "set DIGITALOCEAN_TOKEN in $ENVF" "$out"
assert_eq "" "$(calls)" "with no API call"
write_env "DIGITALOCEAN_TOKEN=$TOKEN" DEVBOX_DIGITALOCEAN_IDLE_SECONDS=28801
devbox rent up digitalocean
assert_eq 2 "$rc" "an idle time over 8 hours is refused"
write_env "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_DIGITALOCEAN_SIZE=c-8,c-16;id"
devbox rent up digitalocean
assert_eq 2 "$rc" "a size list with a word that is not a slug is refused"
assert_ok "and the refusal names the list form" contains "is not a comma-separated list of DigitalOcean size slugs" "$out"
write_env "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_DIGITALOCEAN_REGION=fra 1"
devbox rent up digitalocean
assert_eq 2 "$rc" "a region that is not a slug is refused"
write_env "DIGITALOCEAN_TOKEN=fixture'token"
devbox rent up digitalocean
assert_eq 2 "$rc" "a token with a quote is refused before it reaches a header file"
assert_eq "" "$(calls)" "and no setting refusal reaches an API call"

# ── the removed command ──────────────────────────────────────────────────────
devbox digitalocean up
assert_eq 2 "$rc" "devbox digitalocean is no command"
assert_ok "and the refusal names devbox rent" contains "Run 'devbox rent up digitalocean'" "$out"
assert_fail "and no file of the client is devbox-digitalocean" test -e "$REPO/client/libexec/devbox-digitalocean"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
