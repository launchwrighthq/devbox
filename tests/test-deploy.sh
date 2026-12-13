#!/bin/bash
# deploy.sh driven end to end against a host that does not exist.
#
# A fake ssh, a fake server/install.sh and a fake devbox-image-check sit in front
# of every side effect and RECORD what they were handed, so this file can assert
# the two things that matter about a command which provisions a machine: what it
# did, and what it did NOT do. No connection is opened, no docker runs, and
# nothing is written outside one mktemp -d.
#
# tests/test-deploy-config.sh covers the refusals with an ssh that always fails.
# This file uses an ssh that ANSWERS, which is the harder fixture: a check that
# had moved to after the connection would sail past it here and go on to build.
# So every "nothing reached the host" assertion below is a claim about ordering
# as much as about the refusal itself.
#
# deploy.sh addresses its payloads from beside itself, so the copy under test
# runs out of a fake checkout. render.sh is the real one, because the dry run
# renders for real; the two programs that change a machine are stubs.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
mkdir -p "$T/server/bin" "$T/server/workspace/features" "$TMP/bin"
cp "$REPO/deploy.sh" "$T/deploy.sh"
cp "$REPO/server/workspace/render.sh" "$T/server/workspace/render.sh"
# The real key tool too: deploy.sh builds its build-arg string and the image key with it.
cp "$REPO/server/workspace/image-key.sh" "$T/server/workspace/image-key.sh"
printf 'FROM debian:trixie-slim\nRUN true\n' >"$T/server/workspace/Dockerfile.base"
# Two features, each a fragment and the probe render.sh insists on beside it.
# Named alpha and beta rather than after a real feature, so a change to the
# shipped manifest can never make or break a case here.
for n in alpha beta; do
  printf '# a fragment with no build argument\nRUN true\n' >"$T/server/workspace/features/$n.Dockerfile"
  printf '%s\n' "$n" >"$T/server/workspace/features/$n.probe"
done

SSH_LOG="$TMP/ssh.log"
INSTALL_LOG="$TMP/install.log"
CHECK_LOG="$TMP/check.log"
export SSH_LOG INSTALL_LOG CHECK_LOG

# ── the fake host ────────────────────────────────────────────────────────────
#
# Every argv is recorded before anything else happens, including the ones that
# are answered, because a refusal that arrives after the command was sent is not
# a refusal.
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  # The workspace query. deploy.sh sends the script itself on stdin, so it is
  # drained rather than read: leaving it unread would close the pipe under the
  # writer on a longer script.
  *"bash -s"*)   cat >/dev/null; printf '%s\n' "${FAKE_WS_STATE-}"; exit 0 ;;
  *"mktemp -d"*) printf '/tmp/devbox-build.aB3xY9\n'; exit 0 ;;
  # The label of the image that is there: FAKE_IMAGE_KEY, or none.
  *"docker image inspect"*) printf '%s\n' "${FAKE_IMAGE_KEY-}"; exit 0 ;;
  *"cat >"*)     cat >/dev/null; exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/ssh"

# ── the two programs that change a machine ───────────────────────────────────
#
# install.sh is asked TWICE on a full run and for two different things: once with
# --dry-run, which is how deploy.sh reads back the image name that install.sh's
# own adoption logic resolved, and once for real. Only the second changes
# anything, so the assertions below distinguish them rather than counting calls.
cat >"$T/server/install.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$INSTALL_LOG"
image="${FAKE_IMAGE-devbox-workspace-base:latest}"
source_text="${FAKE_IMAGE_SOURCE-fresh host, nothing to adopt}"
prev=""
for a in "$@"; do
  [ "$prev" = "--workspace-image" ] && { image="$a"; source_text="named by --workspace-image"; }
  prev="$a"
done
case " $* " in
  *" --dry-run "*)
    printf 'dry run: nothing is changed on that host\n'
    printf '    workspace image: %s (%s)\n' "$image" "$source_text"
    printf '    would deploy server/bin/devbox-runner to /usr/local/bin/devbox-runner\n'
    exit 0 ;;
esac
exit "${FAKE_INSTALL_RC-0}"
STUB
cat >"$T/server/bin/devbox-image-check" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$CHECK_LOG"
exit "${FAKE_CHECK_RC-0}"
STUB
chmod +x "$T/server/install.sh" "$T/server/bin/devbox-image-check"

# A FULL sha256. deploy.sh compares ids on both sides and prints the first
# twelve characters, because docker truncates an id to twelve unless it is asked
# not to, and two spellings of one identity compare unequal.
WS_IMAGE_ID="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
CONF="$TMP/deploy.conf"
out=""; err=""; rc=0; ssh_log=""; install_log=""
# The workspace query's answer, in the shape the remote script prints: the tag's
# image id, then one line per ws-* container. Set per case.
WS_STATE='tag none'
# What the stub install.sh reports as the resolved image, set per case for the
# same reason. install.sh adopts an image by its ID when the host's one image
# carries no tag, so an ID has to be a value these cases can make it return.
FAKE_RESOLVED_IMAGE="devbox-workspace-base:latest"
conf() { printf '%s\n' "$@" >"$CONF"; }
deploy() {
  : >"$SSH_LOG"; : >"$INSTALL_LOG"; : >"$CHECK_LOG"
  out="$(env PATH="$TMP/bin:$PATH" FAKE_WS_STATE="$WS_STATE" \
    FAKE_IMAGE="$FAKE_RESOLVED_IMAGE" \
    FAKE_IMAGE_SOURCE="adopted from ws-other on box" \
    bash "$T/deploy.sh" --config "$CONF" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  ssh_log="$(cat "$SSH_LOG")"
  install_log="$(cat "$INSTALL_LOG")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
has_line() { grep -qxF -- "$1" <<<"$2"; }
# The three recorders, empty. A refusal that reached any of them is a refusal
# that arrived after deploy.sh had started talking to a machine.
nothing_reached_the_host() {
  [ ! -s "$SSH_LOG" ] && [ ! -s "$INSTALL_LOG" ] && [ ! -s "$CHECK_LOG" ]
}
# install.sh asked to do something other than report. Its --dry-run is
# read-only: it is where the resolved image name comes from.
install_would_provision() { grep -v -- '--dry-run' "$INSTALL_LOG" | grep -q .; }

# ── a dry run changes nothing ────────────────────────────────────────────────
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha beta"'
WS_STATE='tag none'
deploy --dry-run
assert_eq "0" "$rc" "a dry run against a reachable host exits 0"
assert_fail "no docker build reached the host" contains "docker build" "$ssh_log"
assert_fail "nothing was shipped to it either: no build directory was made" \
  contains "mktemp -d" "$ssh_log"
assert_fail "server/install.sh was never asked to provision" install_would_provision
assert_ok "though it WAS asked for its dry run, which is where the image name comes from" \
  test -s "$INSTALL_LOG"
assert_eq "" "$(cat "$CHECK_LOG")" "and devbox-image-check never ran, because no image was built"
assert_ok "the dry run says so in as many words" contains "nothing on box was changed" "$out"
assert_ok "it names the apparmor step it would run" \
  contains "would install apparmor when the kernel has AppArmor on and apparmor_parser is missing" "$out"
assert_fail "and sends it nowhere" contains "apparmor" "$ssh_log"

# ── a dry run prints the resolved image and where the name came from ─────────
#
# The name is not resolved here at all: it is read back out of server/install.sh's
# own dry run, because two copies of that adoption logic is the failure this
# project exists to stop repeating. So the source string has to survive the trip
# through the parse, or an operator cannot tell an adopted name from a default.
# Matched as a WHOLE LINE, at deploy.sh's own indent. The install.sh dry run it
# parsed is also relayed into this output, indented further, so a `contains`
# would keep reporting green over a deploy.sh that had stopped carrying the
# image and the source through its own parse at all.
assert_ok "the step that resolves the image prints what it settled on, and where the name came from" \
  has_line "    devbox-workspace-base:latest (adopted from ws-other on box)" "$out"
assert_ok "and the dry run's closing summary repeats both" \
  has_line "    workspace image: devbox-workspace-base:latest (adopted from ws-other on box)" "$out"
assert_ok "and the build it would have run, with the tag it would have applied" \
  contains "would run: docker build -t 'devbox-workspace-base:latest'" "$out"
assert_ok "and what the image would carry" contains "the image would carry: alpha beta" "$out"

# ── the config is refused before anything is contacted ───────────────────────
conf '# a config that names no machine'
deploy --dry-run
assert_eq "2" "$rc" "a config with no DEVBOX_DEPLOY_HOST exits 2"
assert_ok "the missing key is named" contains "sets no DEVBOX_DEPLOY_HOST" "$err"
assert_ok "and nothing was contacted" nothing_reached_the_host

: >"$SSH_LOG"; : >"$INSTALL_LOG"; : >"$CHECK_LOG"
out="$(env PATH="$TMP/bin:$PATH" bash "$T/deploy.sh" --config "$TMP/no-such-file" --dry-run 2>"$TMP/err")"
rc=$?
err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "a config file that cannot be read exits 2"
assert_ok "the unreadable file is named" contains "cannot read config file" "$err"
assert_ok "and nothing was contacted" nothing_reached_the_host

conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha gamma"'
deploy --dry-run
assert_eq "2" "$rc" "an unknown feature exits 2"
assert_ok "the unknown feature is named" contains "unknown feature 'gamma'" "$err"
assert_ok "and it is refused before the host is contacted at all" nothing_reached_the_host

# ── a value that would reach a remote root shell ─────────────────────────────
#
# The host goes into ssh's own argv, the image into `docker build -t` and a
# feature name into the argv of devbox-image-check, all of them on a machine
# where the commands run as root. Each is checked before it leaves this laptop,
# and the recorders are what prove "before".
conf "DEVBOX_DEPLOY_HOST='box;id'"
deploy --dry-run
assert_eq "2" "$rc" "a host name holding a shell metacharacter exits 2"
assert_ok "the refusal names the key and the value" \
  contains "refusing DEVBOX_DEPLOY_HOST 'box;id'" "$err"
assert_ok "and it never became an ssh destination" nothing_reached_the_host

conf 'DEVBOX_DEPLOY_HOST=box' "DEVBOX_WORKSPACE_IMAGE='img;id'"
deploy --dry-run
assert_eq "2" "$rc" "an image name holding a shell metacharacter exits 2"
assert_ok "the refusal names the key and the value" \
  contains "refusing DEVBOX_WORKSPACE_IMAGE 'img;id'" "$err"
assert_ok "and it never reached a docker build" nothing_reached_the_host

conf 'DEVBOX_DEPLOY_HOST=box' "DEVBOX_FEATURES='alpha;id'"
deploy --dry-run
assert_eq "2" "$rc" "a feature name holding a shell metacharacter exits 2"
# The exit code alone proves nothing for this one. `alpha;id` is also a name no
# fragment carries, so a deploy.sh with its character check deleted exits 2
# anyway, as "unknown feature". The refusal has to be about the NAME, because a
# feature name that a config file can spell freely is what becomes a path and
# then an argv on the remote root shell.
assert_ok "the refusal is about the name, not about a fragment that is missing" \
  contains "refusing a DEVBOX_FEATURES name 'alpha;id'" "$err"
assert_ok "and it never reached the host either" nothing_reached_the_host

# ── the config is sourced in a subshell ──────────────────────────────────────
#
# The file is plain KEY=value shell an operator wrote, and only DEVBOX_ keys come
# back out of that subshell. ASSUME_YES and DRY_RUN are
# the two variables a stray line must never reach: one decides the single
# destructive step, the other decides whether any step runs. A config that
# switched either off by accident is not a config anybody would suspect.
WS_STATE="tag $WS_IMAGE_ID
ws /ws-live-one $WS_IMAGE_ID"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'ASSUME_YES=1'
deploy
assert_eq "4" "$rc" "a config setting ASSUME_YES=1 does not switch off the --yes guard"
assert_fail "and no build ran on the strength of it" contains "docker build" "$ssh_log"

conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DRY_RUN=1'
deploy
assert_eq "4" "$rc" "a config setting DRY_RUN=1 does not turn a real run into a plan that exits 0"

WS_STATE='tag none'
conf 'DEVBOX_DEPLOY_HOST=box' 'IMAGE=an-image-nobody-asked-for'
deploy --dry-run
assert_ok "a config setting IMAGE does not replace the name deploy.sh resolved" \
  contains "devbox-workspace-base:latest" "$out"
assert_fail "and the stray value is nowhere in the plan" \
  contains "an-image-nobody-asked-for" "$out"

# ── replacing an image a live workspace was created from ─────────────────────
#
# A rebuild breaks nothing at the moment it happens: each workspace keeps the
# image it was created FROM. What it does instead is silent. The tag moves, every
# existing workspace goes on running an older image, and `devbox verify` reports
# green out of it with nobody told. That is the one destructive thing this
# command can do, so it is the one step that needs --yes.
WS_STATE="tag $WS_IMAGE_ID
ws /ws-live-one $WS_IMAGE_ID"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
deploy
assert_eq "4" "$rc" "replacing an image a running workspace was created from exits non-zero without --yes"
assert_ok "the plan is printed anyway: a refusal that names --yes without showing what it would do is not a plan" \
  contains "would run: docker build" "$out"
assert_ok "the workspace is named rather than counted" contains "ws-live-one" "$out"
assert_ok "and shown with the id it is actually running" \
  contains "0123456789ab" "$out"
assert_ok "and the refusal names the fix" contains "re-run with --yes" "$err"
assert_fail "no build ran" contains "docker build" "$ssh_log"
assert_fail "and install.sh was never asked to provision" install_would_provision
assert_eq "" "$(cat "$CHECK_LOG")" "and no image was proven, because none was built"

# The same run with --yes, which is what makes every assertion above mean
# something: the recorders DO see a build when one is allowed to happen.
deploy --yes
assert_eq "0" "$rc" "the same run with --yes completes"
assert_ok "the build reaches the host, tagged with the resolved name" \
  contains "docker build -t 'devbox-workspace-base:latest'" "$ssh_log"
# A Debian host with AppArmor on and no apparmor_parser failed its first build
# at the first RUN, and the build runs before install.sh, so deploy.sh sends the
# apparmor line itself, ahead of the build.
aa="$(grep -n -m1 -F 'apt-get install -y -qq apparmor' "$SSH_LOG" | cut -d: -f1)"
db="$(grep -n -m1 -F 'docker build' "$SSH_LOG" | cut -d: -f1)"
assert_ok "the apparmor line reaches the host before the build" test "${aa:-0}" -gt 0 -a "${aa:-0}" -lt "${db:-0}"
assert_ok "install.sh is then asked to provision" install_would_provision
# --workspace-image carries the name THIS run resolved. Without it, adoption on a
# host with no /etc/devbox/config would now see the freshly tagged id AND the id
# a live ws-* container still holds, and refuse the whole provision.
assert_ok "and is handed the name this run resolved, not asked to resolve again" \
  contains "--workspace-image devbox-workspace-base:latest" "$install_log"
assert_ok "the built image is proven before the ready line" test -s "$CHECK_LOG"
assert_ok "and only then is the host called ready" contains "box is ready." "$out"

# The build labels the image with the sha256 of its Dockerfile and build
# arguments, and a deploy whose label matches reuses the image. A deploy that
# changed only the server half rebuilt the image every time, most of the
# deploy's wall clock.
key="$(grep -m1 -oE "label 'devbox\.dockerfile=[0-9a-f]{64}'" "$SSH_LOG" | grep -oE '[0-9a-f]{64}')"
assert_ok "the build labels the image with a sha256 of what built it" test -n "$key"
FAKE_IMAGE_KEY="$key" deploy --yes
assert_eq "0" "$rc" "a deploy whose image carries the same label completes"
assert_fail "and no build reaches the host" contains "docker build" "$ssh_log"
assert_ok "and it says the image is reused" contains "so it is reused" "$out"
assert_ok "the reused image is still proven" test -s "$CHECK_LOG"
assert_ok "and the server half is still provisioned" install_would_provision
FAKE_IMAGE_KEY="$(printf '0%.0s' $(seq 64))" deploy --yes
assert_ok "an image with another label is built again" contains "docker build -t 'devbox-workspace-base:latest'" "$ssh_log"

# A workspace exists, but the tag does not: there is no image to replace, so
# nothing is destroyed and --yes is not asked for.
WS_STATE="tag none
ws /ws-live-one $WS_IMAGE_ID"
deploy
assert_eq "0" "$rc" "a host whose tag does not exist yet needs no --yes: there is no image to replace"
assert_ok "and it builds" contains "docker build" "$ssh_log"

# ── the text contract with the REAL server/install.sh ────────────────────────
#
# Everything above drives deploy.sh against a STUB install.sh, so every
# assertion about the "    workspace image: " line has so far been an assertion
# about a stub this file wrote. install.sh could reformat that line, deploy.sh
# would stop finding it, and this suite would stay green over a deploy that
# refuses to guess a name and exits 1.
#
# So the real program is run here, far enough to emit the line, and the line is
# parsed with deploy.sh's own expression. --dry-run is the same read-only path
# deploy.sh itself uses to read the name back: it resolves the image and stops,
# and only that lookup talks to the host, which is the fake ssh above.
real_out="$(env PATH="$TMP/bin:$PATH" FAKE_WS_STATE='tag none' \
  bash "$REPO/server/install.sh" --dry-run --workspace-image devbox-workspace-base:latest box 2>&1)"
real_rc=$?
assert_eq "0" "$real_rc" "the real server/install.sh --dry-run completes against the fake host"

# Byte for byte what deploy.sh runs, and asserted below to still be what
# deploy.sh runs. Copying the expression is what makes the parse real; the grep
# is what stops the copy from drifting away from the original.
real_line="$(printf '%s\n' "$real_out" | sed -n 's/^    workspace image: //p' | head -1)"
assert_ok "deploy.sh still parses that line with the expression this case copies" \
  grep -qF "sed -n 's/^    workspace image: //p'" "$REPO/deploy.sh"
assert_ok "and the real install.sh still prints a line that expression matches" \
  test -n "$real_line"
assert_eq "devbox-workspace-base:latest (from --workspace-image)" "$real_line" \
  "the real line carries the image and its source in the shape deploy.sh splits on"
# deploy.sh's own split of that line, applied here for the same reason.
assert_eq "devbox-workspace-base:latest" "${real_line%% (*}" \
  "so deploy.sh reads back the image name it asked install.sh to settle"
assert_eq "from --workspace-image" "$(x="${real_line#* (}"; printf '%s' "${x%)}")" \
  "and the source string, which is what tells an adopted name from a default"

# The other path through the same line: no --workspace-image, so install.sh
# resolves the name itself. The source string differs, and deploy.sh has to
# carry whichever one it is given.
real_out="$(env PATH="$TMP/bin:$PATH" FAKE_WS_STATE='tag none' \
  bash "$REPO/server/install.sh" --dry-run box 2>&1)"
real_line="$(printf '%s\n' "$real_out" | sed -n 's/^    workspace image: //p' | head -1)"
assert_eq "devbox-workspace-base:latest (fresh host, nothing to adopt)" "$real_line" \
  "a host with nothing to adopt reports the neutral default and says where it came from"


# ── the six runs a shipped deploy.sh got wrong ───────────────────────────────
#
# One case per finding of a review. They sit together because they
# share one fixture: a feature that REQUIRES a pin, which no case above needs.
# The remote workspace query prints three fixed lines before the ws-* ones, so
# every WS_STATE below carries all three: the tag's id, the tags that id holds,
# and the image name /etc/devbox/config records.
cat >"$T/server/workspace/features/pinned.Dockerfile" <<'FRAGMENT'
ARG DEVBOX_PINNED_VERSION
RUN test -n "${DEVBOX_PINNED_VERSION}"
FRAGMENT
printf 'true\n' >"$T/server/workspace/features/pinned.probe"

# A build argument is filled from the CONFIG and from nothing else. An exported
# DEVBOX_DOCKER_VERSION in the deploying operator's own shell used to fill a pin
# the config never set, so one config file produced two different images on two
# laptops and the pin proved nothing about either.
WS_STATE='tag none
tags
recorded'
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="pinned"'
export DEVBOX_PINNED_VERSION=9.9.9-only-in-this-shell
deploy --dry-run
assert_eq "2" "$rc" "a pin only the operator's shell holds does not fill a required build argument"
assert_ok "the refusal names the feature, the argument and the config file" \
  contains "feature pinned requires the build argument DEVBOX_PINNED_VERSION, and $CONF sets no DEVBOX_PINNED_VERSION" "$err"
assert_ok "and states that this shell is not read" \
  contains "an exported DEVBOX_PINNED_VERSION in this shell is not read" "$err"
assert_ok "and nothing was contacted" nothing_reached_the_host

# The same shell, with the config setting the pin. The config's value is the one
# that reaches the build, which is what makes the refusal above a rule rather
# than a missing feature.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="pinned"' 'DEVBOX_PINNED_VERSION=2:3.4.5-0+deb13u1'
deploy --dry-run
unset DEVBOX_PINNED_VERSION
assert_eq "0" "$rc" "the same run with the pin in the config completes"
assert_ok "the build argument carries the config's value" \
  contains "--build-arg 'DEVBOX_PINNED_VERSION=2:3.4.5-0+deb13u1'" "$out"
assert_fail "and the exported value is nowhere in the plan" \
  contains "9.9.9-only-in-this-shell" "$out"

# A DEVBOX_FEATURES written one name per line, which is how a list with a comment
# per entry is written. `read -ra` stops at the first newline, so the image was
# built without every feature after the first and the deploy reported success
# over it.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="' 'alpha' 'beta' '"'
deploy --dry-run
assert_eq "0" "$rc" "a feature list written across lines is accepted"
assert_ok "every name is kept" contains "features: alpha beta" "$out"
assert_ok "the render is asked for both" contains "the base, then alpha beta" "$out"
assert_ok "and the image is proven against both, on one line" \
  contains "DEVBOX_FEATURES='alpha beta'" "$out"

# The --yes gate keys on what this run CHANGES for the host. It used to key on
# "this tag already exists", so renaming DEVBOX_WORKSPACE_IMAGE to a name the
# host had never seen went through unconfirmed, and that rename moves every
# project on the machine to another image at its next workspace.
WS_STATE='tag none
tags
recorded devbox-workspace-base:latest'
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_WORKSPACE_IMAGE=devbox-workspace-v2:latest' 'DEVBOX_FEATURES="alpha"'
deploy
assert_eq "4" "$rc" "renaming the image the host is recorded to use needs --yes, with no workspace on that host at all"
assert_ok "the refusal names the recorded name and the new one" \
  contains "recorded to use devbox-workspace-base:latest, and this run records devbox-workspace-v2:latest instead" "$err"
assert_ok "the plan is printed anyway" contains "would run: docker build" "$out"
assert_fail "no build ran" contains "docker build" "$ssh_log"
assert_fail "and install.sh was never asked to provision" install_would_provision

deploy --yes
assert_eq "0" "$rc" "the same rename with --yes completes"
assert_ok "and the build reaches the host under the new name" \
  contains "docker build -t 'devbox-workspace-v2:latest'" "$ssh_log"

deploy --dry-run
assert_eq "0" "$rc" "a dry run of that rename still exits 0, because an operator previews a rename this way"
assert_ok "and it says what --yes would be for" contains "would need --yes" "$out"

# The ordinary rebuild: the recorded name is the name this run resolves, and the
# one workspace there runs an image older than the tag. Nothing changes for the
# host, so --yes is not asked for. A guard an operator passes every time guards
# nothing.
WS_STATE="tag $WS_IMAGE_ID
tags devbox-workspace-base:latest
recorded devbox-workspace-base:latest
ws /ws-live-one sha256:99999999999999999999999999999999999999999999999999999999999999999"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
deploy
assert_eq "0" "$rc" "a rebuild that changes neither the recorded name nor a live workspace's image needs no --yes"
assert_ok "and it builds" contains "docker build" "$ssh_log"

# install.sh adopts an image by its ID when the host's one image carries no tag,
# which is what keeps that host on the image it already runs. A digest is NOT a
# tag: `docker build -t sha256:<64 hex>` fails on "invalid reference format", so
# the very host that branch protects was a host deploy.sh could not deploy to.
FAKE_RESOLVED_IMAGE="$WS_IMAGE_ID"
WS_STATE="tag $WS_IMAGE_ID
tags
recorded"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
deploy
assert_eq "2" "$rc" "an adopted image ID that carries no tag is a refusal, not a build that fails on the host"
assert_ok "the refusal says there is no name to tag" contains "no name to tag" "$err"
assert_ok "and names the key that settles it" contains "set DEVBOX_WORKSPACE_IMAGE in $CONF" "$err"
assert_fail "no build ran" contains "docker build" "$ssh_log"
assert_fail "and install.sh was never asked to provision" install_would_provision

# The same ID on a host that has since tagged it. <none>:<none> is what docker
# prints for an untagged repository, and docker build refuses that name in its
# turn, so it is skipped rather than used.
WS_STATE="tag $WS_IMAGE_ID
tags <none>:<none> devbox-workspace-base:latest
recorded"
deploy
assert_eq "0" "$rc" "the same ID with a real tag on it builds under that tag"
assert_ok "the build uses the tag" \
  contains "docker build -t 'devbox-workspace-base:latest'" "$ssh_log"
assert_fail "and no digest ever reached docker build -t" \
  contains "docker build -t 'sha256:" "$ssh_log"
assert_fail "nor did the placeholder docker prints for an untagged repository" \
  contains "<none>" "$ssh_log"
FAKE_RESOLVED_IMAGE="devbox-workspace-base:latest"

# The config is sourced ONCE. A second pass over the file read the build
# arguments back, so a config holding a side effect, a log line or a lock,
# performed it twice per deploy.
: >"$TMP/sourced.count"
WS_STATE='tag none
tags
recorded'
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="pinned"' \
  'DEVBOX_PINNED_VERSION=2:3.4.5-0+deb13u1' "printf 'x\n' >>'$TMP/sourced.count'"
deploy --dry-run
assert_eq "0" "$rc" "a config that has a side effect in it still deploys"
assert_ok "and the pin still arrives" \
  contains "--build-arg 'DEVBOX_PINNED_VERSION=2:3.4.5-0+deb13u1'" "$out"
assert_eq "1" "$(wc -l <"$TMP/sourced.count" | tr -d ' ')" \
  "and the side effect ran once, because the file is read once"

# The two pool keys are checked, printed back and PASSED to server/install.sh,
# which records them in the file devbox-pool sources. They reached no machine at
# all until this round, and the run said so; a key that is checked and printed
# reads as a key that took effect, so the run has to say which it is either way.
# These assertions are what stop that note going stale in the other direction.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_TOTAL_TOKENS=16' 'DEVBOX_MAX_JOBS=4'
deploy --dry-run
assert_eq "0" "$rc" "the pool keys are accepted"
assert_ok "the run reports the pair" contains "DEVBOX_TOTAL_TOKENS=16 DEVBOX_MAX_JOBS=4" "$out"
assert_ok "and names the file that makes them effective" \
  contains "records both in /etc/devbox/config" "$out"
assert_fail "the old note, which said the pair applied nowhere, is gone" \
  contains "applied nowhere" "$out"
# The plan is the run: install.sh is where both values land, so the dry run that
# prints the plan carries them exactly as the provisioning call does.
assert_ok "both reach server/install.sh" contains "--total-tokens 16 --max-jobs 4" "$install_log"
# The keys travel as install.sh's arguments, never in a command deploy.sh sends
# to the host itself. This is the same claim about ordering the cases above make:
# the only thing deploy.sh asks the machine directly is what it has.
assert_fail "and deploy.sh sends neither name to the host on its own" contains "DEVBOX_MAX_JOBS" "$ssh_log"


# ── the firewall key is named in the plan, never dropped ─────────────────────
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_FIREWALL=1'
deploy --dry-run
assert_eq "0" "$rc" "a config with DEVBOX_FIREWALL=1 deploys"
assert_ok "the plan says deploy.sh does not install the firewall, and who does" \
  contains "firewall: DEVBOX_FIREWALL=1. deploy.sh does not install it: infra/deploy runs infra/bootstrap.sh" "$out"
assert_fail "and the key is no build argument" contains "DEVBOX_FIREWALL=1'" "$out"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
deploy --dry-run
assert_ok "a config without the key says deploy.sh installs no firewall" \
  contains "firewall: not set in" "$out"

# ── the host keys of the late-binding queue travel, or nothing does ──────────
#
# On the pool keys' rule: install.sh records each one in the file its reader
# sources, so each travels on BOTH calls, the dry run whose output is the plan
# and the real one, as the option of its own name.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_HOLD_PREP_SECONDS=600' 'DEVBOX_IDLE_CPUS=2' \
  'DEVBOX_CPU_LIMIT=0' 'DEVBOX_MEMORY_HEADROOM=10g' 'DEVBOX_WORKSPACE_MEMORY_HIGH=14g' \
  'DEVBOX_HEALTH_SWAP_MAX_PCT=60' 'DEVBOX_HEALTH_DISK_MAX_PCT=97' 'DEVBOX_SWAP_SIZE=0'
deploy --dry-run
assert_eq "0" "$rc" "every host key is accepted"
host_opts="--hold-prep-seconds 600 --idle-cpus 2 --cpu-limit 0 --memory-headroom 10g --workspace-memory-high 14g --health-swap-max-pct 60 --health-disk-max-pct 97 --swap-size 0"
assert_ok "and each reaches the dry run of server/install.sh" contains "$host_opts" "$install_log"
assert_ok "and the plan's would-run line" contains "$host_opts box" "$out"
assert_ok "the plan names a key it records" contains "host key: DEVBOX_CPU_LIMIT=0, recorded in /etc/devbox/config on box" "$out"
assert_ok "and says a swap size of 0 adds no swap" contains "DEVBOX_SWAP_SIZE=0, so server/install.sh adds no swap on box" "$out"
assert_fail "and deploy.sh sends no key name to the host on its own" contains "DEVBOX_SWAP_SIZE" "$ssh_log"
deploy --yes
assert_eq "0" "$rc" "the full run completes"
assert_ok "the real call carries them too" grep -q -- "$host_opts box$" <<<"$(grep -v -- '--dry-run' <<<"$install_log")"

# The busy wait of the gate-overload spec, D6, where 0 turns it off: 0
# travels, and a value devbox-pool refuses on every command never leaves.
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_ADMIT_BUSY_DELAY=0'
deploy --dry-run
assert_eq "0" "$rc" "DEVBOX_ADMIT_BUSY_DELAY=0 is accepted"
assert_ok "and reaches server/install.sh as --admit-busy-delay 0" contains "--admit-busy-delay 0 box" "$install_log"
conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"' 'DEVBOX_ADMIT_BUSY_DELAY=060'
deploy --dry-run
assert_eq "2" "$rc" "DEVBOX_ADMIT_BUSY_DELAY=060 is refused before the first ssh"

conf 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha"'
deploy --dry-run
assert_fail "a config that sets none passes no host key option" contains "--swap-size" "$install_log"
assert_ok "and says the host keeps what it records" contains "host keys not set in" "$out"
assert_ok "and that swap falls to the 16g install.sh carries" contains "or gets the 16g server/install.sh carries" "$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
