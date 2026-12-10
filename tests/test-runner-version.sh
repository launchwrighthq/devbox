#!/bin/bash
# The SERVER half of the version handshake, run for real.
#
# Nothing in this suite used to invoke `devbox-runner version` at all. Every
# handshake case drove the CLIENT against a fake ssh whose answer the test
# itself wrote, so the whole verb could have been deleted from
# server/bin/devbox-runner and the gate would have stayed green over a protocol
# that no longer had a server side. tests/test-protocol-handshake.sh and
# tests/test-handshake-fingerprint.sh pin what the client does with an answer;
# this file pins the answer the shipped program actually prints.
#
# What is asserted is the wire format, because the client parses it with
# `read -r proto fp`: ONE line, exactly two fields, the first the protocol
# integer this checkout's library carries, the second a lowercase hex sha256 of
# the library file the program's own resolver selected. Any third word, any
# banner line and any prompt would be read as a mismatch and would refuse a run
# that would have worked.
#
# The refusal cases matter more than the success case. An empty second field
# compares equal to another empty second field, so a fingerprint that failed to
# compute and printed as "" would report two drifted libraries as agreeing:
# exactly the case the field exists to see. So a verb that cannot fingerprint
# its library must print NOTHING on stdout and exit non-zero.
#
# Hermetic. The program under test is copied into a fixture tree under one
# mktemp -d, so its resolver finds the fixture's lib/devbox-lib.sh two levels
# up rather than /usr/local/lib/devbox. No ssh, no docker, no network.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
RUNNER="$REPO/server/bin/devbox-runner"
LIB="$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
is_hex64() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

# A fixture tree in the shape the resolver expects: the program at depth 2, the
# library at lib/ beside it. Copies rather than symlinks, because the resolver
# uses `readlink -f` and a symlink would resolve straight back to the checkout,
# which is the one thing this fixture exists to avoid.
mkfixture() {  # $1 is the tree root
  mkdir -p "$1/server/bin" "$1/lib"
  cp "$RUNNER" "$1/server/bin/devbox-runner"
  cp "$LIB" "$1/lib/devbox-lib.sh"
}
HOST_A="$TMP/host-a"
mkfixture "$HOST_A"
FIX_RUNNER="$HOST_A/server/bin/devbox-runner"
FIX_LIB="$HOST_A/lib/devbox-lib.sh"

# Read as TEXT out of the fixture library rather than taken from a sourced
# copy, so this compares against the literal the shipped file carries. A bump
# of DEVBOX_PROTOCOL_VERSION moves both sides of the assertion together, which
# is right: the number is not what is under test, the agreement is.
proto="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$FIX_LIB")"
fp="$(sha256sum <"$FIX_LIB" | cut -d' ' -f1)"
assert_ok "the fixture library carries a protocol integer, so nothing below passes vacuously" \
  test -n "$proto"
assert_ok "and the fingerprint this file computes for itself is hex" is_hex64 "$fp"

# ── the answer ───────────────────────────────────────────────────────────────
out=""; err=""; rc=0
run_version() {
  out="$("$BASH" "$FIX_RUNNER" version 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}

run_version
assert_eq "0" "$rc" "the version verb answers"
# The whole of stdout, matched exactly. `contains` would keep reporting green
# over a verb that printed a banner, a warning or a second line beside the
# answer, and the client reads this stream with `read -r proto fp`.
assert_eq "$proto $fp" "$out" \
  "stdout is the protocol integer, one space, the library fingerprint, and nothing else"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l)" "the answer is one line"
assert_eq "2" "$(printf '%s\n' "$out" | wc -w)" "and carries exactly two fields"
assert_eq "" "$err" "and prints nothing on stderr on the path that succeeds"

read -r got_proto got_fp <<<"$out"
assert_eq "$proto" "$got_proto" "the first field is this library's DEVBOX_PROTOCOL_VERSION"
assert_ok "and it is an integer, which is the shape the client branches on" \
  grep -qE '^[0-9]+$' <<<"$got_proto"
assert_eq "$fp" "$got_fp" "the second field is the sha256 of the library file the resolver selected"
assert_ok "and it is 64 lowercase hex characters" is_hex64 "$got_fp"
# GNU sha256sum prints the filename beside the digest. One that travelled would
# make a perfectly good library compare unequal to itself on the client.
assert_fail "the digest carries no filename beside it" contains "devbox-lib" "$got_fp"

# ── the answer describes the library this program RESOLVED ───────────────────
#
# A second fixture whose library differs from the first. Both fields have to
# move with it: a protocol integer read from anywhere but the resolved library,
# or a fingerprint taken over a path the resolver did not choose, would answer
# for a file this process never loaded. That is the drift the field exists to
# see, so the test has to prove the answer is derived and not written down.
HOST_B="$TMP/host-b"
mkfixture "$HOST_B"
B_LIB="$HOST_B/lib/devbox-lib.sh"
sed -i 's/^DEVBOX_PROTOCOL_VERSION=.*/DEVBOX_PROTOCOL_VERSION=987/' "$B_LIB"
b_proto="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$B_LIB")"
b_fp="$(sha256sum <"$B_LIB" | cut -d' ' -f1)"
assert_eq "987" "$b_proto" "the drifted fixture really does carry a different protocol integer"
assert_fail "and really is a different file from the first fixture" test "$fp" = "$b_fp"

b_out="$("$BASH" "$HOST_B/server/bin/devbox-runner" version 2>/dev/null)"
assert_eq "987 $b_fp" "$b_out" \
  "the same program beside a different library answers for THAT library, both fields"

# The shipped copy, run where it sits, answers for this checkout's own library.
# The fixtures above prove the derivation; this proves the file the packages
# ship is the file that was proven.
repo_out="$("$BASH" "$RUNNER" version 2>/dev/null)"
assert_eq "$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$LIB") $(sha256sum <"$LIB" | cut -d' ' -f1)" \
  "$repo_out" \
  "the shipped devbox-runner answers with this checkout's protocol integer and library fingerprint"

# ── it REFUSES rather than printing an empty second field ────────────────────
#
# An empty fingerprint compares equal to another empty fingerprint, so a client
# reading "3 " would report two drifted libraries as agreeing. Both halves are
# asserted every time: a non-zero exit, which is what a caller branches on, and
# an empty stdout, which is what stops a caller that ignored the exit from
# carrying "" into that comparison.
#
# No sha256sum on PATH at all. The PATH holds only the two programs the runner
# needs before it answers, so the absence is the fixture rather than a stub
# pretending to be one. `$BASH` is spelled out because a PATH this short cannot
# find bash either.
mkdir -p "$TMP/no-sha256sum"
ln -s "$(command -v dirname)"  "$TMP/no-sha256sum/dirname"
ln -s "$(command -v readlink)" "$TMP/no-sha256sum/readlink"
assert_fail "the cut-down PATH really has no sha256sum, so the case below is the case it claims" \
  test -e "$TMP/no-sha256sum/sha256sum"

out="$(PATH="$TMP/no-sha256sum" "$BASH" "$FIX_RUNNER" version 2>"$TMP/err")"; rc=$?
err="$(cat "$TMP/err")"
assert_fail "a server that cannot fingerprint its library refuses the handshake" test "$rc" -eq 0
assert_eq "" "$out" "and prints nothing at all on stdout, so no empty field is ever parsed"
read -r got_proto got_fp <<<"$out"
assert_eq "" "$got_proto" "not even the protocol integer leaks out on its own"
assert_ok "the refusal says which library could not be fingerprinted" \
  contains "cannot fingerprint" "$err"
# The resolver's own spelling of the path, `.../server/bin/../../lib`, is what
# the message carries, so the fixture ROOT is what this matches on. What the
# assertion is for is that the named library is the fixture's and not
# /usr/local/lib/devbox, which is the other candidate the resolver knows.
assert_ok "and names the library it resolved, so an operator knows which copy to look at" \
  contains "$HOST_A" "$err"
assert_fail "and it is the fixture's library, not the one a provisioned host carries" \
  contains "/usr/local/lib/devbox" "$err"

# A sha256sum that runs and answers with something that is not a digest. The
# shape check inside devbox_lib_fingerprint is what catches this, and without
# it a truncated or empty digest would travel as though it were a real one.
mkdir -p "$TMP/bad-sha256sum"
cat >"$TMP/bad-sha256sum/sha256sum" <<'STUB'
#!/bin/bash
# Drained first. A stub that ignored stdin would close the pipe under the
# caller's redirection on a longer file.
cat >/dev/null
printf 'not-a-digest  -\n'
STUB
chmod +x "$TMP/bad-sha256sum/sha256sum"

out="$(PATH="$TMP/bad-sha256sum:$PATH" "$BASH" "$FIX_RUNNER" version 2>"$TMP/err")"; rc=$?
err="$(cat "$TMP/err")"
assert_fail "a sha256sum that returns no hex digest is a refusal too" test "$rc" -eq 0
assert_eq "" "$out" "and that refusal prints nothing on stdout either"
assert_ok "the reason names the digest shape, not the file's absence" \
  contains "no hex digest" "$err"

# ── the verb is reachable, and nothing else answers for it ───────────────────
run_version
assert_eq "0" "$rc" "the verb still answers after the refusal cases, which changed no state"

usage_out="$("$BASH" "$FIX_RUNNER" 2>&1)"; usage_rc=$?
assert_eq "2" "$usage_rc" "no verb at all is a usage error"
assert_ok "and the usage line advertises version, so a client can be told to call it" \
  contains "version" "$usage_out"
bad_out="$("$BASH" "$FIX_RUNNER" versionn 2>&1)"; bad_rc=$?
assert_eq "2" "$bad_rc" "a near miss on the verb name is refused rather than answered"
assert_fail "and answers no handshake of its own" contains "$fp" "$bad_out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
