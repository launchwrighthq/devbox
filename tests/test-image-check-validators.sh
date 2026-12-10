#!/bin/bash
# devbox-image-check's input validators, given the inputs they exist to refuse.
#
# Their own comment says why they are there: "install.sh applies this same check
# to the same value, and the two must agree: a name install.sh refuses must not
# reach a remote shell through this file instead." Until this file existed no
# test ever handed one of them a bad value. Every case in
# tests/test-workspace-image.sh feeds them names that pass, so the refusals were
# unexecuted code guarding the one path in this repository that ends in
# `docker run` as root on a shared machine.
#
# WHERE the refusal lands is asserted as hard as the refusal itself. A fake ssh
# sits first on PATH and RECORDS every argv it is handed, and every refusal case
# asserts that recorder is still empty. A value that was rejected after the
# command was sent was not rejected: the remote root shell already parsed it.
#
# The three validators, and what each one guards:
#   the IMAGE case statement  -> `docker run --rm $IMAGE ...`, unquoted
#   require_safe_name         -> a feature name, which becomes a PATH, and a
#                                probe token, which becomes part of that command
#   require_safe_path         -> an absolute path probe in the same command
#
# Hermetic. The manifest is a fixture under one mktemp -d, so a change to the
# shipped feature list can neither make nor break a case here. No ssh, no
# docker, no network.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
CHECK="$REPO/server/bin/devbox-image-check"
INSTALL="$REPO/server/install.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the recorder ─────────────────────────────────────────────────────────────
#
# It writes the argv BEFORE it answers, so a refusal cannot hide behind a stub
# that decided not to reply. Everything the file under test would run is a
# `docker run --rm` on another machine, so this one program stands in for the
# whole remote side.
SSH_LOG="$TMP/ssh.log"
export SSH_LOG
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *--version*) printf 'v1.0.0\n' ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"

# ── the fixture manifest ─────────────────────────────────────────────────────
#
# One base probe and one clean feature. Bad probe files are added per case, so
# each case names exactly the token it is about.
FDIR="$TMP/manifest/features"
mkdir -p "$FDIR"
printf 'socat\n' >"$TMP/manifest/base.probe"
printf 'psql\n' >"$FDIR/good.probe"

err=""; rc=0; log=""
# stdout is discarded on purpose. Every case here asserts on the exit status, on
# stderr and on the recorder, because a refused run has no report to print.
run_check() {  # everything here is passed after the host argument
  : >"$SSH_LOG"
  env PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$FDIR" \
    bash "$CHECK" fake-host "$@" >/dev/null 2>"$TMP/err"
  rc=$?
  err="$(cat "$TMP/err")"
  log="$(cat "$SSH_LOG")"
  return 0
}
# The same call with values coming from the ENVIRONMENT instead of the argv.
# The file's own comment says all three sources are checked, "because the
# environment and /etc/devbox/config are no more trusted than this script's own
# arguments", and only an argument was ever tested.
run_check_env() {  # $1 image, $2 feature list, both as environment values
  : >"$SSH_LOG"
  env PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$FDIR" \
    DEVBOX_WORKSPACE_IMAGE="$1" DEVBOX_FEATURES="$2" \
    bash "$CHECK" fake-host >/dev/null 2>"$TMP/err"
  rc=$?
  err="$(cat "$TMP/err")"
  log="$(cat "$SSH_LOG")"
  return 0
}
nothing_was_sent() { [ ! -s "$SSH_LOG" ]; }
# A refused value must not appear in any argv the recorder saw, even on a path
# where some other, harmless call was allowed to happen first.
never_sent() { ! grep -qF -- "$1" "$SSH_LOG"; }

IMG="devbox-workspace-base:latest"

# ── the positive control ─────────────────────────────────────────────────────
#
# Without it every "the recorder is empty" assertion below would pass for free
# against a recorder that never records, or against a script that refuses
# everything.
run_check "$IMG" good
assert_eq "0" "$rc" "a clean image name and a clean feature name pass"
assert_ok "the base probe reached the host" contains "command -v socat" "$log"
assert_ok "and the feature's probe reached it too" contains "command -v psql" "$log"
assert_fail "so the recorder is not silently empty" nothing_was_sent

# ── the image name ───────────────────────────────────────────────────────────
#
# It is interpolated UNQUOTED into `docker run --rm $IMAGE ...` in a command
# string this laptop builds and another machine's root shell parses. Every one
# of these would be a second word, a second command or a substitution there.
run_check 'img;id' good
assert_eq "2" "$rc" "an image name holding a shell metacharacter is refused"
assert_ok "the refusal names the value" contains "refusing image name 'img;id'" "$err"
assert_ok "and it never reached a remote shell" nothing_was_sent

# shellcheck disable=SC2016  # the literal $(id) is the input under test, so it must not expand here
run_check 'img$(id)' good
assert_eq "2" "$rc" "an image name holding a command substitution is refused"
assert_ok "and it never reached a remote shell" nothing_was_sent

run_check 'img -v /:/host' good
assert_eq "2" "$rc" "an image name holding a space is refused, because a space is another argument over there"
assert_ok "and it never reached a remote shell" nothing_was_sent

run_check 'img
id' good
assert_eq "2" "$rc" "an image name holding a newline is refused, because a newline is another command over there"
assert_ok "and it never reached a remote shell" nothing_was_sent

# The EMPTY image name, which is the first arm of that same case statement. No
# argument can reach it: `IMAGE="${2:-...}"` reads an empty second argument as an
# absent one, so an empty value resolves to the default instead of being refused.
# What is asserted is therefore the property that arm exists for, which is that
# no empty word is ever interpolated into `docker run --rm $IMAGE sh -c ...`. An
# empty image position there makes `sh` the image and `-c` its argument, so the
# remote root shell runs a container this file never named.
run_check '' good
assert_eq "0" "$rc" \
  "an empty image argument resolves to the default rather than travelling as an empty word"
assert_ok "and the default name is what reached the host" \
  contains "docker run --rm devbox-workspace-base:latest sh -c" "$log"
assert_fail "so no command is sent with nothing at all in the image position" \
  contains "docker run --rm  " "$log"
run_check_env '' good
assert_eq "0" "$rc" "an empty image from the ENVIRONMENT resolves to the default too"
assert_fail "and that path sends no empty image position either" \
  contains "docker run --rm  " "$log"

run_check_env 'img;id' good
assert_eq "2" "$rc" "an image name from the ENVIRONMENT is checked by the same rule"
assert_ok "the refusal names that value too" contains "refusing image name 'img;id'" "$err"
assert_ok "and it never reached a remote shell either" nothing_was_sent

# ── the feature name ─────────────────────────────────────────────────────────
#
# A feature name becomes "$FEATURES_DIR/$feature.probe", so it selects a file to
# read, and every token in that file goes on to the remote root shell.
run_check "$IMG" 'good;id'
assert_eq "2" "$rc" "a feature name holding a shell metacharacter is refused"
assert_ok "the refusal names the value and where it came from" \
  contains "refusing feature 'good;id' from the resolved feature list" "$err"
assert_ok "and nothing was sent" nothing_was_sent

run_check "$IMG" '../../etc/passwd'
assert_eq "2" "$rc" "a feature name that traverses out of the manifest is refused"
assert_ok "the refusal names it" contains "refusing feature '../../etc/passwd'" "$err"
assert_ok "and nothing was sent" nothing_was_sent

run_check "$IMG" '-rf'
assert_eq "2" "$rc" "a feature name starting with a dash is refused, because a dash is an option over there"
assert_ok "the refusal names it" contains "refusing feature '-rf'" "$err"
assert_ok "and nothing was sent" nothing_was_sent

# All three all-dots values, not just `..`. require_safe_name's own comment
# records that listing them one at a time is what left `.` and `...` accepted
# while `..` was refused, and each of the three selects a directory rather than
# a probe file.
for dots in . .. ...; do
  run_check "$IMG" "$dots"
  assert_eq "2" "$rc" "the feature name '$dots' is refused, because it is all dots and names a directory"
  # The message, not just the exit code. An all-dots name that got PAST this
  # validator would exit 2 anyway, as an unknown feature with no probe file
  # beside it, so the status alone cannot tell the two apart and the assertion
  # would pass over a validator that had stopped refusing.
  assert_ok "and refused as a name, not merely missed as an unknown feature" \
    contains "refusing feature '$dots'" "$err"
  assert_ok "and '$dots' was not sent" nothing_was_sent
done

# The bad name comes SECOND, after one that passes. The good feature is
# collected first, so this is a claim about ordering: collection finishes before
# a single probe runs, and one bad token cancels the whole run rather than
# letting the good ones through ahead of it.
run_check "$IMG" 'good bad;id'
assert_eq "2" "$rc" "one bad feature name in a list refuses the whole list"
assert_ok "and the good feature that preceded it was not probed either" nothing_was_sent

run_check_env "$IMG" '-rf'
assert_eq "2" "$rc" "a feature list from the ENVIRONMENT is checked by the same rule"
assert_ok "and nothing was sent" nothing_was_sent

# ── a probe token, which is written by whoever writes the feature ────────────
#
# A probe file is a deployment's file, not this program's, and every token in it
# ends up in the remote root shell's command string. The `command -v $tok` arm
# wraps the token in the REMOTE shell's single quotes, so a token holding a
# quote would close them.
probe() { printf '%s\n' "$1" >"$FDIR/case.probe"; }

probe 'psql;id'
run_check "$IMG" case
assert_eq "2" "$rc" "a probe token holding a shell metacharacter is refused"
assert_ok "the refusal names the token and the feature it came from" \
  contains "refusing probe 'psql;id' from feature case" "$err"
assert_ok "and nothing was sent" nothing_was_sent

probe "psql'"
run_check "$IMG" case
assert_eq "2" "$rc" "a probe token holding a single quote is refused, because that quote is the remote shell's"
assert_ok "and nothing was sent" nothing_was_sent

probe '-rf'
run_check "$IMG" case
assert_eq "2" "$rc" "a probe token starting with a dash is refused"
assert_ok "the refusal names it" contains "refusing probe '-rf'" "$err"
assert_ok "and nothing was sent" nothing_was_sent

# The EMPTY value, which no argument or environment variable can carry: a list
# is split on whitespace, so an empty element cannot survive the split. A pin
# written with nothing before the `=` is where the empty arm is actually
# reached, and an empty program name would run `command -v` on whatever the
# remote shell put next.
probe '=1.2.3'
run_check "$IMG" case
assert_eq "2" "$rc" "a pin that names no program before the = is refused as an empty name"
assert_ok "the refusal shows the empty value" contains "refusing probe ''" "$err"
assert_ok "and nothing was sent" nothing_was_sent

probe '..'
run_check "$IMG" case
assert_eq "2" "$rc" "an all-dots probe token is refused"
assert_ok "the refusal names it" contains "refusing probe '..'" "$err"
assert_ok "and nothing was sent" nothing_was_sent

# A relative path is not a path probe at all: only a token starting with `/`
# reaches require_safe_path, so this one is checked as a NAME and the separator
# is what refuses it. Either way it must never become `test -e etc/passwd`
# against the container's working directory.
probe 'etc/passwd'
run_check "$IMG" case
assert_eq "2" "$rc" "a relative path in a probe is refused"
assert_ok "the refusal names it" contains "refusing probe 'etc/passwd'" "$err"
assert_ok "and nothing was sent" nothing_was_sent

# shellcheck disable=SC2016  # the literal $(id) is the input under test, so it must not expand here
probe '/usr/bin/$(id)'
run_check "$IMG" case
assert_eq "2" "$rc" "an absolute path probe holding a command substitution is refused"
assert_ok "the refusal says it is a path probe" contains "refusing path probe" "$err"
assert_ok "and nothing was sent" nothing_was_sent

probe '/etc/pass;wd'
run_check "$IMG" case
assert_eq "2" "$rc" "an absolute path probe holding a metacharacter is refused"
assert_ok "and nothing was sent" nothing_was_sent

# Good tokens ahead of the bad one, on the same line, which is exactly how a
# project spells DEVBOX_REQUIRES. Collection has already accepted two tokens
# when the third is refused, and neither of the first two may have run.
probe 'psql socat bad;id'
run_check "$IMG" case
assert_eq "2" "$rc" "one bad token refuses a probe line whose other tokens are fine"
assert_ok "and neither good token was probed first" nothing_was_sent

rm -f "$FDIR/case.probe"

# The BASE probe is collected before any feature, so a bad token there has to
# stop the run before the feature list is even read. Its own manifest, because
# the base probe is addressed relative to the features directory.
BAD_BASE="$TMP/bad-base"
mkdir -p "$BAD_BASE/features"
printf 'socat;id\n' >"$BAD_BASE/base.probe"
printf 'psql\n' >"$BAD_BASE/features/good.probe"
: >"$SSH_LOG"
env PATH="$TMP/bin:$PATH" DEVBOX_FEATURES_DIR="$BAD_BASE/features" \
  bash "$CHECK" fake-host "$IMG" good >/dev/null 2>"$TMP/err"
rc=$?
err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "a bad token in the base probe is refused"
assert_ok "and is attributed to the base rather than to a feature" \
  contains "refusing probe 'socat;id' from the workspace base" "$err"
assert_ok "and nothing was sent" nothing_was_sent

# ── install.sh and this file agree ───────────────────────────────────────────
#
# This is the reason the image validator is written twice, in the words of its
# own comment: a name install.sh refuses must not reach a remote shell through
# devbox-image-check instead. Asserted by running BOTH programs on one value.
# install.sh is run with --dry-run, which changes nothing on the host and is the
# path deploy.sh already uses to read the resolved name back.
: >"$SSH_LOG"
install_out="$(env PATH="$TMP/bin:$PATH" \
  bash "$INSTALL" --dry-run --workspace-image 'img;id' fake-host 2>&1)"
install_rc=$?
assert_eq "2" "$install_rc" "install.sh refuses the same image name"
assert_ok "with the same reason" contains "refusing image name 'img;id'" "$install_out"
assert_ok "and that name never became part of any argv sent to the host" \
  never_sent 'img;id'
run_check 'img;id' good
assert_eq "2" "$rc" "and devbox-image-check refuses it too, so there is no way in through this file"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
