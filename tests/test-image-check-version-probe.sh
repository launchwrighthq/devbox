#!/bin/bash
# devbox-image-check's version probe, against a tool that prints its version and
# then FAILS.
#
# This file exists because of a measured incident. A deploy refused to finish,
# reporting `<tool> reports "(missing)"` over an image that carried the pinned
# version all along. Two faults stacked:
#
#   1. The media tool's `--version` writes its banner to STDERR, not stdout, and
#      the probe dropped stderr outside the container.
#   2. The same `--version` then EXITS NON-ZERO ("Unrecognized option
#      '-version'"), and the probe's `|| got=""` threw the captured banner away.
#
# The rule both faults broke is the same one: the verdict is the OUTPUT, never
# the exit status. devbox-runner check-requires reached that rule from the other
# side, by piping into `grep -qF` so the pipeline's status is grep's, which is
# why it judged the same token correctly while this file did not.
#
# Hermetic. A fake ssh sits first on PATH and answers as the container would.
# No ssh, no docker, no network.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/features"

# A one-feature manifest, so a change to the shipped feature list can neither
# make nor break a case here.
printf 'FROM scratch\n' >"$TMP/base.Dockerfile"
: >"$TMP/base.probe"
printf 'FROM scratch\n' >"$TMP/features/media.Dockerfile"
printf 'mediatool=%s\n' '9.9.9' >"$TMP/features/media.probe"

# The fake container. $FAKE_OUT is what the tool prints, $FAKE_RC is what it
# exits with, and both are read at call time so one stub serves every case.
cat >"$TMP/bin/ssh" <<'EOF'
#!/bin/bash
for a in "$@"; do :; done
case "$a" in
  *mediatool*) printf '%s\n' "$FAKE_OUT"; exit "$FAKE_RC" ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/ssh"

# DEVBOX_FEATURES_DIR is the documented override, and base.probe is resolved as
# its parent, which is why the fixture puts them in that shape.
check() {
  FAKE_OUT="$1" FAKE_RC="$2" PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$TMP/features" \
    bash "$REPO/server/bin/devbox-image-check" fake-host fake-image:latest media 2>&1
}

# ── the incident itself ──────────────────────────────────────────────────────
out="$(check 'mediatool version 9.9.9-0+deb13u1 Copyright (c) the developers' 1)"
rc=$?
case "$out" in
  *"ok   mediatool"*) _pass "a tool that prints its version and then exits non-zero is ok, which is the incident case" ;;
  *) _fail "a tool that prints its version and then exits non-zero is ok, which is the incident case" \
       "expected an ok line" "got: $out" ;;
esac
assert_eq "0" "$rc" "and the check exits 0, so a deploy over that image finishes"

case "$out" in
  *'(missing)'*) _fail "the banner is not thrown away on a non-zero exit" \
                   "reported (missing) over a tool that printed its version" "got: $out" ;;
  *) _pass "the banner is not thrown away on a non-zero exit" ;;
esac

# ── the case the `|| true` must not swallow ──────────────────────────────────
out="$(check 'sh: 1: mediatool: not found' 127)"
rc=$?
case "$out" in
  *"FAIL mediatool"*) _pass "a genuinely absent tool still FAILS, rather than passing on its own error text" ;;
  *) _fail "a genuinely absent tool still FAILS, rather than passing on its own error text" \
       "expected a FAIL line" "got: $out" ;;
esac
assert_eq "1" "$rc" "and the check exits non-zero, so a deploy over that image refuses"

case "$out" in
  *'not found'*) _pass "and the report quotes what the image actually said, which names the cause" ;;
  *) _fail "and the report quotes what the image actually said, which names the cause" \
       "expected the image's own text in the report" "got: $out" ;;
esac

# ── a real mismatch is still a mismatch ──────────────────────────────────────
out="$(check 'mediatool version 8.0.0 Copyright (c) the developers' 0)"
rc=$?
case "$out" in
  *"FAIL mediatool"*) _pass "a version that does not match the pin FAILS even when the tool exits 0" ;;
  *) _fail "a version that does not match the pin FAILS even when the tool exits 0" \
       "expected a FAIL line" "got: $out" ;;
esac
assert_eq "1" "$rc" "and that mismatch decides the exit code"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
