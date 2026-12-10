#!/bin/bash
# gate-root's `ledger` verb, actually executed (resumable gates spec, section 6).
#
# The verb prints the workspace's ledger of finished steps and test files, so a
# client can resume a gate the watchdog stopped. It runs as root on the host,
# and the file it reads lives in a volume that code in the workspace controls
# with container root. So the read happens inside the container, as dev, and
# these cases prove the argv says so, and that the reader prints a ledger byte
# for byte, says when there is none, and refuses one over 4 MiB without
# printing any of it.
#
# Hermetic. docker is a stub first on PATH that records its argv and then plays
# the container: it runs the reader gate-root passed, as this user, with
# /home/dev mapped onto a directory under one mktemp -d. Nothing here runs as
# root or reaches a real container.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
ROOTV="$REPO/server/libexec/gate-root"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/run" "$TMP/fakehome/.devbox/ledger"
export LOG="$TMP/docker.log" FAKE_HOME="$TMP/fakehome"

# The stub writes one argument per line, so a word that held a space cannot
# pass as two. It then runs `bash -c <reader> <name> <path> <slug> <project>`
# from the end of the argv, with the container's /home/dev replaced by
# FAKE_HOME, which is what the reader would find in the workspace's home volume.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
{ printf '[docker]\n'; printf '%s\n' "$@"; } >>"$LOG"
[ "$1" = exec ] || exit 0
args=("$@")
n="${#args[@]}"
[ "$n" -ge 7 ] && [ "${args[$((n - 6))]}" = "-c" ] || { echo "docker stub: no bash -c reader in the argv" >&2; exit 99; }
path="${args[$((n - 3))]}"
exec bash -c "${args[$((n - 5))]}" "${args[$((n - 4))]}" "$FAKE_HOME${path#/home/dev}" \
  "${args[$((n - 2))]}" "${args[$((n - 1))]}"
STUB
chmod +x "$TMP/bin/docker"

# Only a whole `[docker]` line starts a call. The reader is one argument of many
# lines, and some of them begin with `[`.
argv_of() { awk '$0 == "[docker]" { on = 1; next } on' "$LOG"; }
lines() { printf '%s\n' "$@"; }

# stdout and stderr apart, because the verb's whole contract is which one holds
# what: the ledger on stdout, one line on stderr when there is no ledger to give.
rc=0
ledger() {  # $1 slug, $2 project
  : >"$LOG"
  rc=0
  env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" ledger "$1" "$2" \
    >"$TMP/stdout" 2>"$TMP/stderr" </dev/null || rc=$?
}

# ── a present ledger, byte for byte ──────────────────────────────────────────
#
# Tabs, a line with no final newline and a trailing blank line are the bytes a
# $(...) capture or a `read` loop would lose, so the fixture carries all three.
LEDGER="$TMP/fakehome/.devbox/ledger/proj.ledger"
printf 'key\t0123456789abcdef\nresume\t0\nstep\ttypecheck\tpass\t12\nfile\tvitest\tsrc/a.test.ts\tstart\n\nfile\tpytest\ttests/test_b.py\tpass\t3' >"$LEDGER"
ledger laptop-app-main-a1b2c3 proj
assert_eq "0" "$rc" "a present ledger exits 0"
assert_ok "  and is printed on stdout byte for byte" cmp -s "$LEDGER" "$TMP/stdout"
assert_eq "" "$(cat "$TMP/stderr")" "  with nothing on stderr"
assert_eq "$(lines exec -u dev ws-laptop-app-main-a1b2c3 bash -c)" "$(argv_of | head -n 6)" \
  "docker exec runs the reader as dev in the lane's container"
assert_eq "$(lines devbox-ledger /home/dev/.devbox/ledger/proj.ledger laptop-app-main-a1b2c3 proj)" \
  "$(argv_of | tail -n 4)" "  with the container's path, the slug and the project as arguments"
assert_fail "  and never as root" grep -qx -- '-u root\|root' <(argv_of | head -n 4)
assert_eq "1" "$(grep -c '^\[docker\]$' "$LOG")" "  in one docker call, so no host-side read comes first"

# An empty ledger is a ledger: a gate that started and recorded nothing yet.
: >"$LEDGER"
ledger s1 proj
assert_eq "0" "$rc" "an empty ledger exits 0"
assert_ok "  and prints nothing" test ! -s "$TMP/stdout"

# ── no ledger ────────────────────────────────────────────────────────────────
ledger s1 other
assert_eq "1" "$rc" "a missing ledger exits 1"
assert_eq "gate-root: no ledger for project other in workspace ws-s1" "$(cat "$TMP/stderr")" \
  "  with one line on stderr naming the project and the workspace"
assert_ok "  and nothing on stdout" test ! -s "$TMP/stdout"
# A link to nothing is no ledger either.
ln -s "$TMP/fakehome/.devbox/ledger/nowhere" "$TMP/fakehome/.devbox/ledger/dangling.ledger"
ledger s1 dangling
assert_eq "1" "$rc" "a ledger that is a dangling link exits 1"

# ── the 4 MiB cap ────────────────────────────────────────────────────────────
#
# A runaway writer in the workspace must not fill the laptop through one fetch,
# so a ledger past 4194304 bytes is refused whole, and none of it is printed.
head -c 5242880 /dev/zero | tr '\0' 'x' >"$LEDGER"
ledger s1 proj
assert_eq "2" "$rc" "a 5 MiB ledger exits 2"
assert_ok "  and prints nothing on stdout" test ! -s "$TMP/stdout"
assert_eq "gate-root: refusing the ledger of project proj in workspace ws-s1: 5242880 bytes, over the 4194304-byte cap" \
  "$(cat "$TMP/stderr")" "  with one line on stderr that names the size and the cap"
head -c 4194304 /dev/zero | tr '\0' 'y' >"$LEDGER"
ledger s1 proj
assert_eq "0" "$rc" "a ledger of exactly 4194304 bytes is at the cap, and is printed"
assert_ok "  in full" cmp -s "$LEDGER" "$TMP/stdout"
printf 'z' >>"$LEDGER"
ledger s1 proj
assert_eq "2" "$rc" "one byte more is refused"
assert_ok "  and prints nothing on stdout" test ! -s "$TMP/stdout"

# The cap is measured on the file the reader opens, through any link. A link
# to a large file is the large file.
head -c 5242880 /dev/zero >"$TMP/fakehome/big"
ln -s "$TMP/fakehome/big" "$TMP/fakehome/.devbox/ledger/linked.ledger"
ledger s1 linked
assert_eq "2" "$rc" "a link to a 5 MiB file is refused by the size of what it names"
assert_ok "  and prints nothing" test ! -s "$TMP/stdout"

# ── what is not a regular file ───────────────────────────────────────────────
#
# A read of a FIFO waits for a writer, and a read of a device such as /dev/zero
# never ends while stat calls its size 0. Workspace code can link either in.
mkdir "$TMP/fakehome/.devbox/ledger/dir.ledger"
ledger s1 dir
assert_eq "1" "$rc" "a directory where the ledger should be is no ledger"
ln -s /dev/zero "$TMP/fakehome/.devbox/ledger/zero.ledger"
ledger s1 zero
assert_eq "1" "$rc" "a link to a device is no ledger"
assert_ok "  and nothing of the device is printed" test ! -s "$TMP/stdout"

# ── what dev cannot read ─────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
  printf 'key\tabc\n' >"$TMP/fakehome/.devbox/ledger/locked.ledger"
  chmod 0000 "$TMP/fakehome/.devbox/ledger/locked.ledger"
  ledger s1 locked
  chmod 0600 "$TMP/fakehome/.devbox/ledger/locked.ledger"
  assert_eq "2" "$rc" "a ledger dev cannot read exits 2"
  assert_eq "gate-root: refusing the ledger of project locked in workspace ws-s1: dev cannot read it" \
    "$(cat "$TMP/stderr")" "  with one line on stderr"
else
  echo "  skipped: a 0000 file is readable for root, so the unreadable case runs only as another user"
fi

# ── refused words start nothing ──────────────────────────────────────────────
ledger s1 ..
assert_eq "2" "$rc" "a project of .. is refused"
assert_fail "  before docker is started" test -s "$LOG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
