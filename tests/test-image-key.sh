#!/bin/bash
# server/workspace/image-key.sh, the one computation of the devbox.dockerfile
# label.
#
# Every deployed host compares its image's label with the key its next deploy
# computes, and rebuilds on any difference, so the key must stay byte-identical
# to the one deploy.sh computed before the computation moved. OLD_KEY below is
# that computation as deploy.sh held it, kept here as the reference, and two
# literal keys pin its output on a fixture. deploy.sh then runs end to end
# against a fake host, and the label it sends is compared with the reference
# and with the release mode's key for the same features and pins.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
KEYTOOL="$REPO/server/workspace/image-key.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# The computation deploy.sh carried before it called image-key.sh, verbatim but
# for the arrays it read: NAME=VALUE words in, the key out.
OLD_ARG_STR=""
old_arg_str() {
  local kv
  OLD_ARG_STR=""
  for kv in "$@"; do
    [ -n "${kv#*=}" ] || continue
    OLD_ARG_STR="$OLD_ARG_STR --build-arg '${kv%%=*}=${kv#*=}'"
  done
}
old_key() {
  local df="$1"; shift
  old_arg_str "$@"
  { cat "$df"; printf '%s\n' "$OLD_ARG_STR"; } | sha256sum | cut -d' ' -f1
}
new_key() {
  local df="$1"; shift
  if [ "$#" -gt 0 ]; then printf '%s\n' "$@"; fi | bash "$KEYTOOL" key "$df"
}

# ── the key equals the old computation ───────────────────────────────────────
DF="$TMP/Dockerfile"
printf 'FROM debian:trixie-slim\nARG DEVBOX_ALPHA_VERSION\nRUN true\n' >"$DF"
PAIRS=("DEVBOX_ALPHA_VERSION=7:7.1.0+deb13u1" "DEVBOX_EMPTY=" "DEVBOX_BETA_PIN=2.0")
assert_eq "2ac9775b5b3a2ae64de967bf32787fcfd3b971693e8cf05fbee17ee8883b6ed5" "$(old_key "$DF" "${PAIRS[@]}")" \
  "the reference computes the pinned key of the fixture"
assert_eq "2ac9775b5b3a2ae64de967bf32787fcfd3b971693e8cf05fbee17ee8883b6ed5" "$(new_key "$DF" "${PAIRS[@]}")" \
  "image-key.sh key computes the same key, with the empty value left out"
assert_eq "f9e787bf05762e5330b0e0692463b84cd12ce3d375e5996d06db5d1a6d25e042" "$(new_key "$DF")" \
  "and the same key for a build with no argument"
assert_eq "$(old_key "$DF" DEVBOX_X=1 DEVBOX_Y=a/b:c+d~e=f)" "$(new_key "$DF" DEVBOX_X=1 DEVBOX_Y=a/b:c+d~e=f)" \
  "and for a value with every character the build-arg class allows"
old_arg_str "${PAIRS[@]}"
assert_eq "$OLD_ARG_STR" "$(printf '%s\n' "${PAIRS[@]}" | bash "$KEYTOOL" build-args)" \
  "image-key.sh build-args prints the string deploy.sh pasted into its build line"
assert_eq "" "$(: | bash "$KEYTOOL" build-args)" "and nothing for no argument"

rc=0; printf '%s\n' "DEVBOX_X=it's" | bash "$KEYTOOL" key "$DF" >/dev/null 2>"$TMP/err" || rc=$?
assert_eq "2" "$rc" "a value with a quote, which would be shell text on the host, exits 2"
assert_ok "and names the argument" contains "build argument DEVBOX_X" "$(cat "$TMP/err")"
rc=0; printf '%s\n' "DEVBOX_X=-v" | bash "$KEYTOOL" build-args >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "a value with a leading dash exits 2"
rc=0; printf '%s\n' "1BAD=x" | bash "$KEYTOOL" build-args >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "a name that is not a shell name exits 2"
rc=0; printf '%s\n' "DEVBOX_X" | bash "$KEYTOOL" build-args >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "a line with no = exits 2"
rc=0; bash "$KEYTOOL" key "$TMP/none" </dev/null >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "a Dockerfile that does not exist exits 2"
rc=0; bash "$KEYTOOL" frobnicate >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "an unknown mode exits 2"

# ── a fake checkout: deploy.sh and the release mode on one manifest ──────────
T="$TMP/checkout"
WS="$T/server/workspace"
mkdir -p "$T/server/bin" "$WS/features" "$TMP/bin"
cp "$REPO/deploy.sh" "$T/deploy.sh"
cp "$REPO/server/workspace/render.sh" "$REPO/server/workspace/image-key.sh" "$WS/"
printf 'FROM debian:trixie-slim\nRUN true\n' >"$WS/Dockerfile.base"
# alpha requires a pin, beta takes an optional DEVBOX_ one and an optional one a
# deployment config can never fill.
# shellcheck disable=SC2016  # the fragment's own RUN text, which docker's shell expands
printf '# alpha\nARG DEVBOX_ALPHA_VERSION\nRUN test -n "$DEVBOX_ALPHA_VERSION"\n' >"$WS/features/alpha.Dockerfile"
printf '# beta\nARG DEVBOX_BETA_PIN=1.0\nARG BETA_OTHER=x\nRUN true\n' >"$WS/features/beta.Dockerfile"
for n in alpha beta; do printf '%s\n' "$n" >"$WS/features/$n.probe"; done

SSH_LOG="$TMP/ssh.log"
export SSH_LOG
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"bash -s"*)   cat >/dev/null; printf 'tag none\n'; exit 0 ;;
  *"mktemp -d"*) printf '/tmp/devbox-build.aB3xY9\n'; exit 0 ;;
  *"docker image inspect"*) printf '\n'; exit 0 ;;
  *"cat >"*)     cat >/dev/null; exit 0 ;;
esac
exit 0
STUB
cat >"$T/server/install.sh" <<'STUB'
#!/bin/bash
case " $* " in
  *" --dry-run "*)
    printf 'dry run: nothing is changed on that host\n'
    printf '    workspace image: devbox-workspace-base:latest (fresh host, nothing to adopt)\n'
    exit 0 ;;
esac
exit 0
STUB
printf '#!/bin/bash\nexit 0\n' >"$T/server/bin/devbox-image-check"
chmod +x "$TMP/bin/ssh" "$T/server/install.sh" "$T/server/bin/devbox-image-check"

CONF="$TMP/deploy.conf"
printf '%s\n' 'DEVBOX_DEPLOY_HOST=box' 'DEVBOX_FEATURES="alpha beta"' \
  'DEVBOX_ALPHA_VERSION=1.2.3' 'DEVBOX_BETA_PIN=2.0' >"$CONF"
: >"$SSH_LOG"
rc=0
env PATH="$TMP/bin:$PATH" bash "$T/deploy.sh" --config "$CONF" --yes >"$TMP/deploy.out" 2>&1 || rc=$?
assert_eq "0" "$rc" "deploy.sh completes against the fake host"
[ "$rc" = 0 ] || tail -n 5 "$TMP/deploy.out"
label="$(grep -m1 -oE "label 'devbox\.dockerfile=[0-9a-f]{64}'" "$SSH_LOG" | grep -oE '[0-9a-f]{64}')"
assert_ok "deploy.sh labels the build with a key" test -n "$label"
bash "$WS/render.sh" "$WS/features" "$WS/Dockerfile.base" alpha beta >"$TMP/rendered"
assert_eq "$(old_key "$TMP/rendered" DEVBOX_ALPHA_VERSION=1.2.3 DEVBOX_BETA_PIN=2.0)" "$label" \
  "and the label is the key the old computation gives for that Dockerfile and those arguments"
old_arg_str DEVBOX_ALPHA_VERSION=1.2.3 DEVBOX_BETA_PIN=2.0
assert_ok "the build line carries the old build-arg string" \
  grep -qF "docker build -t 'devbox-workspace-base:latest' --label 'devbox.dockerfile=$label'$OLD_ARG_STR -f" "$SSH_LOG"

rm -f "$WS/image-key.sh"
rc=0
env PATH="$TMP/bin:$PATH" bash "$T/deploy.sh" --config "$CONF" --dry-run >/dev/null 2>"$TMP/err" || rc=$?
assert_eq "2" "$rc" "a checkout with no image-key.sh exits 2 before any connection"
assert_ok "and names the file" contains "server/workspace/image-key.sh" "$(cat "$TMP/err")"
cp "$REPO/server/workspace/image-key.sh" "$WS/"

# ── the release mode ─────────────────────────────────────────────────────────
release() {
  rc=0; out=""
  rm -rf "$TMP/rel"
  out="$(bash "$WS/image-key.sh" release "$TMP/rel" 2>"$TMP/err")" || rc=$?
  err="$(cat "$TMP/err")"
}
printf 'alpha beta\n' >"$WS/release.features"
# The file's order differs from the ARG order on purpose: the key follows the
# fragments, as a deploy's does.
printf '%s\n' DEVBOX_BETA_PIN=2.0 DEVBOX_ALPHA_VERSION=1.2.3 >"$WS/release.args"
release
assert_eq "0" "$rc" "the release mode computes a key"
[ "$rc" = 0 ] || printf '%s\n' "$err"
assert_eq "$label" "$out" "and it is the label deploy.sh sends for the same features and pins"
assert_eq "$(cat "$TMP/rendered")" "$(cat "$TMP/rel/Dockerfile")" "it writes the rendered Dockerfile"
assert_eq "$(printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 DEVBOX_BETA_PIN=2.0)" "$(cat "$TMP/rel/build-args")" \
  "and the build arguments, in the order the fragments declare them"

printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 >"$WS/release.args"
release
assert_eq "0" "$rc" "an optional argument may go unpinned"
assert_eq "DEVBOX_ALPHA_VERSION=1.2.3" "$(cat "$TMP/rel/build-args")" "and is left out of the build"
assert_ok "and the key changes with it" test "$out" != "$label"

printf '%s\n' DEVBOX_BETA_PIN=2.0 >"$WS/release.args"
release
assert_eq "2" "$rc" "a defaultless argument with no pin exits 2"
assert_ok "and names the argument and the file" \
  contains "server/workspace/release.args sets no DEVBOX_ALPHA_VERSION" "$err"
printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 DEVBOX_GONE=1 >"$WS/release.args"
release
assert_eq "2" "$rc" "a pin no fragment declares exits 2"
assert_ok "and names it" contains "sets DEVBOX_GONE, which no fragment" "$err"
printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 BETA_OTHER=y >"$WS/release.args"
release
assert_eq "2" "$rc" "a pin a deployment config could not fill exits 2"
assert_ok "and says why" contains "only a DEVBOX_-named argument is filled" "$err"
printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 DEVBOX_ALPHA_VERSION=1.2.4 >"$WS/release.args"
release
assert_eq "2" "$rc" "a pin set twice exits 2"
printf '%s\n' DEVBOX_ALPHA_VERSION= >"$WS/release.args"
release
assert_eq "2" "$rc" "an empty pin exits 2"
printf '%s\n' "DEVBOX_ALPHA_VERSION=1 2" >"$WS/release.args"
release
assert_eq "2" "$rc" "a pin with a space exits 2"
printf '%s\n' DEVBOX_ALPHA_VERSION=1.2.3 >"$WS/release.args"

printf 'alpha\nbeta\n' >"$WS/release.features"
release
assert_eq "2" "$rc" "a feature list on two lines exits 2"
printf '\n' >"$WS/release.features"
release
assert_eq "2" "$rc" "an empty feature list exits 2"
printf 'alpha delta\n' >"$WS/release.features"
release
assert_eq "2" "$rc" "an unknown feature exits 2"
assert_ok "with render.sh's message" contains "unknown feature 'delta'" "$err"
rm -f "$WS/release.features"
release
assert_eq "2" "$rc" "a checkout with no release.features exits 2"

printf 'alpha beta\n' >"$WS/release.features"
release
before="$out"
printf 'RUN echo changed\n' >>"$WS/features/beta.Dockerfile"
release
assert_eq "0" "$rc" "a changed fragment still renders"
assert_ok "and gives another key" test "$out" != "$before"

# ── the release files of this checkout ───────────────────────────────────────
#
# Every feature is in the release image once, so a rental never lacks a tool a
# deployed host carries, and render.sh accepts the order. Each pin is an
# argument of a fragment in that list, named for a deployment key.
RWS="$REPO/server/workspace"
read -r -a rel_features <"$RWS/release.features"
assert_eq "1" "$(grep -c . "$RWS/release.features")" "release.features is one line"
all="$(for f in "$RWS"/features/*.Dockerfile; do b="${f##*/}"; printf '%s\n' "${b%.Dockerfile}"; done | sort)"
assert_eq "$all" "$(printf '%s\n' "${rel_features[@]}" | sort)" \
  "release.features names every feature of server/workspace/features exactly once"
assert_ok "render.sh accepts its order" bash "$RWS/render.sh" "$RWS/features" "$RWS/Dockerfile.base" "${rel_features[@]}"
declared="$(for f in "${rel_features[@]}"; do awk 'toupper($1) == "ARG" { sub(/=.*/, "", $2); print $2 }' "$RWS/features/$f.Dockerfile"; done | sort -u)"
while IFS= read -r line; do
  name="${line%%=*}"
  assert_ok "release.args pins $name, an argument a release feature declares" grep -qx "$name" <<<"$declared"
  # shellcheck disable=SC2016  # the inner shell expands its own positional parameters
  assert_ok "and its value passes the build-arg class" bash -c 'printf "%s\n" "$1" | bash "$2" build-args' _ "$line" "$KEYTOOL"
done <"$RWS/release.args"
assert_ok "release.args was read, so the loop above checked something" grep -q '^DEVBOX_' "$RWS/release.args"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
