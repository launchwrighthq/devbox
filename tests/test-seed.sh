#!/bin/bash
# `devbox-runner seed`, the host half of the seed verb
# (docs/specs/2026-11-15-prep-throughput-design.md, section 3): rows D1, D2, D3
# and D4a, the source rules of section 3.2, and the helper container the copy
# runs in.
#
# MEASURED before it: an agent worktree got a new, empty workspace on every
# target, and its first run sent the whole git common dir and ran the whole
# setup. A seed copies an idle sibling's home volume first. The cases that
# matter most here are the ones where it must copy NOTHING: the source's
# Postgres password, the contents of .ssh and the ledger never cross, a busy
# source is never read, another owner's workspace is never a source, and a copy
# that fails leaves the target as ensure-workspace left it.
#
# The copy runs in a throwaway container, never as host root through the
# volume mountpoints, because host root that walks a workspace volume follows
# any symlink the workspace's code planted there. Two checks hold that: the
# fake docker records every mount of each helper run, and cp, mv, ln, rsync,
# tar, du, find and rm on the runner's own PATH refuse and record any word
# under the fixture volumes. A runner that copied on the host path again fails
# the second check, whatever its tests of the copy say.
#
# Hermetic. docker and those eight tools are stubs on PATH for the runner. The
# fake docker plays the helper container by running its script on the host,
# with each mount target in its words replaced by the volume's fixture
# directory and a PATH without the eight guards. The volume mountpoints are
# directories under one mktemp -d, laid out as docker's local driver lays them
# out (<volume>/_data), and the copy of the runner under test has its two
# absolute host paths redirected into that directory, on
# test-runner-gc-rescue.sh's rule. Nothing runs as root.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/hostbin" "$TMP/helperbin" "$TMP/volumes" "$TMP/labels" "$TMP/pids" "$TMP/pressure" "$TMP/pool"
LOCKS="$TMP/locks"
CONFIG="$TMP/etc-config"
VOLUMES="$TMP/volumes"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# The keys the cases below set one at a time, never inherited from the caller.
unset DEVBOX_SEED_MAX_SECONDS DEVBOX_ADMIT_IO_PRESSURE

# ── the copy under test ──────────────────────────────────────────────────────
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$LOCKS#g" \
  -e "s#^PRESSURE_DIR=/proc/pressure\$#PRESSURE_DIR=$TMP/pressure#" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
chmod +x "$RUNNER"
assert_fail "no real /run/devbox-locks survives in the copy under test" \
  grep -q "/run/devbox-locks" "$RUNNER"
assert_fail "and no real /etc/devbox/config survives either" \
  grep -q "/etc/devbox/config" "$RUNNER"
assert_eq "1" "$(grep -c "^PRESSURE_DIR=$TMP/pressure\$" "$RUNNER")" \
  "the runner reads the host's pressure through one PRESSURE_DIR line, here a fixture"

# ── the stubs ────────────────────────────────────────────────────────────────
#
# docker answers from the fixture: a container exists while
# $FAKE_LABELS/<name> holds its devbox.machine label, and a volume while
# $FAKE_VOLUMES/<name>/_data is a directory. Every call is logged first, so a
# case that says the seed ran no chown proves it with the log.
#
# `run` is the helper, and it records its pid under FAKE_PIDS by its --name.
# `stop` plays docker stop past its grace: it kills that pid and the processes
# a slow fake cp recorded, and answers "No such container" when none runs.
# Each run writes one line per mount to FAKE_MOUNT_LOG as
# `<mode> <mount>`, and `<mode> option <word>` for an option this stub does
# not know, so a case reads exactly what the helper could reach. A `--mount`,
# a `--privileged`, a `--runtime` or a second network is such an option.
cat >"$TMP/hostbin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$FAKE_DOCKER_LOG"
case "$1" in
  inspect)
    c="${!#}"
    [ -f "$FAKE_LABELS/$c" ] || { echo "Error: No such object: $c" >&2; exit 1; }
    cat "$FAKE_LABELS/$c"
    exit 0 ;;
  volume)
    v="${!#}"
    [ -d "$FAKE_VOLUMES/$v/_data" ] || { echo "Error: No such volume: $v" >&2; exit 1; }
    printf '%s\n' "$FAKE_VOLUMES/$v/_data"
    exit 0 ;;
  ps)
    want=""
    for a in "$@"; do case "$a" in label=devbox.machine=*) want="${a#label=devbox.machine=}" ;; esac; done
    for f in "$FAKE_LABELS"/ws-*; do
      [ -f "$f" ] || continue
      [ "$(cat "$f")" = "$want" ] && printf '%s\n' "${f##*/}"
    done
    exit 0 ;;
  exec)
    exit "${FAKE_CHOWN_RC:-0}" ;;
  stop)
    n="${!#}"
    if [ -s "$FAKE_PIDS/$n" ] && kill -0 "$(cat "$FAKE_PIDS/$n")" 2>/dev/null; then
      # shellcheck disable=SC2046  # each recorded pid is one word, on purpose
      kill -KILL $(cat "$FAKE_PIDS/$n" "$FAKE_PIDS/cp" 2>/dev/null) 2>/dev/null
      rm -f "$FAKE_PIDS/$n" "$FAKE_PIDS/cp"
      printf '%s\n' "$n"
      exit 0
    fi
    echo "Error response from daemon: No such container: $n" >&2
    exit 1 ;;
  run)
    shift
    mounts=() unknown=() opts=() ep="" net=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --rm) opts+=("$1"); shift ;;
        --name) printf '%s\n' "$$" >"$FAKE_PIDS/$2"; opts+=("$1" "$2"); shift 2 ;;
        --pull|--security-opt|--user) opts+=("$1" "$2"); shift 2 ;;
        --network) net="$2"; opts+=("$1" "$2"); shift 2 ;;
        --entrypoint) ep="$2"; opts+=("$1" "$2"); shift 2 ;;
        -v) mounts+=("$2"); shift 2 ;;
        -*) unknown+=("$1"); shift ;;
        *) printf '%s\n' "$1" >"$FAKE_IMAGE_LOG"; shift; break ;;
      esac
    done
    # $1 -c, $2 the script, $3 the name, $4 the mode.
    mode="${4-}"
    printf '%s %s\n' "$mode" "${opts[*]}" >>"$FAKE_OPTS_LOG"
    for m in ${mounts[@]+"${mounts[@]}"}; do printf '%s %s\n' "$mode" "$m" >>"$FAKE_MOUNT_LOG"; done
    for u in ${unknown[@]+"${unknown[@]}"}; do printf '%s option %s\n' "$mode" "$u" >>"$FAKE_MOUNT_LOG"; done
    [ "$net" = none ] || printf '%s option --network %s\n' "$mode" "$net" >>"$FAKE_MOUNT_LOG"
    args=()
    for a in "$@"; do
      for m in ${mounts[@]+"${mounts[@]}"}; do
        v="${m%%:*}" rest="${m#*:}"
        [ "$a" = "${rest%%:*}" ] && a="$FAKE_VOLUMES/$v/_data"
      done
      args+=("$a")
    done
    exec env PATH="$FAKE_HELPER_PATH" "$ep" "${args[@]}" ;;
esac
exit 0
STUB
chmod +x "$TMP/hostbin/docker"

# The guards. Each refuses and records a call with a word under the fixture
# volumes, and runs the real tool for any other word, so the runner keeps the
# tools it needs for its own files.
for tool in cp mv ln rsync tar du find rm; do
  real="$(command -v "$tool")" || real=/bin/false
  {
    printf '#!/bin/bash\n_real=%q\n_tool=%q\n' "$real" "$tool"
    cat <<'STUB'
for a in "$@"; do
  case "$a" in
    *"$FAKE_VOLUMES"*)
      printf '%s %s\n' "$_tool" "$*" >>"$FAKE_HOST_TOUCH"
      echo "$_tool: refused by the fixture: the host walked a volume path" >&2
      exit 1 ;;
  esac
done
exec "$_real" "$@"
STUB
  } >"$TMP/hostbin/$tool"
  chmod +x "$TMP/hostbin/$tool"
done

# Inside the helper: df answers FAKE_DF_AVAIL KiB free, and cp fails AFTER it
# copied, as a disk that fills half way does, when one of its words ends in
# /$FAKE_CP_FAIL. A cp whose word ends in /$FAKE_CP_SLOW waits
# FAKE_CP_SLOW_SECONDS first, as a copy on a busy disk does, with its own pid
# and its sleep's under FAKE_PIDS for the fake docker stop.
cat >"$TMP/helperbin/df" <<'STUB'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 50000000 %s 50%% /\n' "${FAKE_DF_AVAIL:-50000000}"
STUB
{
  printf '#!/bin/bash\n_real=%q\n' "$(command -v cp)"
  cat <<'STUB'
if [ -n "${FAKE_CP_SLOW-}" ]; then
  for a in "$@"; do
    case "$a" in
      */"$FAKE_CP_SLOW")
        sleep "${FAKE_CP_SLOW_SECONDS:-30}" &
        printf '%s %s\n' "$$" "$!" >"$FAKE_PIDS/cp"
        wait "$!"
        break ;;
    esac
  done
fi
if [ -n "${FAKE_CP_FAIL-}" ]; then
  for a in "$@"; do
    case "$a" in
      */"$FAKE_CP_FAIL")
        "$_real" "$@"
        echo "cp: error writing '$a': No space left on device" >&2
        exit 1 ;;
    esac
  done
fi
exec "$_real" "$@"
STUB
} >"$TMP/helperbin/cp"
chmod +x "$TMP/helperbin/df" "$TMP/helperbin/cp"
export FAKE_DOCKER_LOG="$TMP/docker.log" FAKE_LABELS="$TMP/labels" FAKE_VOLUMES="$VOLUMES" \
  FAKE_MOUNT_LOG="$TMP/mounts.log" FAKE_IMAGE_LOG="$TMP/image.log" FAKE_HOST_TOUCH="$TMP/host-touch.log" \
  FAKE_HELPER_PATH="$TMP/helperbin:$PATH" FAKE_OPTS_LOG="$TMP/opts.log" FAKE_PIDS="$TMP/pids" \
  DEVBOX_POOL_DIR="$TMP/pool"
: >"$FAKE_HOST_TOUCH"

# ── the workspaces ───────────────────────────────────────────────────────────
ME=0123456789abcdef
OTHER=fedcba9876543210
home_of() { printf '%s/ws-%s-home/_data' "$VOLUMES" "$1"; }

# A workspace as ensure-workspace leaves it: the image's home and the
# workspace's own Postgres password.
new_ws() {  # <slug> <machine-id>
  local h
  h="$(home_of "$1")"
  mkdir -p "$h/.ssh" "$h/Projects"
  chmod 700 "$h/.ssh"
  printf 'target bashrc\n' >"$h/.bashrc"
  printf 'own password of %s\n' "$1" >"$h/.devbox-pgpassword"
  printf '%s\n' "$2" >"$FAKE_LABELS/ws-$1"
}
# A workspace whose last setup of project app passed, its key file dated $3.
warm_ws() {  # <slug> <machine-id> <key mtime, epoch seconds>
  local h
  new_ws "$1" "$2"
  h="$(home_of "$1")"
  mkdir -p "$h/app/src" "$h/app/node_modules/pkg" "$h/app/.git-common/objects/pack" \
    "$h/app/.git-common/objects/ab" "$h/.devbox/setup" "$h/.devbox/ledger" "$h/.npm/_cacache"
  printf 'source bashrc\n' >"$h/.bashrc"
  printf 'password of the source %s\n' "$1" >"$h/.devbox-pgpassword"
  printf 'a private key a run left\n' >"$h/.ssh/id_fixture"
  printf 'one\n' >"$h/app/src/a.ts"
  printf 'module.exports = 1\n' >"$h/app/node_modules/pkg/index.js"
  printf 'ref: refs/heads/main\n' >"$h/app/.git-common/HEAD"
  printf 'PACK fixture\n' >"$h/app/.git-common/objects/pack/pack-1.pack"
  printf 'loose\n' >"$h/app/.git-common/objects/ab/cdef"
  printf 'cache\n' >"$h/.npm/_cacache/index"
  printf 'file\tvitest\tsrc/a.test.ts\tpass\t1\n' >"$h/.devbox/ledger/app.ledger"
  printf 'setup key of %s\n' "$1" >"$h/.devbox/setup/app.key"
  touch -d "@$3" "$h/.devbox/setup/app.key"
}
# The workspace of a main checkout: its sync sends the real .git with the tree,
# and no .git-common.
main_ws() {  # <slug> <machine-id> <key mtime, epoch seconds>
  local h
  new_ws "$1" "$2"
  h="$(home_of "$1")"
  mkdir -p "$h/app/src" "$h/app/node_modules/pkg" "$h/app/.git/objects/pack" "$h/.devbox/setup"
  printf 'main one\n' >"$h/app/src/a.ts"
  printf 'module.exports = 2\n' >"$h/app/node_modules/pkg/index.js"
  printf 'ref: refs/heads/main\n' >"$h/app/.git/HEAD"
  printf 'PACK of the main checkout\n' >"$h/app/.git/objects/pack/pack-2.pack"
  printf 'setup key of %s\n' "$1" >"$h/.devbox/setup/app.key"
  touch -d "@$3" "$h/.devbox/setup/app.key"
}
# Every path, type, mode and content of a home, so "as ensure-workspace left
# it" is one string comparison.
snapshot() {
  (cd "$1" && find . -printf '%p %y %m\n' | sort && find . -type f -exec sha256sum {} + | sort -k2)
}
# A workspace gc removed. A seeded workspace holds the checkout and the copied
# key, so it is a source for the next seed, and each case below drops the ones
# it seeded to keep its own source in view.
drop_ws() { rm -f "$FAKE_LABELS/ws-$1"; rm -rf "$VOLUMES/ws-$1-home"; }
# A stage the seed left behind: a .devbox-seed.* in the home, or anything
# beside the volume's _data.
stage_left() {
  find "$VOLUMES/ws-$1-home" -mindepth 1 -maxdepth 1 ! -name _data -printf '%f\n'
  find "$(home_of "$1")" -mindepth 1 -maxdepth 1 -name '.devbox-seed.*' -printf '%f\n'
}
# The mounts of the helper runs of the last seed, for one mode.
mounts_of() { awk -v m="$1" '$1 == m { print $1, $2 }' "$FAKE_MOUNT_LOG"; }

out=""; err=""; rc=0
seed() {  # <slug> <machine-id> <project>
  : >"$FAKE_DOCKER_LOG"
  : >"$FAKE_MOUNT_LOG"
  : >"$FAKE_OPTS_LOG"
  rc=0
  out="$(env PATH="$TMP/hostbin:$PATH" bash "$RUNNER" seed "$@" 2>"$TMP/err")" || rc=$?
  err="$(cat "$TMP/err")"
}

SRC=laptop-app-main-a1b2c3
warm_ws "$SRC" "$ME" 1700000000
SRC_HOME="$(home_of "$SRC")"
SRC_SNAP="$(snapshot "$SRC_HOME")"

# ═══ D1: a new workspace is seeded from its warm idle sibling ════════════════
T1=laptop-app-feat-d4e5f6
new_ws "$T1" "$ME"
T1_HOME="$(home_of "$T1")"
seed "$T1" "$ME" app
assert_eq "0" "$rc" "D1: the seed exits 0"
assert_ok "D1: and answers one line, seed copied, naming the source, its MiB and its seconds" \
  grep -qxE "seed copied $SRC [0-9]+ [0-9]+" <<<"$out"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "D1: one line on stdout and nothing else"
assert_eq "one" "$(cat "$T1_HOME/app/src/a.ts" 2>/dev/null)" "D1: the checkout was copied"
assert_eq "module.exports = 1" "$(cat "$T1_HOME/app/node_modules/pkg/index.js" 2>/dev/null)" "D1: node_modules/ was copied"
assert_eq "setup key of $SRC" "$(cat "$T1_HOME/.devbox/setup/app.key" 2>/dev/null)" \
  "D1: the setup key was copied, so the next setup can be skipped"
assert_eq "ref: refs/heads/main" "$(cat "$T1_HOME/app/.git-common/HEAD" 2>/dev/null)" "D1: the git common dir was copied"
assert_eq "loose" "$(cat "$T1_HOME/app/.git-common/objects/ab/cdef" 2>/dev/null)" "D1: and its loose objects"
assert_eq "cache" "$(cat "$T1_HOME/.npm/_cacache/index" 2>/dev/null)" "D1: the npm cache was copied"
assert_eq "PACK fixture" "$(cat "$T1_HOME/app/.git-common/objects/pack/pack-1.pack" 2>/dev/null)" "D1: the packs were copied"
assert_ok "D1: a pack file is a copy, never a hard link, which link(2) refuses across the helper's two mounts" \
  test "$(stat -c %i "$SRC_HOME/app/.git-common/objects/pack/pack-1.pack")" != "$(stat -c %i "$T1_HOME/app/.git-common/objects/pack/pack-1.pack")"
assert_ok "D1: a node_modules/ file is a copy and never a link, so a cache write cannot reach the source" \
  test "$(stat -c %i "$SRC_HOME/app/node_modules/pkg/index.js")" != "$(stat -c %i "$T1_HOME/app/node_modules/pkg/index.js")"
assert_eq "1" "$(stat -c %h "$T1_HOME/app/node_modules/pkg/index.js")" "D1: the node_modules/ file has one link"
assert_eq "source bashrc" "$(cat "$T1_HOME/.bashrc")" "D1: an entry of the image's home is replaced by the source's"
assert_ok "D1: the tree is given to dev inside the new container, as sync-finish does" \
  grep -qx "exec -u root ws-$T1 chown -R dev:dev /home/dev" "$FAKE_DOCKER_LOG"
assert_eq "" "$(stage_left "$T1")" "D1: no stage is left"
assert_eq "$SRC_SNAP" "$(snapshot "$SRC_HOME")" "D1: the source is unchanged"

# ═══ the helper: the copy never runs as host root ════════════════════════════
assert_eq "$(printf '%s\n' "copy ws-$SRC-home:/seed/src:ro" "copy ws-$T1-home:/seed/dst")" "$(mounts_of copy)" \
  "the copy's helper mounts the source read-only and the target read-write, and nothing else"
assert_eq "finish ws-$T1-home:/seed/dst" "$(mounts_of finish)" "the finish mounts the target alone"
assert_fail "no helper run has an option the fixture does not know, a host mount, --privileged or a network" \
  grep -q ' option ' "$FAKE_MOUNT_LOG"
assert_eq "devbox-workspace-base:latest" "$(cat "$FAKE_IMAGE_LOG")" "the helper runs the workspace image of this host"
copy_run="$(sed -n 's/^copy //p' "$FAKE_OPTS_LOG")"
for word in "--network none" "--entrypoint bash" "--pull never" "--name devbox-seed-$T1" "--user 0:0"; do
  assert_ok "the copy's helper runs with $word" contains " $word " " $copy_run "
done
for word in --privileged --runtime "--network host" sysbox; do
  assert_fail "the copy's helper never runs with $word" contains "$word" "$copy_run"
done
assert_eq "" "$(cat "$FAKE_HOST_TOUCH")" "D1: the host ran no cp, mv, ln, rsync, tar, du, find or rm on a volume path"

# ═══ D2: no credential and no run state crosses ══════════════════════════════
assert_eq "own password of $T1" "$(cat "$T1_HOME/.devbox-pgpassword")" \
  "D2: the target keeps its own Postgres password"
assert_fail "D2: the contents of the source's .ssh are not copied" test -e "$T1_HOME/.ssh/id_fixture"
assert_eq "700" "$(stat -c %a "$T1_HOME/.ssh")" "D2: the target keeps its own .ssh, mode 0700"
assert_fail "D2: the ledger is not copied" test -e "$T1_HOME/.devbox/ledger"
assert_fail "D2: no file of the target holds the source's password" \
  grep -rq "password of the source" "$T1_HOME"

# ═══ warm: a workspace that holds the checkout copies nothing ════════════════
T1_SNAP="$(snapshot "$T1_HOME")"
seed "$T1" "$ME" app
assert_eq "0 seed warm" "$rc $out" "a workspace with the project's .git-common answers seed warm"
assert_fail "  and runs no chown" grep -q chown "$FAKE_DOCKER_LOG"
assert_eq "$T1_SNAP" "$(snapshot "$T1_HOME")" "  and changes nothing"

# ═══ section 3.2: what is a source ═══════════════════════════════════════════
seed "$T1" "$ME" other
assert_eq "0 seed cold no-source" "$rc $out" "no workspace holds the project: seed cold no-source"
assert_eq "$T1_SNAP" "$(snapshot "$T1_HOME")" "  and changes nothing"
drop_ws "$T1"
# Another owner's warm workspace is never a source.
T2=laptop-app-feat-0a0b0c
new_ws "$T2" "$OTHER"
seed "$T2" "$OTHER" app
assert_eq "0 seed cold no-source" "$rc $out" "the warm workspace of another machine is never a source"
assert_eq "own password of $T2" "$(cat "$(home_of "$T2")/.devbox-pgpassword")" "  and nothing reached the target"
# A workspace whose last setup did not pass holds no key file.
NOKEY=laptop-app-old-9f8e7d
warm_ws "$NOKEY" "$OTHER" 1700000000
rm "$(home_of "$NOKEY")/.devbox/setup/app.key"
seed "$T2" "$OTHER" app
assert_eq "0 seed cold no-source" "$rc $out" "a workspace without the setup key is never a source"

# ═══ D3: a busy source is skipped, and two seeds share an idle one ═══════════
mkdir -p "$LOCKS"
T3=laptop-app-feat-1a2b3c
new_ws "$T3" "$ME"
T3_SNAP="$(snapshot "$(home_of "$T3")")"
# A gate of the source holds its lane lock exclusively, as gate-root's lock
# verb does. flock conflicts between open file descriptions, so this shell's
# lock stands in for that gate.
exec 8>"$LOCKS/$SRC.lock"
flock -n 8 || { echo "could not take the fixture lock" >&2; exit 1; }
seed "$T3" "$ME" app
exec 8>&-
assert_eq "0 seed cold sources-busy" "$rc $out" "D3: a source whose lane lock is held answers seed cold sources-busy"
assert_eq "$T3_SNAP" "$(snapshot "$(home_of "$T3")")" "D3: and nothing was copied"
# A shared hold stands in for a first seed that is still copying. A seed that
# took the lock exclusively would find it busy.
T4=laptop-app-feat-4d5e6f
new_ws "$T4" "$ME"
exec 8>"$LOCKS/$SRC.lock"
flock -s -n 8 || { echo "could not take the fixture lock shared" >&2; exit 1; }
( env PATH="$TMP/hostbin:$PATH" bash "$RUNNER" seed "$T3" "$ME" app >"$TMP/t3.out" 2>&1 ) &
p3=$!
( env PATH="$TMP/hostbin:$PATH" bash "$RUNNER" seed "$T4" "$ME" app >"$TMP/t4.out" 2>&1 ) &
p4=$!
wait "$p3"; wait "$p4"
exec 8>&-
assert_ok "D3: the first of two seeds from one idle source copies" grep -qE "^seed copied $SRC " "$TMP/t3.out"
assert_ok "D3: and so does the second, while a third holds the lock shared" grep -qE "^seed copied $SRC " "$TMP/t4.out"
drop_ws "$T3"; drop_ws "$T4"

# ═══ section 3.2: newest key first, at most three ════════════════════════════
N1=laptop-app-n1-111111 N2=laptop-app-n2-222222 N3=laptop-app-n3-333333
warm_ws "$N1" "$ME" 1800000003
warm_ws "$N2" "$ME" 1800000002
warm_ws "$N3" "$ME" 1800000001
T5=laptop-app-feat-555555
new_ws "$T5" "$ME"
exec 8>"$LOCKS/$N1.lock"
flock -n 8 || exit 1
seed "$T5" "$ME" app
assert_ok "the newest idle source is the one copied, past a busy newer one" grep -qE "^seed copied $N2 " <<<"$out"
drop_ws "$T5"
T6=laptop-app-feat-666666
new_ws "$T6" "$ME"
exec 7>"$LOCKS/$N2.lock"
exec 6>"$LOCKS/$N3.lock"
flock -n 7 || exit 1
flock -n 6 || exit 1
seed "$T6" "$ME" app
exec 8>&- 7>&- 6>&-
assert_eq "0 seed cold sources-busy" "$rc $out" \
  "the three newest sources busy: the idle fourth (the first source, older) is never tried"
drop_ws "$N1"; drop_ws "$N2"; drop_ws "$N3"

# ═══ the disk rule ═══════════════════════════════════════════════════════════
T7=laptop-app-feat-777777
new_ws "$T7" "$ME"
T7_SNAP="$(snapshot "$(home_of "$T7")")"
SRC_KB="$(du -sk "$SRC_HOME" | cut -f1)"
FAKE_DF_AVAIL=$((2 * SRC_KB - 1)) seed "$T7" "$ME" app
assert_eq "0 seed cold disk" "$rc $out" "free space below twice the source's size answers seed cold disk"
assert_eq "$T7_SNAP" "$(snapshot "$(home_of "$T7")")" "  and copies nothing"

# ═══ D4a: a failed copy leaves no copied path ════════════════════════════════
# app/ is one cp of its own, so the cp that fails there fails after the copy
# of every entry before it in the stage.
FAKE_CP_FAIL=app seed "$T7" "$ME" app
assert_eq "0 seed cold copy-failed" "$rc $out" "D4a: cp failing half way answers seed cold copy-failed"
assert_eq "$T7_SNAP" "$(snapshot "$(home_of "$T7")")" "D4a: the target is as ensure-workspace left it"
assert_eq "" "$(stage_left "$T7")" "D4a: and no stage is left"
assert_ok "D4a: cp's own error reaches stderr" contains "No space left on device" "$err"
# The chown runs after every entry was moved into place, so this case proves
# the moves are undone too, the target's own replaced entries moved back, by
# one more helper run that mounts the target alone.
FAKE_CHOWN_RC=1 seed "$T7" "$ME" app
assert_eq "0 seed cold copy-failed" "$rc $out" "D4a: a chown that fails after the copy answers seed cold copy-failed"
assert_eq "$T7_SNAP" "$(snapshot "$(home_of "$T7")")" "D4a: and every placed entry was taken back out"
assert_eq "" "$(stage_left "$T7")" "D4a: and no stage is left"
assert_eq "undo ws-$T7-home:/seed/dst" "$(mounts_of undo)" "D4a: the undo runs in a helper that mounts the target alone"
# A seed killed after it moved an entry aside leaves its stage and journal.
# The next seed's helper undoes that stage before it copies.
dead="$(home_of "$T7")/.devbox-seed.dead01"
mkdir -p "$dead/new" "$dead/old"
mv "$(home_of "$T7")/.bashrc" "$dead/old/.bashrc"
printf '%s\0' .bashrc >"$dead/aside"
FAKE_DF_AVAIL=1 seed "$T7" "$ME" app
assert_eq "0 seed cold disk" "$rc $out" "a stage a killed seed left: the next seed's helper starts"
assert_eq "$T7_SNAP" "$(snapshot "$(home_of "$T7")")" "  and undoes it first, the moved entry back in place"
seed "$T7" "$ME" app
assert_ok "and the next seed of that workspace copies" grep -qE "^seed copied " <<<"$out"
assert_eq "" "$(stage_left "$T7")" "  and leaves no stage"
drop_ws "$T7"

# ═══ a main checkout's workspace as the source ═══════════════════════════════
# MEASURED in a live test: a main checkout's workspace holds a real .git and no
# .git-common, so it was never a source, and the first worktree of a project
# always started cold. Its key is the newest here, so it is the one copied.
MAIN=laptop-app-root-abcabc
main_ws "$MAIN" "$ME" 1900000000
MAIN_HOME="$(home_of "$MAIN")"
MAIN_SNAP="$(snapshot "$MAIN_HOME")"
T9=laptop-app-feat-999999
new_ws "$T9" "$ME"
T9_HOME="$(home_of "$T9")"
T9_SNAP="$(snapshot "$T9_HOME")"
# The chown fails after every entry is in place, so the undo has to take the
# renamed git dir back out with the rest.
FAKE_CHOWN_RC=1 seed "$T9" "$ME" app
assert_eq "0 seed cold copy-failed" "$rc $out" "main source: a chown that fails after the copy answers seed cold copy-failed"
assert_eq "$T9_SNAP" "$(snapshot "$T9_HOME")" "main source: the undo leaves the target as ensure-workspace left it"
assert_eq "" "$(stage_left "$T9")" "main source: and no stage is left"
seed "$T9" "$ME" app
assert_ok "main source: a main checkout's workspace is a source" grep -qxE "seed copied $MAIN [0-9]+ [0-9]+" <<<"$out"
assert_eq "ref: refs/heads/main" "$(cat "$T9_HOME/app/.git-common/HEAD" 2>/dev/null)" \
  "main source: its .git lands at .git-common, where a worktree's sync and sync-finish expect it"
assert_eq "PACK of the main checkout" "$(cat "$T9_HOME/app/.git-common/objects/pack/pack-2.pack" 2>/dev/null)" \
  "main source: with its packs"
assert_fail "main source: no .git is left in the target, for the worktree's sync to write its own .git file" \
  test -e "$T9_HOME/app/.git"
assert_eq "main one" "$(cat "$T9_HOME/app/src/a.ts" 2>/dev/null)" "main source: the checkout was copied"
assert_eq "module.exports = 2" "$(cat "$T9_HOME/app/node_modules/pkg/index.js" 2>/dev/null)" "main source: and node_modules/"
assert_eq "setup key of $MAIN" "$(cat "$T9_HOME/.devbox/setup/app.key" 2>/dev/null)" "main source: and the setup key"
assert_eq "own password of $T9" "$(cat "$T9_HOME/.devbox-pgpassword")" "main source: the target keeps its own Postgres password"
assert_eq "" "$(stage_left "$T9")" "main source: no stage is left"
assert_eq "$MAIN_SNAP" "$(snapshot "$MAIN_HOME")" "main source: the source is unchanged"
seed "$T9" "$ME" app
assert_eq "0 seed warm" "$rc $out" "main source: the seeded worktree workspace is warm on its next seed"
drop_ws "$T9"
# The dead .git-common that a seed before the main-checkout rule placed in a
# main checkout's workspace, which the sync's `P /.git-common/` rule kept.
# Beside a real .git it is left out, and the real .git is what is copied.
mkdir "$MAIN_HOME/app/.git-common"
printf 'dead copy\n' >"$MAIN_HOME/app/.git-common/HEAD"
T10=laptop-app-feat-101010
new_ws "$T10" "$ME"
seed "$T10" "$ME" app
assert_ok "main source with a dead .git-common: still copied" grep -qE "^seed copied $MAIN " <<<"$out"
assert_eq "ref: refs/heads/main" "$(cat "$(home_of "$T10")/app/.git-common/HEAD" 2>/dev/null)" \
  "main source with a dead .git-common: the real .git is the one at .git-common"
assert_fail "main source with a dead .git-common: the dead copy is left out" grep -rq "dead copy" "$(home_of "$T10")"
assert_fail "main source with a dead .git-common: and no .git is left" test -e "$(home_of "$T10")/app/.git"
drop_ws "$T10"

# ═══ warm: a main checkout's own workspace copies nothing ════════════════════
# devbox verify sends the verb on every gate, a main checkout's too. Its warm
# workspace holds a real .git and no .git-common. Its key is gone here, so it
# is no source, and the warm test alone keeps an idle sibling from being copied
# over it. Before the warm test read a real .git, this seed copied the first
# source over it.
rm "$MAIN_HOME/app/.git-common/HEAD" "$MAIN_HOME/.devbox/setup/app.key"
rmdir "$MAIN_HOME/app/.git-common"
MAIN_SNAP="$(snapshot "$MAIN_HOME")"
seed "$MAIN" "$ME" app
assert_eq "0 seed warm" "$rc $out" "a main checkout's workspace with a real .git answers seed warm"
assert_fail "  and runs no chown" grep -q chown "$FAKE_DOCKER_LOG"
assert_eq "$MAIN_SNAP" "$(snapshot "$MAIN_HOME")" "  and changes nothing"
drop_ws "$MAIN"

# A .git that is a symlink is neither a source nor warm: the host's test reads
# it through the mountpoint, and a link there is workspace code's to plant.
LINKED=laptop-app-link-acacac
main_ws "$LINKED" "$OTHER" 1900000000
rm -rf "$(home_of "$LINKED")/app/.git"
mkdir "$(home_of "$LINKED")/app/.git-real"
ln -s .git-real "$(home_of "$LINKED")/app/.git"
seed "$T2" "$OTHER" app
assert_eq "0 seed cold no-source" "$rc $out" "a workspace whose .git is a symlink is never a source"
seed "$LINKED" "$OTHER" app
assert_eq "0 seed cold no-source" "$rc $out" "  and is not warm either"
drop_ws "$LINKED"

# ═══ D5: the seed marks its start and end for the held run ═══════════════════
# MEASURED: a seed of a few GiB took most of the window on a busy disk, and
# the sync and setup after it passed the 900 s hold window, so the pool
# released the grant. The pool now reads the seed's own span out of
# $DEVBOX_POOL_DIR/seeds/<slug> and moves the run's deadline by it.
T11=laptop-app-feat-111aaa
new_ws "$T11" "$ME"
T11_SNAP="$(snapshot "$(home_of "$T11")")"
seed "$T11" "$ME" app
mark=""; read -r m_pid m_st m_t0 m_t1 m_rest <"$TMP/pool/seeds/$T11" 2>/dev/null && mark=1
assert_eq "1" "$mark" "D5: a seed leaves a mark at the pool's seeds/<slug>"
assert_ok "D5: the mark names the runner's pid and start time, then the seed's start and end epochs" \
  test -n "$mark" -a -z "${m_rest:-}" -a "${m_pid:-x}" -gt 0 -a "${m_st:-x}" -gt 0 -a "${m_t1:-x}" -ge "${m_t0:-y}"
drop_ws "$T11"
new_ws "$T11" "$ME"

# A copy past DEVBOX_SEED_MAX_SECONDS is stopped, its stage undone, and the
# answer is seed cold slow. The fake docker stop kills the helper outright, as
# docker stop does past its grace, so the helper's own trap never runs and the
# runner's next helper undoes the stage by its journal.
t0="$SECONDS"
FAKE_CP_SLOW=app FAKE_CP_SLOW_SECONDS=60 DEVBOX_SEED_MAX_SECONDS=2 seed "$T11" "$ME" app
assert_eq "0 seed cold slow" "$rc $out" "D5: a copy past DEVBOX_SEED_MAX_SECONDS answers seed cold slow"
assert_ok "D5: within a few seconds of the limit, not at the end of the copy" test "$((SECONDS - t0))" -lt 20
assert_ok "D5: the helper was stopped" grep -qx "stop -t 30 devbox-seed-$T11" "$FAKE_DOCKER_LOG"
assert_eq "$T11_SNAP" "$(snapshot "$(home_of "$T11")")" "D5: the target is as ensure-workspace left it"
assert_eq "" "$(stage_left "$T11")" "D5: and no stage is left"
assert_eq "undo-all ws-$T11-home:/seed/dst" "$(mounts_of undo-all)" "D5: the undo runs in a helper that mounts the target alone"
read -r _ _ m_t0 m_t1 _ <"$TMP/pool/seeds/$T11" 2>/dev/null || m_t1=""
assert_ok "D5: the mark of a stopped seed has its end too" test "${m_t1:-x}" -ge "${m_t0:-y}"
DEVBOX_SEED_MAX_SECONDS=soon seed "$T11" "$ME" app
assert_eq "2" "$rc" "D5: a DEVBOX_SEED_MAX_SECONDS that is not a whole number is refused with exit 2"
assert_ok "  naming the key" contains "DEVBOX_SEED_MAX_SECONDS 'soon'" "$err"
assert_eq "$T11_SNAP" "$(snapshot "$(home_of "$T11")")" "  and copies nothing"
FAKE_CP_SLOW=app FAKE_CP_SLOW_SECONDS=3 DEVBOX_SEED_MAX_SECONDS=0 seed "$T11" "$ME" app
assert_ok "D5: DEVBOX_SEED_MAX_SECONDS=0 sets no limit, and a slow copy finishes" grep -qE "^seed copied $SRC " <<<"$out"
drop_ws "$T11"

# ═══ D5a: no seed starts while the disk is busy ══════════════════════════════
T12=laptop-app-feat-121212
new_ws "$T12" "$ME"
T12_SNAP="$(snapshot "$(home_of "$T12")")"
io() { printf 'some avg10=40.00 avg60=1.00 avg300=1.00 total=1\nfull avg10=%s avg60=1.00 avg300=1.00 total=1\n' "$1" >"$TMP/pressure/io"; }
io 12.00
seed "$T12" "$ME" app
assert_eq "0 seed cold disk-busy" "$rc $out" "D5a: io full avg10 above the 10 % the pool carries answers seed cold disk-busy"
assert_eq "$T12_SNAP" "$(snapshot "$(home_of "$T12")")" "D5a: and copies nothing"
assert_fail "D5a: and starts no helper" grep -q '^run ' "$FAKE_DOCKER_LOG"
io 10.00
seed "$T12" "$ME" app
assert_eq "0 seed cold disk-busy" "$rc $out" "D5a: at the limit is busy too"
io 30.00
DEVBOX_ADMIT_IO_PRESSURE=50 seed "$T12" "$ME" app
assert_ok "D5a: below a DEVBOX_ADMIT_IO_PRESSURE the host sets, the seed copies" grep -qE "^seed copied $SRC " <<<"$out"
drop_ws "$T12"
new_ws "$T12" "$ME"
io 9.99
seed "$T12" "$ME" app
assert_ok "D5a: below the default limit, the seed copies" grep -qE "^seed copied $SRC " <<<"$out"
drop_ws "$T12"
new_ws "$T12" "$ME"
io 50.00
DEVBOX_ADMIT_IO_PRESSURE=x seed "$T12" "$ME" app
assert_eq "2" "$rc" "D5a: a DEVBOX_ADMIT_IO_PRESSURE the pool would refuse is refused with exit 2"
assert_ok "  naming the key" contains "DEVBOX_ADMIT_IO_PRESSURE 'x'" "$err"
rm -f "$TMP/pressure/io"
seed "$T12" "$ME" app
assert_ok "D5a: a host that gives no io pressure reading seeds as before" grep -qE "^seed copied $SRC " <<<"$out"
drop_ws "$T12"

# ═══ exit 1 and 2: what the answer line cannot carry ═════════════════════════
seed laptop-app-gone-000000 "$ME" app
assert_eq "1" "$rc" "a workspace that does not exist exits 1"
assert_eq "" "$out" "  with nothing on stdout"
assert_ok "  and names it on stderr" contains "no workspace ws-laptop-app-gone-000000" "$err"
T8=laptop-app-feat-888888
new_ws "$T8" "$OTHER"
seed "$T8" "$ME" app
assert_eq "1" "$rc" "a target of another machine exits 1, so a seed never crosses owners into it"
assert_fail "  and nothing was copied into it" test -e "$(home_of "$T8")/app"
seed "$T8" "$ME" ..
assert_eq "2" "$rc" "the runner refuses the project '..' itself"
assert_ok "  and names the word" contains "refusing project '..'" "$err"
seed "$T8" machine-a app
assert_eq "2" "$rc" "the runner refuses a machine id that is not hex"

# ═══ D9 of the 4.0.1 spec: a seeded workspace runs the setup check ══════════
#
# docs/specs/2026-11-15-gate-fixes-4-0-1-design.md, D9. MEASURED: most seeded
# gates printed `seed: copied` and then ran their whole setup, with the
# same lock files as the seed's source. Here the client's own hooks run the
# setup in a source workspace, the runner seeds a new one from it, and the
# same hooks run the setup check there. Equal inputs skip. A changed setup
# script, which some of those projects had just committed, runs the
# setup by design, and the first line names it.
CO9="$TMP/co9"
mkdir -p "$CO9/.devbox"
cat >"$CO9/.devbox/config.env" <<'CONFIG'
DEVBOX_PROJECT=app
DEVBOX_SETUP=bash .devbox/setup.sh
DEVBOX_SETUP_INPUTS=package-lock.json uv.lock .devbox/setup.sh
CONFIG
printf 'test -- :\n' >"$CO9/.devbox/steps"
printf '{"lockfileVersion": 3}\n' >"$CO9/package-lock.json"
printf 'version = 1\n' >"$CO9/uv.lock"
# The workspace bash expands the script, never this one.
# shellcheck disable=SC2016
printf 'echo ran >>"$D9_LOG"\nmkdir -p node_modules .venv\n' >"$CO9/.devbox/setup.sh"
git -C "$CO9" init -q
git -C "$CO9" add .devbox package-lock.json uv.lock
export D9_LOG="$TMP/d9-setup.log"
: >"$D9_LOG"
# The sync's part, the checkout's files into <home>/app, then the hooks of the
# checkout, built for this workspace's key directory, run in app/ the way
# gate-root's setup entry runs them. Prints what the setup printed.
# With `probe` as the second word, the hooks have no inputs, as devbox-probe
# builds them.
hooks_for() {  # <key dir> [probe]: the client's hooks of $CO9, in a subshell of its own
  (
    cd "$CO9" || exit
    # shellcheck source=lib/devbox-lib.sh
    source "$REPO/lib/devbox-lib.sh" || exit
    # shellcheck source=client/libexec/devbox-config
    source "$REPO/client/libexec/devbox-config" || exit
    devbox_config_load || exit
    [ "${2-}" != probe ] || DEVBOX_SETUP_INPUTS=''
    DEVBOX_SETUP_KEY_DIR="$1" devbox_hooks_script
  )
}
setup_in() {  # <slug> [probe]
  local h hooks
  h="$(home_of "$1")"
  hooks="$(hooks_for "$h/.devbox/setup" "${2-}")" || return 99
  mkdir -p "$h/app" && cp -a "$CO9/package-lock.json" "$CO9/uv.lock" "$CO9/.devbox" "$h/app/" || return 98
  # The hooks are the workspace's text, expanded by its bash, never here.
  # shellcheck disable=SC2016
  (cd "$h/app" && printf '%s\n' "$hooks" | bash -c 'eval "$(cat)" && devbox_environment && devbox_setup' 2>&1)
}
d9_runs() { wc -l <"$D9_LOG" | tr -d ' '; }
D9S=laptop-app-d9src-0a0a0a
new_ws "$D9S" "$ME"
mkdir -p "$(home_of "$D9S")/app/.git-common"
out="$(setup_in "$D9S")"
assert_eq "==> setup: runs, this workspace has no key of a setup that passed" "$out" \
  "D9: the source's first setup runs, and says why"
assert_eq "1" "$(d9_runs)" "D9: and runs the project's setup once"
# The newest key of every workspace here, so the seeds below take this source.
touch -d @2000000000 "$(home_of "$D9S")/.devbox/setup/app.key"
D9A=laptop-app-d9new-0b0b0b
new_ws "$D9A" "$ME"
seed "$D9A" "$ME" app
assert_ok "D9: a new workspace is seeded from the source" grep -qxE "seed copied $D9S [0-9]+ [0-9]+" <<<"$out"
out="$(setup_in "$D9A")"
assert_eq "==> setup: skipped, package-lock.json uv.lock .devbox/setup.sh unchanged since the last setup here" "$out" \
  "D9: the seeded workspace with the source's inputs skips the setup"
assert_eq "1" "$(d9_runs)" "D9: and the project's setup did not run in it"
drop_ws "$D9A"
printf 'echo second step\n' >>"$CO9/.devbox/setup.sh"
D9B=laptop-app-d9new-0c0c0c
new_ws "$D9B" "$ME"
seed "$D9B" "$ME" app
assert_ok "D9: a second new workspace is seeded from the same source" grep -qxE "seed copied $D9S [0-9]+ [0-9]+" <<<"$out"
out="$(setup_in "$D9B")"
assert_eq "==> setup: runs, .devbox/setup.sh changed since the setup that wrote this workspace's key" \
  "$(head -n 1 <<<"$out")" \
  "D9: with the same lock files and a changed setup script, the setup runs and the first line names the script"
assert_eq "2" "$(d9_runs)" "D9: and the project's setup ran"
drop_ws "$D9B"
# A setup with no inputs, as devbox-probe sends it, installs another
# revision's lock files. The source's key then names inputs its node_modules/
# no longer come from, so the setup removes it, and the seed passes the
# workspace over.
out="$(setup_in "$D9S" probe)"
assert_eq "3" "$(d9_runs)" "D9: a setup with no inputs runs in the source"
assert_fail "D9: and leaves no key file in it" test -e "$(home_of "$D9S")/.devbox/setup/app.key"
D9C=laptop-app-d9new-0d0d0d
new_ws "$D9C" "$ME"
seed "$D9C" "$ME" app
assert_ok "D9: the next seed answers one seed line" grep -qxE "seed (copied|cold) .+" <<<"$out"
assert_fail "D9: and does not take the workspace with no key as its source" contains "$D9S" "$out"
drop_ws "$D9C"; drop_ws "$D9S"

# Over every seed above: a copy as host root through a mountpoint is the
# failure the helper exists for, so one call of a guarded tool on a volume path
# fails this file, whatever the copy's own cases said.
assert_eq "" "$(cat "$FAKE_HOST_TOUCH")" "the host never ran cp, mv, ln, rsync, tar, du, find or rm on a volume path"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
