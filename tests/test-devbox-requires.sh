#!/bin/bash
# The client refuses a gate whose workspace image does not carry what the
# project declares, proven with no host, no network and no docker.
#
# This is the check that would have caught the incident every other file here
# refers to. A project's first remote run reported green after ERRORING every
# test that needed a tool the image lacked, and a block of lint tests fell
# out of the remote gate's skip count with nothing said. A gate that is
# quietly weaker than the local one is worse than no remote gate, so a refusal
# that is not itself tested is the same silent green one level up.
#
# A fake `ssh` first on PATH answers the handshake and the new verb, and RECORDS
# every argv it is handed, because half of what this file asserts is that a
# round trip did NOT happen. Everything written here lives under one mktemp -d.
#
# The second half of this file drives the OTHER side of the same contract:
# `devbox-runner check-requires`, with a fake `docker` that records how many
# containers it was asked for and then RUNS the probe script the runner
# rendered, against a directory of fixture commands standing in for the image.
# Running the script rather than reading it is deliberate: an assertion on the
# rendered text would pass on a probe that is spelled correctly and answers the
# wrong question, and the three token forms differ precisely in what they ask.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
REPO="$(cd .. && pwd)"
VERIFY="$REPO/client/libexec/devbox-verify"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# Read as text and computed the way devbox-runner computes it on a real host, so
# the handshake passes on the shipped values rather than on ones chosen here.
# Every case below runs AFTER the handshake, and a fixture that failed it would
# assert nothing about requirements at all.
proto="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$REPO/lib/devbox-lib.sh")"
fp="$(sha256sum <"$REPO/lib/devbox-lib.sh" | cut -d' ' -f1)"

# ── the fake host ────────────────────────────────────────────────────────────
#
# check-requires answers in devbox-runner's own shape: the image and the count
# first, then one line per token, then a refusal on stderr. FAKE_REQ_RC decides
# the verdict. Every call this file does not name gets a silent exit 0, so a run
# that passes both checks stops at ensure-workspace instead of reaching rsync.
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/run" "$TMP/lanes"
export FAKE_LANES="$TMP/lanes"
# A run that passed the handshake takes a lane and a grant first (protocol 3),
# so the lane lock and the held run are played, and ensure-workspace, the next
# call, then gets the silent exit 0.
{ gate_stub_head; gate_stub_hold; cat <<'FAKE'
case "$GATE_CMD" in
  version) printf '%s\n' "${FAKE_SERVER_VERSION-}" ;;
  "check-requires "*)
    [ "${FAKE_REQ_SILENT-0}" = "1" ] && exit "${FAKE_REQ_RC-0}"
    printf 'checking devbox-workspace-base:latest for 3 requirement(s)\n'
    printf '  ok   shellcheck\n'
    if [ "${FAKE_REQ_RC-0}" != "0" ]; then
      printf '  FAIL mediatool=2:3.4.5: mediatool is absent, or its --version output does not contain 2:3.4.5\n'
      echo "devbox-runner check-requires: devbox-workspace-base:latest does not carry every requirement above; the deployment that owns this host adds the feature and redeploys" >&2
    else
      printf '  ok   mediatool=2:3.4.5\n'
    fi
    exit "${FAKE_REQ_RC-0}" ;;
  "lock "*) _hold_lock ;;
  "run "*) _hold_run; cat >/dev/null ;;
  *) exit 0 ;;
esac
FAKE
} >"$TMP/bin/ssh"
chmod +x "$TMP/bin/ssh"
gate_stub_keyscan "$TMP/bin"

# ── the fake checkout ────────────────────────────────────────────────────────
#
# devbox-verify starts with `git rev-parse --show-toplevel`, so the fixture has
# to be a real repository. It needs no commit: nothing before the sync reads
# history.
CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
# The host is a name no resolver is ever asked about, because the fake ssh
# answers first. It shares no substring with DEVBOX_PROJECT below, because the
# refusal names both on one line: a host called devbox-requires-fixture
# satisfied "the refusal names the project" on its own, with the project name
# deleted from the message. MEASURED by deleting it.
printf 'DEVBOX_TARGETS=undertest\nDEVBOX_TARGET_UNDERTEST=devbox-under-test\nDEVBOX_TARGET_UNDERTEST_HOSTKEY=%s\nDEVBOX_GATE_PASSWORD=fixture-gate-password\n' "$GATE_STUB_PIN" >"$CO/.devbox.env"

# Writes the profile with whatever DEVBOX_REQUIRES line it is given, which is
# the one thing these cases vary. The token counts are here because
# devbox-verify refuses a profile without them, and this file is about the
# requirements, not about that refusal.
write_profile() {
  {
    printf 'DEVBOX_PROJECT=requires-fixture\n'
    printf 'DEVBOX_WANT_TOKENS=1\nDEVBOX_MIN_TOKENS=1\n'
    [ "$#" -gt 0 ] && printf '%s\n' "$1"
    printf 'DEVBOX_SETUP=:\n'
  } >"$CO/.devbox/config.env"
  printf 'verify -- :\n' >"$CO/.devbox/steps"
  return 0
}

out=""; rc=0
REQ_RC=0
REQ_SILENT=0
run_verify() {
  : >"$TMP/ssh.log"
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" SSH_LOG="$TMP/ssh.log" \
    FAKE_SERVER_VERSION="$proto $fp" FAKE_REQ_RC="$REQ_RC" \
    FAKE_REQ_SILENT="$REQ_SILENT" bash "$VERIFY" 2>&1)"
  rc=$?
  return 0
}
# What reached the fake host. A refusal that is asserted only on its message
# would still pass if the token had already crossed to the remote shell.
sent_check_requires() { grep -q 'check-requires' "$TMP/ssh.log"; }

contains()     { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
not_contains() { case "$2" in *"$1"*) return 1 ;; esac; return 0; }

# ── an image that is short a requirement ─────────────────────────────────────
#
# The refusal has to carry four things, because the reader is in the wrong
# repository to fix it: which project asked, which token is unmet, which image
# was short, and that the repair is a deployment step. Three of the four are
# relayed from the server verbatim, since only the server knows its image.
write_profile 'DEVBOX_REQUIRES="mediatool=2:3.4.5 shellcheck"'
REQ_RC=1
run_verify
assert_eq "6" "$rc" "an image missing a requirement exits 6"
assert_ok "the refusal names the project" \
  contains "requires-fixture" "$out"
assert_ok "the refusal names the unmet token" \
  contains "FAIL mediatool=2:3.4.5" "$out"
assert_ok "the refusal names the image" \
  contains "devbox-workspace-base:latest" "$out"
assert_ok "the refusal says the fix is in the deployment" \
  contains "the fix is in the DEPLOYMENT" "$out"
assert_ok "and names the command that applies it" \
  contains "deploy.sh" "$out"
assert_ok "nothing was synced: the refusal comes before the workspace step" \
  not_contains "==> workspace" "$out"

# ── an image that carries everything ─────────────────────────────────────────
#
# Asserted on reaching the workspace step, not on exit 0: the run is expected to
# fail a few lines later, when the fake host answers ensure-workspace with
# nothing. What matters is that the requirements did not stop it.
REQ_RC=0
run_verify
assert_ok "a satisfied image gets past the check, to the workspace step" \
  contains "==> workspace" "$out"
assert_ok "a satisfied image is not called short" \
  not_contains "the fix is in the DEPLOYMENT" "$out"

# ── a project that declares nothing ──────────────────────────────────────────
#
# Silence and no round trip. Every gate run pays this check before it syncs, so
# a project that has not adopted the key must not start paying an ssh for it,
# and must not read a line about a key it never wrote.
write_profile
run_verify
assert_fail "an unset DEVBOX_REQUIRES opens no round trip" sent_check_requires
assert_ok "an unset DEVBOX_REQUIRES says nothing" \
  not_contains "image requirements" "$out"
assert_ok "and the run continues to the workspace step" \
  contains "==> workspace" "$out"

# ── a token that could run something on the devbox ───────────────────────────
#
# The list is committed, so any contributor edits it, and every token becomes
# part of a command string that another machine's shell parses AS ROOT. The
# check is on this laptop for that reason: devbox-runner checks its own
# arguments too, and it can only refuse what the remote shell has already
# finished parsing.
write_profile 'DEVBOX_REQUIRES="shellcheck a;id"'
run_verify
assert_eq "2" "$rc" "a token holding a shell metacharacter exits 2"
assert_ok "the refusal names the token and the file it came from" \
  contains "refusing a DEVBOX_REQUIRES token 'a;id'" "$out"
assert_fail "and the token never left this laptop" sent_check_requires

# ── a verb that fails without a word ─────────────────────────────────────────
#
# A refusal that names no token and no image is a refusal nobody can act on, so
# the client says what it asked about when the server says nothing at all.
write_profile 'DEVBOX_REQUIRES="mediatool=2:3.4.5 shellcheck"'
REQ_RC=1
REQ_SILENT=1
run_verify
assert_eq "6" "$rc" "a silent failure of check-requires still exits 6"
assert_ok "the refusal names the exit code it got" \
  contains "exited 1 and printed nothing" "$out"
# Asserted with the sentence around it, not on the token list alone: the run
# already echoed "==> image requirements: mediatool=2:3.4.5 shellcheck" before
# the round trip, and that line satisfied this assertion with the fallback
# deleted.
assert_ok "and names the tokens it asked about" \
  contains "it was asked about: mediatool=2:3.4.5 shellcheck" "$out"

# ═══ the server side ═════════════════════════════════════════════════════════
#
# The verb is reachable over ssh by anything that can log in to the devbox, so
# the client-side refusals above prove nothing about what the server accepts.
# These cases drive the real script.
RUNNER="$REPO/server/bin/devbox-runner"

# ── the fixture image ────────────────────────────────────────────────────────
#
# A directory of commands and files that stands in for what a workspace image
# carries. Every name is a devbox-fixture- one, because the probes run on this
# laptop with the real PATH behind them and a token named `shellcheck` would be
# satisfied by the laptop's own shellcheck, which would make this file report on
# the machine it runs on instead of on the fixture.
IMG="$TMP/img"
mkdir -p "$IMG/bin" "$IMG/share/fixture-data"
printf '#!/bin/sh\necho "devbox-fixture-media version 2:3.4.5-0+deb12u1"\n' \
  >"$IMG/bin/devbox-fixture-media"
printf '#!/bin/sh\necho "devbox-fixture-tool 1.2.3"\n' >"$IMG/bin/devbox-fixture-tool"
# Prints 38415, which `3.4.5` matches as a REGULAR EXPRESSION and does not match
# as text. It is the fixture for the one thing grep -qF is there for: a pin that
# silently stops pinning is worse than no pin, and 3.4.5 read as a pattern also
# accepts a build that is nowhere near 3.4.5.
printf '#!/bin/sh\necho "devbox-fixture-regex version 38415"\n' >"$IMG/bin/devbox-fixture-regex"
chmod +x "$IMG/bin/devbox-fixture-media" "$IMG/bin/devbox-fixture-tool" \
  "$IMG/bin/devbox-fixture-regex"
# One file, sitting in a PATH directory with no execute bit. It is what tells
# the path form and the bare-name form apart: `test -e` finds it and
# `command -v` does not, so the same file must pass as one token and fail as the
# other. Two probes that both merely "look for a thing" would agree here.
printf 'a data file, not a program\n' >"$IMG/bin/devbox-fixture-noexec"
chmod 644 "$IMG/bin/devbox-fixture-noexec"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# One line per invocation in the runs file, which is what proves the runner
# starts ONE container for the whole list. A gate pays this check on every run
# before it syncs anything, so eight requirements as eight container starts
# would be eight of them in series ahead of the first test.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
echo run >>"$FAKE_DOCKER_RUNS"
# The image is the argument before `sh`, read by position rather than assumed to
# be $3, so this stub keeps naming the right one if the run ever grows a flag.
prev=""
for a in "$@"; do
  [ "$a" = "sh" ] && { printf '%s\n' "$prev" >"$FAKE_DOCKER_IMAGE"; break; }
  prev="$a"
done
script="${*: -1}"
printf '%s' "$script" >"$FAKE_DOCKER_SCRIPT"
# /bin/sh, the same shell the real `docker run ... sh -c` gives the script, with
# the fixture directory ahead of the real PATH so the probes find the fixtures.
PATH="$FAKE_IMAGE_BIN:$PATH" exec sh -c "$script"
STUB
chmod +x "$TMP/bin/docker"

srv_out=""
srv_rc=0
run_requires() {
  : >"$TMP/docker.runs"
  : >"$TMP/docker.image"
  srv_rc=0
  srv_out="$(env PATH="$TMP/bin:$PATH" \
    FAKE_DOCKER_RUNS="$TMP/docker.runs" FAKE_DOCKER_SCRIPT="$TMP/docker.script" \
    FAKE_DOCKER_IMAGE="$TMP/docker.image" FAKE_IMAGE_BIN="$IMG/bin" \
    bash "$RUNNER" check-requires "$@" 2>&1)" || srv_rc=$?
  return 0
}
docker_runs() { wc -l <"$TMP/docker.runs" | tr -d ' '; }
# The image the container was actually started from, so the report is compared
# against the name the runner used rather than against a name written here. One
# laptop checks more than one host, and /etc/devbox/config is what decides this
# on a real devbox.
docker_image() { cat "$TMP/docker.image"; }

# One WHOLE line of the report, never a substring of one. `contains "  ok
# devbox-fixture-media"` is satisfied by the ok line of
# devbox-fixture-media=2:3.4.5, so with a substring test the bare-name probe
# could be deleted outright and four assertions here would stay green. MEASURED
# by deleting it.
# A here-string and not `printf | grep -q`. grep -q exits at its first match, and
# a printf still writing the lines after it then dies of SIGPIPE, which pipefail
# turns into a failure. MEASURED on a loaded machine: "the same
# command with no version is satisfied" failed with its line in the output.
has_line() { grep -qxF -- "$1" <<<"$2"; }

# The absolute-path form is tested with paths under this file's own mktemp -d,
# and assert_requires_token allows A-Za-z0-9._/- in one. A TMPDIR holding any
# other character would be refused as malformed and read below as a probe that
# failed, which is a confusing way to learn that the fixture, not the code, is
# wrong.
path_token_shaped() { [[ "$1" =~ ^/[A-Za-z0-9._/-]+$ ]]; }
assert_ok "the temp directory is spellable as an absolute-path token" \
  path_token_shaped "$IMG"

# ── the three token forms, in one call ───────────────────────────────────────
#
# The count in the header is printed with the image because a truncated token
# list is otherwise a shorter report that still says ok.
run_requires "$IMG/share/fixture-data" "devbox-fixture-media=2:3.4.5" "devbox-fixture-tool"
assert_eq "0" "$srv_rc" "an image carrying all three token forms exits 0"
assert_ok "the header names the image the container was started from" \
  has_line "checking $(docker_image) for 3 requirement(s)" "$srv_out"
assert_ok "an absolute path that exists is satisfied" \
  has_line "  ok   $IMG/share/fixture-data" "$srv_out"
assert_ok "a name=version whose version output contains the version is satisfied" \
  has_line "  ok   devbox-fixture-media=2:3.4.5" "$srv_out"
assert_ok "a bare name that is on PATH is satisfied" \
  has_line "  ok   devbox-fixture-tool" "$srv_out"
assert_eq "1" "$(docker_runs)" "three tokens started one container, not three"

# ── the base image's two shortest names ──────────────────────────────────────
#
# base.probe carries `nft` and `ip`, and a project that needs them writes the
# same two tokens into DEVBOX_REQUIRES. `ip` is two characters, the shortest
# name any probe here names, so the shape rule is asserted on it: a rule that
# demanded a third character would refuse a requirement the image meets. The
# fixtures are named for the tokens on purpose, and the laptop may carry the
# same two programs behind them, so what this asserts is the SHAPE, exit 0
# rather than the exit 2 of a refusal, and not which binary answered.
printf '#!/bin/sh\necho "fixture nft"\n' >"$IMG/bin/nft"
printf '#!/bin/sh\necho "fixture ip"\n' >"$IMG/bin/ip"
chmod +x "$IMG/bin/nft" "$IMG/bin/ip"
run_requires "nft" "ip"
assert_eq "0" "$srv_rc" "check-requires accepts the tokens nft and ip"
assert_ok "and reports ip, the two-character name, as met" has_line "  ok   ip" "$srv_out"
assert_ok "and nft" has_line "  ok   nft" "$srv_out"
rm -f "$IMG/bin/nft" "$IMG/bin/ip"

# ── the absolute path is a path test ─────────────────────────────────────────
#
# A requirement written as a path asks whether the image CARRIES something, not
# whether it can run it, so a directory and a file with no execute bit both
# satisfy one. devbox-fixture-noexec is the same file the bare-name case below
# rejects, and that pair is the whole difference between the two forms.
run_requires "$IMG/bin/devbox-fixture-noexec" "$IMG/no-such-file"
assert_eq "1" "$srv_rc" "a path the image does not carry fails the check"
assert_ok "a path that exists but is not executable is still satisfied" \
  has_line "  ok   $IMG/bin/devbox-fixture-noexec" "$srv_out"
assert_ok "and the missing path is reported as a missing path" \
  has_line "  FAIL $IMG/no-such-file: no such path in the image" "$srv_out"

# ── name=version compares the version output ─────────────────────────────────
#
# The bare name is asked in the same call, and it passes. That is what proves
# the two failures below are the VERSION being wrong rather than the command
# being absent: the same program answers all four probes.
run_requires "devbox-fixture-media" "devbox-fixture-media=2:3.4.5" \
  "devbox-fixture-media=9.9.9" "devbox-fixture-regex=3.4.5"
assert_eq "1" "$srv_rc" "a version the image does not carry fails the check"
assert_ok "the same command with no version is satisfied" \
  has_line "  ok   devbox-fixture-media" "$srv_out"
assert_ok "the version that is present is satisfied" \
  has_line "  ok   devbox-fixture-media=2:3.4.5" "$srv_out"
assert_ok "the version that is absent is reported against the --version output" \
  has_line "  FAIL devbox-fixture-media=9.9.9: devbox-fixture-media is absent, or its --version output does not contain 9.9.9" \
  "$srv_out"
# The pin that stops pinning. 3.4.5 as a pattern matches 38415, so this line is
# the difference between grep -qF and grep -q, measured rather than assumed.
assert_ok "the version is matched as literal text, not as a regular expression" \
  has_line "  FAIL devbox-fixture-regex=3.4.5: devbox-fixture-regex is absent, or its --version output does not contain 3.4.5" \
  "$srv_out"
assert_eq "1" "$(docker_runs)" "four tokens started one container, not four"

# ── the bare name is a command lookup ────────────────────────────────────────
#
# devbox-fixture-noexec is in a PATH directory and passed the path form above.
# As a bare name it must fail, because a requirement written as a name asks for
# something the gate can RUN.
run_requires "devbox-fixture-noexec" "devbox-fixture-absent" "devbox-fixture-tool"
assert_eq "1" "$srv_rc" "a name that is not on PATH fails the check"
assert_ok "a file on PATH that cannot be executed does not satisfy a bare name" \
  has_line "  FAIL devbox-fixture-noexec: not on PATH in the image" "$srv_out"
assert_ok "a name the image does not carry at all is reported the same way" \
  has_line "  FAIL devbox-fixture-absent: not on PATH in the image" "$srv_out"
# Each line decides on its own. A probe script that stopped at the first
# failure would leave the reader adding one feature per deploy, and a gate that
# is one round trip per missing requirement away from running is a gate nobody
# finishes fixing.
assert_ok "a token AFTER an unmet one is still reported" \
  has_line "  ok   devbox-fixture-tool" "$srv_out"

# ── an unmet requirement is a report, not a crash ────────────────────────────
#
# Still reading the run above, which is the shortest one that fails: what the
# reader gets after the ok and FAIL lines is asserted separately from the lines
# themselves, because a verb that printed a perfect list and then died would
# still be unusable.
#
# \$rc inside the probe script belongs to the container's shell. Expanded on
# this side instead, under set -u, the verb dies with "rc: unbound variable"
# before docker is ever reached, and the client then reads a refusal that names
# no token at all.
assert_ok "the refusal names the image that was short" \
  contains "$(docker_image) does not carry every requirement above" "$srv_out"
assert_ok "the refusal says the deployment owns the fix" \
  contains "the deployment that owns this host adds the feature and redeploys" "$srv_out"
assert_ok "nothing crashed on an unset variable" \
  not_contains "unbound variable" "$srv_out"

# ── a malformed token is refused on arrival ──────────────────────────────────
#
# The token is rendered into a script that runs as root inside the workspace
# image, so a token that is not one of the three forms is interpolated into
# nothing at all. The two valid tokens ahead of it must not start a container
# either: the whole list is checked before anything runs.
run_requires "devbox-fixture-tool" "devbox-fixture-media" "sh;id"
assert_eq "2" "$srv_rc" "a token holding a shell metacharacter is refused"
assert_ok "the refusal names the token it refused" \
  contains "refusing 'sh;id' as a requirement" "$srv_out"
assert_ok "and names the three forms that are legal" \
  contains "write an absolute path, a name, or name=version" "$srv_out"
assert_eq "0" "$(docker_runs)" "and no container was started for the valid tokens ahead of it"

# A path that is not absolute is not a path token, and as a name it holds a
# slash. Neither form accepts it, which is what keeps `../` out of the probe.
run_requires "etc/passwd"
assert_eq "2" "$srv_rc" "a relative path is refused"
assert_eq "0" "$(docker_runs)" "and started no container"

# ── no tokens at all ─────────────────────────────────────────────────────────
#
# A check of nothing reports a pass over nothing, which is the same silent green
# as the incident this file opens with, and it is exactly what a profile whose
# DEVBOX_REQUIRES was emptied by a bad edit sends.
run_requires
assert_eq "2" "$srv_rc" "check-requires with no tokens refuses"
assert_ok "and says why a check of nothing is not a pass" \
  contains "a check of nothing would report a pass over nothing" "$srv_out"
assert_eq "0" "$(docker_runs)" "and started no container"

# ── the same question, asked of THIS machine ─────────────────────────────────
# devbox-runner check-requires asks it of the workspace image, and only the
# host can answer that. A local fallback runs the gate here, so something has
# to ask it of the laptop, or the fallback reproduces the incident this key
# exists to stop: tests ERRORING under a green gate.
RL="$REPO/client/libexec/devbox-requires-local"
# Fixtures live under the file's own $TMP, cleaned by the trap at the top of
# this file. A second `trap ... EXIT` here would REPLACE that one rather than
# add to it, and everything created before this point would then leak on every
# run of this file.
mkdir -p "$TMP/rl/bin"
cat >"$TMP/rl/bin/faketool" <<'FT'
#!/bin/bash
echo "faketool 3.4.5-0+deb13u1"
FT
chmod +x "$TMP/rl/bin/faketool"
# Some tools write their --version banner to STDERR and leave stdout empty,
# which is why the program merges both streams. A fixture that only ever wrote
# to stdout would pass with that merge deleted, so this one writes to stderr
# alone.
cat >"$TMP/rl/bin/stderrtool" <<'FT'
#!/bin/bash
echo "stderrtool 2.0.0" >&2
FT
chmod +x "$TMP/rl/bin/stderrtool"
# Prints 38415, which `3.4.5` matches as a REGULAR EXPRESSION and does not match
# as text, the same fixture shape the image-check tests use.
# A pin that can silently stop pinning is worse than no pin at all.
cat >"$TMP/rl/bin/regextool" <<'FT'
#!/bin/bash
echo "regextool 38415"
FT
chmod +x "$TMP/rl/bin/regextool"

assert_fail "requires-local refuses an empty token list, rather than passing over nothing" \
  bash "$RL"

assert_ok "a path that exists here is ok" \
  bash "$RL" "$TMP/rl/bin/faketool"
assert_fail "a path that does not exist here fails" \
  bash "$RL" "$TMP/rl/no-such-path"

assert_ok "a name on PATH is ok" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" faketool
assert_fail "a name that is not on PATH fails" \
  bash "$RL" definitely-not-a-real-binary-9f3

assert_ok "a name=version whose banner contains the pin is ok" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" faketool=3.4.5
assert_ok "and the Debian epoch is dropped before comparing, as the library rule says" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" faketool=2:3.4.5
assert_fail "a name=version whose banner does not contain the pin fails" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" faketool=9.9.9

assert_ok "a version banner on stderr alone is still seen, as some tools write it" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" stderrtool=2.0.0

assert_fail "the pin is matched as literal text, not as a regular expression" \
  env PATH="$TMP/rl/bin:$PATH" bash "$RL" regextool=3.4.5

out="$(env PATH="$TMP/rl/bin:$PATH" bash "$RL" faketool definitely-not-a-real-binary-9f3 2>&1 || true)"
assert_eq "1" "$(printf '%s\n' "$out" | grep -c '^  ok   faketool$')" \
  "every token is reported, so one unmet token does not hide the ones after it"
assert_eq "1" "$(printf '%s\n' "$out" | grep -c '^  FAIL definitely-not-a-real-binary-9f3')" \
  "and the unmet one names itself"

# With validation absent, `foo;id` falls to the bare-name arm, `command -v
# 'foo;id'` finds nothing, and the program exits 1: exactly what an ordinary
# unmet token also does. assert_fail alone cannot tell a REFUSAL from a
# not-found, so this is asserted on the refusal message and on exit 2
# specifically, the same generalisation tests/lib.sh's own comment records:
# seven assertions stayed green with the function under test deleted outright,
# because the harness read exit 127 as a rejection.
mal_out="$(bash "$RL" 'foo;id' 2>&1)"; mal_rc=$?
assert_eq "2" "$mal_rc" \
  "a token holding a shell metacharacter is refused before anything runs, not merely left unmet"
assert_ok "and the refusal names the token and the allowed characters" \
  contains "refusing 'foo;id' as a requirement" "$mal_out"

# ── every token is validated before ANY token is probed ──────────────────────
#
# The name=version arm RUNS the program a token names, so validating the whole
# list before any probe starts is the only thing standing between a malformed
# LATER token and a program an EARLIER token has already executed. Two
# separate loops make this true. Merging them into one validate-then-dispatch
# pass would still exit 2 on the same malformed token, with the same message,
# so neither the exit code nor the refusal text can tell the two shapes apart:
# only a side effect of the probe itself can. This is the client-side version
# of the check the server side already runs with $(docker_runs), further up in
# this file: a counter of how many times something actually ran, not a reading
# of what the code was asked to run.
# ── the two halves refuse the SAME tokens ────────────────────────────────────
#
# check-requires and requires-local answer one question about one token, the
# first of the workspace image and the second of this laptop. They agreed on
# which ARM a token lands in and not on whether it is a requirement at all:
# every token below holds only characters the client's union character class
# allows, so `/opt/x=1` landed in the client's path arm, was probed with
# `[ -e ]` and reported, while the server refuses it and exits 2. A project
# reading the local answer would commit a DEVBOX_REQUIRES the remote gate can
# never accept.
#
# Both programs are driven over the same list here, in one loop, because the
# defect is a DISAGREEMENT and not a missing check: asserting each side alone
# is what let the two drift.
for tok in "/opt/x=1" "/opt/x:1" "tool/7" "mediatool=3.4.5+x~y=z"; do
  run_requires "$tok"
  assert_eq "2" "$srv_rc" "check-requires refuses '$tok': it is none of the three forms"
  assert_eq "0" "$(docker_runs)" "and started no container for it"
  agree_out="$(bash "$RL" "$tok" 2>&1)"; agree_rc=$?
  assert_eq "2" "$agree_rc" \
    "requires-local refuses '$tok' too, rather than answering a question the server would have refused"
  assert_ok "and its refusal names the token and the three legal forms" \
    contains "refusing '$tok' as a requirement: write an absolute path, a name, or name=version" "$agree_out"
done

# The three legal forms still pass that shape check, so the rule above refuses
# malformed tokens rather than everything. Each is probed for real further up
# this file; here it is only the shape that is asserted, on a path that exists
# and a name that does not, so a rule accidentally tightened to refuse a real
# requirement fails here instead of reading as an unmet one.
shape_rc=0
bash "$RL" "$TMP/rl/bin/faketool" >/dev/null 2>&1 || shape_rc=$?
assert_eq "0" "$shape_rc" "an absolute path is still a legal shape"
shape_rc=0
bash "$RL" "definitely-not-a-real-binary-9f3" >/dev/null 2>&1 || shape_rc=$?
assert_eq "1" "$shape_rc" \
  "a bare name is still a legal shape: unmet is exit 1, never the exit 2 of a refusal"
shape_rc=0
env PATH="$TMP/rl/bin:$PATH" bash "$RL" "faketool=2:3.4.5-0+deb13u1" >/dev/null 2>&1 || shape_rc=$?
assert_eq "0" "$shape_rc" \
  "and a Debian epoch and revision are still a legal pin, which is what the : + and ~ in that arm are for"

MARKER="$TMP/rl/marker-ran"
cat >"$TMP/rl/bin/markertool" <<FT
#!/bin/bash
touch "$MARKER"
echo "markertool 1.0"
FT
chmod +x "$TMP/rl/bin/markertool"

rm -f "$MARKER"
env PATH="$TMP/rl/bin:$PATH" bash "$RL" "markertool=1.0" 'foo;id' >/dev/null 2>&1
mk_rc=$?
assert_eq "2" "$mk_rc" "a valid token followed by a malformed one still exits 2"
assert_ok "and the valid token ahead of it never ran, because the whole list is validated first" \
  test ! -e "$MARKER"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
