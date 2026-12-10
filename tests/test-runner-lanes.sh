#!/bin/bash
# Lanes on the host's collectors (docs/specs/2026-11-13-late-binding-queue-design.md
# section 5.3, rows R14 and R15).
#
# A lane is a whole workspace with its own slug: its own container, its two
# volumes and its Postgres role. MEASURED: several runs of one worktree waited
# on one host's lock for tens of minutes while that host ran at about a third of
# its CPU, so a worktree now holds up to DEVBOX_LANES workspaces per target. gc,
# gc-volumes and gc-rescue needed no change for that, because each already
# treats a slug as one workspace. This file proves it with real lane slugs from
# the library: gc removes a lane its keep-list leaves out, whole, and keeps the
# rest, and gc-rescue evicts the least recently used lane first.
#
# Hermetic. docker and df are stubs first on PATH that record every call, and
# the runner is a copy whose host paths point into one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/mounts" "$TMP/dockerroot"
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

FAKE="$TMP/fake"
CONFIG="$TMP/etc-config"
LOCKS="$TMP/locks"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
    -e "s#/run/devbox-rescue-continue#$TMP/rescue-continue#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the copy takes no real lock" grep -q "/run/devbox-locks" "$RUNNER"
assert_fail "and reads no real /etc/devbox/config" grep -q "/etc/devbox/config" "$RUNNER"

MID=0123456789abcdef
mapfile -t LANE < <(devbox_lane_slugs laptop "$MID" app /work/app 3)
assert_eq "3" "${#LANE[@]}" "the library gives three lane slugs for one worktree"

# docker: every call is logged. `ps` lists $FAKE_PS, `volume ls` lists
# $FAKE_VOLUMES (with no dangling volume), `volume inspect -f` gives a mount
# under $TMP/mounts when one exists, and every other call succeeds and prints
# nothing, which is an empty psql answer.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$1 ${2-}" in
  "ps "*) cat "$FAKE_PS"; exit 0 ;;
  "info -f") printf '%s\n' "$FAKE_ROOT"; exit 0 ;;
  "volume ls")
    case "$*" in *dangling=true*) exit 0 ;; esac
    cat "$FAKE_VOLUMES"; exit 0 ;;
  "volume inspect")
    if [ "$3" = -f ]; then
      [ -d "$FAKE_MOUNTS/${!#}" ] || exit 1
      printf '%s\n' "$FAKE_MOUNTS/${!#}"
    fi
    exit 0 ;;
  "image ls") exit 0 ;;
esac
[ "${1-} ${2-}" != "exec -i" ] || cat >/dev/null
exit 0
STUB
# df: the usage falls by $FAKE_DF_STEP points for every `volume rm` so far.
cat >"$TMP/bin/df" <<'STUB'
#!/bin/bash
removed="$(grep -c '^volume rm ' "$DOCKER_LOG")"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 90000000 1000000 %d%% /\n' "$(( FAKE_DF_START - removed * FAKE_DF_STEP ))"
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/df"
export DOCKER_LOG="$TMP/docker.log" FAKE_PS="$TMP/ps" FAKE_VOLUMES="$TMP/volumes" \
  FAKE_MOUNTS="$TMP/mounts" FAKE_ROOT="$TMP/dockerroot" FAKE_DF_START=95 FAKE_DF_STEP=20

out=""; rc=0
runner() {
  : >"$DOCKER_LOG"
  out="$(env PATH="$TMP/bin:$PATH" bash "$RUNNER" "$@" 2>&1)"
  rc=$?
}
logged() { grep -qxF -- "$1" "$DOCKER_LOG"; }

# ═══ R14: gc removes a lane the keep-list leaves out ═════════════════════════
#
# The client keeps lanes 1 to DEVBOX_LANES. With DEVBOX_LANES lowered to 1, lane
# 2's slug is not on the list, and its whole workspace goes.
printf 'ws-%s\nws-%s\n' "${LANE[0]}" "${LANE[1]}" >"$FAKE_PS"
runner gc --dry-run "$MID" "${LANE[0]}"
assert_eq "0" "$rc" "a dry run with lane 1 alone on the keep-list"
assert_eq "would keep ws-${LANE[0]}
would remove ws-${LANE[1]}" "$out" "plans lane 1 kept and lane 2 removed"

runner gc "$MID" "${LANE[0]}"
assert_eq "0" "$rc" "gc with lane 1 alone on the keep-list"
assert_ok "removes lane 2's container" logged "rm -f ws-${LANE[1]}"
assert_ok "  and its home volume" logged "volume rm ws-${LANE[1]}-home"
assert_ok "  and its docker volume" logged "volume rm ws-${LANE[1]}-docker"
ident2="$(devbox_pg_ident "${LANE[1]}")"
assert_ok "  and its own Postgres role, by lane 2's ident" \
  grep -qF "drop role if exists \"$ident2\"" "$DOCKER_LOG"
assert_fail "and touches nothing of lane 1" grep -q "ws-${LANE[0]}\b" <(grep -v '^ps ' "$DOCKER_LOG")
assert_fail "  nor lane 1's role" grep -qF "$(devbox_pg_ident "${LANE[0]}")\"" "$DOCKER_LOG"

runner gc "$MID" "${LANE[0]}" "${LANE[1]}"
assert_fail "a keep-list with both lanes removes neither" grep -q '^rm -f ' "$DOCKER_LOG"

# A lane the run holds is skipped, by its own lock, while gc removes another.
mkdir -p "$LOCKS"
exec 7>"$LOCKS/${LANE[1]}.lock"
flock 7
runner gc "$MID" "${LANE[0]}"
exec 7>&-
assert_ok "gc skips lane 2 while a run holds lane 2's lock" contains "skipping ws-${LANE[1]}: a gate holds its lock" "$out"
assert_fail "  and removes nothing of it" logged "rm -f ws-${LANE[1]}"

# ═══ R15: gc-rescue evicts the least recently used lane first ════════════════
#
# Three lanes of one worktree, last used in the order lane 2, lane 3, lane 1.
# The disk is at 95 %, past the 92 % trigger, and one eviction brings it to 75 %,
# under the 80 % target, so the pass evicts exactly one lane.
: >"$FAKE_PS"
: >"$FAKE_VOLUMES"
BASE=1700000000
for k in 0 1 2; do
  printf 'ws-%s-home\n' "${LANE[k]}" >>"$FAKE_VOLUMES"
  mkdir -p "$TMP/mounts/ws-${LANE[k]}-home"
done
touch -d "@$((BASE + 30))" "$TMP/mounts/ws-${LANE[0]}-home"
touch -d "@$((BASE + 10))" "$TMP/mounts/ws-${LANE[1]}-home"
touch -d "@$((BASE + 20))" "$TMP/mounts/ws-${LANE[2]}-home"
rm -rf "$LOCKS"
printf 'DEVBOX_RESCUE_KEEP_RECENT=1\n' >"$CONFIG"
runner gc-rescue --dry-run
assert_eq "0" "$rc" "a dry run plans the eviction"
order="$(grep -oE 'ws-[a-z0-9-]+-home' <<<"$(grep '^would evict' <<<"$out")" | tr '\n' ' ')"
assert_eq "ws-${LANE[1]}-home ws-${LANE[2]}-home " "$order" \
  "the plan ranks lane 2, the oldest, before lane 3, and protects lane 1, the newest"
runner gc-rescue
assert_eq "0" "$rc" "the real pass"
assert_ok "evicts lane 2, the least recently used" logged "volume rm ws-${LANE[1]}-home"
assert_eq "1" "$(grep -c '^volume rm ws-.*-home$' "$DOCKER_LOG")" "  and stops there, at the target"

# A lane whose run started a moment ago is the newest, whatever its volume says.
rm -rf "$LOCKS"; mkdir -p "$LOCKS"
: >"$LOCKS/${LANE[1]}.create"
runner gc-rescue
assert_ok "a lane ensure-workspace opened just now is not the one evicted" \
  logged "volume rm ws-${LANE[2]}-home"
assert_fail "  and lane 2 keeps its volume" logged "volume rm ws-${LANE[1]}-home"
: >"$CONFIG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
