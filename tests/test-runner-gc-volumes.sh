#!/bin/bash
# `devbox-runner gc-volumes` is the only destructive verb in this repository that
# runs on a SCHEDULE, with nobody reading its output at the moment it acts. Every
# other destructive path waits for an operator to type it. So its guards are not
# guards against a mistyped command; they are the whole reason a timer may be
# pointed at it, and each one is driven here.
#
# The leak it closes, MEASURED once: cmd_gc walks CONTAINERS and removes each
# one's volume beside it, so a container that went away by any other path left
# its volume behind with nothing that would ever look at it again. Dozens of
# such volumes held most of the disk, the root filesystem reached 100%, and a
# gate failed on a cache write that named neither the disk nor the cause.
#
# Hermetic. Nothing here reaches ssh, docker or the network: `docker` is a stub
# on PATH, and the copy of the runner under test has its two absolute host paths
# redirected into the mktemp dir, on test-workspace-memory.sh's rule.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
LOCKS="$TMP/locks"
CONFIG="$TMP/etc-config"

# ── the copy under test ──────────────────────────────────────────────────────
#
# The redirection is ASSERTED, not assumed. A source that renamed either path
# would leave this file driving a program with no fixture behind it, and an
# unreadable /etc/devbox/config is a silent default rather than an error. That is
# the shape of green this repository exists to prevent.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
chmod +x "$RUNNER"
assert_fail "no real /run/devbox-locks survives in the copy under test" \
  grep -q "/run/devbox-locks" "$RUNNER"
assert_ok "the copy takes its lock inside the fixture directory" \
  grep -q "$LOCKS" "$RUNNER"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# It answers the three reads gc-volumes makes and LOGS every write. The log is
# what proves the negative cases: a volume that this file says was kept must have
# no `volume rm` line, and a dry run must have no write line at all.
#
# CreatedAt comes from a per-volume file rather than one date, because the age
# floor is the guard that separates an orphan from a workspace whose container is
# still being created, and a single date could not drive both sides of it.
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "volume ls")
    cat "$FAKE_DANGLING"
    exit 0 ;;
  "volume inspect")
    # -f '{{.CreatedAt}}' <name>: the name is the last argument.
    v="${!#}"
    [ -f "$FAKE_TIMES/$v" ] || exit 1
    cat "$FAKE_TIMES/$v"
    exit 0 ;;
  "container inspect")
    # Succeeds only for a container this fixture says exists, which is what the
    # under-lock re-check reads.
    grep -qxF "$3" "$FAKE_CONTAINERS" && exit 0
    exit 1 ;;
esac
echo "$*" >>"$FAKE_DOCKER_LOG"
exit 0
STUB
chmod +x "$TMP/bin/docker"

export FAKE_DOCKER_LOG="$TMP/docker.log"
export FAKE_DANGLING="$TMP/dangling"
export FAKE_CONTAINERS="$TMP/containers"
export FAKE_TIMES="$TMP/times"
mkdir -p "$FAKE_TIMES"

iso_ago() { date -u -d "@$(( $(date +%s) - $1 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ; }

# Seven volumes, one per branch of the verb.
cat > "$FAKE_DANGLING" <<'EOF'
ws-old-a-home
ws-old-b-home
ws-young-home
ws-locked-home
ws-raced-home
ws-badtime-home
some-other-projects-volume
EOF
printf '%s\n' "$(iso_ago 100)" > "$FAKE_TIMES/ws-old-a-home"
printf '%s\n' "$(iso_ago 100)" > "$FAKE_TIMES/ws-old-b-home"
printf '%s\n' "$(iso_ago 2)"   > "$FAKE_TIMES/ws-young-home"
printf '%s\n' "$(iso_ago 100)" > "$FAKE_TIMES/ws-locked-home"
printf '%s\n' "$(iso_ago 100)" > "$FAKE_TIMES/ws-raced-home"
printf '%s\n' "not a date"     > "$FAKE_TIMES/ws-badtime-home"
printf '%s\n' "$(iso_ago 100)" > "$FAKE_TIMES/some-other-projects-volume"
# ws-raced-home is the workspace that came back between the listing and the
# removal. Its container exists, so the under-lock re-check must keep it.
printf '%s\n' "ws-raced" > "$FAKE_CONTAINERS"

OUT=""
STATUS=0
run() {
  STATUS=0
  : >"$FAKE_DOCKER_LOG"
  OUT="$(PATH="$TMP/bin:$PATH" "$RUNNER" "$@" 2>&1)" || STATUS=$?
}
removed_lines() { grep -c "^volume rm " "$FAKE_DOCKER_LOG"; }
was_removed() { grep -qxF "volume rm $1" "$FAKE_DOCKER_LOG"; }

# ── the age floor, which is the guard that makes a timer safe ────────────────
#
# `--older-than 48h` is the typo to expect, and an hours field that reached
# $(( )) as 0 would delete every orphan the instant it was created, racing the
# `docker run` that is still creating its container.
run gc-volumes --older-than 48h
assert_eq "2" "$STATUS" "an age floor with a unit letter is refused, not read as 0 hours"
run gc-volumes --older-than 0
assert_eq "2" "$STATUS" "an age floor of 0 hours is refused"
run gc-volumes --older-than ""
assert_eq "2" "$STATUS" "an empty age floor is refused"
run gc-volumes --older-than -5
assert_eq "2" "$STATUS" "a negative age floor is refused"
assert_eq "0" "$(removed_lines)" "and none of those refusals reached docker"

run gc-volumes --delete-everything
assert_eq "2" "$STATUS" "an unknown flag is refused rather than ignored"

# ── the dry run destroys nothing ─────────────────────────────────────────────
run gc-volumes --dry-run
assert_eq "0" "$STATUS" "a dry run exits 0"
assert_eq "0" "$(removed_lines)" "a dry run sends no volume rm at all"
case "$OUT" in *"would remove ws-old-a-home"*) _pass "a dry run names what it would remove" ;;
  *) _fail "a dry run names what it would remove" "not in: $OUT" ;; esac
case "$OUT" in *"would keep ws-young-home"*) _pass "and names what the floor holds back, with its age" ;;
  *) _fail "and names what the floor holds back, with its age" "not in: $OUT" ;; esac

# ── the real pass ────────────────────────────────────────────────────────────
#
# The lock on `locked` is taken by THIS shell, on its own fd, before the runner
# starts. flock conflicts between open file descriptions, so the runner's own
# `flock -w 0 9` on the same file fails exactly as it does when a gate is mid-run.
mkdir -p "$LOCKS"
exec 8>"$LOCKS/locked.lock"
flock -n 8 || { echo "could not take the fixture lock" >&2; exit 1; }

run gc-volumes
assert_eq "0" "$STATUS" \
  "a pass that removed volumes exits 0, unlike reconcile, which reports by failing"

assert_ok "an orphan past the floor is removed"      was_removed ws-old-a-home
assert_ok "and so is the second one"                 was_removed ws-old-b-home
assert_fail "a volume under the age floor is kept"   was_removed ws-young-home
assert_fail "a volume whose lock a gate holds is kept" was_removed ws-locked-home
assert_fail "a volume whose container came back is kept" was_removed ws-raced-home
assert_fail "a volume whose creation time will not parse is kept" was_removed ws-badtime-home
# The name check is anchored in bash rather than handed to docker's name filter,
# which is an unanchored regex. A volume this verb did not create is never its
# to remove, whoever left it behind.
assert_fail "a dangling volume that is not a workspace home is never touched" \
  was_removed some-other-projects-volume
assert_eq "2" "$(removed_lines)" "exactly two of the seven are removed, and nothing else is sent"

case "$OUT" in *"keeping ws-locked-home: a gate holds locked's lock"*)
  _pass "the skipped workspace is NAMED, so a volume held every pass is findable" ;;
  *) _fail "the skipped workspace is NAMED" "not in: $OUT" ;; esac
case "$OUT" in *"keeping ws-raced-home: ws-raced exists again"*)
  _pass "and so is the one that came back under the lock" ;;
  *) _fail "and so is the one that came back under the lock" "not in: $OUT" ;; esac

# A pass that did nothing still says so. A timer's whole record is its journal,
# and "there was nothing to do" has to be tellable from "the pass never ran".
case "$OUT" in *"gc-volumes: removed 2, kept 1 under the 48h floor, 1 held by a gate, 1 re-created, 1 unreadable, 0 failed"*)
  _pass "the summary line counts every branch, on a pass nobody was watching" ;;
  *) _fail "the summary line counts every branch" "not in: $OUT" ;; esac

exec 8>&-

# ── the floor is a floor, not a decoration ───────────────────────────────────
#
# The same fixture with a wider floor must keep the orphans it removed above.
# Without this, a floor that was read but never compared would pass every case
# in this file.
run gc-volumes --older-than 200
assert_eq "0" "$(removed_lines)" "a floor above every volume's age removes nothing"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
