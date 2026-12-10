#!/bin/bash
# The incident: a gate that hangs holds its tokens forever, and every other
# project on the devbox starves.
#
# Three times in one day, a test fixture in one project's branch leaked a
# transaction. The backend sat "idle in transaction" holding a lock, a later
# TRUNCATE waited on that lock, and Postgres could not break the wait: the
# holder was not itself waiting on anything, so there was no cycle to detect.
# The gate blocked forever. A blocked gate keeps its pool grant, because
# devbox-pool's reaper tests `kill -0`, which is LIVENESS and not progress, and
# a process blocked on a socket read is very much alive. Every token in the pool
# went to gates that were never going to finish. On a laptop that wedges one
# developer. On a shared devbox it takes out every project, and that
# amplification is this repository's fault rather than the branch's.
#
# Two halves close it, and both are driven here.
#
#   devbox-pool  records each grant's IDENTITY and AGE in meta/<pid>, a SIBLING
#                of grants/, and reports on them. It reclaims nothing.
#   devbox-runner reconcile  examines five kinds of leak, REPORTS by default,
#                and reclaims only under an explicit flag.
#
# THE PROPERTY THIS FILE EXISTS TO HOLD is that the default changes nothing.
# Taking a grant back from a gate that is merely SLOW causes exactly the
# over-subscription the pool exists to prevent, which is worse than the leak
# being fixed. A scheduled timer runs the default form every quarter hour on a
# shared machine with nobody reading, so a future edit that makes the default
# destructive is the worst change anybody could make to this feature. The
# whole-tree comparison below is the assertion that stops it.
#
# Hermetic, and it has to be: the code under test reclaims tokens, deletes files
# under /run and terminates Postgres backends. Nothing here reaches ssh, docker,
# postgres or the network. A fake `docker` and a fake `psql` sit first on PATH
# and RECORD every argv, because half of what this file asserts is that a call
# did NOT happen, and only a recorder can tell "did not terminate a backend"
# from "was never asked to". Everything written lives under one mktemp -d.
#
# The two programs read absolute paths this file may not own, so each is driven
# as a COPY with those paths redirected into the fixture, and every redirection
# is ASSERTED. A source that renames a path would otherwise leave these cases
# driving a program with no fixture behind it: an empty /run/devbox-pool reads
# as "nothing to report", which is the silent green this repository exists to
# prevent.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
# The victims below are real processes. They are killed here rather than left
# to a reboot, and the kill runs before the tree goes, so a failure part way
# through this file does not leave a `sleep` loop behind.
cleanup() {
  local p
  for p in ${VICTIMS:-}; do kill -9 "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT
VICTIMS=""

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# Case-insensitive extended regex, for every assertion that ties a FACT to a
# report rather than to one spelling of a sentence. The report is prose written
# for a person, and pinning a whole sentence would fail a reword that changed
# nothing. `matches 'recycl'` still fails loudly if the fact disappears.
# A long report let grep -q close early and SIGPIPE made a matching assertion fail.
matches() { grep -qiE -- "$1" <<< "$2"; }

# ═══ the fixture ═════════════════════════════════════════════════════════════
#
# STATE is where /run goes. It is deliberately NOT called `run`: the assertions
# below prove no real /run path survives the redirection by grepping the copy
# for `/run/devbox-pool`, and a fixture path holding that substring would match
# its own redirection and report success over a program still reading the host.
STATE="$TMP/state"
POOL="$STATE/devbox-pool"
LOCKS="$STATE/devbox-locks"
# Named `procfs` for the same reason: `/proc/` must not be a substring of it.
PROC="$TMP/procfs"
CONFIG="$TMP/etc-config"
mkdir -p "$TMP/bin" "$POOL/grants" "$POOL/meta" "$POOL/queue" "$LOCKS" "$PROC"
: >"$POOL/lock"
: >"$CONFIG"

DOCKER_LOG="$TMP/docker.log"
PSQL_LOG="$TMP/psql.log"
SIGNALS="$TMP/signals.log"
: >"$DOCKER_LOG"; : >"$PSQL_LOG"; : >"$SIGNALS"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# It records every argv first, then answers the three questions a reconcile pass
# asks. The record is the evidence for the cases that assert a workspace process
# is REPORTED and never killed: a `docker kill`, `docker stop` or `docker rm`
# would be written into it.
#
# The answers come from FILES rather than from environment variables, because
# `docker ps -a` and `docker ps` must be able to disagree (a stopped workspace
# is in one list and not the other) and because `docker top` answers per
# container. A fixture that gave every container the same process table could
# not tell a workspace that is covered by a grant from one that is not.
#
# `exec devbox-postgres psql ...` is delegated to the psql fake rather than
# answered here, because devbox-runner reaches Postgres only through
# `docker exec`. Delegating means the psql recorder sees exactly the argv a real
# psql would have seen, including the SQL, which is what the pg_terminate_backend
# assertions read.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
show() { [ -r "$1" ] || return 0; cat "$1"; }
case "${1-}" in
  ps)
    # `-a` is every workspace; without it, only the running ones.
    for a in "$@"; do
      [ "$a" = "-a" ] && { show "$FAKE_DOCKER/all"; exit 0; }
    done
    show "$FAKE_DOCKER/running"; exit 0 ;;
  top) show "$FAKE_DOCKER/top/${2-}"; exit 0 ;;
  # `inspect -f '{{.Id}}' <name>`, the question --reclaim-idle asks to find a
  # workspace's cgroup. A name with no id file is a container docker does not
  # know, and it answers the way docker does: an error.
  inspect)
    [ -r "$FAKE_DOCKER/id/${!#}" ] || exit 1
    cat "$FAKE_DOCKER/id/${!#}"; exit 0 ;;
  exec)
    shift
    # Walk the flags off, so the container name is found wherever it sits.
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -i|-t|-it|-ti|--interactive|--tty) shift ;;
        -u|--user|-e|--env|-w|--workdir|--env-file) shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    shift || true   # the container name
    case "${1-}" in
      psql) shift; exec psql "$@" ;;
    esac
    exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
FAKE_DOCKER="$TMP/docker"
mkdir -p "$FAKE_DOCKER/top" "$FAKE_DOCKER/id"

# ── the fake psql ────────────────────────────────────────────────────────────
#
# It records the argv AND the SQL, then answers by the COLUMNS it was asked for
# rather than by a row shape written here. A fixture row in a fixed order would
# stop being an answer the day the query selected its columns in a different
# order, and this file would then assert a report built from fields it had
# silently misaligned. Reading the select list means the fake answers whatever
# the real query asks, and the report assertions below stay about the report.
#
# pg_terminate_backend is answered but never acted on, and the call lands in the
# log. That log is the whole flag matrix: `reconcile` and `reconcile --reclaim`
# must leave it without one, and only `--reclaim-db` may put one there.
cat >"$TMP/bin/psql" <<'STUB'
#!/bin/bash
printf 'ARGV %s\n' "$*" >>"$PSQL_LOG"

sql=""
zero=0
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    # `-c` and any cluster ending in it, because psql takes both spellings and
    # devbox-runner uses both: `-c "$sql"` for the scan and `-tAc "$sql"` for
    # the terminate. A parser that read only the first would see the destructive
    # statement as no statement at all.
    -c|--command|-[a-zA-Z]*c) i=$((i + 1)); sql="$sql ${args[$i]-}" ;;
    # psql_admin_stdin pipes finished SQL into `-f -`, so the query is on stdin.
    -f) i=$((i + 1)); [ "${args[$i]-}" = "-" ] && sql="$sql $(cat)" ;;
    -0) zero=1 ;;
  esac
  i=$((i + 1))
done
printf 'SQL %s\n' "$sql" >>"$PSQL_LOG"

low="$(printf '%s' "$sql" | tr 'A-Z' 'a-z')"
case "$low" in
  *pg_terminate_backend*) printf 't\n'; exit 0 ;;
esac
[ "${FAKE_IDLE-0}" = "1" ] || exit 0
case "$low" in
  *pg_stat_activity*|*pg_locks*|*pg_blocking_pids*) ;;
  *) exit 0 ;;
esac

# The select list is found with the parentheses counted, because the real query
# carries a SUBQUERY: `(select string_agg(...) from pg_stat_activity b where
# ...)` is one column, and a cut at the first ` from ` would end the select list
# in the middle of it and drop every column after. This walks from the first
# `select ` to the first ` from ` AT DEPTH ZERO.
one="$(printf '%s' "$sql" | tr '\n\t' '  ')"

row="$(SQL="$one" PID="${FAKE_IDLE_PID-}" ROLE="${FAKE_IDLE_ROLE-}" \
       AGE="${FAKE_IDLE_AGE-}" QUERY="${FAKE_IDLE_QUERY-}" \
       BLOCKER="${FAKE_IDLE_BLOCKED-}" DB="${FAKE_IDLE_DB-}" \
  awk 'BEGIN {
    s = ENVIRON["SQL"]; ls = tolower(s)
    i = index(ls, "select ")
    if (i == 0) exit
    start = i + 7
    depth = 0; endpos = 0
    for (p = start; p <= length(s); p++) {
      ch = substr(s, p, 1)
      if (ch == "(") depth++
      else if (ch == ")") depth--
      if (depth == 0 && tolower(substr(s, p, 6)) == " from ") { endpos = p - 1; break }
    }
    if (endpos == 0) endpos = length(s)
    sel = substr(s, start, endpos - start + 1)

    depth = 0; cur = ""; n = 0
    # Split on commas at paren depth 0, so a function call or a subquery in the
    # select list stays one column.
    for (i = 1; i <= length(sel); i++) {
      ch = substr(sel, i, 1)
      if (ch == "(") depth++
      else if (ch == ")") depth--
      if (ch == "," && depth == 0) { cols[++n] = cur; cur = "" }
      else cur = cur ch
    }
    if (cur ~ /[^ ]/) cols[++n] = cur
    out = ""
    for (i = 1; i <= n; i++) {
      c = tolower(cols[i])
      # Order matters: pg_blocking_pids holds "pid", and state_change holds
      # "state", so the more specific test runs first.
      if (c ~ /blocking|blocked|blocker|waiting/) v = ENVIRON["BLOCKER"]
      else if (c ~ /epoch|age|second|duration|xact_start|query_start|state_change/) v = ENVIRON["AGE"]
      else if (c ~ /usename|rolname|role|user/) v = ENVIRON["ROLE"]
      else if (c ~ /datname|database|dbname/) v = ENVIRON["DB"]
      else if (c ~ /state/) v = "idle in transaction"
      else if (c ~ /query/) v = ENVIRON["QUERY"]
      else if (c ~ /pid/) v = ENVIRON["PID"]
      else v = "?"
      out = out (i > 1 ? "|" : "") v
    }
    printf "%s", out
  }')"
printf '%s' "$row"
if [ "$zero" -eq 1 ]; then printf '\000'; else printf '\n'; fi
STUB
chmod +x "$TMP/bin/psql"

# ── real processes, because liveness is the thing under test ─────────────────
#
# `kill -0` and /proc are what both programs read, so a fixture of invented PID
# numbers would prove nothing about either. Each victim traps the signals a
# reclaim might send and RECORDS them, which is how "no process was signalled"
# is asserted rather than assumed. SIGKILL cannot be trapped, so the cases also
# assert the victim is still alive: a killed victim shows up as both an empty
# log and a dead PID, and the pair catches either ending.
cat >"$TMP/victim.sh" <<'VICTIM'
#!/bin/bash
log="$1"; ready="$2"; fifo="$3"
trap 'printf "TERM %s\n" "$$" >>"$log"' TERM
trap 'printf "INT %s\n"  "$$" >>"$log"' INT
trap 'printf "HUP %s\n"  "$$" >>"$log"' HUP
trap 'printf "USR1 %s\n" "$$" >>"$log"' USR1
# A fifo opened for BOTH reading and writing, then read from. It blocks forever,
# because this process is its own writer and no data ever arrives, and it forks
# NOTHING: a `sleep` in the background would be a child this process cannot take
# with it when the suite SIGKILLs it, and a file that spawns dozens of victims
# would leave dozens of sleeps behind on the machine that ran the tests.
# A signal interrupts the read, the trap runs, and the loop goes back to waiting.
exec 9<>"$fifo"
: >"$ready"
while :; do read -r -u 9 || true; done
VICTIM

# The PID lands in a global rather than on stdout. A `$(spawn_victim)` would run
# the whole function in a subshell, and the VICTIMS list the EXIT trap kills
# would be written there and thrown away, leaving a `sleep` loop per case behind
# on the machine that ran the suite.
VICTIM_PID=""
VICTIM_N=0
spawn_victim() {
  VICTIM_N=$((VICTIM_N + 1))
  local ready="$TMP/ready.$VICTIM_N" fifo="$TMP/fifo.$VICTIM_N"
  rm -f "$fifo"; mkfifo "$fifo"
  # stdout and stderr go nowhere. run-tests.sh reads each file through a command
  # substitution, which waits for EOF on that pipe, so a background process that
  # inherited it would hold the whole suite open until this file's EXIT trap
  # killed it.
  bash "$TMP/victim.sh" "$SIGNALS" "$ready" "$fifo" >/dev/null 2>&1 &
  VICTIM_PID=$!
  VICTIMS="$VICTIMS $VICTIM_PID"
  # Dropped from the jobs table, so the shell does not print "Killed" into this
  # file's output when a fixture is rebuilt. The PID is still a real PID and
  # `kill` still reaches it; only the shell's own bookkeeping goes.
  disown "$VICTIM_PID" 2>/dev/null
  # Wait for the traps to be installed. A victim signalled before its trap is in
  # place dies on the default action, and this file would then read a real signal
  # as a clean run.
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -e "$ready" ] && break
    sleep 0.1
  done
  rm -f "$ready"
}

# A background process holding a worktree lock, the way the client holds it: it
# takes /run/devbox-locks/<slug>.lock before it syncs and keeps it for the whole
# run, DSN write included. Two of the file checks spare a file because this lock
# is held, and neither can be driven without really holding one.
#
# A separate process rather than an fd in this shell, so no inherited descriptor
# decides the answer. It is registered as a victim, so the EXIT trap releases it.
hold_lock() {
  VICTIM_N=$((VICTIM_N + 1))
  local f="$1" ready="$TMP/held.$VICTIM_N" fifo="$TMP/heldfifo.$VICTIM_N"
  rm -f "$fifo"; mkfifo "$fifo"
  # The lock is taken with a plain redirect and `flock -n 9`, not with
  # `flock <file> -c <cmd>`: that form FORKS, so $! names the parent and killing
  # it leaves the command it started behind holding nothing. Here the one
  # background process opens the file, locks it, and then blocks on a fifo it
  # writes to itself, so its pid is the lock holder and killing that pid closes
  # the descriptor and releases the lock.
  bash -c 'exec 9>"$1"; flock -n 9 || exit 1; exec 8<>"$3"; : >"$2"; read -r -u 8' \
    _ "$f" "$ready" "$fifo" >/dev/null 2>&1 &
  LOCK_HOLDER=$!
  VICTIMS="$VICTIMS $LOCK_HOLDER"
  disown "$LOCK_HOLDER" 2>/dev/null
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -e "$ready" ] && break
    sleep 0.1
  done
  rm -f "$ready"
}

kill_victims() {
  local p
  for p in $VICTIMS; do kill -9 "$p" 2>/dev/null; done
  VICTIMS=""
}

# Field 22 of /proc/<pid>/stat, by a DIFFERENT route than devbox-pool's. The
# pool cuts the line at the last ')' because a process may put spaces and
# parentheses inside its comm; every process this file makes is `bash` or
# `sleep`, whose comm holds neither, so plain column 22 is the same field
# derived independently rather than a second copy of the code under test.
proc_starttime() { awk '{print $22}' "/proc/$1/stat"; }

# The fake /proc the runner copy reads. It is a real mirror, not an invention:
# the identity test compares a recorded start time against what /proc says now,
# and a made-up field 22 would make every live grant look recycled.
mirror_proc() {
  mkdir -p "$PROC/$1"
  # Removed first, then copied, then made writable. A /proc file is mode 0444,
  # and `cp` carries that mode across, so a second mirror of the same pid (or a
  # cmdline written over it below) would fail on permissions rather than on
  # anything this file is testing.
  rm -f "$PROC/$1/stat" "$PROC/$1/cmdline"
  cp "/proc/$1/stat" "$PROC/$1/stat" 2>/dev/null
  cp "/proc/$1/cmdline" "$PROC/$1/cmdline" 2>/dev/null
  chmod u+w "$PROC/$1/stat" "$PROC/$1/cmdline" 2>/dev/null
  return 0
}

# The same mirror with field 22 rewritten, so the fixture /proc says something
# the host's real /proc does not. It is what makes the /proc redirection
# LOAD-BEARING rather than decorative: a grant recorded against this value reads
# as healthy to a program that reads the fixture and as recycled to one that
# went to the host, and the two verdicts are told apart below.
#
# The line is rebuilt around the LAST ')' for the reason devbox-pool's own
# reader gives: field 2 is the executable name in parentheses, so counting
# columns from the start of the line finds the wrong field.
mirror_proc_start() {
  local pid="$1" want="$2" line head rest
  line="$(cat "/proc/$pid/stat")" || return 1
  head="${line%)*}"
  rest="${line##*)}"
  local -a f
  read -r -a f <<<"$rest"
  f[19]="$want"
  mkdir -p "$PROC/$pid"
  rm -f "$PROC/$pid/stat"
  printf '%s) %s\n' "$head" "${f[*]}" >"$PROC/$pid/stat"
}

# The mirror with field 4, the parent pid, rewritten. A holder whose ssh session
# ended is reparented to pid 1, and a fixture victim's real parent is this shell.
mirror_proc_parent() {
  local pid="$1" want="$2" line head rest
  line="$(cat "$PROC/$pid/stat")" || return 1
  head="${line%)*}"
  rest="${line##*)}"
  local -a f
  read -r -a f <<<"$rest"
  f[1]="$want"
  printf '%s) %s\n' "$head" "${f[*]}" >"$PROC/$pid/stat"
}

# A mirrored /proc entry whose cmdline this file chooses. Two checks read an
# argv rather than a pid: a grant is tied to its workspace by the `ws-<slug>`
# argument its `docker exec` carries, and a DSN file is called live because its
# PATH is an argument of a running process. Both are argv facts, so both need a
# fixture that can write one. The separator is NUL, the way /proc writes it.
mirror_cmdline() {
  local pid="$1"; shift
  mkdir -p "$PROC/$pid"
  local a
  rm -f "$PROC/$pid/cmdline"
  : >"$PROC/$pid/cmdline"
  for a in "$@"; do printf '%s\000' "$a" >>"$PROC/$pid/cmdline"; done
}

# Backdate a file. Both file checks refuse to act on a file younger than the
# grant cap, because there is a window of seconds between the client writing a
# DSN file and the `docker exec --env-file` that names it, and a reconcile
# firing inside that window would delete a live run's password file.
age_file() { touch -d "@$(( $(date +%s) - $2 ))" "$1"; }

# A PID that is really gone, and really absent from the fake /proc, so a reader
# that tests liveness with `kill -0` and one that tests it with /proc reach the
# same verdict about it.
dead_pid() {
  local p
  ( exit 0 ) &
  p=$!
  wait "$p" 2>/dev/null
  rm -rf "${PROC:?}/$p"
  printf '%s' "$p"
}

# ═══ devbox-pool: contract A, the meta file ══════════════════════════════════
#
# The grant file format does not change and pool_held's contract does not
# change, which is why this needs no protocol bump. Both halves of that are
# asserted below.
#
# The pool is driven from a fake tree so it resolves THIS checkout's library
# rather than a /usr/local/lib/devbox one a laptop might have. /proc is NOT
# redirected for the pool: it records its OWN start time, and a fake /proc would
# make it record a number for a process that does not exist there.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
cp "$REPO/server/bin/devbox-pool" "$FAKE/server/bin/devbox-pool"
POOL_BIN="$FAKE/server/bin/devbox-pool"

# The redirection, asserted. DEVBOX_POOL_DIR is the one hook that puts every
# piece of pool state inside the fixture, so a source that stopped reading it
# would run these cases against the host's real /run/devbox-pool.
assert_ok "devbox-pool still takes its state directory from DEVBOX_POOL_DIR" \
  grep -q 'DEVBOX_POOL_DIR' "$POOL_BIN"
assert_ok "and it reads the process start time out of /proc, which is what defeats PID reuse" \
  grep -qE '/proc/[^ "]*/stat' "$POOL_BIN"

# POOL_ENV is how a case adds one setting for one call. A variable assignment
# written in front of `pool` would reach the function and not the `env` inside
# it, which reads as the setting having no effect.
POOL_ENV=()
pool() { env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" \
  DEVBOX_TOTAL_TOKENS=40 DEVBOX_MAX_JOBS=3 "${POOL_ENV[@]}" bash "$POOL_BIN" "$@"; }

pool_reset() {
  rm -rf "${POOL:?}"
  mkdir -p "$POOL/grants" "$POOL/meta" "$POOL/queue"
  : >"$POOL/lock"
}

# ── the meta file is written beside the grant, and goes with it ──────────────
#
# Read from INSIDE the run, because cmd_release removes both files the moment
# the wrapped command returns: a check made afterwards can only ever see the
# cleanup.
cat >"$TMP/probe.sh" <<'PROBE'
#!/bin/bash
# Runs as the child of the devbox-pool process that holds the grant, so $PPID is
# the PID the grant is keyed by.
dir="$1"; out="$2"
{
  printf 'grants %s\n' "$(ls -A "$dir/grants" | tr '\n' ' ')"
  printf 'meta %s\n'   "$(ls -A "$dir/meta" 2>/dev/null | tr '\n' ' ')"
  printf 'line %s\n'   "$(cat "$dir/meta/$PPID" 2>/dev/null)"
  printf 'stat22 %s\n' "$(awk '{print $22}' "/proc/$PPID/stat")"
  printf 'pid %s\n'    "$PPID"
  printf 'tokens %s\n' "$DEVBOX_TOKENS"
} >"$out"
PROBE

pool_reset
pool run 4 1 -- bash "$TMP/probe.sh" "$POOL" "$TMP/probe.out" >/dev/null 2>&1
probe="$(cat "$TMP/probe.out" 2>/dev/null)"
field() { printf '%s\n' "$probe" | sed -n "s/^$1 //p"; }
grant_pid="$(field pid)"

meta_line="$(field line)"
assert_ok "the run reached the probe at all" test -n "$grant_pid"
assert_ok "and the meta file it read was not empty" test -n "$meta_line"
assert_eq "$grant_pid " "$(field grants)" \
  "grants/ holds ONLY that per-pid grant file: a bookkeeping file parked there would be summed as somebody's tokens"
assert_eq "$grant_pid " "$(field meta)" \
  "the meta file is written beside the grant, in meta/, a sibling of grants/"
# Split with `read`, not `${meta_line% *}` / `${meta_line##* }`. devbox-pool
# now writes a THIRD field here, the grant's label, empty on this unlabelled
# run, and an empty field still ends the line in a trailing space. Suffix
# stripping read that space as a field boundary: `% *` stopped at the space
# right before it and left the epoch attached to the start time, and `##* }`
# consumed everything through that same space and returned nothing at all. A
# meta file that was written correctly then failed both assertions below.
read -r meta_st meta_epoch _ <<<"$meta_line"
assert_eq "$(field stat22)" "$meta_st" \
  "the first field is field 22 of /proc/<pid>/stat, the start time that defeats PID reuse"
assert_ok "the second field is the grant epoch, a plausible now" \
  test "$meta_epoch" -ge "$(($(date +%s) - 120))"
assert_eq "4" "$(field tokens)" "and the grant itself still holds one integer, unchanged"

assert_ok "the grant file goes when the run ends" test ! -e "$POOL/grants/$grant_pid"
assert_ok "and its meta file goes with it, so no reader reports a job that ended cleanly" \
  test ! -e "$POOL/meta/$grant_pid"

# ── an orphaned meta file is cleaned by _reap ────────────────────────────────
pool_reset
orphan="$(dead_pid)"
printf '12345 %s\n' "$(date +%s)" >"$POOL/meta/$orphan"
pool status >/dev/null 2>&1
assert_ok "a meta file whose grant is gone is reaped, so it cannot make a released job look held" \
  test ! -e "$POOL/meta/$orphan"

# ── pool_held sums ONLY the grant files ──────────────────────────────────────
#
# The specific regression contract A exists to prevent. meta/ is a SIBLING of
# grants/ because pool_held sums every file under grants/, so a meta file parked
# there would be counted as somebody's tokens and the pool would under-allocate
# for the rest of its life. Adding one must not move the total by a single token.
pool_reset
spawn_victim; holder="$VICTIM_PID"
mirror_proc "$holder"
printf '8\n' >"$POOL/grants/$holder"
held_before="$(pool status 2>/dev/null | head -1)"
printf '%s %s\n' "$(proc_starttime "$holder")" "$(date +%s)" >"$POOL/meta/$holder"
held_after="$(pool status 2>/dev/null | head -1)"
assert_eq "8/40 1/3" "$held_before" "a grant of 8 reads as 8 held on one job"
assert_eq "$held_before" "$held_after" \
  "and adding its meta file does not move the held total by one token"

# ── the pool reports the age, and never acts on it ───────────────────────────
pool_reset
spawn_victim; stuck="$VICTIM_PID"
mirror_proc "$stuck"
printf '24\n' >"$POOL/grants/$stuck"
printf '%s %s\n' "$(proc_starttime "$stuck")" "$(($(date +%s) - 7200))" >"$POOL/meta/$stuck"
st_out="$(pool status 2>/dev/null)"
assert_ok "status names the pid holding a two-hour-old grant" contains "$stuck" "$st_out"
assert_ok "and marks it past DEVBOX_MAX_GRANT_SECONDS" matches 'stale' "$st_out"
assert_ok "and the grant is still there, because the pool reports and never reclaims" \
  test -e "$POOL/grants/$stuck"
POOL_ENV=(DEVBOX_MAX_GRANT_SECONDS=99999)
st_out="$(pool status 2>/dev/null)"
POOL_ENV=()
assert_fail "the same grant under a higher cap is not called stale, so the cap is really read" \
  matches 'stale' "$st_out"

rm -f "$POOL/meta/$stuck"
st_out="$(pool status 2>/dev/null)"
assert_ok "a grant with no meta file reads as age unknown, never as age 0" \
  matches 'unknown' "$st_out"
assert_fail "and an unknown age is never called stale, because it cannot be judged" \
  matches 'stale' "$st_out"

# ═══ devbox-runner reconcile: contracts B and C ══════════════════════════════
#
# The copy exists because five absolute paths in this program belong to a
# provisioned host and none of them may be touched by a test: /etc/devbox/config,
# which a laptop that has one would otherwise feed into every case; /run/devbox-pool,
# which holds the real grants; /run/devbox-locks and /run/devbox-dsn-*, which
# hold real run state; and /proc, where the identity test reads.
#
# Every redirection is ASSERTED, in both directions: the fixture path is present
# AND no real one survives. A renamed path then fails loudly here instead of
# leaving the cases below running against an empty fixture and calling it clean.
mkdir -p "$FAKE/server/bin"
sed -e "s#/etc/devbox/config#$CONFIG#g" \
    -e "s#/run/devbox-pool#$POOL#g" \
    -e "s#/run/devbox-locks#$LOCKS#g" \
    -e "s#/run/devbox-dsn#$STATE/devbox-dsn#g" \
    -e "s#/proc\\b#$PROC#g" \
    -e "s#/sys/fs/cgroup#$TMP/cgroup#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"

assert_ok "the copy under test reads the fixture pool directory, not the host's" \
  grep -q "$POOL" "$RUNNER"
assert_fail "and no real /run/devbox-pool read survives in it" \
  grep -q '/run/devbox-pool' "$RUNNER"
assert_ok "it reads the fixture lock directory" grep -q "$LOCKS" "$RUNNER"
assert_ok "it reads the fixture DSN files" grep -q "$STATE/devbox-dsn" "$RUNNER"
assert_fail "and no real /run/devbox-dsn path survives in it" \
  grep -q '/run/devbox-dsn' "$RUNNER"
assert_ok "it reads the fixture /proc, which is where the PID identity test looks" \
  grep -q "$PROC/" "$RUNNER"
assert_fail "and no real /proc read survives in it" grep -q '/proc/' "$RUNNER"
# A substring grep can be satisfied by a path that merely starts the same way,
# so the redirection is proved AGAIN, by behaviour, further down: a grant
# recorded against a start time only the fixture /proc carries reads as healthy,
# a DSN file only the fixture holds is reported by name, and a lock file only
# the fixture holds is reported by name. Each of those fails if the copy under
# test went to the host's path instead.
assert_ok "it reads the fixture config file, not the host's" grep -q "$CONFIG" "$RUNNER"

# ── running it ───────────────────────────────────────────────────────────────
#
# stdout and stderr together, because a report is prose for a person and this
# file asserts what it SAYS, not which stream it said it on. The status is kept
# beside it, because "found something" is an exit code as well as a sentence.
OUT=""
RC=0
FAKE_IDLE=0
FAKE_IDLE_PID=""
FAKE_IDLE_ROLE=""
FAKE_IDLE_AGE=""
FAKE_IDLE_QUERY=""
FAKE_IDLE_BLOCKED=""
FAKE_IDLE_DB=""
MAX_GRANT=""
IDLE_SAMPLE=1

reconcile() {
  local -a envv=(PATH="$TMP/bin:$PATH"
    DOCKER_LOG="$DOCKER_LOG" PSQL_LOG="$PSQL_LOG"
    DEVBOX_POOL_DIR="$POOL" FAKE_DOCKER="$FAKE_DOCKER"
    FAKE_IDLE="$FAKE_IDLE" FAKE_IDLE_PID="$FAKE_IDLE_PID"
    FAKE_IDLE_ROLE="$FAKE_IDLE_ROLE" FAKE_IDLE_AGE="$FAKE_IDLE_AGE"
    FAKE_IDLE_QUERY="$FAKE_IDLE_QUERY" FAKE_IDLE_BLOCKED="$FAKE_IDLE_BLOCKED"
    FAKE_IDLE_DB="$FAKE_IDLE_DB" DEVBOX_IDLE_SAMPLE_SECONDS="$IDLE_SAMPLE"
    DEVBOX_KILL_GRACE_SECONDS=1)
  # The cap reaches devbox-runner through /etc/devbox/config on a real host and
  # through the environment here, and the fixture writes BOTH, so a case that
  # sets it proves the value is read whichever of the two the source prefers.
  : >"$CONFIG"
  if [ -n "$MAX_GRANT" ]; then
    envv+=(DEVBOX_MAX_GRANT_SECONDS="$MAX_GRANT")
    printf 'DEVBOX_MAX_GRANT_SECONDS=%s\n' "$MAX_GRANT" >"$CONFIG"
  fi
  : >"$DOCKER_LOG"; : >"$PSQL_LOG"; : >"$SIGNALS"
  RC=0
  OUT="$(env "${envv[@]}" bash "$RUNNER" reconcile "$@" 2>&1)" || RC=$?
  return 0
}

# Every file under the fixture /run, by path and by content. mtimes are left out
# on purpose: a pass that reads a lock file touches its atime and that is not a
# change to the state. A file removed, added or rewritten moves this string.
snapshot() {
  { find "$STATE" | LC_ALL=C sort
    find "$STATE" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  } 2>/dev/null
}

docker_log()  { cat "$DOCKER_LOG"; }
psql_log()    { cat "$PSQL_LOG"; }
signals()     { cat "$SIGNALS"; }
# Any docker verb that would end a workspace process or the container it runs
# in. Reconcile may look at a ws-* container; it may never act on one.
destructive_docker() { matches '(^| )(kill|stop|rm|restart|pause) ' "$(docker_log)"; }

# ── a clean fixture ──────────────────────────────────────────────────────────
#
# A devbox with no workspaces, no grants, no run files and a Postgres holding no
# leaked transaction. Every check runs and finds nothing.
kill_victims
pool_reset
rm -rf "${PROC:?}"; mkdir -p "$PROC"
rm -f "$STATE"/devbox-dsn-*.env "$LOCKS"/*.lock
: >"$FAKE_DOCKER/all"; : >"$FAKE_DOCKER/running"
rm -f "$FAKE_DOCKER"/top/*
FAKE_IDLE=0
reconcile
assert_eq "0" "$RC" "a devbox with nothing wrong exits 0, so a timer stays green"
assert_fail "and a clean pass never terminates a backend" \
  matches 'pg_terminate_backend' "$(psql_log)"

# ── the fixture that has one of everything ───────────────────────────────────
#
# Rebuilt per case, because a reclaim case consumes it. Every item of contract B
# is in it, and so is a healthy neighbour for each: a stuck grant beside a slow
# one, orphaned work beside work a grant accounts for, a dead run file beside a
# live one. Reporting the first group is half the job; leaving the second group
# alone is the other half, and only a fixture holding both can tell them apart.
#
# The workspaces this fixture's devbox carries. Each is a real slug shape,
# because assert_slug and devbox_pg_ident are both applied to them.
#
#   STUCK   running, its work covered by a grant that names it   -> not orphaned
#   ORPHAN  running work that no grant accounts for              -> orphaned
#   QUIET   running, and nothing in it but the image's furniture -> not orphaned
SLUG_STUCK="laptop-app-main-a1b2c3"
SLUG_ORPHAN="laptop-worker-fix-9f8e7d"
SLUG_QUIET="laptop-web-main-5c4d3e"
# A worktree whose run is STARTING: its client holds the lock and has just
# written its DSN file, and no process on this devbox carries that path yet.
SLUG_STARTING="laptop-api-main-7a6b5c"
# The role a workspace Postgres gives ws-<SLUG_STUCK>, spelled the way
# devbox_pg_ident spells it: dashes become underscores. reconcile resolves it
# FORWARD, by identing each container it can see, so a report that names the
# workspace proves the role was tied back to a checkout.
ROLE_STUCK="ws_laptop_app_main_a1b2c3"
IDLE_QUERY="BEGIN; TRUNCATE TABLE items RESTART IDENTITY CASCADE"

# What `docker top -eo pid,etime,args` prints for a workspace with a gate in it:
# the image's own furniture, which every healthy workspace runs, and one real
# worker. Only the worker is work.
TOP_WORKING="PID                 ELAPSED             COMMAND
1                   04:12:55            bash -c trap 'exit 0' TERM; sleep infinity
7                   04:12:55            sleep infinity
41                  04:12:55            socat TCP-LISTEN:5435,fork,reuseaddr TCP:127.0.0.1:5432
90001               00:41:07            /usr/bin/python3 -m pytest -n 8"
# The same workspace with no gate in it. A reconcile that counted the furniture
# as work would report every idle workspace on the box as orphaned every quarter
# hour, and a report that cries wolf is not read.
TOP_QUIET="PID                 ELAPSED             COMMAND
1                   04:12:55            bash -c trap 'exit 0' TERM; sleep infinity
7                   04:12:55            sleep infinity
41                  04:12:55            socat TCP-LISTEN:5435,fork,reuseaddr TCP:127.0.0.1:5432"

build_fixture() {
  kill_victims
  pool_reset
  rm -rf "${PROC:?}"; mkdir -p "$PROC"
  rm -f "$STATE"/devbox-dsn-*.env "$LOCKS"/*.lock

  # 1. a grant past the cap, held by a process that is alive and stuck.
  spawn_victim; P_STUCK="$VICTIM_PID"; mirror_proc "$P_STUCK"
  printf '24\n' >"$POOL/grants/$P_STUCK"
  printf '%s %s\n' "$(proc_starttime "$P_STUCK")" "$(($(date +%s) - 7200))" \
    >"$POOL/meta/$P_STUCK"

  # 2. a grant whose recorded start time is not the one /proc reports now: the
  #    PID was recycled under it. The PID is LIVE, so `kill -0` says nothing is
  #    wrong, which is the whole reason the start time is recorded.
  spawn_victim; P_REUSE="$VICTIM_PID"; mirror_proc "$P_REUSE"
  printf '8\n' >"$POOL/grants/$P_REUSE"
  printf '1 %s\n' "$(($(date +%s) - 300))" >"$POOL/meta/$P_REUSE"

  # 3. a healthy grant well inside the cap. A slow gate is not a leak, and this
  #    is the grant every reclaim case must leave exactly where it found it.
  spawn_victim; P_SLOW="$VICTIM_PID"; mirror_proc "$P_SLOW"
  printf '8\n' >"$POOL/grants/$P_SLOW"
  printf '%s %s\n' "$(proc_starttime "$P_SLOW")" "$(($(date +%s) - 600))" \
    >"$POOL/meta/$P_SLOW"

  # 4. a grant from before meta/ existed. Its age is UNKNOWN, and an unknown age
  #    is never reclaimed on: reclaiming it would take tokens from a gate this
  #    code cannot date.
  spawn_victim; P_OLD="$VICTIM_PID"; mirror_proc "$P_OLD"
  printf '4\n' >"$POOL/grants/$P_OLD"
  rm -f "$POOL/meta/$P_OLD"

  # 5. a live grant whose recorded start time matches the /proc THIS fixture
  #    provides and matches no other. It is healthy, and it is the case that
  #    makes the /proc redirection load-bearing: a reader that went to the
  #    host's real /proc would find a different field 22 and report a perfectly
  #    good grant as recycled.
  spawn_victim; P_MIRROR="$VICTIM_PID"
  mirror_proc_start "$P_MIRROR" 424242
  printf '8\n' >"$POOL/grants/$P_MIRROR"
  printf '424242 %s\n' "$(($(date +%s) - 60))" >"$POOL/meta/$P_MIRROR"

  # 6. a healthy grant that NAMES its workspace, the way a real gate does: the
  #    `docker exec` devbox-pool wraps carries `ws-<slug>` in its argv. It is
  #    what makes ws-$SLUG_STUCK an accounted-for workspace below.
  spawn_victim; P_GRANTED="$VICTIM_PID"; mirror_proc "$P_GRANTED"
  mirror_cmdline "$P_GRANTED" docker exec --workdir /w "ws-$SLUG_STUCK" \
    bash -lc 'make verify'
  printf '8\n' >"$POOL/grants/$P_GRANTED"
  printf '%s %s\n' "$(proc_starttime "$P_GRANTED")" "$(($(date +%s) - 120))" \
    >"$POOL/meta/$P_GRANTED"

  # 7. three DSN files, each holding a workspace Postgres PASSWORD, and each
  #    judged by a rule that can only SPARE it.
  #
  #    The pid in the NAME decides nothing, and cannot: the client builds
  #    /run/devbox-dsn-<slug>-$$-<random>.env on the LAPTOP and creates the file
  #    here over ssh, so that number names no process on this devbox. What is
  #    true here is that a live run carries the PATH in an argv for its whole
  #    length, and that a run too young to have done so yet still holds its
  #    worktree lock. The fixture gives the starting run BOTH, because it really
  #    has both, and this file asserts that it is spared rather than which of
  #    the two spared it.
  DSN_STALE="$STATE/devbox-dsn-$SLUG_ORPHAN-31337-4711.env"
  DSN_INUSE="$STATE/devbox-dsn-$SLUG_STUCK-31338-4712.env"
  DSN_STARTING="$STATE/devbox-dsn-$SLUG_STARTING-31339-4713.env"
  local d
  for d in "$DSN_STALE" "$DSN_INUSE" "$DSN_STARTING"; do
    printf 'DATABASE_URL=postgres://%s:hunter2@127.0.0.1:5435/%s\n' \
      "$ROLE_STUCK" "$ROLE_STUCK" >"$d"
    chmod 600 "$d"
  done
  # Both old, so age spares neither: each survives, or does not, for the one
  # reason its case is about. The starting run's file is left at age 0, which is
  # what a run that is starting really looks like.
  age_file "$DSN_STALE" 7200
  age_file "$DSN_INUSE" 7200
  # A live gate carrying the second path in its argv, which is what is true on
  # this host for the whole of a real run.
  spawn_victim; P_DSNUSER="$VICTIM_PID"
  mirror_cmdline "$P_DSNUSER" docker exec --env-file "$DSN_INUSE" \
    "ws-$SLUG_STUCK" bash -lc 'make verify'

  # 8. four lock files, one per rule that decides a lock. A lock is dead once
  #    its workspace is gone, which is the test devbox gc already applies.
  LOCK_STALE="$LOCKS/laptop-gone-branch-000000.lock"
  LOCK_LIVE="$LOCKS/$SLUG_ORPHAN.lock"
  LOCK_YOUNG="$LOCKS/laptop-also-gone-111111.lock"
  LOCK_HELD="$LOCKS/$SLUG_STARTING.lock"
  : >"$LOCK_STALE"; : >"$LOCK_LIVE"; : >"$LOCK_YOUNG"; : >"$LOCK_HELD"
  age_file "$LOCK_STALE" 7200
  age_file "$LOCK_LIVE" 7200
  # Held after every lock file exists, because build_fixture removes and
  # recreates them and a holder started earlier would be holding an unlinked
  # file while the fixture's own lock sat free. Backdated AFTER it is held, and
  # that order is load-bearing: taking the lock opens the file with `>`, which
  # TRUNCATES it and resets the mtime to now, so a lock aged first would then be
  # spared by its age and this fixture would prove nothing about holding.
  hold_lock "$LOCK_HELD"
  age_file "$LOCK_HELD" 7200

  # 9. what docker says this host carries. ws-$SLUG_ORPHAN is the OTHER
  #    direction: a SIGKILLed `devbox-pool run` leaves the reaper correctly
  #    removing its grant while the docker exec it wrapped keeps burning CPU,
  #    and the pool then believes those cores are free.
  printf '%s\n' "ws-$SLUG_STUCK" "ws-$SLUG_ORPHAN" "ws-$SLUG_QUIET" \
    >"$FAKE_DOCKER/all"
  cp "$FAKE_DOCKER/all" "$FAKE_DOCKER/running"
  printf '%s\n' "$TOP_WORKING" >"$FAKE_DOCKER/top/ws-$SLUG_STUCK"
  printf '%s\n' "$TOP_WORKING" >"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
  printf '%s\n' "$TOP_QUIET"   >"$FAKE_DOCKER/top/ws-$SLUG_QUIET"

  # 10. a backend idle in transaction, holding the lock a gate is waiting on.
  FAKE_IDLE=1
  FAKE_IDLE_PID=40100
  FAKE_IDLE_ROLE="$ROLE_STUCK"
  FAKE_IDLE_AGE=5400
  FAKE_IDLE_QUERY="$IDLE_QUERY"
  FAKE_IDLE_BLOCKED="40200 (ws_laptop_app_main_a1b2c3)"
  FAKE_IDLE_DB="$ROLE_STUCK"
}

# ── THE DEFAULT IS SAFE ──────────────────────────────────────────────────────
#
# The assertion that stops a future edit making a scheduled job destructive.
build_fixture
before="$(snapshot)"
reconcile
after="$(snapshot)"
assert_fail "a devbox with something wrong in every check does not exit 0: the timer's failure is the signal" \
  test "$RC" -eq 0
assert_eq "$before" "$after" \
  "and with no flag the default changes NOTHING: not one file under the fixture /run was removed, added or rewritten"
assert_eq "" "$(signals)" "no process was signalled"
assert_ok "the stuck holder is still alive" kill -0 "$P_STUCK"
assert_ok "the recycled-PID holder is still alive" kill -0 "$P_REUSE"
assert_fail "no backend was terminated" matches 'pg_terminate_backend' "$(psql_log)"
assert_fail "and no docker verb that would end a workspace was run" destructive_docker

# ── GRANTS ───────────────────────────────────────────────────────────────────
assert_ok "the over-cap grant is reported by pid" contains "$P_STUCK" "$OUT"
assert_ok "with the tokens it is holding, so a reader sees the size of the leak" \
  matches '(^|[^0-9])24([^0-9]|$)' "$OUT"
assert_ok "and an age past DEVBOX_MAX_GRANT_SECONDS" \
  matches '7[0-9]{3}|2 ?h|hour|stale|past the cap|too old' "$OUT"

assert_ok "the recycled PID is reported as an identity failure, not as an age" \
  matches 'recycl|start time|identity|reuse' "$OUT"
assert_ok "and it names the pid whose grant it is" contains "$P_REUSE" "$OUT"

assert_ok "the grant with no meta file is reported as an age that cannot be judged" \
  matches 'unknown' "$OUT"

assert_fail "a grant well inside the cap is not reported: a slow gate is not a leak" \
  contains "$P_SLOW" "$OUT"

# The identity test reads a start time; it does not assume one. This grant's
# recorded start time is the one the FIXTURE /proc carries and no other, so a
# reader that went to the host's real /proc would call this healthy grant
# recycled. Silence here is what proves the redirection reaches the code.
assert_fail "a grant whose recorded start time matches the fixture /proc is healthy, which proves the identity test reads that /proc and not the host's" \
  contains "$P_MIRROR" "$OUT"

# --reclaim: cases 1, 2 and 4 only.
build_fixture
reconcile --reclaim
assert_ok "--reclaim removes the over-cap grant" test ! -e "$POOL/grants/$P_STUCK"
assert_ok "and its meta file with it, so no reader reports a grant nobody holds" \
  test ! -e "$POOL/meta/$P_STUCK"
assert_ok "--reclaim removes the grant whose PID was recycled" \
  test ! -e "$POOL/grants/$P_REUSE"
assert_ok "the grant inside the cap survives --reclaim untouched" \
  test -e "$POOL/grants/$P_SLOW"
assert_ok "and so does its meta file" test -e "$POOL/meta/$P_SLOW"
assert_ok "and so does the grant whose identity still checks out" \
  test -e "$POOL/grants/$P_MIRROR"
assert_ok "a grant with no meta file is NEVER reclaimed: it predates the metadata and its age is unknown" \
  test -e "$POOL/grants/$P_OLD"
assert_fail "and --reclaim still terminates no backend" \
  matches 'pg_terminate_backend' "$(psql_log)"

# --reclaim-db on its own is the OTHER half. It must not reach the grants.
build_fixture
reconcile --reclaim-db
assert_ok "--reclaim-db on its own leaves the over-cap grant alone: it is not a second spelling of --reclaim" \
  test -e "$POOL/grants/$P_STUCK"
assert_ok "and leaves the grant inside the cap alone" test -e "$POOL/grants/$P_SLOW"
assert_ok "and leaves the grant with no meta file alone" test -e "$POOL/grants/$P_OLD"

build_fixture
reconcile --reclaim --reclaim-db
assert_ok "both flags together still spare the grant inside the cap" \
  test -e "$POOL/grants/$P_SLOW"
assert_ok "and still spare the grant whose age is unknown" test -e "$POOL/grants/$P_OLD"

# The cap is a value that is read, not a constant. The same healthy 600s grant
# is reportable under a cap of 60 and not under the default.
build_fixture
MAX_GRANT=60
reconcile
MAX_GRANT=""
assert_ok "DEVBOX_MAX_GRANT_SECONDS is really read: a 600s grant is over a 60s cap" \
  contains "$P_SLOW" "$OUT"

# ── a labelled grant's age must still be readable, and still reclaimable ─────
#
# The regression this covers: meta/<pid> gained a third field, the grant's
# label, and `read -r st_rec granted_at <file` (two names, three fields) gave
# the whole rest of the line to $granted_at. Every LABELLED stuck grant then
# failed the digit check below, reported age UNKNOWN, and was never
# reclaimed, exactly the grant a hung, named gate leaves behind.
build_fixture
spawn_victim; P_LABELLED="$VICTIM_PID"; mirror_proc "$P_LABELLED"
printf '24\n' >"$POOL/grants/$P_LABELLED"
printf '%s %s %s\n' "$(proc_starttime "$P_LABELLED")" "$(($(date +%s) - 7200))" "demo-slug" \
  >"$POOL/meta/$P_LABELLED"
reconcile
assert_ok "a labelled grant past the cap is reported stuck, with its real age, not as unknown" \
  matches "stuck.*pid $P_LABELLED" "$OUT"
assert_fail "and its age is never called unknown just because it carries a label" \
  matches "unknown.*pid $P_LABELLED" "$OUT"
reconcile --reclaim
assert_ok "and --reclaim reclaims it, the same as an unlabelled stuck grant" \
  test ! -e "$POOL/grants/$P_LABELLED"
assert_ok "with its meta file gone too" test ! -e "$POOL/meta/$P_LABELLED"

# ── the clock check allows the rounding of two whole-second clocks ───────────
#
# MEASURED on a test host: a normal granted gate, with no clock step,
# was reported as "recorded age 303s exceeds the holder's own 302s lifetime, so
# this host's clock stepped". The fixture /proc reads the real uptime, and the
# holder's start tick is rewritten, so its lifetime is a value this case sets
# and both ages grow at the same rate however long the pass takes to start.
# The holder's lifetime never exceeds the machine's own uptime, because a start
# tick below boot is not a process. MEASURED on a GitHub runner:
# a VM up about six minutes made the fixed 599s and 300s lifetimes negative, and
# the 300s case failed there while it passed on a laptop up for days. So each
# lifetime is capped below the uptime, and the recorded age is that lifetime plus
# 1s (rounding, never a clock step) or plus 300s (a clock step).
clock_grant() {  # $1 the lifetime the holder is to have, $2 the age the grant records, in seconds
  local ticks up
  ticks="$(getconf CLK_TCK)"
  read -r up _ </proc/uptime
  spawn_victim; P_CLOCK="$VICTIM_PID"
  mirror_proc_start "$P_CLOCK" "$(( (${up%%.*} - $1) * ticks ))"
  printf '8\n' >"$POOL/grants/$P_CLOCK"
  printf '%s %s\n' "$(( (${up%%.*} - $1) * ticks ))" "$(($(date +%s) - $2))" \
    >"$POOL/meta/$P_CLOCK"
}
read -r UP_NOW _ </proc/uptime
UP_NOW="${UP_NOW%%.*}"
L_ROUND=$(( UP_NOW - 5 < 599 ? UP_NOW - 5 : 599 ))
L_STEP=$(( (UP_NOW - 5) / 2 < 300 ? (UP_NOW - 5) / 2 : 300 ))
build_fixture
ln -s /proc/uptime "$PROC/uptime"
clock_grant "$L_ROUND" "$(( L_ROUND + 1 ))"
reconcile
assert_fail "a recorded age 1s past the holder's lifetime is rounding, never a clock step" \
  matches "clock .*pid $P_CLOCK " "$OUT"
build_fixture
ln -s /proc/uptime "$PROC/uptime"
clock_grant "$L_STEP" "$(( L_STEP + 300 ))"
reconcile
assert_ok "a recorded age 300s past the holder's lifetime is still reported as a clock step" \
  matches "clock .*pid $P_CLOCK .*exceeds the holder's own ($L_STEP|$(( L_STEP + 1 )))s lifetime" "$OUT"

# ── THE OTHER DIRECTION: work with no grant ──────────────────────────────────
#
# A SIGKILLed `devbox-pool run` leaves the reaper correctly removing its grant
# while the docker exec it wrapped keeps burning CPU. The pool then believes
# those cores are free and hands them to a second job, which is the exact
# over-subscription the pool exists to prevent, arriving through the reaper
# rather than around it. Reporting it is the whole fix; killing it is a separate
# decision and not this verb's.
#
# Three running workspaces, and only one of them is wrong. A check that reported
# every busy container would name two healthy ones every quarter hour, and a
# report that cries wolf stops being read.
build_fixture
reconcile
assert_ok "a ws-* container running work no grant covers is reported, named by its workspace" \
  contains "ws-$SLUG_ORPHAN" "$OUT"
assert_fail "the workspace whose grant names it in its argv is NOT reported: it is accounted for" \
  contains "ws-$SLUG_STUCK: " "$OUT"
assert_fail "and neither is one running nothing but the image's own furniture" \
  contains "ws-$SLUG_QUIET" "$OUT"
assert_fail "and nothing was killed to report any of it" destructive_docker

build_fixture
reconcile --reclaim
assert_ok "--reclaim reports the orphaned work too" contains "ws-$SLUG_ORPHAN" "$OUT"
assert_fail "and still kills nothing" destructive_docker

build_fixture
reconcile --reclaim --reclaim-db
assert_ok "--reclaim-db reports it too" contains "ws-$SLUG_ORPHAN" "$OUT"
assert_fail "and no flag on this verb ends a workspace process" destructive_docker

# ── FILES a dead client left behind ──────────────────────────────────────────
#
# Each file is judged by three tests that can only SPARE it, and the fixture
# gives each of them its own file. Getting this the other way round is what a
# reconcile may never do: deleting the DSN file of a run that is starting fails
# that gate with a missing env file, which is the diagnostic causing the outage.
build_fixture
reconcile
assert_ok "a DSN file no live run accounts for is reported by name" \
  contains "$(basename "$DSN_STALE")" "$OUT"
assert_ok "and the report says a password was in it, so an operator learns a run died badly" \
  matches 'password|secret|credential' "$OUT"
assert_ok "the default removes nothing, that file included" test -e "$DSN_STALE"
assert_fail "a DSN file a live gate still carries in its argv is spared" \
  contains "$(basename "$DSN_INUSE")" "$OUT"
assert_fail "and so is the file of a run that is still starting: removing it would fail that gate with a missing env file, a diagnostic causing the outage" \
  contains "$(basename "$DSN_STARTING")" "$OUT"

build_fixture
reconcile --reclaim
assert_ok "--reclaim removes the DSN file nothing spares" test ! -e "$DSN_STALE"
assert_ok "and says the password went with it" matches 'password' "$OUT"
assert_ok "the one a live gate carries is left exactly where it is" test -e "$DSN_INUSE"
assert_ok "and so is the one whose run is still starting" test -e "$DSN_STARTING"

# A lock file is cheap next to a DSN file: it is a flock target, so an empty one
# left behind costs nothing and the next run of that worktree reuses it. It is
# reaped for the same reason as the rest, that nothing is watching.
build_fixture
reconcile
assert_ok "a lock file whose workspace no longer exists is reported" \
  contains "$(basename "$LOCK_STALE")" "$OUT"
assert_ok "and the default removes it no more than it removes anything else" \
  test -e "$LOCK_STALE"
assert_fail "a lock whose workspace this devbox still carries is not reported" \
  contains "$(basename "$LOCK_LIVE")" "$OUT"
assert_fail "and neither is one written seconds ago" \
  contains "$(basename "$LOCK_YOUNG")" "$OUT"
assert_fail "and neither is one a live run is holding, whatever its age" \
  contains "$(basename "$LOCK_HELD")" "$OUT"

build_fixture
reconcile --reclaim
assert_ok "--reclaim removes the lock whose workspace is gone" test ! -e "$LOCK_STALE"
assert_ok "and leaves the lock of a workspace this devbox still has" test -e "$LOCK_LIVE"
assert_ok "and leaves the one that is only seconds old" test -e "$LOCK_YOUNG"
assert_ok "and leaves the one a live run is holding" test -e "$LOCK_HELD"

# ── POSTGRES: contract C, the diagnosis ──────────────────────────────────────
#
# The runner owns the Postgres, so it can see what the client never could. A
# workspace role is ws_<slug>, so a leaked backend is named back to the
# workspace and therefore to the checkout. That turns a mystery stall into a
# diagnosis, which is the point: a developer whose gate hangs should be told
# which workspace holds the lock.
build_fixture
reconcile
assert_ok "the idle-in-transaction backend is reported with the workspace role that owns it" \
  contains "$ROLE_STUCK" "$OUT"
# The role alone names no checkout. This is the step that turns a mystery stall
# into a diagnosis: the role is resolved forward to the container on this host
# whose slug idents to it, so a developer is told WHICH workspace holds the lock.
assert_ok "and resolved forward to the workspace that carries that role" \
  contains "ws-$SLUG_STUCK" "$OUT"
assert_ok "with its age, so a reader can tell a leak from a long statement" \
  matches '5400|90 ?m|1h ?30' "$OUT"
assert_ok "with the query that left the transaction open" \
  matches 'TRUNCATE TABLE items' "$OUT"
assert_ok "and with what it is blocking, which is the fact the client could never see" \
  contains "$FAKE_IDLE_BLOCKED" "$OUT"
assert_ok "the backend pid itself is named, so an operator can act on it by hand" \
  contains "$FAKE_IDLE_PID" "$OUT"
assert_fail "and no flag was needed to learn any of that" \
  matches 'pg_terminate_backend' "$(psql_log)"

# The exact flag matrix. This is the destructive one: terminating a backend ends
# somebody's running gate, so it happens under one flag and under nothing else.
build_fixture
reconcile --reclaim
assert_fail "--reclaim does NOT terminate a backend: a flag that did both would make the destructive case an accident of the safe one" \
  matches 'pg_terminate_backend' "$(psql_log)"

build_fixture
reconcile --reclaim-db
assert_ok "--reclaim-db terminates the leaked backend" \
  matches 'pg_terminate_backend' "$(psql_log)"
# The pid is proof the terminate names THAT backend. It can only have got into
# the psql log through this statement: no other query in a pass carries it, so a
# blanket terminate over every idle backend would not put it there.
assert_ok "and it terminates THAT backend, by the pid it reported" \
  contains "$FAKE_IDLE_PID" "$(psql_log)"

build_fixture
reconcile --reclaim --reclaim-db
assert_ok "both flags together still terminate it" \
  matches 'pg_terminate_backend' "$(psql_log)"

# A clean Postgres is never terminated on. The fixture keeps every other leak,
# so this proves the psql call follows the finding rather than the flag.
build_fixture
FAKE_IDLE=0
reconcile --reclaim-db
assert_fail "--reclaim-db with no leaked backend terminates nothing" \
  matches 'pg_terminate_backend' "$(psql_log)"

# ── the SCHEDULED powers: --reclaim-files and --reclaim-idle ─────────────────
#
# MEASURED once: the report-only timer had failed on almost every pass for days,
# with hundreds of findings on its last pass. Nearly all were lock files for
# workspaces long gone and orphans that were Redis and RabbitMQ helpers. The one
# finding that mattered, a grant held for hours by a hung gate whose container
# sat at near-zero CPU, was buried in them. These cases hold the two narrow
# powers the timer now runs with, and hold that each stays inside its own lane.

# The helpers the redis and rabbitmq features start are furniture, like socat.
build_fixture
printf '%s\n' "$TOP_QUIET" \
  "101                 01:00:00            redis-server 127.0.0.1:6379" \
  "102                 01:00:00            socat TCP-LISTEN:5672,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-rabbitmq:5672" \
  "103                 01:00:00            socat TCP-LISTEN:15672,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-rabbitmq:15672" \
  >"$FAKE_DOCKER/top/ws-$SLUG_QUIET"
reconcile
assert_fail "a workspace running only the Redis and RabbitMQ helpers is not an orphan" \
  contains "ws-$SLUG_QUIET" "$OUT"

# --reclaim-files removes what check 4 calls stale, and nothing else.
build_fixture
reconcile --reclaim-files
assert_ok "--reclaim-files removes the DSN file nothing spares" test ! -e "$DSN_STALE"
assert_ok "and the lock whose workspace is gone" test ! -e "$LOCK_STALE"
assert_ok "and leaves the DSN file a live gate carries" test -e "$DSN_INUSE"
assert_ok "and the one whose run is still starting" test -e "$DSN_STARTING"
assert_ok "and the lock of a workspace this devbox still has" test -e "$LOCK_LIVE"
assert_ok "and the lock a live run is holding" test -e "$LOCK_HELD"
assert_ok "it touches no grant: the over-cap one is still held" test -e "$POOL/grants/$P_STUCK"
assert_ok "and neither is the recycled one" test -e "$POOL/grants/$P_REUSE"
assert_fail "it terminates no backend" matches 'pg_terminate_backend' "$(psql_log)"
assert_eq "" "$(signals)" "and it signals no process"

# A pass whose only problems were stale files it removed is GREEN. That is the
# whole point: the red unit must mean something is still wrong.
kill_victims
pool_reset
rm -rf "${PROC:?}"; mkdir -p "$PROC"
rm -f "$STATE"/devbox-dsn-*.env "$LOCKS"/*.lock
: >"$FAKE_DOCKER/all"; : >"$FAKE_DOCKER/running"
rm -f "$FAKE_DOCKER"/top/*
FAKE_IDLE=0
: >"$LOCK_STALE"; age_file "$LOCK_STALE" 7200
printf 'DATABASE_URL=x\n' >"$DSN_STALE"; age_file "$DSN_STALE" 7200
reconcile
assert_eq "1" "$RC" "reporting only, two stale files are findings and the pass exits 1"
reconcile --reclaim-files
assert_eq "0" "$RC" "under --reclaim-files the same two files are removed and the pass exits 0"
assert_ok "and the report still names what it removed" contains "$(basename "$LOCK_STALE")" "$OUT"
assert_ok "the lock is gone" test ! -e "$LOCK_STALE"
assert_ok "and so is the DSN file" test ! -e "$DSN_STALE"

# --reclaim-idle. A stuck grant that NAMES its workspace, the way a real gate
# does, and that workspace's cgroup is what decides.
SLUG_HUNG="laptop-worker-feature-3-4e5f6a"
HUNG_ID="$(printf 'f%.0s' $(seq 64))"
HUNG_CPU="$TMP/cgroup/system.slice/docker-$HUNG_ID.scope/cpu.stat"
hung_fixture() {
  build_fixture
  spawn_victim; P_HUNG="$VICTIM_PID"; mirror_proc "$P_HUNG"
  mirror_cmdline "$P_HUNG" docker exec -i -u dev "ws-$SLUG_HUNG" bash -lc 'make verify'
  printf '16\n' >"$POOL/grants/$P_HUNG"
  printf '%s %s %s\n' "$(proc_starttime "$P_HUNG")" "$(($(date +%s) - 24000))" "$SLUG_HUNG" \
    >"$POOL/meta/$P_HUNG"
  printf '%s\n' "ws-$SLUG_HUNG" >>"$FAKE_DOCKER/all"
  printf '%s\n' "ws-$SLUG_HUNG" >>"$FAKE_DOCKER/running"
  printf '%s\n' "$TOP_WORKING" >"$FAKE_DOCKER/top/ws-$SLUG_HUNG"
  printf '%s\n' "$HUNG_ID" >"$FAKE_DOCKER/id/ws-$SLUG_HUNG"
  mkdir -p "$(dirname "$HUNG_CPU")"
  printf 'usage_usec 900000000\nuser_usec 800000000\nsystem_usec 100000000\n' >"$HUNG_CPU"
}

hung_fixture
reconcile
assert_ok "reporting only, the hung grant is reported stuck" matches "stuck.*pid $P_HUNG" "$OUT"
assert_ok "and it is still held" test -e "$POOL/grants/$P_HUNG"

hung_fixture
reconcile --reclaim-idle
assert_ok "--reclaim-idle returns the tokens of a stuck grant whose workspace used no CPU" \
  test ! -e "$POOL/grants/$P_HUNG"
assert_ok "and its meta file goes with it" test ! -e "$POOL/meta/$P_HUNG"
assert_fail "the pass still exits non-zero: a hung gate is the alert this unit exists for" \
  test "$RC" -eq 0
assert_ok "and it tells the operator the gate is still running and must be stopped by hand" \
  matches "still running inside ws-$SLUG_HUNG" "$OUT"
assert_ok "check 3 then names the hung work, because no grant accounts for it any more" \
  matches "orphan +ws-$SLUG_HUNG" "$OUT"
assert_ok "the hung holder was not killed" kill -0 "$P_HUNG"
assert_eq "" "$(signals)" "and no process was signalled"
assert_fail "and no docker verb that would end a workspace was run" destructive_docker
assert_ok "a stuck grant whose workspace cannot be named is kept: there is no cgroup to read" \
  test -e "$POOL/grants/$P_STUCK"
assert_ok "the grant inside the cap is untouched" test -e "$POOL/grants/$P_SLOW"
assert_ok "and --reclaim-idle removes no file: that is --reclaim-files' lane" test -e "$DSN_STALE"

# A BUSY workspace keeps its grant, however old. A background writer burns
# "CPU" into the fixture cgroup, ten cores' worth, while the pass samples it.
hung_fixture
( n=900000000; while :; do n=$((n + 1000000)); printf 'usage_usec %s\n' "$n" >"$HUNG_CPU.tmp"; mv -f "$HUNG_CPU.tmp" "$HUNG_CPU"; sleep 0.1; done ) >/dev/null 2>&1 &
BURNER=$!
VICTIMS="$VICTIMS $BURNER"
disown "$BURNER" 2>/dev/null
reconcile --reclaim-idle
kill -9 "$BURNER" 2>/dev/null
assert_ok "--reclaim-idle keeps a stuck grant whose workspace is still burning CPU: slow is not hung" \
  test -e "$POOL/grants/$P_HUNG"
assert_ok "and says why" matches "kept.*pid $P_HUNG.*still working" "$OUT"

# MEASURED once: test processes spun for hours, up to two days, at 100% of one
# core in an endless loop, and every pass kept their grants as "still working".
# Their holders' parent was pid 1: the ssh session that started each gate was
# gone.
hung_fixture
mirror_proc_parent "$P_HUNG" 1
( n=900000000; while :; do n=$((n + 1000000)); printf 'usage_usec %s\n' "$n" >"$HUNG_CPU.tmp"; mv -f "$HUNG_CPU.tmp" "$HUNG_CPU"; sleep 0.1; done ) >/dev/null 2>&1 &
BURNER=$!
VICTIMS="$VICTIMS $BURNER"
disown "$BURNER" 2>/dev/null
reconcile --reclaim-idle
kill -9 "$BURNER" 2>/dev/null
assert_ok "--reclaim-idle returns a stuck grant whose client is gone, however busy its workspace" \
  test ! -e "$POOL/grants/$P_HUNG"
assert_ok "and its meta file goes with it" test ! -e "$POOL/meta/$P_HUNG"
assert_ok "and the report says the client is gone" matches "reclaimed pid $P_HUNG.*parent is pid 1" "$OUT"
assert_ok "and that the gate is still running and must be stopped by hand" \
  matches "still running inside ws-$SLUG_HUNG" "$OUT"
assert_ok "the holder was not killed" kill -0 "$P_HUNG"
assert_eq "" "$(signals)" "and no process was signalled"

# Reporting only, a client that is gone changes nothing.
hung_fixture
mirror_proc_parent "$P_HUNG" 1
reconcile
assert_ok "reporting only, a stuck grant whose client is gone is still held" test -e "$POOL/grants/$P_HUNG"

# Inside the cap, a gate whose client is gone is not judged at all.
hung_fixture
mirror_proc_parent "$P_HUNG" 1
printf '%s %s %s\n' "$(proc_starttime "$P_HUNG")" "$(($(date +%s) - 60))" "$SLUG_HUNG" \
  >"$POOL/meta/$P_HUNG"
reconcile --reclaim-idle
assert_ok "a grant inside the cap keeps its tokens even when its client is gone" \
  test -e "$POOL/grants/$P_HUNG"

# A parent that cannot be read is never read as pid 1.
hung_fixture
mirror_proc_parent "$P_HUNG" x
( n=900000000; while :; do n=$((n + 1000000)); printf 'usage_usec %s\n' "$n" >"$HUNG_CPU.tmp"; mv -f "$HUNG_CPU.tmp" "$HUNG_CPU"; sleep 0.1; done ) >/dev/null 2>&1 &
BURNER=$!
VICTIMS="$VICTIMS $BURNER"
disown "$BURNER" 2>/dev/null
reconcile --reclaim-idle
kill -9 "$BURNER" 2>/dev/null
assert_ok "a busy stuck grant whose parent cannot be read is kept" test -e "$POOL/grants/$P_HUNG"

# A cgroup that cannot be read is never read as "idle".
hung_fixture
rm -f "$HUNG_CPU"
reconcile --reclaim-idle
assert_ok "a workspace whose cgroup cannot be read keeps its grant" test -e "$POOL/grants/$P_HUNG"
assert_ok "and the report says the reading failed" matches "kept.*pid $P_HUNG.*could not be read" "$OUT"

# A gate inside its own DEVBOX_GATE_MAX_SECONDS is not stuck. Read with the
# first line only, a 7200s gate was stuck at the 3600s cap: --reclaim-idle took
# its grant after one idle sample, and --kill-orphans stopped it on that pass.
hung_meta() {  # $1 age in seconds, $2 the max-seconds line's value
  printf '%s %s %s\nmax-seconds %s\n' "$(proc_starttime "$P_HUNG")" "$(($(date +%s) - $1))" "$SLUG_HUNG" "$2" \
    >"$POOL/meta/$P_HUNG"
}
hung_fixture
hung_meta 3700 7200
reconcile --reclaim-idle --kill-orphans
assert_ok "an idle gate at 3700s inside its own 7200s limit keeps its grant" test -e "$POOL/grants/$P_HUNG"
assert_ok "and its meta file" test -e "$POOL/meta/$P_HUNG"
assert_fail "and it is no stuck finding" matches "stuck.*pid $P_HUNG" "$OUT"
assert_fail "and no orphan: its grant still covers its work" matches "orphan +ws-$SLUG_HUNG" "$OUT"
assert_eq "" "$(signals)" "and nothing is signalled"

hung_fixture
hung_meta 7300 7200
reconcile --reclaim-idle
assert_ok "past its own limit, the same gate is stuck, and the finding names that limit" \
  matches "stuck.*pid $P_HUNG.*held for 7[0-9]+s, past its own DEVBOX_GATE_MAX_SECONDS of 7200s" "$OUT"
assert_ok "and --reclaim-idle returns its grant" test ! -e "$POOL/grants/$P_HUNG"

# A shorter limit never makes reconcile act sooner than the host cap.
hung_fixture
hung_meta 1000 600
reconcile --reclaim-idle
assert_ok "a gate past a 600s limit but inside the 3600s host cap keeps its grant: the watchdog stops it, not reconcile" \
  test -e "$POOL/grants/$P_HUNG"
assert_fail "and it is no stuck finding" matches "stuck.*pid $P_HUNG" "$OUT"

# The limit counts from the meta `go` line (D10 of
# docs/specs/2026-11-13-late-binding-queue-design.md). A run holds its grant
# through its sync and its setup, so a gate that prepared for 600s and has run
# 3100s of its 3600s is 3700s into its grant and still inside its own limit.
hung_fixture
hung_meta 3700 3600
printf 'go %s\n' "$(( $(date +%s) - 3100 ))" >>"$POOL/meta/$P_HUNG"
reconcile --reclaim-idle
assert_ok "a gate 3100s past its go keeps its grant 3700s into it: its 3600s limit counts from go" \
  test -e "$POOL/grants/$P_HUNG"
assert_fail "and it is no stuck finding" matches "stuck.*pid $P_HUNG" "$OUT"
hung_fixture
hung_meta 4400 3600
printf 'go %s\n' "$(( $(date +%s) - 3700 ))" >>"$POOL/meta/$P_HUNG"
reconcile --reclaim-idle
assert_ok "past its limit counted from go, it is stuck, and the finding says where the limit started" \
  matches "stuck.*pid $P_HUNG.*past its own DEVBOX_GATE_MAX_SECONDS of 3600s after its go, 700s into the grant" "$OUT"

# A grant with no max-seconds line keeps the host cap.
hung_fixture
printf '%s %s %s\n' "$(proc_starttime "$P_HUNG")" "$(($(date +%s) - 3700))" "$SLUG_HUNG" >"$POOL/meta/$P_HUNG"
reconcile --reclaim-idle
assert_ok "with no limit line, an idle grant at 3700s is stuck at the 3600s cap" \
  matches "stuck.*pid $P_HUNG.*past the 3600s cap" "$OUT"
assert_ok "and --reclaim-idle returns it, as before" test ! -e "$POOL/grants/$P_HUNG"

# ── --kill-orphans: the twelve-hour limit ────────────────────────────────────
#
# MEASURED once: a test run ran for most of a day in a workspace with no grant,
# at 0% CPU, holding several GiB. Its pool run and its docker exec were gone,
# so nothing owned it. The victims below are real processes, so a TERM is proved
# by the trap that records it and a KILL by the pid being gone.
ORPHAN_ID="$(printf 'a%.0s' $(seq 64))"
orphan_fixture() {
  # $1 the etime docker top reports, $2 the container id the pid's cgroup names,
  # $3 the argv docker top reports for it, a pytest unless a case names another.
  kill_victims
  pool_reset
  rm -rf "${PROC:?}"; mkdir -p "$PROC"
  rm -f "$STATE"/devbox-dsn-*.env "$LOCKS"/*.lock
  FAKE_IDLE=0
  spawn_victim; P_ORPHAN="$VICTIM_PID"; mirror_proc "$P_ORPHAN"
  printf '0::/system.slice/docker-%s.scope\n' "$2" >"$PROC/$P_ORPHAN/cgroup"
  printf '%s\n' "ws-$SLUG_ORPHAN" >"$FAKE_DOCKER/all"
  cp "$FAKE_DOCKER/all" "$FAKE_DOCKER/running"
  rm -f "$FAKE_DOCKER"/top/*
  printf '%s\n' "$TOP_QUIET" "$P_ORPHAN                 $1            ${3:-/usr/bin/python3 -m pytest -n 4}" \
    >"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
  printf '%s\n' "$ORPHAN_ID" >"$FAKE_DOCKER/id/ws-$SLUG_ORPHAN"
}

orphan_fixture 13:00:00 "$ORPHAN_ID"
reconcile
assert_ok "reporting only, 13 hours of orphaned work is reported" contains "ws-$SLUG_ORPHAN" "$OUT"
assert_eq "" "$(signals)" "and nothing is signalled"
assert_ok "and it is still running" kill -0 "$P_ORPHAN"

orphan_fixture 13:00:00 "$ORPHAN_ID"
reconcile --kill-orphans
assert_ok "--kill-orphans sends TERM to orphaned work older than 12 hours" \
  matches "TERM $P_ORPHAN" "$(signals)"
sleep 0.2
assert_fail "and KILL once the grace is over, because this victim traps TERM" kill -0 "$P_ORPHAN"
assert_ok "the report says it was stopped, and how old it was" matches "STOPPED.*46800s old" "$OUT"
assert_fail "the pass exits non-zero, so the stop turns the unit red" test "$RC" -eq 0
assert_fail "and no docker verb was used to do it: the container keeps running" destructive_docker

orphan_fixture 01:00:00 "$ORPHAN_ID"
reconcile --kill-orphans
assert_eq "" "$(signals)" "an orphan one hour old is not stopped"
assert_ok "and the report says it is under the limit" matches "not stopped yet.*3600s old" "$OUT"

orphan_fixture 1-02:03:04 "$(printf 'b%.0s' $(seq 64))"
reconcile --kill-orphans
assert_eq "" "$(signals)" "a pid whose cgroup names another container is never signalled: it may be a reused pid"
assert_ok "and the report says none of the pids is still inside the workspace" matches "none of those pids" "$OUT"

orphan_fixture 13:00:00 "$ORPHAN_ID"
spawn_victim; P_NONAME="$VICTIM_PID"; mirror_proc "$P_NONAME"
printf '8\n' >"$POOL/grants/$P_NONAME"
printf '%s %s\n' "$(proc_starttime "$P_NONAME")" "$(($(date +%s) - 60))" >"$POOL/meta/$P_NONAME"
reconcile --kill-orphans
assert_eq "" "$(signals)" "a pass with a live grant that names no workspace stops nothing: that grant may cover this work"
assert_ok "and says so" matches "not stopped: a live grant on this host names no workspace" "$OUT"

orphan_fixture 13:00:00 "$ORPHAN_ID"
printf '%s\n' "$TOP_QUIET" "$P_ORPHAN                 garbage            /usr/bin/python3 -m pytest" \
  >"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_eq "" "$(signals)" "an etime this pass cannot read is never a reason to stop a process"

# ── the adb server is furniture ──────────────────────────────────────────────
#
# adb forks its server as a daemon that outlives the command, so a gate that
# runs any adb command leaves it behind. A workspace whose only process is that
# server is idle, and a finding for it would bury a real orphan such as a hung
# gate.
build_fixture
printf '%s\n' "$TOP_QUIET" \
  "104                 2-00:00:00          adb -L tcp:5037 fork-server server --reply-fd 4" \
  >"$FAKE_DOCKER/top/ws-$SLUG_QUIET"
reconcile
assert_fail "a workspace running only the adb server is not an orphan" \
  contains "ws-$SLUG_QUIET" "$OUT"
# The skip must not swallow an adb command a gate runs, which IS work.
orphan_fixture 00:05:00 "$ORPHAN_ID" "adb -s emulator-5554 shell getprop ro.build.version.sdk"
reconcile
assert_ok "an adb command that is not the server is still orphaned work" \
  matches "orphan +ws-$SLUG_ORPHAN" "$OUT"

# ── --kill-orphans: the gate limit ───────────────────────────────────────────
#
# MEASURED once: a test gate ran for hours with no grant and its docker exec
# client gone, holding many GiB while devbox-pool's memory gate admitted
# nothing. The twelve-hour limit would have let it hold that for hours more. The
# argv is read out of gate-root rather than typed here, so these cases drive
# what the gate verb `run` really starts: a runner whose copy of it drifts stops
# matching, and the stop case below fails. It lived in devbox-verify until the
# gate account moved the entry to the host.
GATE_ENTRY="$(sed -n "s/^VERIFY_ENTRY='\(.*\)'\$/\1/p" "$REPO/server/libexec/gate-root")"
assert_ok "the gate's entry is read out of gate-root" test -n "$GATE_ENTRY"
GATE_ARGS="bash -lc $GATE_ENTRY"
assert_ok "and devbox-runner matches that exact argv" grep -qF "'$GATE_ARGS'" "$REPO/server/bin/devbox-runner"

# A gate 31 minutes old, a pytest worker it started, and the adb server it left
# behind. All three are real processes inside the container's cgroup, so the
# signal log shows exactly which of them the pass judged to be work.
orphan_fixture 00:31:00 "$ORPHAN_ID" "$GATE_ARGS"
P_GATE="$P_ORPHAN"
# A real process inside the orphan workspace's cgroup, whose parent the fixture
# /proc names as $1. The pid lands in VICTIM_PID, for the reason spawn_victim
# gives for not printing it.
ws_victim() {
  spawn_victim; mirror_proc "$VICTIM_PID"
  printf '0::/system.slice/docker-%s.scope\n' "$ORPHAN_ID" >"$PROC/$VICTIM_PID/cgroup"
  mirror_proc_parent "$VICTIM_PID" "$1"
}
ws_victim "$P_GATE"; P_WORKER="$VICTIM_PID"
# The adb server's parent is the container's CMD once adb has daemonized it.
ws_victim 1; P_ADB="$VICTIM_PID"
printf '%s\n' "$P_WORKER                 00:30:58            .venv/bin/python -m pytest -n 4" \
  "$P_ADB                 00:29:10            adb -L tcp:5037 fork-server server --reply-fd 4" \
  >>"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_ok "--kill-orphans sends TERM to an orphaned gate past the gate limit" \
  matches "TERM $P_GATE" "$(signals)"
assert_ok "and to the work the gate started, not the gate root alone" \
  matches "TERM $P_WORKER" "$(signals)"
assert_fail "and never to the adb server, which is furniture" \
  matches "TERM $P_ADB" "$(signals)"
assert_ok "the adb server is still running" kill -0 "$P_ADB"
assert_ok "the report names the gate limit as the one that applied" \
  matches "STOPPED: 2 process.*gate is 1860s old.*1800s DEVBOX_GATE_ORPHAN_KILL_SECONDS" "$OUT"
assert_fail "and no docker verb was used to do it" destructive_docker

# ── the docker feature's daemon pair is furniture ────────────────────────────
#
# The docker feature's entry point starts dockerd in every workspace on such a
# host, and dockerd starts the containerd it supervises. Counted as work, every
# such workspace would be an orphan finding on every pass, as the redis and
# socat helpers once were, and --kill-orphans would stop the daemon
# twelve hours after the workspace started. The containerd argv is the one
# MEASURED under dockerd 26.1.5. The dockerd argv is read out of
# the fragment, so a drift between the image and the runner fails here.
DOCKERD_ARGS="$(sed -n "s/^    'exec \(dockerd .*\) >>.*/\1/p" "$REPO/server/workspace/features/docker.Dockerfile")"
assert_eq "dockerd --host=unix:///var/run/docker.sock --group=docker --log-level=warn" "$DOCKERD_ARGS" \
  "the dockerd argv is read out of the docker fragment"
CONTAINERD_ARGS="containerd --config /var/run/docker/containerd/containerd.toml --log-level warn"
build_fixture
printf '%s\n' "$TOP_QUIET" \
  "3200101             1-02:00:00          $DOCKERD_ARGS" \
  "3200160             1-01:59:58          $CONTAINERD_ARGS" \
  >"$FAKE_DOCKER/top/ws-$SLUG_QUIET"
reconcile
assert_fail "a workspace running only dockerd and containerd is not an orphan" \
  contains "ws-$SLUG_QUIET" "$OUT"
# What a gate runs through that daemon is work: a docker command, and a dockerd
# started any other way. A miss falls on the side of a finding.
orphan_fixture 00:05:00 "$ORPHAN_ID" "docker compose up -d"
reconcile
assert_ok "a docker command a gate runs is still orphaned work" matches "orphan +ws-$SLUG_ORPHAN" "$OUT"
orphan_fixture 00:05:00 "$ORPHAN_ID" "dockerd --debug"
reconcile
assert_ok "a dockerd started with another argv is still orphaned work" matches "orphan +ws-$SLUG_ORPHAN" "$OUT"

# Thirteen hours of orphaned work beside the daemon pair. The work is stopped,
# and the daemons, real processes inside the container's cgroup, keep running.
orphan_fixture 13:00:00 "$ORPHAN_ID"
ws_victim 1; P_DOCKERD="$VICTIM_PID"
ws_victim "$P_DOCKERD"; P_CONTAINERD="$VICTIM_PID"
printf '%s\n' "$P_DOCKERD                 13:00:05            $DOCKERD_ARGS" \
  "$P_CONTAINERD                 13:00:04            $CONTAINERD_ARGS" \
  >>"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_ok "--kill-orphans stops thirteen hours of orphaned work in a docker workspace" \
  matches "TERM $P_ORPHAN\b" "$(signals)"
assert_fail "and never dockerd" matches "TERM $P_DOCKERD\b" "$(signals)"
assert_fail "or containerd" matches "TERM $P_CONTAINERD\b" "$(signals)"
assert_ok "dockerd is still running" kill -0 "$P_DOCKERD"
assert_ok "and so is containerd" kill -0 "$P_CONTAINERD"

# The race a security review named. The grants are read BEFORE docker top, so a
# developer who re-runs verify in the same workspace can have a new gate granted
# in between, and its tree lands in the same snapshot as the stale one. Two gate
# roots, 2 hours and 60 seconds old, each with a child, and a pytest of the old
# gate's age that descends from neither: only the old gate's tree may stop.
orphan_fixture 02:00:00 "$ORPHAN_ID" "$GATE_ARGS"
P_OLD="$P_ORPHAN"
ws_victim "$P_OLD"; P_OLD_CHILD="$VICTIM_PID"
ws_victim 4242; P_NEW="$VICTIM_PID"
ws_victim "$P_NEW"; P_NEW_CHILD="$VICTIM_PID"
ws_victim 1; P_LONER="$VICTIM_PID"
# The child is listed BEFORE its root, which docker top is free to do.
printf '%s\n' "$TOP_QUIET" \
  "$P_OLD_CHILD                 01:59:58            .venv/bin/python -m verify" \
  "$P_OLD                 02:00:00            $GATE_ARGS" \
  "$P_NEW                 00:01:00            $GATE_ARGS" \
  "$P_NEW_CHILD                 00:00:58            .venv/bin/python -m verify" \
  "$P_LONER                 02:00:00            /usr/bin/python3 -m pytest -n 4" \
  >"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_ok "the gate 2 hours old is stopped" matches "TERM $P_OLD\b" "$(signals)"
assert_ok "and so is its child" matches "TERM $P_OLD_CHILD\b" "$(signals)"
assert_fail "the gate 60 seconds old is not: a grant may have covered it since the grants were read" \
  matches "TERM $P_NEW\b" "$(signals)"
assert_fail "and neither is its child" matches "TERM $P_NEW_CHILD\b" "$(signals)"
assert_fail "work of the old gate's age that does not descend from it is not stopped by the gate rule" \
  matches "TERM $P_LONER\b" "$(signals)"
assert_ok "the young gate is still running" kill -0 "$P_NEW"
assert_ok "and the work beside it" kill -0 "$P_LONER"
assert_ok "the report says 2 were stopped and 3 left for the next pass" \
  matches "STOPPED: 2 process.*left running: 3 process" "$(tr '\n' ' ' <<<"$OUT")"

# The rest of the container waits for the next pass even when it is past the
# twelve-hour limit, because it may hold the new gate.
orphan_fixture 02:00:00 "$ORPHAN_ID" "$GATE_ARGS"
P_OLD="$P_ORPHAN"
ws_victim 1; P_LONER="$VICTIM_PID"
printf '%s\n' "$P_LONER                 13:00:00            /usr/bin/python3 -m pytest -n 4" \
  >>"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_ok "with a stale gate and 13-hour work beside it, the gate is stopped" matches "TERM $P_OLD\b" "$(signals)"
assert_fail "and the 13-hour work is left for the next pass" matches "TERM $P_LONER\b" "$(signals)"

# A pid whose parent cannot be read is never stopped, nor anything under it.
orphan_fixture 02:00:00 "$ORPHAN_ID" "$GATE_ARGS"
P_OLD="$P_ORPHAN"
ws_victim "$P_OLD"; P_BLIND="$VICTIM_PID"
ws_victim "$P_BLIND"; P_UNDER="$VICTIM_PID"
rm -f "$PROC/$P_BLIND/stat"
printf '%s\n' "$P_BLIND                 01:59:00            make check" \
  "$P_UNDER                 01:58:00            .venv/bin/python -m verify" \
  >>"$FAKE_DOCKER/top/ws-$SLUG_ORPHAN"
reconcile --kill-orphans
assert_ok "the stale gate whose parent reads is stopped" matches "TERM $P_OLD\b" "$(signals)"
assert_fail "a child whose parent cannot be read is not" matches "TERM $P_BLIND\b" "$(signals)"
assert_fail "and neither is what runs under it" matches "TERM $P_UNDER\b" "$(signals)"

# A stale gate root whose own parent cannot be read stops nothing.
orphan_fixture 02:00:00 "$ORPHAN_ID" "$GATE_ARGS"
rm -f "$PROC/$P_ORPHAN/stat"
reconcile --kill-orphans
assert_eq "" "$(signals)" "a stale gate whose parent cannot be read is not stopped"
assert_ok "and the report says why" matches "not stopped: the parent of no gate" "$OUT"

orphan_fixture 00:20:00 "$ORPHAN_ID" "$GATE_ARGS"
reconcile --kill-orphans
assert_eq "" "$(signals)" "an orphaned gate under the gate limit is not stopped"
assert_ok "and the report says it is under the gate limit" \
  matches "not stopped yet.*gate is 1200s old.*DEVBOX_GATE_ORPHAN_KILL_SECONDS" "$OUT"

orphan_fixture 00:31:00 "$ORPHAN_ID"
reconcile --kill-orphans
assert_eq "" "$(signals)" "orphaned work of the same age that is not a gate keeps the twelve-hour limit"
assert_ok "and the report names that limit" \
  matches "not stopped yet.*1860s old.*43200s DEVBOX_ORPHAN_KILL_SECONDS" "$OUT"

# The setup step's bash -lc runs with no grant by design, so it is not a gate.
orphan_fixture 00:31:00 "$ORPHAN_ID" "bash -lc ${GATE_ENTRY/devbox_verify/devbox_setup}"
reconcile --kill-orphans
assert_eq "" "$(signals)" "the setup step is not a gate and keeps the twelve-hour limit"

orphan_fixture 00:31:00 "$ORPHAN_ID" "$GATE_ARGS"
DEVBOX_GATE_ORPHAN_KILL_SECONDS=7200 reconcile --kill-orphans
assert_eq "" "$(signals)" "DEVBOX_GATE_ORPHAN_KILL_SECONDS is read: under a 7200s limit a 1860s gate keeps running"

orphan_fixture 00:31:00 "$ORPHAN_ID" "$GATE_ARGS"
: >"$SIGNALS"
for bad in 0 30m -5 1.5; do
  env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" FAKE_DOCKER="$FAKE_DOCKER" \
    DOCKER_LOG="$DOCKER_LOG" PSQL_LOG="$PSQL_LOG" DEVBOX_GATE_ORPHAN_KILL_SECONDS="$bad" \
    DEVBOX_KILL_GRACE_SECONDS=1 bash "$RUNNER" reconcile --kill-orphans >/dev/null 2>&1
  assert_eq "2" "$?" "DEVBOX_GATE_ORPHAN_KILL_SECONDS='$bad' is refused"
done
assert_eq "" "$(signals)" "and nothing was stopped on a refused value"

etime() { bash -c "$(awk '/^etime_seconds\(\) \{/,/^\}/' "$RUNNER")"'
  etime_seconds "$1"' _ "$1"; }
assert_eq "93784" "$(etime 1-02:03:04)" "etime with days is read as seconds"
assert_eq "489"   "$(etime 08:09)" "and 08 and 09 are read base ten, never as octal"
assert_eq "43200" "$(etime 12:00:00)" "twelve hours is the default limit exactly"

env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" FAKE_DOCKER="$FAKE_DOCKER" \
  DOCKER_LOG="$DOCKER_LOG" PSQL_LOG="$PSQL_LOG" DEVBOX_ORPHAN_KILL_SECONDS=0 \
  bash "$RUNNER" reconcile --kill-orphans >/dev/null 2>&1
assert_eq "2" "$?" "DEVBOX_ORPHAN_KILL_SECONDS=0 is refused: it would stop every orphan on sight"

# The values are refused before anything is sampled, not misread.
hung_fixture
env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" FAKE_DOCKER="$FAKE_DOCKER" \
  DOCKER_LOG="$DOCKER_LOG" PSQL_LOG="$PSQL_LOG" DEVBOX_IDLE_CPU_PCT=0 \
  bash "$RUNNER" reconcile --reclaim-idle >/dev/null 2>&1
assert_eq "2" "$?" "DEVBOX_IDLE_CPU_PCT=0 is refused: it would call nothing idle"
assert_ok "and nothing was reclaimed on it" test -e "$POOL/grants/$P_HUNG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
