#!/bin/bash
# The workspace image manifest, proven with no docker, no host and no network.
#
# Until this manifest existed the image was the one artifact in the system with
# no owner, no contract and no test, and the image is what decides how strong a
# gate is: the first remote run of a project reported green after erroring
# every test that needed a tool the image lacked. So this file covers the three
# pieces that make the image checkable from a laptop. render.sh, which assembles
# the Dockerfile. The pairing of every fragment with a probe, which is what lets
# a layer be proved rather than assumed. And devbox-image-check deriving its
# probes FROM that manifest, which is the property the seven-tool list it used
# to hardcode could never have.
#
# A fake ssh sits first on PATH and RECORDS every argv it is handed, because
# half of what this file asserts is about what did NOT cross to a host. Nothing
# is written outside one mktemp -d, and no docker runs anywhere.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
WS="$REPO/server/workspace"
RENDER="$WS/render.sh"
BASE="$WS/Dockerfile.base"
FEATURES="$WS/features"
CHECK="$REPO/server/bin/devbox-image-check"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

out=""; err=""; rc=0
render() {
  out="$(bash "$RENDER" "$FEATURES" "$BASE" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}

# ── the base first, then the features in the order given ─────────────────────
#
# Asserted by POSITION and not by presence. A fragment may depend on an earlier
# one: claude-code installs an npm package, so the node fragment has to have run
# before it. A render that emitted the right SET in the wrong ORDER satisfies
# every presence check and still dies at `npm: not found`, minutes into a build
# on the host, with nothing on this laptop having noticed.
marker_order() {
  local n acc=""
  while IFS= read -r n; do acc="${acc:+$acc }$n"; done < <(
    printf '%s\n' "$1" | sed -n 's/^# ---- feature: \(.*\) ----$/\1/p')
  printf '%s' "$acc"
}
line_of() { printf '%s\n' "$1" | grep -n -m1 -F -- "$2" | cut -d: -f1; }

render postgres-client node claude-code
assert_eq "0" "$rc" "the shipped manifest renders three of its own features"
assert_eq "postgres-client node claude-code" "$(marker_order "$out")" \
  "the features are emitted in the order the caller named them"

base_at="$(line_of "$out" 'FROM debian')"
first_at="$(line_of "$out" '# ---- feature:')"
assert_ok "the rendered file carries the base's own FROM line" test -n "$base_at"
assert_ok "the base is emitted before the first feature, by line number" \
  test "${base_at:-0}" -lt "${first_at:-0}"

render claude-code node postgres-client
assert_eq "claude-code node postgres-client" "$(marker_order "$out")" \
  "the same three names in another order render in that other order"

# ── the same inputs render the same bytes ────────────────────────────────────
#
# A header that carried a timestamp, a host name or a user would change on every
# run and invalidate the build cache, so a deployment that changed nothing would
# rebuild every layer. Run twice from a different directory, user, host and
# timezone, because a second run one second later would not catch a %H:%M stamp.
bash "$RENDER" "$FEATURES" "$BASE" node python >"$TMP/render-a" 2>/dev/null
(cd "$TMP" && env USER=someone-else HOSTNAME=another-machine TZ=UTC-14 \
  bash "$RENDER" "$FEATURES" "$BASE" node python) >"$TMP/render-b" 2>/dev/null
assert_eq "$(sha256sum <"$TMP/render-a" | cut -d' ' -f1)" \
          "$(sha256sum <"$TMP/render-b" | cut -d' ' -f1)" \
  "two renders of the same inputs are byte identical, so a rebuild is cacheable"

# ── an unknown feature is refused, and refused whole ─────────────────────────
render node no-such-feature
assert_eq "2" "$rc" "an unknown feature exits 2"
assert_ok "the unknown feature is named back" \
  contains "unknown feature 'no-such-feature'" "$err"
assert_ok "and the refusal lists what this checkout does carry" \
  contains "this checkout carries:" "$err"
# The caller pipes this into `docker build -f -`, which starts building the
# moment it reads a FROM. A refusal that arrived after the base had been printed
# would be a build that already ran on half a manifest.
assert_eq "" "$out" "nothing reached stdout, so a caller piping into docker build never builds half a manifest"

# ── a feature name is a path, and it comes out of a config file ──────────────
#
# Whoever owns the machine writes DEVBOX_FEATURES by hand, and render.sh turns
# each word into a path under the features directory. `..` and a leading dash
# are what turn a feature name into a file somewhere else on the disk; a space,
# a semicolon and a pipe are what turn it into a second command.
leaked=""
wrong_reason=""
for bad in '../../etc/passwd' '..' '.' 'node;id' 'node id' 'node|id' '-rf'; do
  render "$bad"
  assert_eq "2" "$rc" "the feature name '$bad' is refused"
  # The exit code alone proves nothing here. Every one of these names is also a
  # name no fragment carries, so a render.sh with its character check deleted
  # exits 2 for all seven anyway, as "unknown feature". The refusal has to be
  # about the NAME.
  contains "refusing feature name '$bad'" "$err" || wrong_reason="$wrong_reason$bad "
  [ -z "$out" ] || leaked="$leaked$bad "
done
assert_eq "" "$wrong_reason" "each is refused AS A NAME, not merely missed as a feature that does not exist"
assert_eq "" "$leaked" "and not one of them wrote a byte to stdout"

# The traversal, with something real at the end of it. Every name above is also
# a name no fragment carries, so the check that matters is what happens when the
# path a name walks to DOES hold a fragment and a probe: a deployment's config
# file is where that name comes from.
mkdir -p "$TMP/traversal/features" "$TMP/traversal/outside"
printf '# a fragment from outside the manifest\nRUN echo FRAGMENT-FROM-OUTSIDE\n' \
  >"$TMP/traversal/outside/evil.Dockerfile"
printf 'evil\n' >"$TMP/traversal/outside/evil.probe"
out="$(bash "$RENDER" "$TMP/traversal/features" "$BASE" '../outside/evil' 2>"$TMP/err")"
rc=$?
err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "a feature name that walks out of the features directory is refused"
assert_fail "and the fragment it points at is not rendered" \
  contains "FRAGMENT-FROM-OUTSIDE" "$out"
assert_ok "the refusal is about the name" contains "refusing feature name" "$err"

# ── every fragment has a probe, and every probe line is a token ──────────────
#
# This is the assertion that stops a feature shipping with no way to prove it
# landed. The manifest is the single source of what the image carries, and a
# fragment whose layer nothing checks puts that promise back where it was:
# written down, never verified.
#
# safe_name and token_form below restate the rule devbox-image-check applies,
# deliberately rather than by reusing it. A manifest that only satisfies the
# resolver shipped beside it proves nothing about the manifest; this is the
# expectation the files are held to, and the controls under it are what keep the
# restatement honest.
safe_name() {
  case "$1" in
    ""|-*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  # An all-dots name passes a per-character check, because every one of its
  # characters is already allowed.
  [ -n "${1//./}" ]
}
# Prints the form's name, or exits non-zero for a line that is no form at all. A
# ${DEVBOX_...} is replaced with a placeholder rather than refused, because
# devbox-image-check fills it from the environment before applying these rules,
# and refusing an empty one is its job rather than this one's.
token_form() {
  local tok="$1" name ver
  while [[ "$tok" =~ \$\{(DEVBOX_[A-Z0-9_]+)\} ]]; do
    tok="${tok//\$\{${BASH_REMATCH[1]}\}/0.0.0}"
  done
  case "$tok" in
    /*)  [ -z "${tok//[A-Za-z0-9._\/-]/}" ] && { printf 'path'; return 0; } ;;
    *=*) name="${tok%%=*}"
         ver="${tok#*=}"
         safe_name "$name" && [ -n "$ver" ] && { printf 'version'; return 0; } ;;
    *)   safe_name "$tok" && { printf 'name'; return 0; } ;;
  esac
  return 1
}
# One token per line. A probe line may hold several space-separated tokens,
# because that is exactly how a project spells DEVBOX_REQUIRES, and a line whose
# first non-blank character is # is a comment.
tokens_of() {
  local line trimmed
  local -a words=()
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    case "$trimmed" in ''|'#'*) continue ;; esac
    read -r -a words <<<"$trimmed"
    printf '%s\n' "${words[@]}"
  done <"$1"
}

assert_eq "path"    "$(token_form /usr/share/zoneinfo)" \
  "a probe naming an absolute path is the path form"
assert_eq "name"    "$(token_form shellcheck)" \
  "a bare name is the name form"
assert_eq "version" "$(token_form "$(grep '^ffmpeg=' "$FEATURES/ffmpeg.probe")")" \
  "the shipped ffmpeg probe is the name=version form, with the deployment's own variable still in it"
# A bare `initdb` passes on an image whose link leads to another major, and the
# feature exists for one major, so both probes read the major back.
assert_eq "initdb=18.
pg_ctl=18." "$(grep -E '^(initdb|pg_ctl)' "$FEATURES/postgres-server-18.probe")" \
  "the postgres-server-18 probe reads the major back from initdb and pg_ctl"
assert_eq "version" "$(token_form "$(grep '^initdb=' "$FEATURES/postgres-server-18.probe")")" \
  "and initdb=18. is the name=version form"
assert_fail "a token holding a shell metacharacter is no form at all" token_form 'a;id'
assert_fail "a name= with nothing after it is no form at all" token_form 'ffmpeg='
assert_fail "a relative path is no form at all" token_form '../etc/passwd'

unpaired=""
for f in "$FEATURES"/*.Dockerfile; do
  [ -e "$f" ] || continue
  n="${f##*/}"; n="${n%.Dockerfile}"
  [ -r "$FEATURES/$n.probe" ] || unpaired="$unpaired$n "
done
orphan=""
empty=""
bad=""
probes_seen=0
for p in "$WS/base.probe" "$FEATURES"/*.probe; do
  [ -e "$p" ] || continue
  probes_seen=$((probes_seen + 1))
  if [ "$p" != "$WS/base.probe" ]; then
    n="${p##*/}"; n="${n%.probe}"
    [ -r "$FEATURES/$n.Dockerfile" ] || orphan="$orphan$n "
  fi
  count=0
  while IFS= read -r tok; do
    count=$((count + 1))
    token_form "$tok" >/dev/null || bad="$bad${p##*/}:$tok "
  done < <(tokens_of "$p")
  [ "$count" -gt 0 ] || empty="$empty${p##*/} "
done
assert_ok "the manifest holds probe files at all, so the three loops above asserted something" \
  test "$probes_seen" -gt 1
assert_eq "" "$unpaired" "every features/<name>.Dockerfile has a features/<name>.probe beside it"
assert_eq "" "$orphan"   "and every probe has the fragment whose layer it proves"
assert_eq "" "$empty"    "no probe is comments only: a feature with no token ships with nothing to prove it landed"
assert_eq "" "$bad"      "every probe line is one of the three DEVBOX_REQUIRES token forms"

# render.sh enforces the same pairing at render time, on a manifest it has never
# seen. That is what keeps a feature's three files whole once a deployment
# points DEVBOX_EXTRA_DOCKERFILE or its own directory at something else.
mkdir -p "$TMP/manifest"
printf '# a fragment with no probe beside it\nRUN true\n' >"$TMP/manifest/orphan.Dockerfile"
out="$(bash "$RENDER" "$TMP/manifest" "$BASE" orphan 2>"$TMP/err")"; rc=$?; err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "render.sh refuses a fragment that has no probe beside it"
assert_ok "and says that nothing could have proved that layer landed" \
  contains "devbox-image-check could never prove it landed" "$err"

# ── a feature that pins refuses an empty value ───────────────────────────────
#
# The guard is EXTRACTED FROM THE SHIPPED FRAGMENT AND RUN, not matched as text.
# An unset ARG expands to an empty string, which turns the install into
# `ffmpeg=*`: the latest on the day of the build, with no error at all, and a
# pin that can silently stop pinning is worse than no pin. A grep for the words
# `test -n` would keep reporting green over a guard whose branch had stopped
# exiting.
argc=0
unguarded=""
permissive=""
strict=""
for f in "$FEATURES"/*.Dockerfile; do
  [ -e "$f" ] || continue
  while IFS= read -r a; do
    # ARG NAME=default carries its own value and needs no guard.
    case "$a" in *=*) continue ;; esac
    argc=$((argc + 1))
    # Matched to the closing brace rather than to `exit 1`, so a guard whose
    # branch has stopped exiting non-zero is EXTRACTED AND RUN, and reported
    # as a guard that lets an empty pin through rather than as no guard at all.
    guard="$(grep -o "test -n \"\\\$$a\".*; }" "$f" | head -1)"
    if [ -z "$guard" ]; then unguarded="$unguarded${f##*/}:$a "; continue; fi
    env "$a=" bash -c "$guard" >/dev/null 2>&1 && permissive="$permissive${f##*/}:$a "
    env "$a=7:7.1.0" bash -c "$guard" >/dev/null 2>&1 || strict="$strict${f##*/}:$a "
    # toupper, because docker accepts `arg` as readily as `ARG`, and deploy.sh
    # reads these declarations the same way.
  done < <(awk 'toupper($1) == "ARG" { print $2 }' "$f")
done
assert_ok "at least one fragment declares a pin, so the loop above asserted something" \
  test "$argc" -gt 0
assert_eq "" "$unguarded"  "every fragment declaring a defaultless ARG carries the empty-value guard"
assert_eq "" "$permissive" "and that guard, run with the value empty, exits non-zero"
assert_eq "" "$strict"     "and lets a real pin through"

# ── devbox-image-check derives its probes from the feature list ──────────────
#
# The seven tools it used to hardcode were a THIRD copy of a requirement written
# nowhere authoritative, and a third copy is the one that goes stale: a feature
# added to the manifest could never add its own check. The fake ssh answers
# every probe and records the argv, so what is asserted below is the SET of
# probes the file chose to run.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
# The pin is compared on the machine that started the check, so a version probe
# needs an answer that looks like a real banner rather than a bare number.
case "$*" in
  *"ffmpeg --version"*) printf 'ffmpeg version 7.1.0-0+deb13u1 Copyright (c) 2000-2025 the FFmpeg developers\n' ;;
  *--version*)          printf 'v1.0.0\n' ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"

log=""
image_check() {
  : >"$TMP/ssh.log"
  out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$TMP/ssh.log" \
    DEVBOX_FEATURES_DIR="$FEATURES" DEVBOX_FFMPEG_VERSION=7:7.1.0 \
    bash "$CHECK" fake-host devbox-workspace-base:latest "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  log="$(cat "$TMP/ssh.log")"
  return 0
}

image_check postgres-client
assert_eq "0" "$rc" "an image that answers every probe passes"
assert_ok "the feature's own probe ran" contains "command -v psql" "$log"
assert_fail "a feature the list does not name is not probed" contains "command -v shellcheck" "$log"
# base.probe exists because a feature list names FEATURES. socat and the dev
# user are in the base, so nothing derived from that list would ever check them,
# and an image without socat fails at the runner's 127.0.0.1:5435 forwarder
# minutes into a gate, reported as a database error.
assert_ok "the base's probes run under every feature list" contains "command -v socat" "$log"
assert_ok "including the dev user, checked as a path because it is not a program" \
  contains "test -e /home/dev" "$log"

image_check postgres-client shellcheck
assert_ok "adding a feature to the list adds its probe" contains "command -v shellcheck" "$log"
assert_ok "and the feature that was already there is still probed" contains "command -v psql" "$log"

# A pinned feature is where the derivation has to carry a value as well as a
# name, and the value is the one thing that must NOT travel: the binary reports
# its own version, and the comparison happens on the machine that started the
# check.
image_check ffmpeg
assert_eq "0" "$rc" "a pinned feature whose binary reports the pin passes"
assert_ok "the pinned binary is asked for its version" contains "ffmpeg --version" "$log"
assert_ok "and the second binary in that package is probed too" contains "command -v ffprobe" "$log"
assert_ok "the pin is compared here, not on the host" contains "matching the pin 7.1.0" "$out"
assert_fail "the pin itself never reaches the remote shell" contains "7:7.1.0" "$log"
assert_fail "nor does it with the epoch stripped" contains "7.1.0" "$log"

image_check no-such-feature
assert_eq "2" "$rc" "a feature with no probe is a refusal, not a check that is skipped"
assert_ok "the unknown feature is named" contains "unknown feature 'no-such-feature'" "$err"
assert_eq "" "$log" "and nothing ran on the host: every probe is collected before one runs"

# The behavioural proof that no list of its own survives in that file. With the
# manifest taken away it can check NOTHING, where a hardcoded list would still
# have had seven tools to fall back on and would have reported a pass.
mkdir -p "$TMP/no-manifest/features"
: >"$TMP/ssh.log"
out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$TMP/ssh.log" \
  DEVBOX_FEATURES_DIR="$TMP/no-manifest/features" \
  bash "$CHECK" fake-host devbox-workspace-base:latest postgres-client 2>"$TMP/err")"
rc=$?
err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "with no manifest beside it, devbox-image-check refuses rather than falling back to a list of its own"
assert_ok "and names the manifest as the thing that is missing" contains "no base probe" "$err"
assert_eq "" "$(cat "$TMP/ssh.log")" "and it probed nothing at all"

# The static half of the same claim. Those seven were ffmpeg, ffprobe, uv,
# socat, psql, node and python3, each written into the file beside a version
# flag. A tool name may only survive in the code if it also names a FEATURE,
# because the file does carry a default FEATURE list, and a list of features is
# not a list of tools.
code="$(grep -v '^[[:space:]]*#' "$CHECK")"
hardcoded=""
for t in ffmpeg ffprobe uv socat psql node python3; do
  # A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
  grep -qw -- "$t" <<<"$code" || continue
  [ -r "$FEATURES/$t.Dockerfile" ] && continue
  hardcoded="$hardcoded$t "
done
assert_eq "" "$hardcoded" "devbox-image-check's code names no tool of its own"
assert_fail "and pairs no name with a version flag, which is the shape the seven had" \
  grep -qE '(ffmpeg|ffprobe|uv|socat|psql|node|python3)[[:space:]]+-{1,2}version' <<<"$code"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
