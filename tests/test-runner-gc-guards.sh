#!/bin/bash
# devbox-runner is the process that actually destroys data, and every guard in
# it is the LAST guard: the verb is reachable over ssh by anything that can log
# in to the devbox, so a client-side refusal proves nothing about what the
# server accepts. These cases drive the real script and read what it refuses.
#
# Hermetic, and it has to be, because the code under test deletes containers,
# volumes, Postgres roles and databases. Nothing here reaches ssh, docker or the
# network: `docker` is a stub on PATH that answers `ps` and records any other
# verb, and every path exercised below either refuses before docker is reached
# or is a --dry-run, which enumerates and decides without touching anything.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
RUNNER="$(cd .. && pwd)/server/bin/devbox-runner"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
# Two workspaces for one machine id, and a log of every verb that is not `ps`.
# The log is what proves a dry run destroys nothing: a real `docker rm -f` or
# `docker volume rm` would be written into it.
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
if [ "$1" = "ps" ]; then
  printf '%s\n' ws-laptop-app-main-a1b2c3 ws-laptop-worker-old-9f8e7d
  exit 0
fi
echo "$*" >>"$FAKE_DOCKER_LOG"
exit 0
STUB
chmod +x "$TMP/bin/docker"
export FAKE_DOCKER_LOG="$TMP/docker.log"
: >"$FAKE_DOCKER_LOG"

MACHINE_ID=0123456789abcdef0123456789abcdef
KEEP=laptop-app-main-a1b2c3
DOOMED=laptop-worker-old-9f8e7d

# stdout and stderr are captured together, and the status is kept beside them,
# because a refusal is two facts: what it printed, and that it stopped. Captured
# rather than printed, so a refusal message does not read as this file's own
# output in the suite's log.
OUT=""
STATUS=0
run() {
  STATUS=0
  OUT="$(PATH="$TMP/bin:$PATH" "$RUNNER" "$@" 2>&1)" || STATUS=$?
}

# ── the keep-list ────────────────────────────────────────────────────────────
run gc "$MACHINE_ID"
assert_eq "2" "$STATUS" "gc with no keep-list at all refuses"
assert_eq "devbox-runner gc: refusing to run with an empty keep-list: that would delete every workspace this machine owns" \
  "$OUT" "and names the every-workspace consequence"

# A keep-list that matches nothing is the same catastrophe reached by agreement
# failure: a renamed laptop changes every slug the client computes while every
# container keeps the name it was created with.
run gc --dry-run "$MACHINE_ID" laptop-app-main-zzzzzz
assert_eq "3" "$STATUS" "a keep-list that names none of this machine's workspaces is refused"

# ── the slug and the machine id ──────────────────────────────────────────────
run gc "$MACHINE_ID" "$KEEP" --dry-run
assert_eq "2" "$STATUS" "--dry-run typed after the keep-list is refused as a slug, not run as a delete"
run gc 'not hex' "$KEEP"
assert_eq "2" "$STATUS" "a machine id that is not hex is refused"
run ensure-workspace 'ws"; drop database x --' "$MACHINE_ID"
assert_eq "2" "$STATUS" "a slug carrying SQL punctuation is refused on arrival"
run ensure-workspace
assert_eq "2" "$STATUS" "ensure-workspace with no arguments refuses instead of dying on set -u"

# ── the dry run ──────────────────────────────────────────────────────────────
#
# One line per workspace, and the verdict is the same value the real gc acts on:
# a dry run that computed its own answer would stop predicting the run it is
# read to approve.
run gc --dry-run "$MACHINE_ID" "$KEEP"
assert_eq "0" "$STATUS" "a dry run exits 0"
assert_eq "would keep ws-$KEEP
would remove ws-$DOOMED" "$OUT" "a dry run reports one decision per workspace"
assert_eq "" "$(cat "$FAKE_DOCKER_LOG")" \
  "nothing above reached docker for anything but ps: no rm, no volume rm, no exec"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
