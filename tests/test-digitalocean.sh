#!/bin/bash
# The rented DigitalOcean target on the laptop: the rented-target core
# (client/libexec/devbox-rented) over the DigitalOcean adapter
# (client/libexec/devbox-provider-digitalocean), reached through the real
# devbox-verify, against a DigitalOcean API and a droplet that do not exist.
#
# A fake curl plays the API from a state directory, and a fake ssh plays the
# droplet's gate account, so a whole run creates a droplet, waits for its
# address and its gate, runs the gate there and deletes the droplet on `devbox
# digitalocean down`. The cases prove what a person cannot see: DIGITALOCEAN_TOKEN
# never reaches an argv or the output, the create carries the devbox tags and the
# release this client was built from, a size refused for capacity passes to the
# next size and every other refusal stops the rental, and a deletion is confirmed
# by a later not-found read.
#
# A rental needs DEVBOX_COMMIT and release.image beside the client's VERSION, so
# the cases run a client tree copied as the export lays it out, with fixture
# values in both. The droplet addresses are in 203.0.113.0/24, the range RFC 5737
# reserves for documentation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The join line of a run granted at once shows only with no quiet time.
export DEVBOX_JOIN_QUIET_SECONDS=0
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

TOKEN=dop_v1_fixtureDigitalOceanToken0123456789
FLEET_PW=fixture-fleet-password-never-in-user-data
API="$TMP/api"
ARGV_LOG="$TMP/argv.log"
SSH_LOG="$TMP/ssh.log"
export API ARGV_LOG SSH_LOG
export FAKE_VERSION="$PROTO $FP"
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/lanes"
export FAKE_LANES="$TMP/lanes"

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
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh" "$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=do-fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' \
  >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
STATE="$CO/.git/devbox-digitalocean"
write_env() { printf '%s\n' "$@" >"$CO/.devbox.env"; }
reset_api() { rm -rf "$API" "$STATE" "$CO/.git/devbox-hetzner"; mkdir -p "$API"; : >"$ARGV_LOG"; : >"$SSH_LOG"; }
devbox() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" DEVBOX_LOCK_WAIT=5 \
    DEVBOX_DIGITALOCEAN_POLL_SECONDS=0 DEVBOX_DIGITALOCEAN_READY_SECONDS=30 \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=0 bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
calls() { cat "$API/calls" 2>/dev/null; }
record() { jq -r "$1" "$STATE/server.json" 2>/dev/null; }
SIZE_READS="GET /sizes
GET /sizes"

# ── names and defaults ───────────────────────────────────────────────────────
(
  # Not followed: the core's own locals would read as this file's variables
  # changed in a subshell, and the subshell is here to keep them apart.
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-rented"
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-provider-digitalocean"
  # shellcheck disable=SC2317  # called by rented_name in the sourced core, which the linter does not follow here
  devbox_machine_label() { printf 'dev-laptop'; }
  # shellcheck disable=SC2317  # called by rented_name in the sourced core, which the linter does not follow here
  devbox_machine_id() { printf '11111111111111111111111111111111'; }
  name="$(digitalocean_name)"
  assert_ok "a droplet name carries the laptop label" test "${name:0:19}" = devbox-do-dev-lapt-
  assert_ok "and passes the ownership check" digitalocean_owner_name "$name"
  assert_ok "and fits a 63-character hostname label" test "${#name}" -le 63
  assert_fail "a Hetzner name is not a droplet name" digitalocean_owner_name devbox-hz-dev-lapt-0123456789-0123456789abcdef
  assert_eq "devbox-owner:dev-lapt-${name:19:10}" "$(digitalocean_owner_tag "$name")" \
    "the owner tag is the laptop label and the machine hash of the name"
  assert_eq "devbox-owner:a_b_-0123456789" "$(digitalocean_owner_tag "devbox-do-a.b+-0123456789-0123456789abcdef")" \
    "a character a DigitalOcean tag cannot hold becomes an underscore"
  assert_eq vm "$(digitalocean_mode)" "the DigitalOcean adapter declares the vm mode"
  unset DEVBOX_DIGITALOCEAN_SIZE DEVBOX_DIGITALOCEAN_REGION DEVBOX_DIGITALOCEAN_IDLE_SECONDS DEVBOX_DIGITALOCEAN_READY_SECONDS
  # shellcheck disable=SC2034  # read by digitalocean_settings in the sourced adapter, which the linter does not follow here
  DIGITALOCEAN_TOKEN="$TOKEN"
  digitalocean_settings
  assert_eq "c-8,c-16 fra1 7200 1200" "$RENTED_TYPES $RENTED_WHERE $RENTED_IDLE $RENTED_READY" \
    "the defaults: c-8 then c-16, in fra1, 7200 s idle, 1200 s to become ready"
  assert_eq 65536 "$(digitalocean_user_data_max)" "DigitalOcean's user-data limit is 64 KiB"
  assert_eq running "$(digitalocean_state '{"droplet":{"status":"active"}}')" "an active droplet runs"
  assert_eq starting "$(digitalocean_state '{"droplet":{"status":"new"}}')" "a new droplet is starting"
  assert_eq other "$(digitalocean_state '{"droplet":{"status":"off"}}')" "an off droplet is neither"
  assert_eq 203.0.113.9 "$(digitalocean_endpoint '{"droplet":{"networks":{"v4":[{"ip_address":"198.51.100.2","type":"private"},{"ip_address":"203.0.113.9","type":"public"}]}}}')" \
    "the endpoint is the public IPv4 address, never the private one"
  printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED" >"$TMP/sub.counts"
)
read -r sub_run sub_failed <"$TMP/sub.counts"
TESTS_RUN=$((TESTS_RUN + sub_run)); TESTS_FAILED=$((TESTS_FAILED + sub_failed))

# ── rule 4: DEVBOX_RENT=digitalocean creates a droplet and runs the gate there ─
reset_api
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_GATE_PASSWORD=$FLEET_PW" DEVBOX_DIGITALOCEAN_IDLE_SECONDS=900
devbox verify
assert_eq 0 "$rc" "DEVBOX_RENT=digitalocean runs the gate on a new droplet"
assert_ok "the rental is named" contains "==> devbox: renting digitalocean: no deployed target can take this gate" "$out"
assert_ok "the gate ran on the droplet's public address" contains "GATE RAN ON 203.0.113.1" "$out"
assert_ok "through the gate transport, as devbox-gate" grep -q 'devbox-gate@203.0.113.1 run ' "$SSH_LOG"
assert_eq "$SIZE_READS
POST /droplets
GET /droplets/3001
GET /droplets/3001" "$(calls)" \
  "the API is asked for each size's disk, for one droplet, then for the droplet until it has an address"
REQ="$API/request-3001.json"
assert_eq "debian-13-x64 c-8 fra1 false" "$(jq -r '[.image, .size, .region, .ipv6] | map(tostring) | join(" ")' "$REQ")" \
  "from DigitalOcean's debian-13-x64 image, with the first size of the default list and the default region"
owner="$(record .name)"; owner="${owner#devbox-do-}"; owner="${owner%-*}"
assert_eq "devbox:rented devbox-owner:$owner" "$(jq -r '.tags | join(" ")' "$REQ")" \
  "with the devbox tag and the owner tag"
assert_eq "c-8" "$(record .serverType)" "the record names the size that was created"
assert_eq "$RELEASE_LINE" "$(record .release)" "and the release the droplet installs"
assert_eq "0.25 USD" "$(record '"\(.hourly) \(.currency)"')" "the record keeps the hourly price of the create answer, in USD"
assert_ok "the run names the release it installs" \
  contains "==> DigitalOcean droplet 3001: c-8 in fra1, installing devbox v$VER, USD 0.25/hour" "$out"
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
assert_eq "$(cat "$STATE/gate-password")" "$(sort -u "$API/passwords")" "ssh logs in with the droplet's own password"
assert_eq "203.0.113.1 $(cut -d' ' -f1,2 "$STATE/hostkey.pub")" "$(cat "$STATE/known_hosts")" \
  "the only key ssh accepts there is the one the client made"
assert_fail "DIGITALOCEAN_TOKEN never reaches a curl argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$TOKEN" "$SSH_LOG"
assert_fail "or the output" contains "$TOKEN" "$out"
assert_ok "it reaches curl in a header file" grep -qF "Bearer $TOKEN" "$API/headers"
assert_fail "the request does not stay on the laptop" test -e "$STATE/request.json"
assert_fail "and neither does the user data" test -e "$STATE/user-data"
assert_fail "a rented droplet is never recorded for affinity" test -e "$CO/.git/devbox/last-target"
assert_eq "3001 203.0.113.1 false" "$(record '[.id, .ip, .deleted // false] | map(tostring) | join(" ")')" "the record names the droplet"

# ── reuse ────────────────────────────────────────────────────────────────────
: >"$API/calls"
devbox verify
assert_eq 0 "$rc" "the next run reuses the droplet"
assert_eq "GET /droplets/3001" "$(calls)" "with one read and no create"
assert_ok "and says so" contains "DigitalOcean droplet 3001 at 203.0.113.1: reused" "$out"
assert_ok "and names why it joined the droplet" contains "the rented DigitalOcean droplet of this checkout" "$out"

# A droplet that deleted itself after its idle time is replaced.
touch "$API/deleted-3001"
: >"$API/calls"
devbox verify
assert_eq 0 "$rc" "a run after the idle deletion creates a new droplet"
assert_ok "and says so" contains "DigitalOcean droplet 3001 deleted itself after its idle time; creating another" "$out"
assert_ok "the gate ran on the new one" contains "GATE RAN ON 203.0.113.2" "$out"

# ── devbox digitalocean status, down, up ─────────────────────────────────────
devbox digitalocean status
assert_eq 0 "$rc" "devbox digitalocean status exits 0"
assert_ok "and names the droplet and its state" contains "DigitalOcean droplet 3002 is running at 203.0.113.2" "$out"
: >"$API/calls"
devbox digitalocean down
assert_eq 0 "$rc" "devbox digitalocean down exits 0"
assert_eq "GET /droplets/3002
DELETE /droplets/3002
GET /droplets/3002" "$(calls)" "an ownership read, the delete, then a not-found read"
assert_eq true "$(record .deleted)" "the record says deleted only after that read"
assert_ok "and the run names the deletion" contains "==> DigitalOcean droplet deleted: 3002" "$out"
assert_fail "and the droplet's gate password is gone from the laptop" test -e "$STATE/gate-password"
devbox digitalocean down
assert_eq 0 "$rc" "a second down has nothing to do"

: >"$SSH_LOG"
devbox digitalocean up
assert_eq 0 "$rc" "devbox digitalocean up creates a droplet"
assert_ok "and runs no gate" contains "the DigitalOcean droplet of this checkout is up; no gate ran" "$out"
assert_fail "no gate verb was sent" grep -q ' run ' "$SSH_LOG"
devbox digitalocean sideways
assert_eq 2 "$rc" "an unknown action is refused"
assert_ok "and the refusal names the provider" contains "devbox digitalocean: use up, status or down" "$out"

# A droplet that does not carry this rental's owner tag is not deleted.
printf '["devbox:rented","devbox-owner:someone-else"]\n' >"$API/tags-3003"
: >"$API/calls"
devbox digitalocean down
assert_eq 1 "$rc" "a droplet without this laptop's owner tag is not deleted"
assert_ok "and the refusal says so" contains "does not carry this rental name and the devbox mark; nothing deleted" "$out"
assert_fail "and no delete is sent" grep -q '^DELETE' "$API/calls"

# ── the size list ────────────────────────────────────────────────────────────
# A 422 whose message names the size as unavailable passes the rental to the
# next size of the list.
reset_api
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=$TOKEN"
printf 'c-8\n' >"$API/unavailable"
devbox verify
assert_eq 0 "$rc" "a size with no capacity passes the rental to the next size"
assert_eq "c-8
c-16" "$(cat "$API/tried")" "the default list is tried in its order"
assert_ok "the move is said in one line" \
  contains "==> DigitalOcean droplet type c-8 has no capacity in fra1 (HTTP 422, the size is unavailable); trying c-16" "$out"
assert_fail "with no error line from the API call" contains "HTTP 422 (unprocessable_entity)" "$out"
assert_eq "c-16 c-16 0.5" "$(jq -r .size "$API/request-3001.json") $(record '"\(.serverType) \(.hourly)"')" \
  "the droplet, the record and its price are the size that was created"
assert_ok "the gate ran on it" contains "GATE RAN ON 203.0.113.1" "$out"
devbox digitalocean down

# Every size refused for capacity: no droplet exists, and the API's answer is 1.
reset_api
printf 'c-8\nc-16\n' >"$API/unavailable"
devbox verify
assert_eq 1 "$rc" "a list whose every size has no capacity fails the run"
assert_ok "and names each size" \
  contains "devbox digitalocean: no type of DEVBOX_DIGITALOCEAN_SIZE could be created in fra1: c-8: no capacity in fra1; c-16: no capacity in fra1" "$out"
assert_eq "true false" "$(record '"\(.deleted) \(.createUncertain)"')" "the record says no droplet exists"

# Any other refusal of a create stops the rental, a 422 among them.
reset_api
printf 'c-8\n' >"$API/unavailable"
touch "$API/refuse-create"
devbox verify
assert_eq 1 "$rc" "a create refused for another reason stops the rental"
assert_ok "and names the API's answer" contains "devbox digitalocean: POST /droplets: HTTP 422 (unprocessable_entity)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "c-8
c-16" "$(cat "$API/tried")" "and tries no size after it"
assert_fail "and the user data does not stay on the laptop" test -e "$STATE/user-data"

# ── refusals, plain and strict ───────────────────────────────────────────────
reset_api
touch "$API/refuse-token"
devbox verify
assert_eq 1 "$rc" "a token the API refuses fails the run"
assert_ok "and names the HTTP status and the error id" contains "devbox digitalocean: GET /sizes: HTTP 401 (unauthorized)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "GET /sizes" "$(calls)" "before any create"
DEVBOX_STRICT=1 devbox verify
assert_eq 65 "$rc" "strict mode: an API failure is devbox's own failure (65)"
assert_fail "the token never reaches a curl argv on a refusal either" grep -qF "$TOKEN" "$ARGV_LOG"

reset_api
write_env DEVBOX_TARGETS=lan1 DEVBOX_TARGET_LAN1=lan1.invalid "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW"
devbox verify --target digitalocean
assert_eq 2 "$rc" "--target digitalocean with no DIGITALOCEAN_TOKEN is refused"
assert_ok "and the refusal names the key" contains "DIGITALOCEAN_TOKEN is missing" "$out"
assert_eq "" "$(calls)" "with no API call"
write_env DEVBOX_RENT=digitalocean
devbox verify
assert_eq 2 "$rc" "DEVBOX_RENT=digitalocean with no token is refused"
assert_ok "and the refusal names the key" contains "DEVBOX_RENT names digitalocean, and DIGITALOCEAN_TOKEN is missing from the file" "$out"
write_env DEVBOX_TARGETS=digitalocean DEVBOX_TARGET_DIGITALOCEAN=203.0.113.7 "DEVBOX_TARGET_DIGITALOCEAN_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW"
devbox verify
assert_eq 2 "$rc" "a deployed target named digitalocean is refused"
assert_ok "and the refusal says why" contains "DEVBOX_TARGETS may not name 'digitalocean'" "$out"
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=$TOKEN" DEVBOX_DIGITALOCEAN_IDLE_SECONDS=28801
devbox verify
assert_eq 2 "$rc" "an idle time over 8 hours is refused"
DEVBOX_STRICT=1 devbox verify
assert_eq 66 "$rc" "strict mode: 66"
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_DIGITALOCEAN_SIZE=c-8,c-16;id"
devbox verify
assert_eq 2 "$rc" "a size list with a word that is not a slug is refused"
assert_ok "and the refusal names the list form" contains "is not a comma-separated list of DigitalOcean size slugs" "$out"
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=$TOKEN" "DEVBOX_DIGITALOCEAN_REGION=fra 1"
devbox verify
assert_eq 2 "$rc" "a region that is not a slug is refused"
write_env DEVBOX_RENT=digitalocean "DIGITALOCEAN_TOKEN=fixture'token"
devbox verify
assert_eq 2 "$rc" "a token with a quote is refused before it reaches a header file"
assert_eq "" "$(calls)" "and no setting refusal reaches an API call"

# ── DEVBOX_RENT order ────────────────────────────────────────────────────────
# Rule 4 rents the first provider of DEVBOX_RENT. The fake answers no Hetzner
# call, so the Hetzner rental fails, and the order is read from the line that
# names the rental and from the API that was asked.
reset_api
write_env DEVBOX_RENT=hetzner,digitalocean "HCLOUD_TOKEN=fixtureHcloudToken0123456789" "DIGITALOCEAN_TOKEN=$TOKEN"
devbox verify
assert_ok "DEVBOX_RENT=hetzner,digitalocean rents hetzner first" contains "==> devbox: renting hetzner: no deployed target can take this gate" "$out"
assert_ok "and asks the Hetzner API" grep -q 'api.hetzner.cloud' "$API/calls"
assert_fail "and never the DigitalOcean API" grep -q '/droplets' "$API/calls"
reset_api
write_env DEVBOX_RENT=digitalocean,hetzner "HCLOUD_TOKEN=fixtureHcloudToken0123456789" "DIGITALOCEAN_TOKEN=$TOKEN"
devbox verify
assert_eq 0 "$rc" "DEVBOX_RENT=digitalocean,hetzner rents a droplet"
assert_ok "and names digitalocean" contains "==> devbox: renting digitalocean: no deployed target can take this gate" "$out"
assert_fail "and never asks the Hetzner API" grep -q 'api.hetzner.cloud' "$API/calls"
devbox digitalocean down
assert_eq 0 "$rc" "and its droplet is deleted"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
