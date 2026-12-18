#!/bin/bash
# The runtime of a rented VM, run in a directory instead of on a VM. VM_ROOT
# moves every path it touches. curl, git, iptables, systemctl, chpasswd, docker
# and apt-get are functions that record what they were asked, and the clone holds
# a bootstrap.sh, an install.sh and a devbox-image-check that record the same.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
command -v jq >/dev/null || { echo 'install jq to test the VM runtime' >&2; exit 1; }
command -v flock >/dev/null || { echo 'install flock to test the VM runtime' >&2; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
VM_ROOT="$TMP/root"
export VM_ROOT
# shellcheck source=server/bin/devbox-vm-runtime
source ../server/bin/devbox-vm-runtime
RENTED_STATE="$VM_ROOT/var/lib/devbox-rented"
CONF="$VM_ROOT/etc/devbox/rented"
TOKEN=fixtureApiToken0123456789
SHA=0123456789abcdef0123456789abcdef01234567
OTHER_SHA=fedcba9876543210fedcba9876543210fedcba98
DIGEST=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
IMAGE="ghcr.io/launchwrighthq/devbox-workspace@$DIGEST"
EVENTS="$TMP/events"
LOCK="$RENTED_STATE/activity.lock"
export EVENTS LOCK
HZ_API=https://api.hetzner.cloud/v1
DO_API=https://api.digitalocean.com/v2

NOW=100
date() { printf '%s\n' "$NOW"; }
# No wait in a test: the metadata retries and the delete retries go at once.
sleep() { [ -z "${SLEEP_EXITS:-}" ] || exit 0; }
SCENARIO=normal
curl() {
  printf '%s\n' "$*" >> "$TMP/argv"
  local destination=/dev/stdout method=GET url=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --output) destination=$2; shift 2 ;;
      --request) method=$2; shift 2 ;;
      --header) [ "${2#@}" = "$2" ] || cat "${2#@}" >> "$TMP/headers"; shift 2 ;;
      --write-out|--connect-timeout|--max-time) shift 2 ;;
      -*) shift ;;
      *) url=$1; shift ;;
    esac
  done
  case "$url" in
    http://169.254.169.254/*) printf 'metadata %s\n' "$url" >> "$EVENTS"; printf '4242'; return 0 ;;
  esac
  printf 'api %s %s\n' "$method" "$url" >> "$EVENTS"
  if [ "$method" = DELETE ]; then : > "$destination"; touch "$TMP/deleted"; printf 204; return 0; fi
  local owner; owner=$(cat "$CONF/owner")
  case "$SCENARIO" in
    api-error) printf '{"error":{"code":"unauthorized"}}' > "$destination"; printf 401; return 0 ;;
    wrong) jq -nc '{server: {id: 4242, name: "someone-else", labels: {devbox: "rented"}}}' > "$destination" ;;
    do-untagged) jq -nc --arg name "$owner" '{droplet: {id: 4242, name: $name, tags: ["devbox-owner:x"]}}' > "$destination" ;;
    *)
      case "$url" in
        "$DO_API"/*) jq -nc --arg name "$owner" '{droplet: {id: 4242, name: $name, tags: ["devbox:rented", "devbox-owner:x"]}}' > "$destination" ;;
        *) jq -nc --arg name "$owner" '{server: {id: 4242, name: $name, labels: {devbox: "rented"}}}' > "$destination" ;;
      esac ;;
  esac
  printf 200
}
IPTABLES_FAIL=""
iptables() {
  printf 'iptables %s\n' "$*" >> "$EVENTS"
  [ -z "$IPTABLES_FAIL" ] || return 1
  case "$*" in
    *" -L DOCKER-USER"*) [ -e "$TMP/chain" ] ;;
    *" -N DOCKER-USER"*) touch "$TMP/chain" ;;
    *" -C DOCKER-USER"*) [ -e "$TMP/rule" ] ;;
    *" -I DOCKER-USER"*) touch "$TMP/rule" ;;
  esac
}
systemctl() { printf 'systemctl %s\n' "$*" >> "$EVENTS"; }
apt-get() { printf 'apt-get %s\n' "$*" >> "$EVENTS"; }
# The idle watcher's own check, run while the install holds the activity lock,
# with the clock far past the idle time. It must not delete.
watcher_during_install() {
  ( NOW=$((NOW + 1000)); rented_idle_check ) >/dev/null 2>&1
  [ ! -e "$TMP/deleted" ] || printf 'deleted during %s\n' "$1" >> "$EVENTS"
}
chpasswd() {
  printf 'chpasswd\n' >> "$EVENTS"; cat > "$TMP/chpasswd.in"
  watcher_during_install chpasswd
}
docker() {
  printf 'docker %s\n' "$*" >> "$EVENTS"
  [ "$1" != pull ] || watcher_during_install 'docker pull'
  [ "${STEP_FAIL:-}" != pull ]
}

# The fake clone: each program records its argv, the pins in its environment, and
# whether an exclusive lock on activity.lock, the watcher's lock, was refused.
GIT_SHA="$SHA"
CLONE_FAIL=""
make_clone() {
  local dir="$1" name
  mkdir -p "$dir/infra" "$dir/server/bin" "$dir/server/workspace"
  for name in infra/bootstrap.sh server/install.sh server/bin/devbox-image-check; do
    cat >"$dir/$name" <<'FAKE'
#!/bin/bash
name="${0##*/}"
held=free
flock -n -x "$LOCK" true || held=held
printf '%s %s lock=%s pin=%s\n' "$name" "$*" "$held" "${DEVBOX_FFMPEG_VERSION-unset}" >> "$EVENTS"
[ "${STEP_FAIL:-}" != "$name" ]
FAKE
    chmod +x "$dir/$name"
  done
  printf '# the features of the release image\nnode python\ndocker\n' >"$dir/server/workspace/release.features"
  printf '# public pins\nDEVBOX_FFMPEG_VERSION=7.1\n\nDEVBOX_PROMTOOL_SHA256=abc123\n' >"$dir/server/workspace/release.args"
}
git() {
  printf 'git %s\n' "$*" >> "$EVENTS"
  case "$1" in
    clone)
      [ ! -e "$VM_ROOT/var/lib/cloud/instance/user-data.txt" ] || printf 'git: the user data was still there\n' >> "$EVENTS"
      [ -z "$CLONE_FAIL" ] || return 128
      make_clone "${*: -1}" ;;
    -C) printf '%s\n' "$GIT_SHA" ;;
  esac
}

reset_server() {
  local provider="${1:-hetzner}" f
  rm -rf "$VM_ROOT" "$TMP/chain" "$TMP/rule" "$TMP/deleted" "$TMP/argv" "$TMP/headers" "$TMP/chpasswd.in"
  : > "$EVENTS"
  unset STEP_FAIL
  GIT_SHA="$SHA" CLONE_FAIL="" SCENARIO=normal NOW=100
  mkdir -p "$CONF" "$VM_ROOT/etc/systemd/system" "$VM_ROOT/run/cloud-init" \
    "$VM_ROOT/var/lib/cloud/instances/i-1/sem" "$VM_ROOT/var/lib/cloud/instances/i-1/scripts"
  ln -s instances/i-1 "$VM_ROOT/var/lib/cloud/instance"
  printf '%s\n' "$provider" > "$CONF/provider"
  printf '%s' "$TOKEN" > "$CONF/token"
  printf 'devbox-gate:fixture-rental-password\n' > "$CONF/gate-password"
  printf 'devbox-hz-laptop-0123456789-0123456789abcdef\n' > "$CONF/owner"
  printf '60\n' > "$CONF/idle-seconds"
  printf 'v4.11.0 %s %s\n' "$SHA" "$IMAGE" > "$CONF/release-line"
  for f in user-data.txt user-data.txt.i cloud-config.txt obj.pkl; do
    printf 'content %s and fixture-rental-password\n' "$TOKEN" > "$VM_ROOT/var/lib/cloud/instance/$f"
  done
  printf 'userdata %s\n' "$TOKEN" > "$VM_ROOT/run/cloud-init/instance-data-sensitive.json"
  printf 'a stray copy of %s\n' "$TOKEN" > "$VM_ROOT/var/lib/cloud/instances/i-1/sem/stray"
  printf 'only the password fixture-rental-password\n' > "$VM_ROOT/var/lib/cloud/instances/i-1/sem/other"
  printf 'runcmd\n' > "$VM_ROOT/var/lib/cloud/instances/i-1/scripts/runcmd"
  # The host key cloud-init wrote from ssh_keys, and a copy of it that cloud-init
  # kept as JSON, with its lines joined by a literal \n.
  mkdir -p "$VM_ROOT/etc/ssh"
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfixtureHostKeyLineOne0123456789\nfixtureHostKeyLineTwo0123456789\n-----END OPENSSH PRIVATE KEY-----\n' >"$VM_ROOT/etc/ssh/ssh_host_ed25519_key"  # a fake fixture, no key: gitleaks:allow publish-audit: allow
  printf '{"ed25519_private": "-----BEGIN OPENSSH PRIVATE KEY-----\\nfixtureHostKeyLineOne0123456789\\nfixtureHostKeyLineTwo0123456789\\n"}\n' >"$VM_ROOT/var/lib/cloud/instances/i-1/sem/hostkey-copy"  # a fake fixture, no key: gitleaks:allow publish-audit: allow
  printf 'a note that names -----BEGIN OPENSSH PRIVATE KEY----- and no key\n' > "$VM_ROOT/var/lib/cloud/instances/i-1/scripts/note"  # a fake fixture, no key: gitleaks:allow publish-audit: allow
}

# The boot's steps as they reached the fakes, one word each, in order.
boot_order() {
  sed -nE \
    -e 's/^metadata .*/id/p' \
    -e 's/^systemctl enable --now devbox-rented-idle.service$/watcher/p' \
    -e 's/^iptables -w -I DOCKER-USER .*/block/p' \
    -e 's/^git clone .*/clone/p' \
    -e 's/^git -C .*/sha/p' \
    -e 's/^bootstrap.sh .*/bootstrap/p' \
    -e 's/^docker pull .*/pull/p' \
    -e 's/^install.sh .*/install/p' \
    -e 's/^devbox-image-check .*/image-check/p' \
    -e 's/^chpasswd$/chpasswd/p' \
    "$EVENTS" | tr '\n' ' '
}

# ── boot, the whole order ────────────────────────────────────────────────────
reset_server
assert_ok 'boot completes' vm_boot
assert_eq 'id watcher block clone sha bootstrap pull install image-check chpasswd ' "$(boot_order)" \
  'the id, the watcher, the block, the clone and its sha, bootstrap, the pull, the install, the image check, then the gate password'
assert_eq 4242 "$(cat "$RENTED_STATE/server-id")" 'the server id comes from the metadata service'
assert_ok "Hetzner's metadata path gives it" grep -qx 'metadata http://169.254.169.254/hetzner/v1/metadata/instance-id' "$EVENTS"
assert_eq hetzner "$(cat "$RENTED_STATE/provider")" 'the watcher finds the provider in the state directory'
assert_eq 60 "$(cat "$RENTED_STATE/idle-seconds")" 'the idle time comes from the user data'
assert_eq "Authorization: Bearer $TOKEN" "$(cat "$RENTED_STATE/headers")" 'the token sits in a header file'
assert_eq 700 "$(stat -c %a "$RENTED_STATE")" 'which only root can read'
assert_eq "v4.11.0 $SHA $IMAGE" "$(cat "$CONF/release")" 'the release line is copied to /etc/devbox/rented/release'
assert_ok 'the clone is the pinned tag, one commit deep, of the public repository' \
  grep -qx "git clone --quiet --depth 1 --branch v4.11.0 -c advice.detachedHead=false https://github.com/launchwrighthq/devbox.git $VM_ROOT/opt/devbox" "$EVENTS"
assert_fail "cloud-init's copies of the user data are gone before the clone" grep -q 'user data was still there' "$EVENTS"
assert_ok 'bootstrap runs with the firewall on port 22' grep -q '^bootstrap.sh --firewall=1 --ssh-port=22 ' "$EVENTS"
assert_ok 'the pull is by digest' grep -qx "docker pull --quiet $IMAGE" "$EVENTS"
assert_ok 'install.sh runs in local mode with the image digest and the release features' \
  grep -q "^install.sh --local --workspace-image $IMAGE --features node python docker " "$EVENTS"
assert_ok 'with the pins of release.args in its environment' grep -q '^install.sh .* pin=7.1$' "$EVENTS"
assert_ok 'devbox-image-check runs locally on the digest and the features' \
  grep -q "^devbox-image-check --local $IMAGE node python docker " "$EVENTS"
# A probe compares the image with its pin, and a real VM's image check failed on the
# first pinned feature while the pins reached the install alone.
assert_ok 'and with the same pins, which its probes compare against' grep -q '^devbox-image-check .* pin=7.1$' "$EVENTS"
assert_fail 'the pins stay out of the boot shell itself' test -n "${DEVBOX_FFMPEG_VERSION:-}"
assert_eq 0 "$(grep -c 'lock=free' "$EVENTS")" 'bootstrap, the install and the image check each run under the shared activity lock'
assert_eq 3 "$(grep -c 'lock=held' "$EVENTS")" 'all three of them'
assert_fail 'docker is not installed again on a host that has it' grep -q '^apt-get' "$EVENTS"
assert_ok 'the idle watcher runs as a supervised unit' grep -q 'Restart=always' "$VM_ROOT/etc/systemd/system/devbox-rented-idle.service"
assert_ok 'and is enabled and started' grep -q 'systemctl enable --now devbox-rented-idle.service' "$EVENTS"
# A reboot removes the kernel rule, and dockerd restarts the workspaces during
# its own startup, before the watcher's first pass. The block unit runs first.
BLOCK_UNIT="$VM_ROOT/etc/systemd/system/devbox-rented-block.service"
assert_ok 'a block unit runs before docker.service on every boot' grep -qx 'Before=docker.service' "$BLOCK_UNIT"
assert_ok 'and docker.service requires it, so dockerd never starts without the rule' grep -qx 'RequiredBy=docker.service' "$BLOCK_UNIT"
assert_ok 'it runs the runtime with block' grep -qx "ExecStart=/bin/bash $(readlink -f ../server/bin/devbox-vm-runtime) block" "$BLOCK_UNIT"
assert_ok 'and it is enabled' grep -qx 'systemctl enable devbox-rented-block.service' "$EVENTS"
order=$(grep -nE 'enable devbox-rented-block|enable --now' "$EVENTS" | cut -d: -f2 | cut -c1-22 | tr '\n' '|')
assert_eq 'systemctl enable devbo|systemctl enable --now|' "$order" 'the block unit is enabled before the watcher starts'
assert_ok 'workspaces cannot reach the metadata service' grep -q 'iptables -w -I DOCKER-USER 1 -d 169.254.169.254/32 -j DROP' "$EVENTS"
assert_eq 'devbox-gate:fixture-rental-password' "$(cat "$TMP/chpasswd.in")" 'chpasswd sets the gate password from the user data'
assert_fail 'and the password file is removed' test -e "$CONF/gate-password"
for f in user-data.txt user-data.txt.i cloud-config.txt obj.pkl; do
  assert_fail "cloud-init's $f is removed" test -e "$VM_ROOT/var/lib/cloud/instance/$f"
done
assert_fail 'the sensitive instance data is removed' test -e "$VM_ROOT/run/cloud-init/instance-data-sensitive.json"
assert_fail 'another file that holds the token is removed' test -e "$VM_ROOT/var/lib/cloud/instances/i-1/sem/stray"
assert_fail 'and one that holds the gate password' test -e "$VM_ROOT/var/lib/cloud/instances/i-1/sem/other"
assert_ok 'a file that holds neither is kept' test -e "$VM_ROOT/var/lib/cloud/instances/i-1/scripts/runcmd"
assert_fail 'a copy of the private host key, the client pin for this server, is removed' \
  test -e "$VM_ROOT/var/lib/cloud/instances/i-1/sem/hostkey-copy"
assert_ok 'a file that holds only the BEGIN line every key shares is kept' \
  test -e "$VM_ROOT/var/lib/cloud/instances/i-1/scripts/note"
assert_ok 'the host key sshd uses is kept' test -s "$VM_ROOT/etc/ssh/ssh_host_ed25519_key"
assert_ok 'the runtime keeps its own copy of the token' test -s "$CONF/token"
assert_fail 'the token never reached a curl argv' grep -qF "$TOKEN" "$TMP/argv"
assert_fail 'no API call during a boot that succeeded' grep -q '^api' "$EVENTS"

# A second boot clones again and inserts the metadata rule once.
assert_ok 'boot again completes' vm_boot
assert_eq 1 "$(grep -c -- '-I DOCKER-USER' "$EVENTS")" 'and inserts the metadata rule once'

reset_server
printf 'not-a-rental\n' > "$CONF/owner"
assert_fail 'boot refuses an owner name the client does not make' vm_boot
assert_fail 'and sets no gate password' grep -q chpasswd "$EVENTS"
reset_server
printf 'aws\n' > "$CONF/provider"
assert_fail 'boot refuses a provider it has no functions for' vm_boot
assert_fail 'and calls nothing by that word' grep -q '^metadata' "$EVENTS"

# ── an idle time of 1 s does not delete during the install ───────────────────
reset_server
printf '1\n' > "$CONF/idle-seconds"
assert_ok 'boot with an idle time of 1 s completes' vm_boot
assert_fail 'the watcher, past the idle time during the pull and the password, deleted nothing' grep -q '^deleted during' "$EVENTS"
assert_fail 'and asked the API nothing' grep -q '^api' "$EVENTS"
assert_eq 100 "$(cat "$RENTED_STATE/idle-since")" 'the idle clock counts from the end of the install'
NOW=102
assert_ok 'once the install has ended, the same watcher deletes the idle server' rented_idle_check
assert_ok 'with one DELETE' grep -qx "api DELETE $HZ_API/servers/4242" "$EVENTS"

# ── a failed step deletes the server at once ─────────────────────────────────
reset_server
GIT_SHA="$OTHER_SHA"
err=$(vm_boot 2>&1 >/dev/null); rc=$?
assert_fail 'a clone whose HEAD is not the pinned sha is refused' test "$rc" -eq 0
assert_ok 'with one line that names the step and both commits' \
  grep -qF "devbox-vm-runtime: boot step 6 failed: devbox v4.11.0 is commit $OTHER_SHA, but the release line pins $SHA; deleting this server" <<<"$err"
assert_eq "api GET $HZ_API/servers/4242
api DELETE $HZ_API/servers/4242" "$(grep '^api' "$EVENTS")" 'the server confirms itself and asks for its own deletion'
assert_ok 'and refuses new gates from then on' test -e "$RENTED_STATE/deleting"
assert_fail 'nothing of the clone runs' grep -qE '^(bootstrap.sh|install.sh|docker)' "$EVENTS"
assert_fail 'and the gate password stays locked' grep -q chpasswd "$EVENTS"

reset_server
STEP_FAIL=install.sh
export STEP_FAIL
err=$(vm_boot 2>&1 >/dev/null); rc=$?
unset STEP_FAIL
assert_fail 'a failing install fails the boot' test "$rc" -eq 0
assert_ok 'with one line that names step 10' grep -qF 'boot step 10 failed: server/install.sh --local; deleting this server' <<<"$err"
assert_ok 'and the server is deleted at once' grep -qx "api DELETE $HZ_API/servers/4242" "$EVENTS"
assert_fail 'no image check runs' grep -q '^devbox-image-check' "$EVENTS"
assert_fail 'and the gate password stays locked' grep -q chpasswd "$EVENTS"

reset_server
STEP_FAIL=pull
err=$(vm_boot 2>&1 >/dev/null); rc=$?
unset STEP_FAIL
assert_fail 'a failed pull fails the boot' test "$rc" -eq 0
assert_ok 'names step 9' grep -qF "boot step 9 failed: docker pull $IMAGE" <<<"$err"
assert_ok 'and deletes the server' test -e "$TMP/deleted"

reset_server
CLONE_FAIL=1
err=$(vm_boot 2>&1 >/dev/null); rc=$?
assert_fail 'a clone that fails fails the boot' test "$rc" -eq 0
assert_ok 'names step 6' grep -qF 'boot step 6 failed: could not clone devbox v4.11.0' <<<"$err"
assert_ok 'and deletes the server' test -e "$TMP/deleted"

reset_server
printf 'v4.11.0 %s ghcr.io/launchwrighthq/devbox-workspace:4.11.0\n' "$SHA" > "$CONF/release-line"
err=$(vm_boot 2>&1 >/dev/null); rc=$?
assert_fail 'a release line that names a tag and no digest fails the boot' test "$rc" -eq 0
assert_ok 'names step 4' grep -qF 'boot step 4 failed' <<<"$err"
assert_ok 'and deletes the server' test -e "$TMP/deleted"
assert_fail 'before any clone' grep -q '^git' "$EVENTS"

reset_server
IPTABLES_FAIL=1
err=$(vm_boot 2>&1 >/dev/null); rc=$?
IPTABLES_FAIL=""
assert_fail 'a block that fails fails the boot' test "$rc" -eq 0
assert_ok 'names step 3' grep -qF 'boot step 3 failed' <<<"$err"
assert_ok 'and deletes the server' test -e "$TMP/deleted"

reset_server
SCENARIO=wrong
GIT_SHA="$OTHER_SHA"
err=$(vm_boot 2>&1 >/dev/null)
assert_ok 'a failed step whose server the API names otherwise' grep -qF 'does not confirm this server' <<<"$err"
assert_fail 'deletes nothing' grep -q DELETE "$EVENTS"
assert_ok 'and leaves the deletion to the watcher' grep -qF 'the idle watcher deletes this server after 60s' <<<"$err"

# ── DigitalOcean ─────────────────────────────────────────────────────────────
reset_server digitalocean
assert_ok 'a droplet boots' vm_boot
assert_ok "the id comes from DigitalOcean's metadata path" grep -qx 'metadata http://169.254.169.254/metadata/v1/id' "$EVENTS"
assert_eq "Authorization: Bearer $TOKEN" "$(cat "$RENTED_STATE/headers")" 'the token sits in a header file'
: > "$EVENTS"
printf '0\n' > "$RENTED_STATE/idle-since"
assert_ok 'an idle droplet asks for its own deletion' rented_idle_check
assert_eq "api GET $DO_API/droplets/4242
api DELETE $DO_API/droplets/4242" "$(cat "$EVENTS")" 'after the API confirms its name and the devbox:rented tag'
assert_fail 'the token never reached a curl argv' grep -qF "$TOKEN" "$TMP/argv"
reset_server digitalocean
vm_boot >/dev/null 2>&1
: > "$EVENTS"
printf '0\n' > "$RENTED_STATE/idle-since"
SCENARIO=do-untagged
assert_fail 'a droplet without the devbox:rented tag is not deleted' rented_idle_check
assert_fail 'and no DELETE is sent' grep -q DELETE "$EVENTS"
reset_server digitalocean
STEP_FAIL=devbox-image-check
export STEP_FAIL
err=$(vm_boot 2>&1 >/dev/null); rc=$?
unset STEP_FAIL
assert_ok 'a failed image check names step 11' grep -qF 'boot step 11 failed' <<<"$err"
assert_ok 'and deletes the droplet at once' grep -qx "api DELETE $DO_API/droplets/4242" "$EVENTS"

# ── the parts of a step ──────────────────────────────────────────────────────
: > "$EVENTS"
assert_ok 'a tool the image lacks is installed with apt-get' vm_need devbox-absent-tool-0123 iptables
assert_ok 'by its package name' grep -qx 'apt-get install -y -qq iptables' "$EVENTS"
: > "$EVENTS"
assert_ok 'a tool the image has' vm_need iptables iptables
assert_fail 'is not installed again' grep -q apt-get "$EVENTS"
install_line=$(sed -n "s/^DOCKER_REMOTE=//p" ../server/install.sh)
runtime_line=$(sed -n "s/^VM_DOCKER_INSTALL=//p" ../server/bin/devbox-vm-runtime)
assert_ok 'install.sh carries a docker install line' test -n "$install_line"
assert_eq "$install_line" "$runtime_line" "the runtime installs docker with install.sh's own line"
printf 'node\nbad;name\n' > "$TMP/features"
assert_fail 'a feature list with a name that is no feature name is refused' vm_features "$TMP/features"
printf '# nothing\n' > "$TMP/features"
assert_fail 'and so is one with no feature' vm_features "$TMP/features"
printf 'lowercase=1\n' > "$TMP/args"
assert_fail 'a release.args line that is not KEY=value is refused' vm_export_args "$TMP/args"

# ── the watch pass ───────────────────────────────────────────────────────────
reset_server
vm_boot >/dev/null 2>&1
rm -f "$TMP/rule"
assert_ok 'a pass puts back a metadata rule that a firewall reload removed' rented_pass
assert_ok 'with the same insert' test -e "$TMP/rule"

# The watch verb: one pass, then the fake sleep ends the loop.
reset_server
vm_boot >/dev/null 2>&1
: > "$EVENTS"
rm -f "$TMP/rule"
printf '0\n' > "$RENTED_STATE/idle-since"
NOW=1000
( SLEEP_EXITS=1; vm_main watch ) >/dev/null 2>&1
assert_ok 'watch restores the metadata rule on its pass' test -e "$TMP/rule"
assert_eq "api GET $HZ_API/servers/4242
api DELETE $HZ_API/servers/4242" "$(grep '^api' "$EVENTS")" 'and deletes an idle server after the API confirms it'
rm -f "$RENTED_STATE/provider"
assert_fail 'watch refuses to run before boot wrote the provider' vm_main watch

# ── block, the unit's action after a reboot ──────────────────────────────────
reset_server
assert_ok 'block inserts the rule on a fresh kernel' vm_main block
assert_ok 'and makes the chain dockerd has not made yet' grep -q 'iptables -w -N DOCKER-USER' "$EVENTS"
assert_ok 'with the DROP for the metadata service' grep -q 'iptables -w -I DOCKER-USER 1 -d 169.254.169.254/32 -j DROP' "$EVENTS"
assert_fail 'and touches no other part of the server' grep -qE '^(api|systemctl|chpasswd|metadata|git)' "$EVENTS"
: > "$EVENTS"
assert_ok 'a second block finds the rule' vm_main block
assert_fail 'and inserts no copy' grep -q -- '-I DOCKER-USER' "$EVENTS"
rm -f "$TMP/chain" "$TMP/rule"
IPTABLES_FAIL=1
assert_fail 'a block that fails fails the unit, so docker.service does not start' vm_main block
IPTABLES_FAIL=""
assert_fail 'an unknown verb is refused' vm_main reboot

# ── idle deletion ────────────────────────────────────────────────────────────
reset_server
vm_boot >/dev/null 2>&1
: > "$EVENTS"
printf '50\n' > "$RENTED_STATE/idle-since"
assert_ok 'keeps a server below its idle time' rented_idle_check
assert_fail 'and makes no API call' grep -q '^api' "$EVENTS"
printf '0\n' > "$RENTED_STATE/idle-since"
(
  exec 8>"$RENTED_STATE/activity.lock"
  flock -s 8
  rented_idle_check
)
assert_fail 'a gate that holds the activity lock is never deleted' test -e "$TMP/deleted"
assert_eq 100 "$(cat "$RENTED_STATE/idle-since")" 'and it starts the idle clock again'
NOW=160
assert_ok 'an idle server asks for its own deletion' rented_idle_check
assert_eq "api GET $HZ_API/servers/4242
api DELETE $HZ_API/servers/4242" "$(cat "$EVENTS")" 'after the API confirms its name and label'
assert_ok 'and refuses new gates from then on' test -e "$RENTED_STATE/deleting"
assert_fail 'the token never reached a curl argv' grep -qF "$TOKEN" "$TMP/argv"

reset_server
vm_boot >/dev/null 2>&1
: > "$EVENTS"
printf '0\n' > "$RENTED_STATE/idle-since"
SCENARIO=wrong
assert_fail 'a server the API names otherwise is not deleted' rented_idle_check
assert_fail 'and no DELETE is sent' grep -q DELETE "$EVENTS"
SCENARIO=api-error
assert_fail 'an API error leaves the deletion for the next pass' rented_idle_check
assert_fail 'and sends no DELETE' grep -q DELETE "$EVENTS"
SCENARIO=normal
assert_ok 'the next pass deletes the server' rented_idle_check
assert_ok 'with one DELETE' grep -q "DELETE $HZ_API/servers/4242" "$EVENTS"

# ── the lifetime cap of `devbox rent up --hours` ─────────────────────────────
#
# max-until is an epoch in the user data. From that second the VM deletes
# itself even while a gate holds the activity lock. No file means no cap. The
# cap 5000 lies past the clock of the watcher pass during the install, 1100.
reset_server
assert_ok 'boot with no max-until completes' vm_boot
assert_fail 'and writes no cap for the watcher' test -e "$RENTED_STATE/max-until"
reset_server
printf '5000\n' > "$CONF/max-until"
assert_ok 'boot with a max-until completes' vm_boot
assert_eq 5000 "$(cat "$RENTED_STATE/max-until")" 'and gives the watcher the cap beside idle-seconds'
rm -f "$CONF/max-until"
assert_ok 'a boot again with no max-until completes' vm_boot
assert_fail 'and drops the cap of the earlier boot' test -e "$RENTED_STATE/max-until"
for bad in 'soon' '-1' '0' '1e9' ''; do
  reset_server
  printf '%s\n' "$bad" > "$CONF/max-until"
  assert_fail "boot refuses the max-until '$bad'" vm_boot
  assert_fail 'and sets no gate password' grep -q chpasswd "$EVENTS"
done

reset_server
printf '5000\n' > "$CONF/max-until"
vm_boot >/dev/null 2>&1
: > "$EVENTS"
held_check() (
  exec 8>"$RENTED_STATE/activity.lock"
  flock -s 8
  rented_idle_check
)
NOW=4999
held_check >/dev/null
assert_fail 'a busy server before its max-until is not deleted' test -e "$TMP/deleted"
assert_fail 'and makes no API call' grep -q '^api' "$EVENTS"
NOW=5000
SCENARIO=wrong
out=$(held_check)
assert_fail 'at max-until, a server the API names otherwise is not deleted' test -e "$TMP/deleted"
SCENARIO=normal
out=$(held_check); rc=$?
assert_eq 0 "$rc" 'at max-until, the watcher deletes the server while a gate holds the activity lock'
assert_ok 'with one DELETE' grep -qx "api DELETE $HZ_API/servers/4242" "$EVENTS"
assert_eq '==> rented server lifetime ended (max-until 5000); deleting this host, with or without a gate' "$out" \
  'and one line that says the lifetime ended'
assert_ok 'and refuses new gates from then on' test -e "$RENTED_STATE/deleting"
assert_fail 'the token never reached a curl argv' grep -qF "$TOKEN" "$TMP/argv"
reset_server
printf '5000\n' > "$CONF/max-until"
vm_boot >/dev/null 2>&1
NOW=100
printf '0\n' > "$RENTED_STATE/idle-since"
out=$(rented_idle_check)
assert_ok 'an idle server before its max-until still goes by the idle rule' test -e "$TMP/deleted"
assert_ok 'with the idle line' grep -q 'idle timeout reached' <<<"$out"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
