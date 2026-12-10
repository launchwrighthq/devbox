#!/bin/bash
# The gate account's two programs on the host, actually executed.
#
# server/bin/devbox-gate is the sshd ForceCommand of devbox-gate. It is the one
# thing between the gate password and a root process, so every word shape it
# must refuse is fed to it here, and each accepted verb is proved to reach
#
#   sudo -n /usr/local/libexec/devbox/gate-root <verb> <words>
#
# with that exact argv. server/libexec/gate-root runs as root and checks every
# word again, so the same refusals are fed to it directly, and each verb is run
# against stubs of the programs it starts.
#
# The client used to send a command STRING to a root shell. server/install.sh
# records what that cost: a `$(cat ...)` that the REMOTE shell expanded put a
# password into a `docker exec` argv. These cases are what keeps a word from
# ever becoming code again.
#
# Hermetic. sudo, docker, devbox-runner, devbox-pool and ps are stubs first on
# PATH that record their argv (ps answers from a table instead). Nothing here runs as root, and every file it
# writes lives under one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
GATE="$REPO/server/bin/devbox-gate"
ROOTV="$REPO/server/libexec/gate-root"
LIB="$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the stubs ────────────────────────────────────────────────────────────────
#
# Each one writes its own name and then one argument per line, so an argv is
# compared word for word and a word that held a space cannot pass as two.
mkdir -p "$TMP/bin" "$TMP/run"
LOG="$TMP/calls.log"
export LOG
for tool in sudo devbox-runner devbox-pool; do
  cat >"$TMP/bin/$tool" <<'STUB'
#!/bin/bash
{ printf '[%s]\n' "${0##*/}"; printf '%s\n' "$@"; } >>"$LOG"
case "${0##*/}" in
  # The run verb's whole stdin reaches the pool, which reads `go` and the env
  # header itself in hold mode. The cancel verb reads a snapshot from
  # FAKE_SNAPSHOT and gets FAKE_STOP_RC from a stop.
  devbox-pool)
    case "${1-}" in
      snapshot) [ -z "${FAKE_SNAPSHOT-}" ] || cat "$FAKE_SNAPSHOT"; exit "${FAKE_SNAPSHOT_RC:-0}" ;;
      admission) printf '%s\n' "${FAKE_ADMISSION-ok pressure: cpu idle 62.40 (at least 25), memory some 0.00 (limit 5), io full 0.00 (limit 10), settle 30s}"
                 exit "${FAKE_ADMISSION_RC:-0}" ;;
      stop) [ -z "${FAKE_STOP_OUT-}" ] || echo "$FAKE_STOP_OUT" >&2; exit "${FAKE_STOP_RC:-0}" ;;
    esac
    printf '%s' "${DEVBOX_POOL_WATCH_PID-}" >"$TMP/watch.pid"
    cat >"$TMP/pool.stdin"
    exit "${FAKE_POOL_RC:-0}" ;;
esac
exit 0
STUB
  chmod +x "$TMP/bin/$tool"
done
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
{ printf '[docker]\n'; printf '%s\n' "$@"; } >>"$LOG"
case "$1 $2" in
  "exec -i") cat >"$TMP/docker.stdin" ;;
  # The owner label the cancel verb compares with the caller's machine id.
  "inspect --format") printf '%s\n' "${FAKE_OWNER-}"; exit "${FAKE_INSPECT_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
# ps, for gate-root's walk from its parent up to the sshd session process. A
# test cannot know the pid of the shell that starts gate-root, so any pid the
# stub does not know answers FAKE_PS_COMM (sudo by default) with parent 4242,
# and 4242 is the sshd session. 4243 is the sshd listener, which never exits.
cat >"$TMP/bin/ps" <<'STUB'
#!/bin/bash
field="" pid=""
while [ "$#" -gt 0 ]; do
  case "$1" in -o) field="${2%=}"; shift 2 ;; -p) pid="$2"; shift 2 ;; *) shift ;; esac
done
case "$pid" in
  4242) comm="${FAKE_PS_SESSION:-sshd-session}"; ppid=4243 ;;
  4243) comm=sshd; ppid=1 ;;
  *) comm="${FAKE_PS_COMM:-sudo}"; ppid=4242 ;;
esac
# lstart is the start time of the session, from FAKE_PS_LSTART_FILE when a case
# names one, so a case can make the session look gone.
case "$field" in
  comm) echo "$comm" ;;
  lstart)
    if [ -n "${FAKE_PS_LSTART_FILE-}" ]; then
      [ -s "$FAKE_PS_LSTART_FILE" ] || exit 1
      cat "$FAKE_PS_LSTART_FILE"
    else
      echo "Fri Nov 13 00:00:00 2026"
    fi ;;
  *) echo "  $ppid" ;;
esac
STUB
chmod +x "$TMP/bin/ps"
export TMP

# The argv a stub recorded, as one line per word, without the stub's name line.
# A stub's name line is a whole line of `[name]`, and nothing looser: the
# ledger verb's reader is one argument of many lines, and its `[ -f ... ]` line
# ended the argv when any line that began with `[` did.
argv_of() { awk -v t="[$1]" '$0 == t { on = 1; next } /^\[[a-z-]+\]$/ { on = 0 } on' "$LOG"; }
lines() { printf '%s\n' "$@"; }
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
matches_re() { grep -qE "$1" <<<"$2"; }

# Both read stdin from /dev/null. A verb that reads stdin (setup, lock, a
# docker exec -i stub) would otherwise wait on whatever stdin the suite was
# started with, and a terminal never sends EOF.
out=""; rc=0
gate() {  # $1 is SSH_ORIGINAL_COMMAND
  : >"$LOG"
  out="$(env SSH_ORIGINAL_COMMAND="$1" PATH="$TMP/bin:$PATH" bash "$GATE" -c /usr/local/bin/devbox-gate 2>&1 </dev/null)"
  rc=$?
  return 0
}
groot() {
  : >"$LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" "$@" 2>&1 </dev/null)"
  rc=$?
  return 0
}

# ── devbox-gate: accepted verbs reach gate-root with the exact argv ──────────
accepted() {  # $1 the ssh command, then the gate-root words expected after the verb path
  local cmd="$1"; shift
  gate "$cmd"
  assert_eq "0" "$rc" "accepts: $cmd"
  assert_eq "$(lines -n /usr/local/libexec/devbox/gate-root "$@")" "$(argv_of sudo)" \
    "  and runs sudo -n gate-root with exactly: $*"
}
accepted "version" version
accepted "memory-cap" memory-cap
accepted "doctor" doctor
accepted "pool-status" pool-status
accepted "check-requires mediatool=2:3.4.5-0+deb12u1 /usr/bin/node shellcheck" \
  check-requires mediatool=2:3.4.5-0+deb12u1 /usr/bin/node shellcheck
accepted "queue-estimate 12 4" queue-estimate 12 4
accepted "ensure-workspace laptop-proj-wt-a1b2c3 0123456789abcdef" \
  ensure-workspace laptop-proj-wt-a1b2c3 0123456789abcdef
accepted "seed laptop-proj-wt-a1b2c3 0123456789abcdef proj" \
  seed laptop-proj-wt-a1b2c3 0123456789abcdef proj
accepted "lock 3600 laptop-proj-wt-a1b2c3" lock 3600 laptop-proj-wt-a1b2c3
accepted "lock 0 laptop-app-main-a1b2c3 laptop-app-main-7c209c laptop-app-main-15332b laptop-app-main-233e14" \
  lock 0 laptop-app-main-a1b2c3 laptop-app-main-7c209c laptop-app-main-15332b laptop-app-main-233e14
accepted "sync-finish laptop-proj-wt-a1b2c3 proj" sync-finish laptop-proj-wt-a1b2c3 proj
accepted "sync-finish laptop-proj-wt-a1b2c3 proj fix+topic" sync-finish laptop-proj-wt-a1b2c3 proj fix+topic
accepted "setup laptop-proj-wt-a1b2c3 proj" setup laptop-proj-wt-a1b2c3 proj
accepted "run laptop-proj-wt-a1b2c3 proj 12 4 600 3600 verify laptop-proj-wt-a1b2c3 0123456789abcdef.4242" \
  run laptop-proj-wt-a1b2c3 proj 12 4 600 3600 verify laptop-proj-wt-a1b2c3 0123456789abcdef.4242
accepted "run laptop-app-main-7c209c proj 8 8 0 14400 command laptop-app-main-a1b2c3 01234567.1" \
  run laptop-app-main-7c209c proj 8 8 0 14400 command laptop-app-main-a1b2c3 01234567.1
accepted "oom-count laptop-proj-wt-a1b2c3" oom-count laptop-proj-wt-a1b2c3
accepted "gc --dry-run 01234567 s-one s-two" gc --dry-run 01234567 s-one s-two
accepted "gc 01234567 s-one" gc 01234567 s-one
# The rsync server side, in the exact shape an rsync 3.x client sends it.
accepted "rsync --server -logDtpre.iLsfxCIvu --delete . sync/laptop-proj-wt-a1b2c3/proj/" \
  sync laptop-proj-wt-a1b2c3 proj root -logDtpre.iLsfxCIvu --delete
accepted "rsync --server -logDtprze.iLsfxCIvu --delete . sync/s/proj/.git-common/" \
  sync s proj git-common -logDtprze.iLsfxCIvu --delete

# The account is its own login shell, so sshd runs it as `devbox-gate -c <cmd>`.
# Its own arguments name nothing: only SSH_ORIGINAL_COMMAND does.
: >"$LOG"
out="$(env SSH_ORIGINAL_COMMAND="version" PATH="$TMP/bin:$PATH" bash "$GATE" -c "rm -rf /" 2>&1 </dev/null)"
assert_eq "$(lines -n /usr/local/libexec/devbox/gate-root version)" "$(argv_of sudo)" \
  "the dispatcher's own -c argument is ignored, and only the ssh command is read"

# ── devbox-gate: every rejected shape ────────────────────────────────────────
#
# Each is refused with exit 2 and a line that names devbox-gate, and sudo is
# never started. The last assertion is the one that matters: a refusal printed
# AFTER gate-root ran is still a word that reached root.
refused() {  # $1 the ssh command, $2 a word the refusal must carry
  gate "$1"
  assert_eq "2" "$rc" "refuses: $(printf '%q' "$1")"
  assert_ok "  and says why ($2)" contains "$2" "$out"
  assert_fail "  and never starts sudo" test -s "$LOG"
}
# The dollar and backquote cases are literal text under test.
# shellcheck disable=SC2016
{
  # Shell metacharacters, in each position a word can take.
  refused 'version;id' "unknown verb"
  refused 'ensure-workspace a;id 123' "refusing slug 'a;id'"
  refused 'lock $(id) s' "refusing wait '\$(id)'"
  refused 'lock 60 s1 s2;id' "refusing slug 's2;id'"
  refused 'lock 60 s1 s2 s3 -x' "refusing slug '-x'"
  refused 'run s p 1 2 0 3600 verify h;id 01234567.1' "refusing history slug 'h;id'"
  refused 'run s p 1 2 0 3600 verify .. 01234567.1' "refusing history slug '..'"
  refused 'run s p 1 2 0 3600 verify -h 01234567.1' "refusing history slug '-h'"
  refused 'setup s p`id`' "refusing project 'p\`id\`'"
  refused 'check-requires tool|id' "refusing a DEVBOX_REQUIRES token 'tool|id'"
  refused 'setup s p&' "refusing project 'p&'"
  refused 'oom-count s>x' "refusing slug 's>x'"
  refused 'sync-finish s p w*' "refusing worktree 'w*'"
  refused 'ensure-workspace s $HOME' "refusing machine id"
  # seed: each of its three words, and its count (R1 of the prep-throughput
  # spec). The machine id must be hex, as status and cancel require.
  refused 'seed s;id 0123456789abcdef proj' "refusing slug 's;id'"
  refused 'seed s machine-a proj' "refusing machine id 'machine-a'"
  refused 'seed s 0123456789abcdef ..' "refusing project '..'"
  refused 'seed s 0123456789abcdef -p' "refusing project '-p'"
  refused 'seed s 0123456789abcdef' "seed takes 3 word(s)"
  refused 'seed s 0123456789abcdef proj extra' "seed takes 3 word(s)"
  # All dots, which walk a path out of the workspace.
  refused 'setup s ..' "refusing project '..'"
  refused 'setup s .' "refusing project '.'"
  refused 'sync-finish s ... w' "refusing project '...'"
  refused 'sync-finish s p ..' "refusing worktree '..'"
  # A leading dash, which a program reads as an option.
  refused 'ensure-workspace -rf 123' "refusing slug '-rf'"
  refused 'setup s --help' "refusing project '--help'"
  refused 'check-requires -x' "refusing a DEVBOX_REQUIRES token '-x'"
  refused 'gc -d s' "refusing machine id '-d'"
  # Unknown verbs, the raw strings an older client sends among them.
  refused 'bash' "unknown verb"
  refused 'sh -c id' "unknown verb"
  refused 'true' "unknown verb"
  refused 'devbox-runner version' "unknown verb"
  refused 'docker info' "unknown verb"
  # Too many words, and too few.
  refused 'version extra' "version takes 0 word(s)"
  refused 'oom-count a b' "oom-count takes 1 word(s)"
  refused 'run s p 1 2 0 3600 verify h 01234567.1 extra' "run takes 9 word(s)"
  refused 'run s p 1 2 0 3600 verify' "run takes 9 word(s)"
  refused 'run s p 1 2 0 3600 verify h' "run takes 9 word(s)"
  # The lane list: a wait and one to four slugs.
  refused 'lock 60' "lock takes a wait and 1 to 4 lane slugs, and 1 words were sent"
  refused 'lock 60 s1 s2 s3 s4 s5' "lock takes a wait and 1 to 4 lane slugs, and 6 words were sent"
  refused 'lock' "lock takes a wait and 1 to 4 lane slugs"
  # The run id: 8 to 32 lowercase hex characters, a dot, then 1 to 10 digits.
  refused 'run s p 1 2 0 3600 verify h 0123456.1' "refusing run id '0123456.1'"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef0123456789abcdef0.1' "refusing run id"
  refused 'run s p 1 2 0 3600 verify h 0123456789ABCDEF.1' "refusing run id '0123456789ABCDEF.1'"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef' "refusing run id '0123456789abcdef'"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef.' "refusing run id '0123456789abcdef.'"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef.12345678901' "refusing run id"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef.1.2' "refusing run id"
  refused 'run s p 1 2 0 3600 verify h 0123456789abcdef.1;id' "refusing run id"
  refused 'run s p 1 2 0 3600 verify h -' "refusing run id '-'"
  refused 'sync-finish s p w extra' "sync-finish takes"
  refused 'check-requires' "check-requires takes one token or more"
  # A gc with no keep-list deletes every workspace the machine owns.
  refused 'gc 01234567' "an empty keep-list would delete every workspace"
  refused 'gc --dry-run 01234567' "an empty keep-list would delete every workspace"
  # Words a verb takes from a closed set.
  refused 'run s p 1 2 0 3600 shell h 01234567.1' "refusing the run mode 'shell'"
  # The gate's wall-clock limit: a whole number from 1 to 14400.
  refused 'run s p 1 2 0 0 verify h 01234567.1' "refusing DEVBOX_GATE_MAX_SECONDS '0'"
  refused 'run s p 1 2 0 14401 verify h 01234567.1' "refusing DEVBOX_GATE_MAX_SECONDS '14401'"
  refused 'run s p 1 2 0 0600 verify h 01234567.1' "refusing DEVBOX_GATE_MAX_SECONDS '0600'"
  refused 'run s p 1 2 0 1h verify h 01234567.1' "refusing DEVBOX_GATE_MAX_SECONDS '1h'"
  refused 'run s;id p 1 2 0 3600 verify h 01234567.1' "refusing slug 's;id'"
  refused 'run s p 1 x 0 3600 verify h 01234567.1' "refusing min 'x'"
  refused 'run s p 1 2 -1 3600 verify h 01234567.1' "refusing max wait '-1'"
  refused 'queue-estimate 12 x' "refusing min 'x'"
  # A command that is no command.
  refused '' "no command was sent"
  refused "version
id" "newline"
  refused "$(printf 'version\tid')" "a tab"
  # rsync to anywhere but a workspace.
  refused 'rsync --server -logDtpre.iLsfxCIvu --delete . /etc/' "write sync/<slug>/<project>/"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/p/../' "refusing the rsync destination"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/../x/' "refusing the rsync destination"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/../' "refusing project '..'"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/p/c/' "refusing the rsync destination"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/p' "refusing the rsync destination"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/-x/p/' "refusing slug '-x'"
  refused 'rsync --server --sender -logDtpre.iLsfxCIvu . sync/s/p/' "never read from this host"
  refused 'rsync --server -logDtpre.iLsfxCIvu . sync/s/p/ sync/s/q/' "exactly one destination"
  refused 'rsync --server -logDtpre.iLsfxCIvu sync/s/p/' "refusing the rsync option 'sync/s/p/'"
  refused 'rsync --server -logDtpre.iLsfxCIvu' "no '.' before its destination"
  refused 'rsync --server --log-file=/tmp/x . sync/s/p/' "refusing the rsync option"
  refused 'rsync -logDtpre.iLsfxCIvu . sync/s/p/' "rsync --server"
}

# ── gate-root: the same words, refused again as root ─────────────────────────
#
# gate-root is started only by sudo from devbox-gate, and it must not trust
# that. Each refusal names gate-root and starts nothing.
root_refused() {  # $1 the reason the refusal must carry, then gate-root's words
  local why="$1"; shift
  groot "$@"
  assert_eq "2" "$rc" "gate-root refuses: $*"
  assert_ok "  and says why ($why)" contains "$why" "$out"
  assert_fail "  and starts nothing" test -s "$LOG"
}
# The dollar case is literal text under test.
# shellcheck disable=SC2016
{
  root_refused "unknown verb" bash
  root_refused "unknown verb" ""
  root_refused "gate-root: refusing slug 'a;id'" ensure-workspace 'a;id' 123
  root_refused "refusing project '..'" setup s ..
  root_refused "refusing slug '-rf'" oom-count -rf
  root_refused "version takes 0 word(s)" version extra
  root_refused "refusing a DEVBOX_REQUIRES token" check-requires 'a$(id)'
  root_refused "empty keep-list" gc 01234567
  root_refused "refusing the sync target 'etc'" sync s p etc --delete
  root_refused "refusing the rsync option" sync s p root '--log-file=/tmp/x'
  root_refused "rsync may only write" sync s p root --sender
  # The destination is /home/dev/<project>/ inside ws-<slug>, built from two
  # safe names. A target computed from the basename of a path that ended in
  # `/..` once ran `rsync --delete` over a host's /root, so no word may climb out.
  root_refused "refusing project '..'" sync s .. root --delete
  root_refused "refusing project '.'" sync s . root --delete
  root_refused "refusing project 'a/b'" sync s a/b root --delete
  root_refused "refusing project '../../root'" sync s ../../root root --delete
  root_refused "refusing slug '..'" sync .. p root --delete
  root_refused "refusing the run mode" run s p 1 1 0 3600 shell h 01234567.1
  root_refused "refusing DEVBOX_GATE_MAX_SECONDS '14401'" run s p 1 1 0 14401 verify h 01234567.1
  root_refused "run takes 9 word(s)" run s p 1 1 0 3600 verify
  root_refused "run takes 9 word(s)" run s p 1 1 0 3600 verify h 01234567.1 extra
  root_refused "gate-root: refusing history slug 'h;id'" run s p 1 1 0 3600 verify 'h;id' 01234567.1
  root_refused "refusing history slug ''" run s p 1 1 0 3600 verify '' 01234567.1
  root_refused "gate-root: refusing run id '0123456789ABCDEF.1'" run s p 1 1 0 3600 verify h 0123456789ABCDEF.1
  root_refused "refusing run id '01234567.1 2'" run s p 1 1 0 3600 verify h '01234567.1 2'
  root_refused "refusing run id ''" run s p 1 1 0 3600 verify h ''
  root_refused "refusing slug 'a b'" run 'a b' p 1 1 0 3600 verify h 01234567.1
  root_refused "lock takes a wait and 1 to 4 lane slugs, and 1 were given" lock 60
  root_refused "lock takes a wait and 1 to 4 lane slugs, and 6 were given" lock 60 s1 s2 s3 s4 s5
  root_refused "refusing wait 's1'" lock s1 60
  root_refused "gate-root: refusing slug 's2;id'" lock 60 s1 's2;id'
  root_refused "refusing slug '..'" lock 60 s1 ..
  root_refused "doctor takes 0 word(s)" doctor extra
  root_refused "gate-root: refusing slug 'a;id'" seed 'a;id' 0123456789abcdef proj
  root_refused "gate-root: refusing machine id 'machine-a'" seed s machine-a proj
  root_refused "gate-root: refusing project '..'" seed s 0123456789abcdef ..
  root_refused "seed takes 3 word(s)" seed s 0123456789abcdef
}

# ── gate-root: each verb runs what the client used to send ───────────────────
groot version
assert_eq "$(lines version)" "$(argv_of devbox-runner)" "version runs devbox-runner version"
groot check-requires mediatool shellcheck
assert_eq "$(lines check-requires mediatool shellcheck)" "$(argv_of devbox-runner)" \
  "check-requires passes every token, one word each"
groot queue-estimate 12 4
assert_eq "$(lines queue-estimate 12 4)" "$(argv_of devbox-pool)" "queue-estimate asks the pool"
groot ensure-workspace s1 abc123
assert_eq "$(lines ensure-workspace s1 abc123)" "$(argv_of devbox-runner)" "ensure-workspace asks the runner"
groot seed s1 0123456789abcdef proj
assert_eq "$(lines seed s1 0123456789abcdef proj)" "$(argv_of devbox-runner)" "seed asks the runner with its three words"
groot oom-count s1
assert_eq "$(lines oom-count s1)" "$(argv_of devbox-runner)" "oom-count asks the runner"
groot gc --dry-run abc123 s1 s2
assert_eq "$(lines gc --dry-run abc123 s1 s2)" "$(argv_of devbox-runner)" "gc --dry-run keeps its flag first"
groot gc abc123 s1
assert_eq "$(lines gc abc123 s1)" "$(argv_of devbox-runner)" "gc without the flag sends none"
groot pool-status
assert_eq "$(lines status)" "$(argv_of devbox-pool)" "pool-status runs devbox-pool status"
groot setup s1 proj
# The entry is a fixed string in gate-root; the hooks arrive on stdin.
# shellcheck disable=SC2016
assert_eq "$(lines exec -i -u dev -w /home/dev/proj ws-s1 bash -lc 'eval "$(cat)" && devbox_environment && devbox_setup')" \
  "$(argv_of docker)" "setup runs the fixed setup entry in the workspace as dev"
groot doctor
assert_ok "doctor answers one line per component" contains "devbox-runner ok" "$out"

# ── doctor: the CPU limit, the soft memory limit and swap ────────────────────
#
# Each limit answers `ok` or `skipped <reason>`, never a bare `ok` for a limit
# that cannot hold: every workspace container on one host once read `max` in
# cpu.max while each grant looked like a limit. The fixtures stand in for the
# cgroup v2 root, /etc/devbox/config and /proc/swaps.
CG="$TMP/cgroup"
CONF="$TMP/devbox.config"
SWAPS="$TMP/swaps"
mkdir -p "$CG"
printf 'cpuset cpu io memory hugetlb pids rdma misc\n' >"$CG/cgroup.controllers"
printf 'cpuset cpu io memory pids\n' >"$CG/cgroup.subtree_control"
printf 'DEVBOX_WORKSPACE_MEMORY=16g\n' >"$CONF"
# Two areas, 16g and 1g, in KiB as the kernel writes them.
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n/swapfile-devbox                        file\t\t16777216\t0\t\t-2\n/dev/vda3                               partition\t1048576\t\t0\t\t-3\n' >"$SWAPS"
doctor_root() {
  : >"$LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" DEVBOX_CGROUP_ROOT="$CG" \
    DEVBOX_GATE_CONFIG="$CONF" DEVBOX_GATE_PROC_SWAPS="$SWAPS" "$@" bash "$ROOTV" doctor 2>&1 </dev/null)"
  rc=$?
}
line_of() { grep -E "^$1( |$)" <<<"$out"; }
doctor_root
assert_eq "0" "$rc" "doctor answers on a host with every limit in place"
assert_eq "$(lines 'docker ok' 'devbox-runner ok' 'devbox-pool ok' 'cpu-limit ok' 'memory-high ok' 'swap ok 18253611008' \
  'admission ok pressure: cpu idle 62.40 (at least 25), memory some 0.00 (limit 5), io full 0.00 (limit 10), settle 30s')" \
  "$out" "  seven lines, swap names the sum of every area in bytes, and admission the pool's own line"

# ── doctor: the admission rule (prep-throughput spec, R4) ────────────────────
#
# The pool answers its own line, so the rule, its limits and the readings come
# from the one program that admits by them. gate-root passes `ok` and
# `skipped` through, and names a pool that refuses its config as `failed`.
FAKE_ADMISSION="skipped no pressure readings in /proc/pressure, so the pool admits on tokens" doctor_root
assert_eq "admission skipped no pressure readings in /proc/pressure, so the pool admits on tokens" \
  "$(line_of admission)" "a host with no pressure readings answers skipped, never ok"
assert_eq "$(lines admission)" "$(argv_of devbox-pool)" "  from devbox-pool admission, with no other word"
FAKE_ADMISSION="devbox-pool: refusing 'x' as DEVBOX_ADMISSION" FAKE_ADMISSION_RC=2 doctor_root
assert_eq "0" "$rc" "a pool that refuses its config still leaves doctor answering"
assert_eq "admission failed devbox-pool admission exited 2: devbox-pool: refusing 'x' as DEVBOX_ADMISSION" \
  "$(line_of admission)" "  with a failed line that names the refusal"
FAKE_ADMISSION=$'ok pressure\033[2J' doctor_root
assert_eq "admission ok pressure[2J" "$(line_of admission)" "a control byte from the pool never reaches the line"
mv "$TMP/bin/devbox-pool" "$TMP/devbox-pool.away"
PATH_NO_POOL="$TMP/bin:$(printf '%s' "$PATH" | tr ':' '\n' | while IFS= read -r d; do [ -x "$d/devbox-pool" ] || printf '%s:' "$d"; done)"
out="$(env PATH="$PATH_NO_POOL" DEVBOX_GATE_RUN_DIR="$TMP/run" DEVBOX_CGROUP_ROOT="$CG" \
  DEVBOX_GATE_CONFIG="$CONF" DEVBOX_GATE_PROC_SWAPS="$SWAPS" bash "$ROOTV" doctor 2>&1 </dev/null)"
mv "$TMP/devbox-pool.away" "$TMP/bin/devbox-pool"
assert_eq "admission skipped devbox-pool is not on PATH" "$(line_of admission)" \
  "a host without devbox-pool skips the admission line"
# The operator's own switches. The file decides, never gate-root's environment.
printf 'DEVBOX_CPU_LIMIT=0\nDEVBOX_SWAP_SIZE="0"\n' >"$CONF"
doctor_root
assert_eq "cpu-limit skipped DEVBOX_CPU_LIMIT=0 in $CONF" "$(line_of cpu-limit)" \
  "DEVBOX_CPU_LIMIT=0 skips the CPU limit and names the key"
assert_eq "memory-high ok" "$(line_of memory-high)" "  and leaves the soft memory limit ok"
assert_eq "swap skipped DEVBOX_SWAP_SIZE=0 in $CONF" "$(line_of swap)" \
  "DEVBOX_SWAP_SIZE=0 skips swap even on a host with swap of its own"
printf 'DEVBOX_SWAP_SIZE=0g\n' >"$CONF"
doctor_root
assert_eq "swap skipped DEVBOX_SWAP_SIZE=0g in $CONF" "$(line_of swap)" \
  "0g is install.sh's no swap too, and names the operator's value"
# `.` answers with the last line's status, and a false last line still sets
# every key above it.
printf 'DEVBOX_CPU_LIMIT=0\nfalse\n' >"$CONF"
doctor_root
assert_eq "cpu-limit skipped DEVBOX_CPU_LIMIT=0 in $CONF" "$(line_of cpu-limit)" \
  "a config whose last line is false still reads its keys"
printf 'DEVBOX_CPU_LIMIT=1\n' >"$CONF"
doctor_root DEVBOX_CPU_LIMIT=0 DEVBOX_SWAP_SIZE=0
assert_eq "cpu-limit ok" "$(line_of cpu-limit)" "a key in gate-root's environment is never read as the host's"
assert_eq "swap ok 18253611008" "$(line_of swap)" "  for swap as well"
# A controller that child cgroups cannot use leaves a container no file to write.
printf 'cpuset memory pids\n' >"$CG/cgroup.subtree_control"
doctor_root
assert_eq "cpu-limit skipped the cpu controller is not enabled for child cgroups in $CG/cgroup.subtree_control" \
  "$(line_of cpu-limit)" "no cpu in subtree_control skips the CPU limit, and cpuset is not cpu"
assert_eq "memory-high ok" "$(line_of memory-high)" "  and the memory controller is still enabled"
printf 'cpu pids\n' >"$CG/cgroup.subtree_control"
doctor_root
assert_eq "memory-high skipped the memory controller is not enabled for child cgroups in $CG/cgroup.subtree_control" \
  "$(line_of memory-high)" "no memory in subtree_control skips the soft memory limit"
printf 'cpuset cpu io memory pids\n' >"$CG/cgroup.subtree_control"
# A cgroup v1 host has no cgroup.controllers at the root.
mv "$CG/cgroup.controllers" "$CG/controllers.away"
doctor_root
assert_eq "$(lines "cpu-limit skipped no cgroup v2 at $CG" "memory-high skipped no cgroup v2 at $CG")" \
  "$(line_of 'cpu-limit|memory-high')" "a host without cgroup v2 skips both limits"
mv "$CG/controllers.away" "$CG/cgroup.controllers"
if [ "$(id -u)" -ne 0 ]; then
  chmod 0555 "$CG"
  doctor_root
  chmod 0755 "$CG"
  assert_eq "$(lines "cpu-limit skipped $CG is not writable" "memory-high skipped $CG is not writable")" \
    "$(line_of 'cpu-limit|memory-high')" "a cgroup root that cannot be written skips both limits"
else
  echo "  skipped: a 0555 cgroup root is writable for root, so the unwritable case runs only as another user"
fi
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' >"$SWAPS"
doctor_root
assert_eq "swap skipped no active swap in $SWAPS" "$(line_of swap)" "a host with no swap area skips swap"
rm -f "$SWAPS"
doctor_root
assert_eq "swap skipped $SWAPS is not readable" "$(line_of swap)" "an unreadable /proc/swaps skips swap"
assert_eq "0" "$rc" "  and doctor still answers"
rm -f "$CONF"
doctor_root
assert_eq "cpu-limit ok" "$(line_of cpu-limit)" "a host with no config file applies the CPU limit"

# sync: the rsync receiver runs INSIDE the workspace container, never as root
# on this host. Code in the workspace has container root and can swap a
# directory for a symlink between a host-side path check and rsync's write, and
# inside the container that symlink resolves in the container's own namespace.
groot sync s1 proj root -logDtpre.iLsfxCIvu --delete
assert_eq "0" "$rc" "sync runs"
assert_eq "$(lines exec -i -u root ws-s1 rsync --server -logDtpre.iLsfxCIvu --delete . /home/dev/proj/)" \
  "$(argv_of docker)" "sync runs rsync --server in the workspace container, with the checked options and a fixed destination"
groot sync s1 proj git-common -logDtpre.iLsfxCIvu --delete
assert_eq "$(lines exec -i -u root ws-s1 rsync --server -logDtpre.iLsfxCIvu --delete . /home/dev/proj/.git-common/)" \
  "$(argv_of docker)" "the git common dir lands beside the checkout's own files"
assert_fail "no rsync of any kind runs on the host side" grep -qx '\[rsync\]\|\[rrsync\]' "$LOG"

# sync-finish: chown as root in the workspace, then the ONE finish script from
# lib/devbox-lib.sh, run as dev inside the container and never on this host.
groot sync-finish s1 proj wt-a
assert_eq "$(lines exec ws-s1 chown -R dev:dev /home/dev/proj exec -i -u dev ws-s1 bash -s -- /home/dev/proj wt-a)" \
  "$(argv_of docker | tr '\n' '\n')" "sync-finish chowns, then runs the finish script as dev"
# shellcheck source=lib/devbox-lib.sh
assert_eq "$(source "$LIB"; devbox_sync_finish_script)" "$(cat "$TMP/docker.stdin")" \
  "and the script on stdin is the library's, byte for byte"

# lock: one lane per worktree workspace, lane 1 first. A holder keeps its lane
# while its stdin is open, as a client keeps the session open for a whole run.
#
# Each holder and each waiter starts with the write ends of the earlier
# holders' fifos closed. A child that inherited one kept that fifo open after
# this shell closed its own copy, so the holder never read the end of its stdin
# and kept its lane.
hold_fd=""
hold_fds=()
lock_bg() {  # $1 stdin, $2 stdout, then the lock words, in the background
  local in="$1" outf="$2"; shift 2
  (
    for f in "${hold_fds[@]}"; do exec {f}>&-; done
    exec env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" lock "$@" <"$in" >"$outf" 2>&1
  ) &
}
hold() {  # $1 a name for the holder, then the lock words; sets hold_fd
  local n="$1"; shift
  rm -f "$TMP/$n.in" "$TMP/$n.out"
  mkfifo "$TMP/$n.in"
  lock_bg "$TMP/$n.in" "$TMP/$n.out" "$@"
  exec {hold_fd}>"$TMP/$n.in"
  hold_fds+=("$hold_fd")
}
wait_out() {  # $1 the holder's name: wait up to 5 seconds for its first line
  local i=0
  while [ ! -s "$TMP/$1.out" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
}
hold lane1 5 s1 s2
fd_lane1="$hold_fd"
wait_out lane1
assert_eq "LOCKED s1" "$(cat "$TMP/lane1.out")" "lock takes lane 1 when it is free, and names the lane it holds"
assert_ok "  in the lock file of that lane's slug" test -e "$TMP/run/devbox-locks/s1.lock"
groot lock 0 s1 s2
assert_eq "0" "$rc" "a second run of the worktree takes a lane while lane 1 is held"
assert_eq "LOCKED s2" "$out" "  and it is lane 2"
hold lane2 5 s2
fd_lane2="$hold_fd"
wait_out lane2
assert_eq "LOCKED s2" "$(cat "$TMP/lane2.out")" "a holder of lane 2 alone"
groot lock 0 s1 s2
assert_eq "1" "$rc" "with every lane held, a wait of 0 is one round, and it fails"
assert_eq "gate-root: no lane of s1 was free within 0s" "$out" "  and names lane 1's slug and the wait"
t0="$SECONDS"
groot lock 2 s1 s2
assert_eq "1" "$rc" "a wait of 2 seconds fails too"
assert_ok "  after the wait and not before it" test "$((SECONDS - t0))" -ge 2
assert_ok "  and not long after it" test "$((SECONDS - t0))" -le 4
# A lane that frees during the wait is taken on the next round.
rm -f "$TMP/waiter.out"
lock_bg /dev/null "$TMP/waiter.out" 10 s1 s2
waiter=$!
sleep 1
assert_fail "a waiter holds nothing while every lane is busy" test -s "$TMP/waiter.out"
exec {fd_lane2}>&-
wait "$waiter"
assert_eq "LOCKED s2" "$(cat "$TMP/waiter.out")" "and takes lane 2 within a round of its release"
exec {fd_lane1}>&-
wait
groot lock 0 s1 s2
assert_eq "LOCKED s1" "$out" "closing stdin releases lane 1, and the next run takes it first"
# A lane wait whose sshd session is gone stops within a round, and takes no
# lane: the client left this target's wait by killing its ssh, and a waiter
# that polled on took a lane later for nobody.
hold lane1 30 s1
fd_lane1="$hold_fd"
wait_out lane1
printf 'Fri Nov 13 00:00:00 2026\n' >"$TMP/session.lstart"
rm -f "$TMP/gone.out"
(
  for f in "${hold_fds[@]}"; do exec {f}>&-; done
  exec env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" FAKE_PS_LSTART_FILE="$TMP/session.lstart" \
    bash "$ROOTV" lock 30 s1 <"$TMP/lane1.in" >"$TMP/gone.out" 2>&1
) &
waiter=$!
sleep 1.5
assert_ok "a waiter whose session runs keeps waiting" kill -0 "$waiter"
: >"$TMP/session.lstart"
t0="$SECONDS"
wait "$waiter"
assert_ok "its session gone, the wait stops within a round or two" test "$((SECONDS - t0))" -le 3
assert_eq "gate-root: the session that asked for a lane of s1 is gone, so its wait stops" "$(cat "$TMP/gone.out")" \
  "  and says why, holding no lane"
exec {fd_lane1}>&-
wait
groot lock 0 s1 's2;id'
assert_fail "a refused lock creates no lock file" test -e "$TMP/run/devbox-locks/s2;id.lock"

# run: hold mode. gate-root reads nothing from stdin: `go`, the env header and
# the gate's own stdin all reach devbox-pool untouched, and the pool reads the
# header only once the client sends `go`.
GATE_IN="$(printf 'go\n2\nDEMO_DB_URL=postgresql://u:s3cret@h/db\nDEMO_FLAG=1\neval-this-hook\ndevbox_environment && devbox_verify')"
before_env="$(find "$TMP/run" -name 'devbox-env-*' | sort)"
: >"$LOG"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" run s2 proj 12 4 600 3600 verify s1 0123456789abcdef.4242 <<<"$GATE_IN" 2>&1)"; rc=$?
assert_eq "0" "$rc" "run exits with the pool's status"
# shellcheck disable=SC2016  # the entry is literal text under test
assert_eq "$(lines run --hold --env-header-dir "$TMP/run" --label s1 --run-id 0123456789abcdef.4242 --max-seconds 3600 --max-wait 600 12 4 -- docker exec -i -u dev -w /home/dev/proj -e DEVBOX_TOKENS -e PYTEST_WORKERS ws-s2 bash -lc 'eval "$(cat)" && devbox_environment && devbox_verify')" \
  "$(argv_of devbox-pool)" "run holds the grant in devbox-pool, with the history slug as the label, the run id, the env header dir and the lane's container"
assert_eq "$GATE_IN" "$(cat "$TMP/pool.stdin")" "the whole of stdin reaches the pool untouched, go and the env header included"
assert_eq "$before_env" "$(find "$TMP/run" -name 'devbox-env-*' | sort)" "gate-root writes no env file of its own"
assert_fail "the secret is in no argv the pool was given" contains "s3cret" "$(cat "$LOG")"
assert_eq "4242" "$(cat "$TMP/watch.pid")" \
  "devbox-pool is told to watch the sshd session process above sudo"

# sudo that execs gate-root directly, with no fork: the parent IS the session.
# The old lookup took the parent's parent and named the sshd listener here,
# which never exits, so the stop never fired.
: >"$LOG"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" FAKE_PS_COMM=sshd bash "$ROOTV" run s1 proj 8 8 0 3600 command s1 01234567.1 <<<"$(printf 'go\n0\necho hi')" 2>&1)"; rc=$?
assert_eq "0" "$rc" "a run under a sudo that exec'ed still runs"
assert_ok "and the session it watches is its own parent, never the listener" \
  grep -qE '^[0-9]+$' "$TMP/watch.pid"
assert_fail "  (not 4242, the stub's parent of an unknown pid)" grep -qx '4242\|4243' "$TMP/watch.pid"
# OpenSSH before 9.8 names the session process sshd.
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" FAKE_PS_SESSION=sshd bash "$ROOTV" run s1 proj 8 8 0 3600 command s1 01234567.1 <<<"$(printf 'go\n0\necho hi')" 2>&1)"
assert_eq "4242" "$(cat "$TMP/watch.pid")" "a session process named sshd is accepted too"
# No sshd above sudo: nothing is watched, and the run says so.
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" FAKE_PS_SESSION=bash bash "$ROOTV" run s1 proj 8 8 0 3600 command s1 01234567.1 <<<"$(printf 'go\n0\necho hi')" 2>&1)"; rc=$?
assert_eq "0" "$rc" "a run with no sshd session above it still runs"
assert_eq "" "$(cat "$TMP/watch.pid")" "but watches no pid rather than the wrong one"
assert_ok "and warns on stderr" contains "no sshd session process above this run" "$out"

: >"$LOG"
out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" FAKE_POOL_RC=3 bash "$ROOTV" run s1 proj 8 8 0 3600 command s1 01234567.1 <<<"$(printf 'go\n0\necho hi')" 2>&1)"; rc=$?
assert_eq "3" "$rc" "a gate's own exit code passes through"
# shellcheck disable=SC2016  # the entry is literal text under test
assert_eq "$(lines run --hold --env-header-dir "$TMP/run" --label s1 --run-id 01234567.1 --max-seconds 3600 8 8 -- docker exec -i -u dev -w /home/dev/proj -e DEVBOX_TOKENS -e PYTEST_WORKERS ws-s1 bash -lc 'eval "$(cat)"')" \
  "$(argv_of devbox-pool)" "a command run with no ceiling sends no --max-wait, and still sends its wall-clock limit"
# devbox run sends GATE_MODE="command" and the command itself on stdin. This
# check lived in test-devbox-run.sh, which reads only client files.
assert_ok "in command mode the workspace evals stdin in place of devbox_verify" \
  contains "COMMAND_ENTRY='eval \"\$(cat)\"'" "$(cat "$ROOTV")"
# The env header moved to the pool, which reads it after `go`: a bad header
# reaches the pool, and the pool's own tests refuse it there.
assert_fail "gate-root reads no env header of its own" grep -q 'env line count' "$ROOTV"

# ── probe: one line that answers three questions ─────────────────────────────
#
# A client probes every deployed target before it chooses one, so the verb
# carries the handshake, the queue estimate and the watchdog's health in one
# round trip. The dispatcher checks its two words like queue-estimate's.
accepted "probe 12 4" probe 12 4
refused 'probe 12' "probe takes 2 word(s)"
refused 'probe x 4' "refusing want 'x'"
root_refused "probe takes 2 word(s)" probe 12
root_refused "refusing min" probe 12 '4;id'

# gate-root asks the runner and the pool, reads the health file, and answers
# one line in devbox_probe_line's format. These stubs answer as the real ones do.
mkdir -p "$TMP/probebin" "$TMP/run/devbox"
cat >"$TMP/probebin/devbox-runner" <<'STUB'
#!/bin/bash
{ printf '[devbox-runner]\n'; printf '%s\n' "$@"; } >>"$LOG"
[ "$1" = version ] && printf '6 %s\n' "$(printf 'lib' | sha256sum | cut -d' ' -f1)"
STUB
cat >"$TMP/probebin/devbox-pool" <<'STUB'
#!/bin/bash
{ printf '[devbox-pool]\n'; printf '%s\n' "$@"; } >>"$LOG"
if [ -n "${FAKE_ESTIMATE-}" ]; then printf '%s\n' "$FAKE_ESTIMATE"; exit 0; fi
printf 'wait 30 2 8/16 2/3 1\n       30s is a projection, not a reservation\n'
STUB
chmod +x "$TMP/probebin/devbox-runner" "$TMP/probebin/devbox-pool"
probe_root() {
  : >"$LOG"
  out="$(env PATH="$TMP/probebin:$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" probe "$@" 2>&1 </dev/null)"
  rc=$?
}
lib_fp="$(printf 'lib' | sha256sum | cut -d' ' -f1)"
printf '%s degraded disk 93%%\n' "$(( $(date +%s) - 12 ))" >"$TMP/run/devbox/health"
probe_root 12 4
assert_eq "0" "$rc" "gate-root answers the probe"
assert_ok "with the handshake, the health and its age, the queue and the reason, on one line" \
  matches_re "^6 $lib_fp degraded 1[2-4] wait 30 8/16 2/3 1 disk 93%$" "$out"
assert_eq "$(lines queue-estimate 12 4)" "$(argv_of devbox-pool)" "  the pool is asked for the client's own want and min"
assert_eq "$(lines version)" "$(argv_of devbox-runner)" "  and the runner for its version"
rm -f "$TMP/run/devbox/health"
probe_root 12 4
assert_eq "6 $lib_fp missing -1 wait 30 8/16 2/3 1" "$out" \
  "a host with no watchdog yet answers health missing and age -1, which a client reads as not healthy"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l)" "  and a pool whose second line is detail gives no second line"

# A pool that admits on pressure writes no job limit and an admission record
# second. The probe line takes `-` for the jobs, and the record follows it.
export FAKE_ESTIMATE=$'now 0 3 8/16 1/- 0\nadmission pressure 1 61.20 25 0.00 5 0.00 10 0 fits\n       detail'
probe_root 12 4
assert_eq "6 $lib_fp missing -1 now 0 8/16 - 0"$'\n'"admission pressure 1 61.20 25 0.00 5 0.00 10 0 fits" "$out" \
  "a pressure pool's answer is the probe line, then its admission record"
export FAKE_ESTIMATE=$'now 0 3 8/16 1/- 0\nadmission pressure 1 61.20 25 0.00 5 0.00 10 0 fits\033[2J'
probe_root 12 4
assert_eq "6 $lib_fp missing -1 now 0 8/16 - 0" "$out" "a record that does not parse is never sent"
unset FAKE_ESTIMATE

# ── status: one hex machine id ───────────────────────────────────────────────
#
# The runner compares this word with each workspace's devbox.machine label. A
# word that is not hex is refused in both programs, so it starts nothing as
# root. The gc verb's guard, require_safe_name, would accept it.
accepted "status 0123456789abcdef" status 0123456789abcdef
accepted "status ABCDEF0123" status ABCDEF0123
refused 'status' "status takes 1 word(s)"
refused 'status 01234567 01234567' "status takes 1 word(s)"
# A word with a space arrives at devbox-gate as two words.
refused 'status 0123 4567' "status takes 1 word(s)"
refused 'status not-hex' "refusing machine id 'not-hex'"
refused 'status 0123;id' "refusing machine id '0123;id'"
refused 'status -0123' "refusing machine id '-0123'"
root_refused "status takes 1 word(s)" status
root_refused "status takes 1 word(s)" status 01234567 01234567
root_refused "gate-root: refusing machine id 'not-hex'" status not-hex
root_refused "refusing machine id '0123 4567'" status '0123 4567'
root_refused "refusing machine id ''" status ''

# gate-root runs the runner under its own 20-second limit, so a runner that
# hangs ends on the host before the client's 25-second limit.
mkdir -p "$TMP/timeoutbin"
cat >"$TMP/timeoutbin/timeout" <<'STUB'
#!/bin/bash
{ printf '[timeout]\n'; printf '%s\n' "$@"; } >>"$LOG"
shift
exec "$@"
STUB
chmod +x "$TMP/timeoutbin/timeout"
: >"$LOG"
out="$(env PATH="$TMP/timeoutbin:$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" bash "$ROOTV" status 0123456789abcdef 2>&1 </dev/null)"; rc=$?
assert_eq "0" "$rc" "gate-root runs status"
assert_eq "$(lines 20 devbox-runner status 0123456789abcdef)" "$(argv_of timeout)" \
  "under timeout 20"
assert_eq "$(lines status 0123456789abcdef)" "$(argv_of devbox-runner)" \
  "and the runner gets the verb and the machine id, and nothing else"

# ── ledger: a slug and a project, read-only ─────────────────────────────────
#
# The project word becomes part of a path in the workspace, so both programs
# refuse `..` and a leading dash in it, as they do for setup. What the verb
# reads, and its cap, is tests/test-ledger-verb.sh.
accepted "ledger laptop-proj-wt-a1b2c3 proj" ledger laptop-proj-wt-a1b2c3 proj
accepted "ledger laptop-app-main-7c209c my_app.v2" ledger laptop-app-main-7c209c my_app.v2
# The dollar case is literal text under test.
# shellcheck disable=SC2016
{
  refused 'ledger s;id proj' "refusing slug 's;id'"
  refused 'ledger -rf proj' "refusing slug '-rf'"
  refused 'ledger s ..' "refusing project '..'"
  refused 'ledger s p/../x' "refusing project 'p/../x'"
  refused 'ledger s $(id)' "refusing project '\$(id)'"
  refused 'ledger s --help' "refusing project '--help'"
  refused 'ledger s' "ledger takes 2 word(s), and 1 were sent"
  refused 'ledger' "ledger takes 2 word(s), and 0 were sent"
  refused 'ledger s p extra' "ledger takes 2 word(s), and 3 were sent"
  root_refused "gate-root: refusing slug 's;id'" ledger 's;id' proj
  root_refused "gate-root: refusing slug 'a b'" ledger 'a b' proj
  root_refused "gate-root: refusing project '..'" ledger s ..
  root_refused "gate-root: refusing project '../../etc/shadow'" ledger s ../../etc/shadow
  root_refused "gate-root: refusing project ''" ledger s ''
  root_refused "ledger takes 2 word(s), and 1 were given" ledger s
  root_refused "ledger takes 2 word(s), and 3 were given" ledger s p extra
}
groot ledger s1 proj
assert_eq "0" "$rc" "gate-root runs ledger"
assert_eq "$(lines exec -u dev ws-s1 bash -c)" "$(argv_of docker | head -n 6)" \
  "ledger reads in the workspace container as dev, with no -i and no login shell"
assert_eq "$(lines devbox-ledger /home/dev/.devbox/ledger/proj.ledger s1 proj)" "$(argv_of docker | tail -n 4)" \
  "  and the path, the slug and the project are arguments of the fixed reader, never its text"

# ── a rented Hetzner server: every verb holds the activity lock ─────────────
#
# The server's runtime deletes it when it can take activity.lock exclusively and
# the clock in idle-since is old. gate-root holds a shared lock for the
# verb's whole life and starts the clock again, so a gate keeps the server alive.
RENTED="$TMP/rented"
rented_root() {
  : >"$LOG"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" \
    DEVBOX_GATE_RENTED_IDLE="$REPO/server/bin/devbox-rented-idle" DEVBOX_GATE_RENTED_DIR="$RENTED" \
    bash "$ROOTV" "$@" 2>&1 </dev/null)"
  rc=$?
}
rented_root version
assert_eq 0 "$rc" "a host with no rented state runs the verb as a deployed host does"
assert_fail "and keeps no idle clock" test -e "$RENTED/idle-since"
mkdir -p "$RENTED"
rented_root version
assert_eq 0 "$rc" "on a rented server the verb runs"
assert_eq "$(lines version)" "$(argv_of devbox-runner)" "with the same argv"
assert_ok "and it starts the idle clock again" test -s "$RENTED/idle-since"
# The watcher holds the lock exclusively on every pass, and up to a minute for its
# API calls once the idle time is over. A verb that arrives then waits for the
# lock: with `flock -n` it exited 75 with no deletion, and the client deleted a
# healthy server.
flock -x "$RENTED/activity.lock" sleep 1 &
holder=$!
for _ in $(seq 50); do flock -n -x "$RENTED/activity.lock" true || break; sleep 0.02; done
rented_root version
wait "$holder"
assert_eq 0 "$rc" "a verb that arrives during a watch pass waits for the lock and runs"
assert_eq "$(lines version)" "$(argv_of devbox-runner)" "with its own argv"
(
  exec 9>"$RENTED/activity.lock"
  flock -x 9
  RENTED_ENTER_SECONDS=1 rented_root version
  printf '%s\n' "$rc" >"$TMP/rented.rc"
  printf '%s' "$out" >"$TMP/rented.out"
)
assert_eq 75 "$(cat "$TMP/rented.rc")" "a watcher that holds the lock past the wait gives 75"
assert_ok "and says so, in the words the client reads as a deletion" \
  grep -q "is being deleted, or its idle watcher held the activity lock for 1s" "$TMP/rented.out"
(
  exec 9>"$RENTED/activity.lock"
  flock -x 9
  # The watcher's deletion: the API confirmed the server, then the marker.
  (sleep 1; touch "$RENTED/deleting"; flock -u 9) &
  RENTED_ENTER_SECONDS=10 rented_root version
  wait
  printf '%s\n' "$rc" >"$TMP/rented.rc"
  printf '%s' "$out" >"$TMP/rented.out"
)
assert_eq 75 "$(cat "$TMP/rented.rc")" "a verb that waited through the runtime's deletion exits 75"
assert_ok "and says the server is being deleted" grep -q "is being deleted; retry" "$TMP/rented.out"
rm -f "$RENTED/deleting"
touch "$RENTED/deleting"
rented_root version
assert_eq 75 "$rc" "a verb after the delete request exits 75"
assert_eq "" "$(argv_of devbox-runner)" "and runs nothing"
rm -f "$RENTED/deleting"
# The status verb is read-only. It moved idle-since on every call,
# so a `devbox status --watch` kept a rented server alive, and billing, for as long
# as the watch stayed open. It must neither touch the clock nor hold the lock,
# because a watcher pass that finds the lock held touches the clock as well.
printf '100\n' >"$RENTED/idle-since"
rented_tree() { (cd "$RENTED" && find . -printf '%p %s %T@\n' | sort; cat idle-since); }
before="$(rented_tree)"
(
  # >> rather than >: a truncating open moves the mtime the tree compares.
  exec 9>>"$RENTED/activity.lock"
  flock -x 9
  RENTED_ENTER_SECONDS=1 rented_root status 0123456789abcdef
  printf '%s\n' "$rc" >"$TMP/rented.rc"
)
assert_eq 0 "$(cat "$TMP/rented.rc")" "status on a rented server runs while the watcher holds the lock"
assert_eq "$(lines status 0123456789abcdef)" "$(argv_of devbox-runner)" "with the status argv"
assert_eq "100" "$(cat "$RENTED/idle-since")" "and leaves the idle clock where it was"
assert_eq "$before" "$(rented_tree)" "and changes no file in the rented state directory"
rm -f "$RENTED/idle-since"
# The lock verb holds stdin open for a whole run; the runtime must see the lock held.
mkfifo "$TMP/rented.in"
env PATH="$TMP/bin:$PATH" DEVBOX_GATE_RUN_DIR="$TMP/run" \
  DEVBOX_GATE_RENTED_IDLE="$REPO/server/bin/devbox-rented-idle" DEVBOX_GATE_RENTED_DIR="$RENTED" \
  bash "$ROOTV" lock 5 s1 <"$TMP/rented.in" >"$TMP/rented.lock.out" 2>&1 &
lock_pid=$!
exec 6>"$TMP/rented.in"
for _ in $(seq 50); do [ -s "$TMP/rented.lock.out" ] && break; sleep 0.1; done
assert_fail "while a run holds the lock verb, the runtime cannot take activity.lock" \
  flock -n -x "$RENTED/activity.lock" true
exec 6>&-
wait "$lock_pid"
assert_ok "and once the run ends, it can" flock -n -x "$RENTED/activity.lock" true

# ── cancel: one grant, matched on run id, slug and machine ───────────────────
#
# A newer `devbox verify` of one checkout stops the older one's gate with this
# verb (client-owns-the-gate spec, D7 and section 6.5). The gate password opens
# every target to every developer, so the verb must stop the grant of the named
# run id, slug and machine and nothing else: a second run of the same slug, a
# gate of another laptop, a queued ticket.
MID=0123456789abcdef
OTHER_MID=fedcba9876543210
S1=laptop-app-main-a1b2c3
RUN_OLD=0123456789abcdef.4242
accepted "cancel $S1 $MID $RUN_OLD" cancel "$S1" "$MID" "$RUN_OLD"
accepted "cancel $S1 ABCDEF0123 $RUN_OLD" cancel "$S1" ABCDEF0123 "$RUN_OLD"
# shellcheck disable=SC2016  # the dollar case is literal text under test
{
  refused "cancel $S1 $MID" "cancel takes 3 word(s)"
  refused "cancel $S1 $MID $RUN_OLD extra" "cancel takes 3 word(s)"
  refused 'cancel' "cancel takes 3 word(s)"
  refused "cancel s;id $MID $RUN_OLD" "refusing slug 's;id'"
  refused "cancel .. $MID $RUN_OLD" "refusing slug '..'"
  refused "cancel -rf $MID $RUN_OLD" "refusing slug '-rf'"
  refused "cancel $S1 not-hex $RUN_OLD" "refusing machine id 'not-hex'"
  refused "cancel $S1 \$HOME $RUN_OLD" "refusing machine id"
  refused "cancel $S1 -0123 $RUN_OLD" "refusing machine id '-0123'"
  refused "cancel $S1 $MID 0123456.1" "refusing run id '0123456.1'"
  refused "cancel $S1 $MID 0123456789ABCDEF.1" "refusing run id '0123456789ABCDEF.1'"
  refused "cancel $S1 $MID -" "refusing run id '-'"
  refused "cancel $S1 $MID $RUN_OLD;id" "refusing run id"
}
root_refused "cancel takes 3 word(s)" cancel "$S1" "$MID"
root_refused "cancel takes 3 word(s)" cancel "$S1" "$MID" "$RUN_OLD" extra
root_refused "gate-root: refusing slug 'a b'" cancel 'a b' "$MID" "$RUN_OLD"
root_refused "refusing slug '..'" cancel .. "$MID" "$RUN_OLD"
root_refused "gate-root: refusing machine id 'not-hex'" cancel "$S1" not-hex "$RUN_OLD"
root_refused "refusing machine id ''" cancel "$S1" '' "$RUN_OLD"
root_refused "gate-root: refusing run id '0123456789abcdef'" cancel "$S1" "$MID" 0123456789abcdef
root_refused "refusing run id ''" cancel "$S1" "$MID" ''

# The pool as gate-root reads it: the older gate in lane 2 of the worktree, a
# second gate of the same slug with another run id (a `devbox run` beside it),
# a gate of the same run id under another slug, and a queued ticket.
cat >"$TMP/cancel.snap" <<SNAP
pool 24 32 3 3 1 60
grant 4301 4711 8 1700000000 $S1 3600 300 3 $RUN_OLD ws-laptop-app-main-7c209c
grant 4302 4712 8 1700000000 $S1 3600 300 3 0123456789abcdef.5151 ws-$S1
grant 4303 4713 8 1700000000 laptop-app-other-d4e5f6 3600 300 3 0123456789abcdef.6161 -
ticket 1 4304 1700000000 8 8 $S1 - 0123456789abcdef.7070
SNAP
export FAKE_SNAPSHOT="$TMP/cancel.snap" FAKE_OWNER="$MID"
cancel_stop() { argv_of devbox-pool | sed -n '/^stop$/,$p'; }

groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "0" "$rc" "cancel stops the grant whose run id, slug and machine all match"
assert_eq "gate-root: cancelled run $RUN_OLD of slug $S1: TERM sent to its pool process 4301" "$out" \
  "  and says so in one line"
assert_eq "$(lines snapshot stop --cancel 4301 4711 "cancelled from this checkout")" "$(argv_of devbox-pool)" \
  "  through devbox-pool stop --cancel with that grant's pid, its start time and the exact reason, once"
assert_fail "  and the reason names no newer gate, since its own client sends the verb too" \
  grep -q "newer gate" <<<"$(argv_of devbox-pool)"
assert_eq "$(lines inspect --format '{{index .Config.Labels "devbox.machine"}}' ws-laptop-app-main-7c209c)" \
  "$(argv_of docker)" "  and reads the owner of the lane's container, from the grant's record"

groot cancel "$S1" "$MID" 0123456789abcdef.9999
assert_eq "1" "$rc" "a run id no grant carries stops nothing, exit 1"
assert_eq "gate-root: no running gate of run 0123456789abcdef.9999 and slug $S1 belongs to this machine" "$out" \
  "  with one line"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"

groot cancel laptop-app-main-ffffff "$MID" "$RUN_OLD"
assert_eq "1" "$rc" "the right run id under another slug stops nothing, exit 1"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"
groot cancel laptop-app-other-d4e5f6 "$MID" "$RUN_OLD"
assert_eq "1" "$rc" "a grant of that slug with another run id is not the one named"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"

export FAKE_OWNER="$OTHER_MID"
groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "1" "$rc" "a grant whose container another machine owns stops nothing, exit 1"
assert_eq "gate-root: no running gate of run $RUN_OLD and slug $S1 belongs to this machine" "$out" \
  "  with the same line a missing gate gets, so it tells the caller nothing"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"
export FAKE_OWNER="" FAKE_INSPECT_RC=1
groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "1" "$rc" "an owner docker cannot report is not the caller's"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"
export FAKE_OWNER="$MID" FAKE_INSPECT_RC=0

# A grant whose meta names no container runs in the workspace of its label.
groot cancel laptop-app-other-d4e5f6 "$MID" 0123456789abcdef.6161
assert_eq "0" "$rc" "a grant with no container in its record is matched too"
assert_eq "$(lines inspect --format '{{index .Config.Labels "devbox.machine"}}' ws-laptop-app-other-d4e5f6)" \
  "$(argv_of docker)" "  and its owner is read from the workspace its label names"

groot cancel "$S1" "$MID" 0123456789abcdef.7070
assert_eq "1" "$rc" "a run that is only queued is not stopped, exit 1"
assert_ok "  and the line says it is queued and leaves with its client's session" \
  contains "is queued and holds no grant" "$out"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"

export FAKE_STOP_RC=1
groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "1" "$rc" "a run that ended between the snapshot and the stop answers exit 1"
export FAKE_STOP_RC=2 FAKE_STOP_OUT="devbox-pool: cannot write the reason"
groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "3" "$rc" "a stop the pool could not make answers exit 3"
assert_ok "  with the pool's own line" contains "devbox-pool: cannot write the reason" "$out"
export FAKE_STOP_RC=0 FAKE_STOP_OUT="" FAKE_SNAPSHOT_RC=1
groot cancel "$S1" "$MID" "$RUN_OLD"
assert_eq "3" "$rc" "a pool that gives no snapshot answers exit 3, never 'no such gate'"
assert_eq "" "$(cancel_stop)" "  and no stop is sent"
unset FAKE_SNAPSHOT FAKE_SNAPSHOT_RC FAKE_OWNER FAKE_INSPECT_RC FAKE_STOP_RC FAKE_STOP_OUT

# ── one verb list on three sides ─────────────────────────────────────────────
#
# A new remote action is a new verb in devbox-gate AND gate-root (AGENTS.md).
# The phases that built them each added verbs, and nothing compared the two
# lists, so a verb in one program and not the other would reach the host and
# exit 2 there, after the sync and the setup had run. The client side is read
# from every `devbox_gate <verb>` and `devbox_gate_spawn <verb>` call in
# client/libexec, plus `sync`, which the client reaches through rsync and
# devbox-gate names `rsync`. Since protocol 3 `lock` and `run` go through
# devbox_gate_spawn, and a list read from devbox_gate alone lost `run`.
verbs_of() {
  awk '/^case "\$verb" in$/ { on = 1; next } on && /^esac$/ { exit }
       on && /^  [a-z|-]+\)$/ { sub(/\)$/, ""); gsub(/^ +/, ""); n = split($0, v, "|"); for (i = 1; i <= n; i++) print v[i] }' "$1"
}
gate_verbs="$(verbs_of "$GATE" | sed 's/^rsync$/sync/' | sort -u)"
root_verbs="$(verbs_of "$ROOTV" | sort -u)"
client_verbs="$( { grep -hvE '^[[:space:]]*#' "$REPO"/client/libexec/* \
                     | grep -oE 'devbox_gate(_spawn)? [a-z][a-z-]+' | awk '{print $2}'
                   echo sync; } | sort -u)"
assert_ok "devbox-gate names at least the fourteen documented verbs and the probe" \
  test "$(printf '%s\n' "$gate_verbs" | grep -c .)" -ge 15
assert_eq "$gate_verbs" "$root_verbs" "devbox-gate and gate-root accept the same verbs"
assert_ok "the client list is read, so the next line cannot pass on an empty list" \
  test "$(printf '%s\n' "$client_verbs" | grep -cxE 'probe|run|setup')" -eq 3
missing="$(comm -23 <(printf '%s\n' "$client_verbs") <(printf '%s\n' "$root_verbs"))"
assert_eq "" "$missing" "every verb the client sends is a verb both host programs accept"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
