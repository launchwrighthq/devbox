#!/bin/bash
# tools/export-client.sh and the release image.
#
# The export refuses a checkout with no server/workspace/release.image, one
# that is not the digest, the key and the size on disk in GB, and one whose
# image key differs from the key release.features and release.args give now,
# so a fragment changed after the image was built cannot ship beside the old
# digest. DEVBOX_EXPORT_ALLOW_NO_IMAGE=1 lifts the first refusal alone, for
# the CI export check of a checkout whose first image is not built yet. The
# client tree carries DEVBOX_COMMIT and release.image beside VERSION, and its
# npm and Python manifests ship both.
#
# Run against a copy of this checkout in a fresh git repository, so the release
# files and a fragment can change without touching the real ones.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
command -v jq >/dev/null 2>&1 || { echo "install jq to test tools/export-client.sh, which needs it" >&2; exit 1; }

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

T="$TMP/checkout"
mkdir -p "$T"
cp -R "$REPO/client" "$REPO/lib" "$REPO/server" "$REPO/packaging" "$REPO/tests" "$REPO/tools" "$T/"
cp "$REPO/VERSION" "$REPO/package.json" "$REPO/pyproject.toml" "$T/"
WS="$T/server/workspace"
rm -f "$WS/release.image"
# A small release image, so the key renders fast and a fixture pin is all it
# needs. The rule under test is the same for every feature list.
printf 'ffmpeg\n' >"$WS/release.features"
printf 'DEVBOX_FFMPEG_VERSION=7:7.1\n' >"$WS/release.args"
# GIT_* from a calling hook would point these commands at another repository.
g() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$T" -c user.name=fixture \
  -c user.email=fixture@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
g init -q
g add -A
g commit -qm fixture
HEAD_SHA="$(g rev-parse HEAD)"
DIGEST_REF="ghcr.io/launchwrighthq/devbox-workspace@sha256:$(printf '0123456789abcdef%.0s' 1 2 3 4)"

n=0; rc=0; out=""; err=""; X=""
# export [NAME=VALUE...]: the export into a new directory X, with those variables.
export_tree() {
  n=$((n + 1)); X="$TMP/tree$n"; rc=0
  out="$(env -u DEVBOX_EXPORT_ALLOW_NO_IMAGE "$@" bash "$T/tools/export-client.sh" "$X" 2>"$TMP/err")" || rc=$?
  err="$(cat "$TMP/err")"
}
key_now() { bash "$WS/image-key.sh" release "$TMP/key$n" 2>/dev/null; }

# ── no release.image ─────────────────────────────────────────────────────────
export_tree
assert_eq "2" "$rc" "a checkout with no release.image exits 2"
assert_ok "and the refusal names the file" contains "no server/workspace/release.image" "$err"
assert_ok "and the repair: the workflow, then the commit" \
  contains "run the workspace-image workflow for $(cat "$T/VERSION")" "$err"
assert_fail "and nothing is written" test -e "$X"

export_tree DEVBOX_EXPORT_ALLOW_NO_IMAGE=1
assert_eq "0" "$rc" "DEVBOX_EXPORT_ALLOW_NO_IMAGE=1 lets the export go on"
assert_eq "1" "$(grep -c 'warning' <<<"$err")" "with one warning line"
assert_ok "that names the escape" contains "DEVBOX_EXPORT_ALLOW_NO_IMAGE=1 lets this export go on" "$err"
assert_eq "$HEAD_SHA" "$(cat "$X/DEVBOX_COMMIT")" "the tree carries DEVBOX_COMMIT, the HEAD of the exported checkout"
assert_fail "and no release.image" test -e "$X/release.image"
assert_fail "and its wheel maps none, which would fail the build" grep -q '"release.image" =' "$X/pyproject.toml"
assert_ok "while it maps DEVBOX_COMMIT beside VERSION" \
  grep -qxF '"DEVBOX_COMMIT" = "devbox_client/DEVBOX_COMMIT"' "$X/pyproject.toml"
export_tree DEVBOX_EXPORT_ALLOW_NO_IMAGE=yes
assert_eq "2" "$rc" "any other value of the escape is no escape"

# ── a release.image whose key matches ────────────────────────────────────────
KEY="$(key_now)"
assert_ok "the fixture's release key computes" test -n "$KEY"
printf '%s %s 7\n' "$DIGEST_REF" "$KEY" >"$WS/release.image"
export_tree
assert_eq "0" "$rc" "a release.image whose key the release files give exits 0"
[ "$rc" = 0 ] || printf '%s\n' "$err"
assert_eq "$DIGEST_REF $KEY 7" "$(cat "$X/release.image")" "the tree carries release.image as it is, the size included"
assert_ok "and the export names the size" contains "7 GB on disk" "$out"
assert_eq "$HEAD_SHA" "$(cat "$X/DEVBOX_COMMIT")" "and DEVBOX_COMMIT"
assert_ok "and the existing checks still ran: the library is identical" contains "lib identical" "$out"
assert_ok "the npm package ships DEVBOX_COMMIT" jq -e '.files | index("DEVBOX_COMMIT")' "$X/package.json"
assert_ok "and release.image" jq -e '.files | index("release.image")' "$X/package.json"
assert_ok "the sdist includes both" grep -qE '^include = \[.*"DEVBOX_COMMIT", "release.image"' "$X/pyproject.toml"
assert_ok "the wheel maps release.image beside VERSION" \
  grep -qxF '"release.image" = "devbox_client/release.image"' "$X/pyproject.toml"
assert_eq "" "$err" "and the export prints no warning"

# ── a release.image whose key no longer matches ──────────────────────────────
cp "$WS/features/ffmpeg.Dockerfile" "$TMP/ffmpeg.Dockerfile"
printf 'RUN true\n' >>"$WS/features/ffmpeg.Dockerfile"
export_tree
assert_eq "2" "$rc" "a fragment changed after the build exits 2"
assert_ok "and names the key of release.image" contains "built with the image key ${KEY:0:12}" "$err"
assert_ok "and the repair" contains "then commit the line it prints as server/workspace/release.image" "$err"
assert_fail "and nothing is written" test -e "$X"
export_tree DEVBOX_EXPORT_ALLOW_NO_IMAGE=1
assert_eq "2" "$rc" "the escape does not lift the key check"
cp "$TMP/ffmpeg.Dockerfile" "$WS/features/ffmpeg.Dockerfile"

printf 'DEVBOX_FFMPEG_VERSION=7:7.2\n' >"$WS/release.args"
export_tree
assert_eq "2" "$rc" "a pin changed after the build exits 2"
printf 'DEVBOX_GONE=1\n' >"$WS/release.args"
export_tree
assert_eq "2" "$rc" "release files the key tool refuses exit 2"
assert_ok "and say why" contains "cannot compute the release image key" "$err"
printf 'DEVBOX_FFMPEG_VERSION=7:7.1\n' >"$WS/release.args"
export_tree
assert_eq "0" "$rc" "with the files restored, the export passes again"

# ── a release.image that is not one line of the format ───────────────────────
bad_image() {
  printf '%s' "$1" >"$WS/release.image"
  export_tree
  assert_eq "2" "$rc" "$2 exits 2"
}
bad_image "$DIGEST_REF $KEY
" "a release.image with no size on disk"
assert_ok "and the refusal names the size word" contains "<size on disk in GB, a positive integer>" "$err"
assert_ok "and the repair, the workflow that prints all three words" \
  contains "then commit the line it prints as server/workspace/release.image" "$err"
assert_fail "and nothing is written" test -e "$X"
bad_image "$DIGEST_REF $KEY 0
" "a release.image whose size is 0"
bad_image "$DIGEST_REF $KEY 2.5
" "a release.image whose size is not a whole number"
bad_image "$DIGEST_REF $KEY 07
" "a release.image whose size has a leading zero"
bad_image "$DIGEST_REF $KEY 12345
" "a release.image whose size has more digits than a client reads"
bad_image "$DIGEST_REF $KEY 7 extra
" "a release.image with a fourth word"
bad_image "$DIGEST_REF $KEY 7
$DIGEST_REF $KEY 7
" "a release.image of two lines"
bad_image "ghcr.io/launchwrighthq/devbox-workspace:4.11.0 $KEY 7
" "a release.image that names a tag, not a digest"
bad_image "ghcr.io/someone/devbox-workspace@sha256:${KEY} $KEY 7
" "a release.image of another registry path"
bad_image "$DIGEST_REF ${KEY:0:12} 7
" "a release.image with a short key"
assert_ok "and the refusal names the format" contains "is not one line" "$err"
printf '%s %s 1234\n' "$DIGEST_REF" "$KEY" >"$WS/release.image"
export_tree
assert_eq "0" "$rc" "a size of four digits, the most a client reads, exits 0"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
