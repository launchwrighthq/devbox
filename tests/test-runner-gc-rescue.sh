#!/bin/bash
# `devbox-runner gc-rescue`, the only verb in this repository that removes a LIVE
# workspace, driven end to end together with the three keys that settle it and
# the two units that run it.
#
# The incident it exists for, MEASURED once: the devbox root filesystem
# reached 100% with 0 bytes free, Postgres entered a restart loop and every gate
# on the box died. Nothing was left to reclaim by safe means. `docker builder
# prune -af` freed 0B, `docker image prune -f` freed 0B, `journalctl --vacuum`
# freed 0B, and there were 0 dangling workspace volumes, because
# devbox-volume-gc had already removed every volume it was allowed to remove.
# The mass was LIVE workspaces.
#
# Eviction is NOT free, which is why the stopping rules below are tested harder
# than the removing ones. MEASURED once: workspaces that had to re-sync after a
# collection ran their gates at roughly twice their usual time. Every eviction
# buys disk by spending one developer's next gate, so a pass that took one
# workspace more than it needed spent somebody's afternoon on nothing.
#
# The case this file exists for above all others is the ALLOWLIST. devbox-pgdata
# holds live Postgres data in this same namespace, and a host may hold another
# project's volume, here example-db-data, beside it. The fixture below puts BOTH in
# front of this verb under maximum pressure, and gives each one a mountpoint
# whose mtime makes it the least recently used thing on the box, so a collector
# with a wrong allowlist would take them FIRST. They are proved unreachable, not
# merely unlisted.
#
# Hermetic. Nothing here reaches ssh, docker, df or the network: `docker` and
# `df` are stubs on PATH for the runner, `ssh` and `scp` are stubs for
# install.sh and deploy.sh, and the copy of the runner under test has its two
# absolute host paths redirected into the mktemp dir, on
# test-runner-gc-volumes.sh's rule.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/hostbin" "$TMP/dockerroot" "$TMP/mounts"
LOCKS="$TMP/locks"
CONFIG="$TMP/etc-config"
MOUNTS="$TMP/mounts"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the copy under test ──────────────────────────────────────────────────────
#
# The redirection is ASSERTED, not assumed. A source that renamed either path
# would leave this file driving a program with no fixture behind it, and an
# unreadable /etc/devbox/config is a silent default rather than an error. That
# is the shape of green this repository exists to prevent.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
CONTINUE="$TMP/rescue-continue"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
  -e "s#/run/devbox-rescue-continue#$CONTINUE#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
chmod +x "$RUNNER"
assert_fail "no real /run/devbox-locks survives in the copy under test" \
  grep -q "/run/devbox-locks" "$RUNNER"
assert_fail "and no real /etc/devbox/config survives either" \
  grep -q "/etc/devbox/config" "$RUNNER"
assert_fail "and no real /run/devbox-rescue-continue survives either" \
  grep -q "/run/devbox-rescue-continue" "$RUNNER"
assert_ok "the copy takes its lock inside the fixture directory" \
  grep -q "$LOCKS" "$RUNNER"
assert_ok "and reads its three rescue keys from the fixture config" \
  grep -q "$CONFIG" "$RUNNER"

# ── the fake df ──────────────────────────────────────────────────────────────
#
# It answers `df -P <dir>` in the POSIX six-field form rescue_df reads, and its
# percentage FALLS as volumes are removed. That closed loop is what makes the
# stopping rule testable at all: the verb removes, the disk answers smaller, and
# the verb stops. A df that answered one constant could not tell "stopped at the
# target" apart from "ran out of plan".
cat >"$TMP/hostbin/df" <<'STUB'
#!/bin/bash
if [ -n "${FAKE_DF_FAIL:-}" ]; then
  echo "df: cannot read the filesystem" >&2
  exit 1
fi
if [ -n "${FAKE_DF_GARBAGE:-}" ]; then
  # A df that answers, and answers something no number can be read out of. This
  # is the case that separates "fails closed" from "reads a word as a zero".
  printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
  printf 'devbox-overlay - - - - /\n'
  exit 0
fi
removed=0
if [ -f "${FAKE_DOCKER_LOG:-/dev/null}" ]; then
  removed="$(grep -c '^volume rm ' "$FAKE_DOCKER_LOG" || true)"
fi
pct=$(( ${FAKE_DF_START:-50} - removed * ${FAKE_DF_STEP:-0} ))
[ "$pct" -lt 0 ] && pct=0
avail=$(( 1000000 + removed * 2500000 ))
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 90000000 %d %d%% /\n' "$avail" "$pct"
exit 0
STUB
chmod +x "$TMP/hostbin/df"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# Every invocation is LOGGED before anything is answered, so a case that says
# this verb did nothing is proved by an empty log rather than by an absent
# message. The log is also what the df above counts, so the two stubs agree on
# what has been freed.
cat >"$TMP/hostbin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$FAKE_DOCKER_LOG"
case "$1 $2" in
  "info -f")
    [ -n "${FAKE_DOCKER_INFO_FAIL:-}" ] && exit 1
    printf '%s\n' "$FAKE_DOCKER_ROOT"
    exit 0 ;;
  "volume ls")
    case "$*" in
      *dangling=true*)
        [ -n "${FAKE_DANGLING_FAIL:-}" ] && exit 1
        cat "$FAKE_DANGLING"
        exit 0 ;;
      *)
        [ -n "${FAKE_ALL_FAIL:-}" ] && exit 1
        cat "$FAKE_ALL"
        exit 0 ;;
    esac ;;
  "volume rm")
    # How long one removal takes, so the time budget can be driven. MEASURED:
    # one eviction can take from seconds to minutes.
    [ -n "${FAKE_RM_SLEEP:-}" ] && sleep "$FAKE_RM_SLEEP"
    exit 0 ;;
  "volume inspect")
    # -f '{{.Mountpoint}}' <name>: the name is the last argument.
    v="${!#}"
    [ -d "$FAKE_MOUNTS/$v" ] || exit 1
    printf '%s\n' "$FAKE_MOUNTS/$v"
    exit 0 ;;
  "container inspect")
    grep -qxF "$3" "$FAKE_CONTAINERS" && exit 0
    exit 1 ;;
  "image ls")
    printf '%s\n' "c0ffee1234ab"
    exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/hostbin/docker"

export FAKE_DOCKER_LOG="$TMP/docker.log"
export FAKE_DOCKER_ROOT="$TMP/dockerroot"
export FAKE_DANGLING="$TMP/dangling"
export FAKE_ALL="$TMP/all"
export FAKE_CONTAINERS="$TMP/containers"
export FAKE_MOUNTS="$MOUNTS"
: >"$FAKE_DOCKER_LOG"

# ── the volumes this box holds ───────────────────────────────────────────────
#
# devbox-pgdata is NOT dangling, because the Postgres container references it,
# so the only path that can reach it is tier 2. example-db-data IS dangling, so the
# only path that can reach it is tier 1. One of the two names guards each tier,
# and neither may be removed on any pass.
cat >"$FAKE_DANGLING" <<'EOF'
example-db-data
0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
ws-orphan-a-home
ws-raced-home
EOF
cat >"$FAKE_ALL" <<'EOF'
devbox-pgdata
example-db-data
0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
ws-orphan-a-home
ws-raced-home
ws-old1-home
ws-old2-home
ws-old3-home
ws-locked-home
ws-new1-home
ws-new2-home
ws-new3-home
ws-noread-home
ws-Bad_Slug-home
some-other-projects-volume
EOF
# ws-raced is the workspace that came back between the listing and the removal.
# Every live workspace has a container, which is what makes the eviction path
# remove one before it removes the volume it mounts.
cat >"$FAKE_CONTAINERS" <<'EOF'
ws-raced
ws-old1
ws-old2
ws-old3
ws-locked
ws-new1
ws-new2
ws-new3
EOF

# Last-use times, oldest first, as a fixed epoch so no assertion here depends on
# the day this suite runs. devbox-pgdata and some-other-projects-volume are the
# two OLDEST things on the box: a collector whose allowlist let either through
# would take it before it touched any workspace, which is exactly what the
# allowlist case below has to be able to see.
BASE=1700000000
VOLUME_TIMES=(
  "devbox-pgdata:1"
  "some-other-projects-volume:2"
  "ws-old1-home:10"
  "ws-old2-home:20"
  "ws-old3-home:30"
  "ws-locked-home:40"
  "ws-new1-home:50"
  "ws-new2-home:60"
  "ws-new3-home:70"
)
touch_mounts() {
  local pair name off
  for pair in "${VOLUME_TIMES[@]}"; do
    name="${pair%:*}"; off="${pair#*:}"
    mkdir -p "$MOUNTS/$name"
    touch -d "@$(( BASE + off ))" "$MOUNTS/$name"
  done
}
# ws-noread-home gets no mountpoint at all, so this host cannot say when it was
# last used, and the verb must keep it rather than guess.

# `9>` TRUNCATES the lock file, which resets its mtime, and rescue_last_use
# reads that mtime as "when a gate last started here". So every real pass moves
# the very signal the next pass sorts on. The fixture is put back before each
# run for that reason, or case two would rank on what case one wrote. The pass
# opens <slug>.create the same way since protocol 3, and rescue_last_use reads
# the newer of the two files, so both go.
reset_fixture() {
  touch_mounts
  if [ -d "$LOCKS" ]; then
    find "$LOCKS" -maxdepth 1 \( -name '*.lock' -o -name '*.create' \) ! -name 'locked.lock' -delete 2>/dev/null
    [ -e "$LOCKS/locked.lock" ] && touch -d "@$(( BASE + 40 ))" "$LOCKS/locked.lock"
  fi
  return 0
}

OUT=""
STATUS=0
run() {
  reset_fixture
  STATUS=0
  : >"$FAKE_DOCKER_LOG"
  OUT="$(PATH="$TMP/hostbin:$PATH" "$RUNNER" "$@" 2>&1)" || STATUS=$?
}
out_has() { case "$OUT" in *"$1"*) return 0 ;; esac; return 1; }
log_has() { grep -qxF "$1" "$FAKE_DOCKER_LOG"; }
rm_count() { grep -c '^volume rm ' "$FAKE_DOCKER_LOG" || true; }
log_lines() { wc -l <"$FAKE_DOCKER_LOG" | tr -d ' '; }

set_config() { printf '%s\n' "$@" >"$CONFIG"; }
set_config "DEVBOX_RESCUE_KEEP_RECENT=3"

# ── below the trigger it does nothing, and says so ───────────────────────────
#
# This is what almost every pass on a healthy box does, and the line it prints
# is the whole reason a five minute timer may be pointed at it: a journal full
# of "nothing to do" is how "the pass ran and the disk was fine" stays tellable
# from "the pass never ran".
FAKE_DF_START=50 FAKE_DF_STEP=0 run gc-rescue
assert_eq "0" "$STATUS" "a pass under the trigger exits 0"
assert_ok "and says so, naming both the usage it read and the trigger it compared against" \
  out_has "gc-rescue: nothing to do, usage 50% is under the 92% trigger"
# One docker call, and it is the read that located the filesystem. Nothing was
# pruned, nothing was listed and nothing was removed.
assert_eq "1" "$(log_lines)" "a pass under the trigger asks docker exactly one question and acts on nothing"
assert_ok "and that one question is where docker keeps its data" \
  log_has "info -f {{.DockerRootDir}}"

# 91 against a 92 trigger is the off-by-one that would turn this collector into
# a routine cleaner.
FAKE_DF_START=91 FAKE_DF_STEP=0 run gc-rescue
assert_eq "0" "$STATUS" "one percent under the trigger is still under the trigger"
assert_eq "1" "$(log_lines)" "and still removes nothing"

# ── every value is refused BEFORE anything is measured ───────────────────────
#
# bash's `-ge` and `-le` on a word print an error and answer FALSE, so a typo in
# one of these keys would not fail, it would quietly turn a guard off. These are
# the guards that protect somebody's running work, so each refusal is proved to
# happen with an EMPTY docker log: refused before the first read, not after.
refuse_config() {
  local desc="$1"; shift
  set_config "$@"
  FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue
  assert_eq "2" "$STATUS" "$desc"
  assert_eq "0" "$(log_lines)" "  and it reached neither docker nor df"
}
refuse_config "a trigger of 49 is refused: this verb may not evict live work off a half-empty disk" \
  "DEVBOX_RESCUE_TRIGGER_PCT=49" "DEVBOX_RESCUE_TARGET_PCT=40"
refuse_config "a trigger of 100 is refused: df reports 100% only once the box is already dead" \
  "DEVBOX_RESCUE_TRIGGER_PCT=100" "DEVBOX_RESCUE_TARGET_PCT=80"
refuse_config "a trigger that is not a number is refused rather than read as zero" \
  "DEVBOX_RESCUE_TRIGGER_PCT=ninety" "DEVBOX_RESCUE_TARGET_PCT=80"
refuse_config "a target equal to the trigger is refused: a pass that starts at its target never stops" \
  "DEVBOX_RESCUE_TRIGGER_PCT=92" "DEVBOX_RESCUE_TARGET_PCT=92"
refuse_config "a target above the trigger is refused for the same reason" \
  "DEVBOX_RESCUE_TRIGGER_PCT=92" "DEVBOX_RESCUE_TARGET_PCT=95"
refuse_config "a target of 0 is refused: no real disk reaches it, so the pass takes every workspace it may" \
  "DEVBOX_RESCUE_TRIGGER_PCT=92" "DEVBOX_RESCUE_TARGET_PCT=0"
refuse_config "a target that is not a number is refused" \
  "DEVBOX_RESCUE_TRIGGER_PCT=92" "DEVBOX_RESCUE_TARGET_PCT=eighty"
refuse_config "a keep-recent of 0 is refused: it is the one value that removes the rail entirely" \
  "DEVBOX_RESCUE_KEEP_RECENT=0"
refuse_config "a negative keep-recent is refused" \
  "DEVBOX_RESCUE_KEEP_RECENT=-1"
refuse_config "a keep-recent that is not a number is refused" \
  "DEVBOX_RESCUE_KEEP_RECENT=ten"

# A LEADING ZERO, which is the one malformed value that passed every guard here.
# `[ 010 -lt 1 ]` reads base ten and answers 10, while `$(( ))` and printf's %d
# read the same text as octal. MEASURED against this fixture:
# DEVBOX_RESCUE_KEEP_RECENT=010 was accepted and the pass printed "protecting the
# 7 most recently used (DEVBOX_RESCUE_KEEP_RECENT=8)"; =08 ended the pass with
# `08: value too great for base` after tier 0 had already pruned, so there was no
# summary line at all; and a trigger of 092 beside a target of 080 announced
# "usage 95% is at or over the 0% trigger, collecting down to 0%".
refuse_config "a trigger with a leading zero is refused, because only [ ] reads it as ninety-two" \
  "DEVBOX_RESCUE_TRIGGER_PCT=092" "DEVBOX_RESCUE_TARGET_PCT=080"
refuse_config "a target with a leading zero is refused on that same rule" \
  "DEVBOX_RESCUE_TRIGGER_PCT=92" "DEVBOX_RESCUE_TARGET_PCT=080"
refuse_config "a keep-recent of 010 is refused: the arithmetic below reads it as octal 8, and two workspaces the operator meant to protect are evicted" \
  "DEVBOX_RESCUE_KEEP_RECENT=010"
refuse_config "a keep-recent of 08 is refused: it is not even octal, and it ended a pass on a raw bash arithmetic error" \
  "DEVBOX_RESCUE_KEEP_RECENT=08"

set_config "DEVBOX_RESCUE_TRIGGER_PCT=49" "DEVBOX_RESCUE_TARGET_PCT=40"
FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue
assert_ok "the refusal names the value it read, so a typo is read back rather than guessed at" \
  out_has "refusing '49' as DEVBOX_RESCUE_TRIGGER_PCT"

set_config "DEVBOX_RESCUE_KEEP_RECENT=3"

# A flag typed one field too late must never read as a value this verb acts on.
run gc-rescue --delete-everything
assert_eq "2" "$STATUS" "an unknown flag is refused rather than ignored"
assert_eq "0" "$(log_lines)" "and it reached neither docker nor df"

# ── FAIL CLOSED: an unreadable disk or docker removes nothing ────────────────
#
# A collector that guesses under disk pressure is worse than one that stops,
# because it spends developers' gates against a number it made up.
FAKE_DOCKER_INFO_FAIL=1 FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue
assert_eq "1" "$STATUS" "a docker that will not say where its data root is ends the pass non-zero"
assert_ok "and says so, rather than measuring the wrong filesystem" \
  out_has "docker did not say where its data root is, so this pass measured nothing and removed nothing"
assert_eq "0" "$(rm_count)" "and it removed nothing"

FAKE_DF_FAIL=1 FAKE_DF_START=99 run gc-rescue
assert_eq "1" "$STATUS" "a df that fails ends the pass non-zero"
assert_ok "and names the filesystem it could not read" \
  out_has "df gave no readable usage for $TMP/dockerroot"
assert_eq "0" "$(rm_count)" "and it removed nothing"

# The harder half: a df that SUCCEEDS and answers something no number can be
# read out of. Reading that as a zero would put usage under every trigger and
# report a healthy box; reading it as a large number would evict on a lie.
FAKE_DF_GARBAGE=1 FAKE_DF_START=99 run gc-rescue
assert_eq "1" "$STATUS" "a df whose output will not parse ends the pass non-zero rather than reading it as 0%"
assert_eq "0" "$(rm_count)" "and it removed nothing"

FAKE_DANGLING_FAIL=1 FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue
assert_eq "1" "$STATUS" "a docker that will not list the volumes with no container ends the pass non-zero"
assert_ok "and says which listing it could not get" \
  out_has "docker would not list the volumes with no container, so this pass removed nothing"
assert_eq "0" "$(rm_count)" "and no volume was removed against a listing it never saw"

FAKE_ALL_FAIL=1 FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue
assert_eq "1" "$STATUS" "a docker that will not list all volumes ends the pass non-zero"
assert_eq "0" "$(rm_count)" "and no volume was removed against that listing either"

# ── the dry run changes absolutely nothing ───────────────────────────────────
#
# The lock directory is part of "nothing". This verb can be the first thing to
# run on a freshly installed server, and a dry run that created /run/devbox-locks
# would have left the box changed by a command whose whole promise is that it
# does not.
rm -rf "$LOCKS"
FAKE_DF_START=99 FAKE_DF_STEP=0 run gc-rescue --dry-run
assert_eq "0" "$STATUS" "a dry run exits 0 even on a box that is over its target"
assert_eq "0" "$(rm_count)" "a dry run sends no volume rm at all"
assert_fail "and removes no container either"        log_has "rm -f ws-old1"
assert_fail "and prunes no build cache"              log_has "builder prune -af"
assert_fail "and prunes no image"                    log_has "image prune -f"
assert_fail "and does not create the lock directory" test -d "$LOCKS"
assert_ok "it names the build cache it would prune" \
  out_has "would run docker builder prune -af"
assert_ok "and the dangling images it would prune, with a count" \
  out_has "would remove 1 dangling images with docker image prune -f"
assert_ok "and the anonymous volume it would remove" \
  out_has "would remove 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef: an anonymous volume with no container"
assert_ok "and the orphan it would take past the age floor gc-volumes keeps" \
  out_has "would remove ws-orphan-a-home: no container, and this tier ignores the age floor gc-volumes keeps"
assert_ok "and the least recently used workspace it would evict, with what that costs" \
  out_has "would evict ws-old1-home: last used"
assert_ok "and it says out loud that the real pass acts on a PREFIX of this plan" \
  out_has "so it acts on a prefix of this plan"
# The summary is the one line an operator greps, and on a dry run it has to
# count the PLAN. It read "would evict up to 0" under a plan naming four
# evictions, which told whoever was deciding whether to enable the schedule that
# the pass would take nothing at all.
assert_ok "the summary counts the workspaces the plan would spend, not zero" \
  out_has "usage 99% -> 99%, would evict up to 4, skipped 0 held by a gate, 0 failed"
assert_ok "and the volumes it would reclaim for free" \
  out_has "gc-rescue: reclaimed 3 volumes with no container, 0 re-created while the pass ran"
assert_ok "while still saying plainly that a dry run frees nothing" \
  out_has "freed nothing, a dry run removes nothing"
# The plan a dry run prints is a plan for the run, so the two must agree about
# what may never be touched.
assert_fail "a dry run plans nothing against devbox-pgdata" out_has "devbox-pgdata"
assert_fail "and nothing against example-db-data"                  out_has "example-db-data"

# ── a workspace whose lock a gate holds ──────────────────────────────────────
#
# The lock is taken by THIS shell, on its own fd, before the runner starts.
# flock conflicts between open file descriptions, so the runner's own
# `flock -w 0 9` on the same file fails exactly as it does when a gate is
# mid-run. The mtime is pushed back afterwards so this workspace stays where the
# fixture put it in the eviction order: `exec 9>` truncates, and rescue_last_use
# reads that truncation as a gate starting.
mkdir -p "$LOCKS"
: >"$LOCKS/locked.lock"
exec 8>"$LOCKS/locked.lock"
flock -n 8 || { echo "could not take the fixture lock" >&2; exit 1; }
touch -d "@$(( BASE + 40 ))" "$LOCKS/locked.lock"

# ── maximum pressure: the disk never falls, so every tier runs out ───────────
#
# FAKE_DF_STEP=0 means nothing this pass removes moves the number it watches, so
# the pass works the whole plan and still ends over its target. That is the only
# state in which the allowlist and the keep-recent rail are actually load
# bearing, and it is the state this fixture puts them in.
FAKE_DF_START=95 FAKE_DF_STEP=0 run gc-rescue
assert_eq "1" "$STATUS" \
  "a pass that ran every tier and is still over the target exits non-zero, so the timer's unit goes red"
assert_ok "and it says what is left, rather than leaving an operator to read a log" \
  out_has "still at 95% after every tier, over the 80% target"

# THE case this file exists for. Both names are in front of the verb, both are
# older than every workspace on the box, and the disk never stops asking for
# more. Neither may be removed, and neither may have a container taken.
assert_fail "devbox-pgdata is never removed, at maximum pressure, with the oldest mtime on the box" \
  log_has "volume rm devbox-pgdata"
assert_fail "example-db-data is never removed either, and it reaches this verb by the other tier" \
  log_has "volume rm example-db-data"
assert_fail "and no container of theirs is taken on the way" \
  grep -q "^rm -f devbox-pgdata\|^rm -f example-db-data" "$FAKE_DOCKER_LOG"
assert_fail "a volume that is neither a workspace home nor anonymous is never touched" \
  log_has "volume rm some-other-projects-volume"

# Tier 0 and tier 1, which cost nobody a re-sync, run first and run every time.
assert_ok "the build cache is pruned before any workspace is judged" log_has "builder prune -af"
assert_ok "and the dangling images with it"                          log_has "image prune -f"
assert_ok "an anonymous volume with no container is reclaimed" \
  log_has "volume rm 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
assert_ok "and an orphaned workspace volume, past the age floor gc-volumes keeps" \
  log_has "volume rm ws-orphan-a-home"

# Tier 2, least recently used first.
assert_ok "the least recently used live workspace is evicted"     log_has "volume rm ws-old1-home"
assert_ok "and its container goes first, because it mounts the volume" log_has "rm -f ws-old1"
assert_ok "the second oldest goes too"                            log_has "volume rm ws-old2-home"
assert_ok "and the third"                                         log_has "volume rm ws-old3-home"

# Rail 5: the keep-recent workspaces survive a pass that never reached its
# target and had nothing else left to take.
assert_fail "the most recently used workspace survives maximum pressure" \
  log_has "volume rm ws-new3-home"
assert_fail "and so does the second most recent"  log_has "volume rm ws-new2-home"
assert_fail "and the third, which is the last one DEVBOX_RESCUE_KEEP_RECENT covers" \
  log_has "volume rm ws-new1-home"
assert_ok "the pass says how many it protected and which key decides that" \
  out_has "gc-rescue: 7 live workspaces, protecting the 3 most recently used (DEVBOX_RESCUE_KEEP_RECENT=3)"

# Rail 2: held, skipped, and NAMED. A workspace skipped on every pass has to be
# findable in a journal, or it becomes a leak nobody can see.
assert_fail "a workspace whose lock a gate holds is not evicted" log_has "volume rm ws-locked-home"
assert_fail "and its container is left alone too"                log_has "rm -f ws-locked"
assert_ok "and it is NAMED, with the slug whose lock is held" \
  out_has "keeping ws-locked-home: a gate holds locked's lock"

# The two workspaces this host cannot judge are kept and named as well.
assert_fail "a workspace whose last use cannot be read is never evicted" \
  log_has "volume rm ws-noread-home"
assert_ok "and it says why, because a signal it could not read is not a reason to evict" \
  out_has "keeping ws-noread-home: this host cannot say when noread was last used"
assert_fail "a volume whose slug is not a slug is kept" log_has "volume rm ws-Bad_Slug-home"
assert_ok "and named, rather than ending a rescue pass on a box that is out of disk" \
  out_has "keeping ws-Bad_Slug-home: 'Bad_Slug' is not a workspace slug"

# The orphan that came back under the lock is kept, as gc-volumes keeps it.
assert_fail "an orphan whose container came back under the lock is kept" \
  log_has "volume rm ws-raced-home"
assert_ok "and named"  out_has "keeping ws-raced-home: ws-raced exists again"

# Exactly five removals, and every one of them is accounted for above.
assert_eq "5" "$(rm_count)" "five volumes are removed of the fifteen this box holds, and nothing else is sent"
assert_ok "the summary counts the live evictions apart from the free reclaims" \
  out_has "usage 95% -> 95%, evicted 3, skipped 1 held by a gate, 0 failed"
assert_ok "and the free ones on their own line, because those cost nobody a gate" \
  out_has "gc-rescue: reclaimed 2 volumes with no container, 1 re-created while the pass ran"

# ── it stops the moment it reaches the target ────────────────────────────────
#
# The same fixture, with a df that falls five points per removal. 95 -> 90 -> 85
# -> 80 stops on the third removal, so the fourth and fifth candidates above are
# never taken. Every eviction this rule prevents is a re-sync on somebody's next
# gate that the box did not need to spend.
FAKE_DF_START=95 FAKE_DF_STEP=5 run gc-rescue
assert_eq "0" "$STATUS" "a pass that reached its target exits 0, however much it removed"
assert_eq "3" "$(rm_count)" "it removes three volumes and stops, rather than working the whole plan"
assert_ok "the anonymous volume goes first, because it costs nobody anything" \
  log_has "volume rm 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
assert_ok "then the orphan"                    log_has "volume rm ws-orphan-a-home"
assert_ok "then one live workspace, the least recently used" log_has "volume rm ws-old1-home"
assert_fail "and the pass STOPS: the next candidate keeps its workspace" \
  log_has "volume rm ws-old2-home"
assert_fail "and its container is never taken either" log_has "rm -f ws-old2"
assert_fail "nor the one after that"                  log_has "volume rm ws-old3-home"
assert_ok "the summary says one live workspace was spent, not three" \
  out_has "usage 95% -> 80%, evicted 1, skipped 0 held by a gate, 0 failed"
assert_fail "and devbox-pgdata is untouched on this path too" log_has "volume rm devbox-pgdata"

# ── the keep-recent rail can hold the whole box ──────────────────────────────
#
# 10 is the default, and there are 7 live workspaces. Every one of them is
# protected, so the pass reclaims only what costs nobody a re-sync and then
# reports that it could not reach the target. A rail that was read but never
# compared would pass every case above and fail this one.
set_config "DEVBOX_RESCUE_KEEP_RECENT=10"
FAKE_DF_START=95 FAKE_DF_STEP=0 run gc-rescue
assert_eq "1" "$STATUS" "a pass with nothing left it may touch exits non-zero"
assert_ok "it protects all seven live workspaces" \
  out_has "gc-rescue: 7 live workspaces, protecting the 7 most recently used (DEVBOX_RESCUE_KEEP_RECENT=10)"
assert_fail "so the least recently used one keeps its workspace" log_has "volume rm ws-old1-home"
assert_eq "2" "$(rm_count)" "and only the two volumes that belong to nobody are reclaimed"
assert_ok "the summary reports no live eviction at all" \
  out_has "evicted 0, skipped 0 held by a gate, 0 failed"
set_config "DEVBOX_RESCUE_KEEP_RECENT=3"

exec 8>&-

# ── the three keys, through install.sh and deploy.sh ─────────────────────────
#
# A fake ssh answers the config read-backs, so nothing below opens a connection.
# It sits in a different directory from the docker and df stubs above, which the
# runner cases reach through `run` alone: a df stub on install.sh's PATH would be
# a fixture answering a question this half never asks.
export SSH_LOG="$TMP/ssh.log"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *DEVBOX_RESCUE_TRIGGER_PCT*) printf '%s' "${FAKE_TRIGGER:-}" ;;
  *DEVBOX_RESCUE_TARGET_PCT*)  printf '%s' "${FAKE_TARGET:-}" ;;
  *DEVBOX_RESCUE_KEEP_RECENT*) printf '%s' "${FAKE_KEEP:-}" ;;
  *) printf '' ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"
cp "$TMP/bin/ssh" "$TMP/bin/scp"
PATH="$TMP/bin:$PATH"

plan() { bash "$REPO/server/install.sh" --dry-run "$@" fakehost 2>&1; }

# ── install.sh: the options, both spellings ──────────────────────────────────
out="$(plan --rescue-trigger-pct 88 --rescue-target-pct 70 --rescue-keep-recent 5)"
assert_ok "install.sh --dry-run takes --rescue-trigger-pct as two words" \
  contains "rescue trigger pct: 88 (from --rescue-trigger-pct)" "$out"
assert_ok "and --rescue-target-pct" \
  contains "rescue target pct: 70 (from --rescue-target-pct)" "$out"
assert_ok "and --rescue-keep-recent" \
  contains "rescue keep recent: 5 (from --rescue-keep-recent)" "$out"
assert_ok "and the plan says it would write the trigger, so the plan is not narrower than the run" \
  contains "would write DEVBOX_RESCUE_TRIGGER_PCT=88 to /etc/devbox/config" "$out"
assert_ok "and the target" \
  contains "would write DEVBOX_RESCUE_TARGET_PCT=70 to /etc/devbox/config" "$out"
assert_ok "and the keep-recent floor" \
  contains "would write DEVBOX_RESCUE_KEEP_RECENT=5 to /etc/devbox/config" "$out"

out="$(plan --rescue-trigger-pct=88 --rescue-target-pct=70 --rescue-keep-recent=5)"
assert_ok "the =value spelling reaches the same trigger, the way every other option here is accepted twice" \
  contains "rescue trigger pct: 88 (from --rescue-trigger-pct)" "$out"
assert_ok "and the same target" \
  contains "rescue target pct: 70 (from --rescue-target-pct)" "$out"
assert_ok "and the same keep-recent floor" \
  contains "rescue keep recent: 5 (from --rescue-keep-recent)" "$out"

# ── install.sh: no option, and the two hosts it can meet ─────────────────────
out="$(plan)"
assert_ok "a host that records no window leaves devbox-runner's own 92 standing" \
  contains "not recorded, so devbox-runner gc-rescue uses the 92 it carries" "$out"
assert_ok "and its own 80" \
  contains "not recorded, so devbox-runner gc-rescue uses the 80 it carries" "$out"
assert_ok "and its own 10" \
  contains "not recorded, so devbox-runner gc-rescue uses the 10 it carries" "$out"
assert_ok "and the plan says it writes none of them, rather than inventing a copy to write" \
  contains "would record no DEVBOX_RESCUE_TRIGGER_PCT" "$out"

out="$(FAKE_TRIGGER=88 FAKE_TARGET=70 FAKE_KEEP=5 plan)"
assert_ok "a host that already records a trigger keeps it, so a provision never resets another operator's window" \
  contains "rescue trigger pct: 88 (already set in /etc/devbox/config)" "$out"
assert_ok "and its target" \
  contains "rescue target pct: 70 (already set in /etc/devbox/config)" "$out"
assert_ok "and its keep-recent floor" \
  contains "rescue keep recent: 5 (already set in /etc/devbox/config)" "$out"
assert_ok "and each is reported unchanged rather than rewritten" \
  contains "would leave DEVBOX_RESCUE_TRIGGER_PCT=88 in /etc/devbox/config unchanged" "$out"

# 90, under the watchdog's 95 disk limit: a trigger at or past that limit is
# refused by require_disk_health_limit, which tests/test-install-swap.sh drives.
out="$(FAKE_TRIGGER=88 FAKE_TARGET=70 FAKE_KEEP=5 plan --rescue-trigger-pct 90 --rescue-target-pct 85 --rescue-keep-recent 2)"
assert_ok "the option beats the host's recorded value, on the resolution order every other key follows" \
  contains "rescue trigger pct: 90 (from --rescue-trigger-pct)" "$out"

# ── install.sh: refusals, from the argument and from the host alike ──────────
#
# Every one of these values reaches a root shell on another machine through
# /etc/devbox/config, and is then read by a schedule that removes LIVE
# workspaces. A value this script would not accept must not arrive there by the
# other road, so the host is checked exactly as the arguments are.
for bad in 49 100 9 092 abc; do
  assert_fail "install.sh refuses --rescue-trigger-pct '$bad'" \
    bash "$REPO/server/install.sh" --dry-run --rescue-trigger-pct "$bad" --rescue-target-pct 70 fakehost
done
out="$(plan --rescue-trigger-pct 49 --rescue-target-pct 40 2>&1)" || true
assert_ok "and the refusal names the value, so a typo is read back rather than guessed at" \
  contains "refusing rescue trigger percent '49'" "$out"

for bad in 0 08 abc 7; do
  assert_fail "install.sh refuses --rescue-target-pct '$bad'" \
    bash "$REPO/server/install.sh" --dry-run --rescue-trigger-pct 92 --rescue-target-pct "$bad" fakehost
done
assert_fail "install.sh refuses a target that is not below the trigger" \
  bash "$REPO/server/install.sh" --dry-run --rescue-trigger-pct 80 --rescue-target-pct 92 fakehost
out="$(plan --rescue-trigger-pct 80 --rescue-target-pct 92 2>&1)" || true
assert_ok "and the refusal names both halves of the window" \
  contains "refusing rescue target percent 92 against a trigger of 80" "$out"

for bad in 0 010 abc -1; do
  assert_fail "install.sh refuses --rescue-keep-recent '$bad'" \
    bash "$REPO/server/install.sh" --dry-run --rescue-keep-recent "$bad" fakehost
done
out="$(plan --rescue-keep-recent 0 2>&1)" || true
assert_ok "and that refusal names the value too" \
  contains "refusing rescue keep recent '0'" "$out"

# Half a window is refused rather than completed from whatever the host records.
assert_fail "install.sh refuses a trigger with no target beside it" \
  bash "$REPO/server/install.sh" --dry-run --rescue-trigger-pct 92 fakehost
out="$(plan --rescue-trigger-pct 92 2>&1)" || true
assert_ok "and says which half is missing" \
  contains "refusing half a rescue window" "$out"

# Adopted from the host, which is the road an argument check alone does not
# cover: nothing on this laptop typed these, and they still reach the collector.
assert_fail "a bad trigger already recorded on the host is refused rather than carried forward" \
  env FAKE_TRIGGER=101 FAKE_TARGET=80 bash "$REPO/server/install.sh" --dry-run fakehost
out="$(FAKE_TRIGGER=101 FAKE_TARGET=80 plan 2>&1)" || true
assert_ok "and the refusal names it" contains "refusing rescue trigger percent '101'" "$out"

out="$(FAKE_TRIGGER=40 FAKE_TARGET=30 plan 2>&1)" || true
assert_ok "a trigger under 50 recorded on the host is refused too" \
  contains "refusing rescue trigger percent '40'" "$out"

out="$(FAKE_TRIGGER=70 FAKE_TARGET=90 plan 2>&1)" || true
assert_ok "a window recorded upside down on the host is refused" \
  contains "refusing rescue target percent 90 against a trigger of 70" "$out"

out="$(FAKE_KEEP=0 plan 2>&1)" || true
assert_ok "a keep-recent of 0 already recorded on the host is refused rather than carried forward" \
  contains "refusing rescue keep recent '0'" "$out"

out="$(FAKE_TRIGGER=92 plan 2>&1)" || true
assert_ok "and half a window recorded on the host is refused as well" \
  contains "refusing half a rescue window" "$out"

# ── install.sh: the usage line and the unit table ────────────────────────────
usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
assert_ok "usage names --rescue-trigger-pct, so an operator who mistypes it learns the option exists" \
  contains "--rescue-trigger-pct <n>" "$usage"
assert_ok "and --rescue-target-pct"  contains "--rescue-target-pct <n>" "$usage"
assert_ok "and --rescue-keep-recent" contains "--rescue-keep-recent <n>" "$usage"

out="$(plan)"
assert_ok "the plan says it would deploy the rescue units, by their exact file names" \
  contains "would deploy server/systemd/devbox-rescue-gc.service and server/systemd/devbox-rescue-gc.timer" "$out"

# ── deploy.sh: the keys travel whole, or nothing does ────────────────────────
cat >"$TMP/deploy.conf" <<'CONF'
DEVBOX_DEPLOY_HOST=fakehost
DEVBOX_FEATURES="shellcheck"
DEVBOX_RESCUE_TRIGGER_PCT=88
DEVBOX_RESCUE_TARGET_PCT=70
DEVBOX_RESCUE_KEEP_RECENT=5
CONF
out="$(bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run 2>&1)"
assert_ok "deploy.sh passes the trigger through to install.sh" \
  contains "--rescue-trigger-pct 88" "$out"
assert_ok "and the target"       contains "--rescue-target-pct 70" "$out"
assert_ok "and the keep-recent"  contains "--rescue-keep-recent 5" "$out"
assert_ok "and tells the operator what the schedule will do with the pair, in the developer's terms" \
  contains "past 88% and stops at 70%" "$out"
assert_ok "and that an eviction costs its owner a re-sync" \
  contains "costs each owner one re-sync" "$out"
assert_ok "and how many workspaces the floor holds back whatever the pressure" \
  contains "the 5 most recently used workspaces are never evicted" "$out"

sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"
out="$(bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run 2>&1)"
assert_fail "a config that sets no window passes no option at all, rather than a second copy of the 92" \
  contains "--rescue-trigger-pct" "$out"
assert_ok "and says the host keeps what it records, or the numbers devbox-runner carries" \
  contains "the 92 and 80 devbox-runner carries" "$out"
assert_ok "and the same for the keep-recent floor" \
  contains "the 10 workspaces devbox-runner carries" "$out"

# A value deploy.sh would refuse must never reach the host by this road either.
printf 'DEVBOX_RESCUE_TRIGGER_PCT=49\nDEVBOX_RESCUE_TARGET_PCT=40\n' >>"$TMP/deploy.conf"
: >"$SSH_LOG"
assert_fail "deploy.sh refuses a trigger under 50" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
# The connections are COUNTED, not described. MEASURED once: the sister
# key DEVBOX_VOLUME_GC_MIN_AGE_HOURS was checked against a value class that did
# not exist, so deploy.sh accepted every value and server/install.sh refused it
# many ssh calls later. The test that covered it asserted "before the first ssh"
# and proved only that the deploy failed somewhere.
assert_eq "0" "$(wc -l <"$SSH_LOG" | tr -d ' ')" \
  "and it refuses before the first ssh, so nothing was contacted"
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"

printf 'DEVBOX_RESCUE_TRIGGER_PCT=80\nDEVBOX_RESCUE_TARGET_PCT=92\n' >>"$TMP/deploy.conf"
assert_fail "and a window written upside down" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"

printf 'DEVBOX_RESCUE_TRIGGER_PCT=92\n' >>"$TMP/deploy.conf"
assert_fail "and half a window, which install.sh would otherwise complete from the host" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"

printf 'DEVBOX_RESCUE_KEEP_RECENT=0\n' >>"$TMP/deploy.conf"
: >"$SSH_LOG"
assert_fail "and a keep-recent of 0, which is the one value that removes the rail" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
assert_eq "0" "$(wc -l <"$SSH_LOG" | tr -d ' ')" \
  "and that one is refused before the first ssh too"

# A keep-recent with a LEADING ZERO, which the capacity class accepted: it
# strips every 0 and asks only whether anything is left. MEASURED once:
# DEVBOX_RESCUE_KEEP_RECENT=010 passed every check in deploy.sh, was printed to
# the operator as "the 010 most recently used workspaces are never evicted", and
# was refused by server/install.sh many ssh calls later. That is the hours
# class's own incident, on the key that decides how many workspaces a pass may
# not take.
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"
printf 'DEVBOX_RESCUE_KEEP_RECENT=010\n' >>"$TMP/deploy.conf"
: >"$SSH_LOG"
assert_fail "and a keep-recent with a leading zero, which devbox-runner would subtract as octal 8" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
assert_eq "0" "$(wc -l <"$SSH_LOG" | tr -d ' ')" \
  "and it is refused before the first ssh, rather than by server/install.sh many calls later"

# require_value is the one place all eleven keys are checked, and a class name it
# does not know must be LOUD. MEASURED once: `hours` was such a name, it
# matched no branch, and the check it was called for accepted everything for as
# long as it shipped. Nothing here can see that directly, so the three rescue
# keys are driven through the classes they actually name instead: a class that
# stopped existing would take these with it.
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"
printf 'DEVBOX_RESCUE_TRIGGER_PCT=abc\nDEVBOX_RESCUE_TARGET_PCT=70\n' >>"$TMP/deploy.conf"
assert_fail "deploy.sh refuses a trigger that is not a number at all" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
sed -i -e '/^DEVBOX_RESCUE_/d' "$TMP/deploy.conf"
printf 'DEVBOX_RESCUE_KEEP_RECENT=abc\n' >>"$TMP/deploy.conf"
assert_fail "and a keep-recent that is not a number at all" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run

# ── the units ────────────────────────────────────────────────────────────────
timer="$(cat "$REPO/server/systemd/devbox-rescue-gc.timer")"
assert_ok "the valve checks every five minutes, because a pass under the trigger is one df and an exit" \
  contains "OnUnitActiveSec=5min" "$timer"
assert_ok "and the first check is five minutes after boot, not at boot, because dockerd is still coming up" \
  contains "OnBootSec=5min" "$timer"
assert_ok "and the timer is installed, or it never runs at all" \
  contains "WantedBy=timers.target" "$timer"

service="$(cat "$REPO/server/systemd/devbox-rescue-gc.service")"
assert_ok "the service runs the verb this file drives, under its exact name" \
  contains "ExecStart=/usr/local/bin/devbox-runner gc-rescue" "$service"
assert_ok "as a oneshot, so systemd never starts a second pass over a running one" \
  contains "Type=oneshot" "$service"
# Anchored at the start of a line, because the comment in that file says the
# words "Environment=" while explaining why there is no such setting.
assert_fail "the service sets no Environment=, so each of the three keys keeps exactly one home" \
  grep -q "^Environment=" "$REPO/server/systemd/devbox-rescue-gc.service"
assert_ok "and it points at the deployment options that write those keys" \
  contains "--rescue-trigger-pct" "$service"

# ── the time budget, and the pass that continues it ──────────────────────────
#
# MEASURED over two weeks: dozens of passes were killed by the unit's
# timeout part way through, with no summary line, and each left usage between
# the target and the trigger, where the next pass did nothing.
#
# A budget of 2 and not 1. The pass reads `date +%s`, whole seconds, so a pass
# that starts at x.99 has spent a 1s budget 10ms later, before its first
# removal. MEASURED: 1 run in 6 of this file removed nothing.
set_config "DEVBOX_RESCUE_KEEP_RECENT=3" "DEVBOX_RESCUE_BUDGET_SECONDS=2"
rm -f "$CONTINUE"
FAKE_RM_SLEEP=2.2 FAKE_DF_START=99 FAKE_DF_STEP=1 run gc-rescue
assert_eq "0" "$STATUS" "a pass that stops on its budget exits 0: it did its job for as long as it was allowed to"
assert_eq "1" "$(rm_count)" "it starts no removal once the budget is spent"
assert_ok "it says it stopped on the budget, and that the next pass continues" \
  out_has "stopped on the 2s budget at 98%, over the 80% target, and the next pass continues from here"
assert_ok "and it leaves the marker that makes the next pass continue" test -e "$CONTINUE"

# The next tick reads 88%, under the 92% trigger. Without the marker it does
# nothing; with it, it collects on to the target.
set_config "DEVBOX_RESCUE_KEEP_RECENT=3"
FAKE_DF_START=88 FAKE_DF_STEP=4 run gc-rescue
assert_eq "0" "$STATUS" "the continuing pass exits 0"
assert_ok "it says why it runs under the trigger" \
  out_has "the last pass stopped on its 600s budget before the target, so this pass continues down to 80%"
assert_fail "and it removes something, where a pass with no marker would have done nothing" \
  test "$(rm_count)" -eq 0
assert_ok "reaching the target clears the marker" test ! -e "$CONTINUE"
FAKE_DF_START=88 FAKE_DF_STEP=4 run gc-rescue
assert_ok "so the pass after it is back to doing nothing under the trigger" \
  out_has "gc-rescue: nothing to do, usage 88% is under the 92% trigger"

# A marker is never a reason to collect below the target.
: >"$CONTINUE"
FAKE_DF_START=70 FAKE_DF_STEP=4 run gc-rescue
assert_ok "a marker on a disk already under the target does nothing" \
  out_has "gc-rescue: nothing to do, usage 70% is under the 92% trigger"
assert_ok "and is cleared" test ! -e "$CONTINUE"

refuse_config "a budget of 0 is refused: it would stop every pass before its first removal" \
  "DEVBOX_RESCUE_BUDGET_SECONDS=0"
refuse_config "a budget that is not a number is refused" \
  "DEVBOX_RESCUE_BUDGET_SECONDS=ten"
set_config "DEVBOX_RESCUE_KEEP_RECENT=3"

# The unit's timeout must sit above the budget plus one slow eviction, or the
# timeout, not the budget, ends the pass. The unit gives that eviction five
# minutes.
timeout_min="$(sed -n 's/^TimeoutStartSec=\([0-9]*\)min$/\1/p' "$REPO/server/systemd/devbox-rescue-gc.service")"
assert_ok "TimeoutStartSec leaves the 600s default budget five minutes for one slow eviction" \
  test "$(( ${timeout_min:-0} * 60 ))" -ge 900

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
