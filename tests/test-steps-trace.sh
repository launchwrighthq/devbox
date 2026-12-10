#!/bin/bash
# The trace of a step in client/share/steps/devbox-steps.
# docs/specs/2026-11-14-learned-selection-design.md section 5.3 holds the
# trace of a step command, section 5.6 the trace lines and their transport,
# section 5.7 the tokens of a Worker or a node child, and section 15 rows D4,
# D4b and A4 the requirements this file checks of the runner's half.
#
# The risks: a read the trace drops, which would carry a step the change
# broke; a path that reaches the map in the wrong form (absolute, through a
# symlink, with an escape left in, relative to a folder the command left); an
# output or a repository database file taken for an input; a step that fails
# because the trace cannot run; and a transport whose chunks do not join back
# into the trace.
#
# strace is a stub on PATH that writes a recorded strace log, in the form
# strace 6.8 prints with -f -y, and runs the command, so the test needs no
# strace and no ptrace. section 14 P3 records the real strace on a devbox
# workspace and in a container with a default seccomp profile.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
STEPS="$REPO/client/share/steps/devbox-steps"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
unset DEVBOX_STEPS_PLAN DEVBOX_STEPS_LOGS DEVBOX_LEDGER DEVBOX_RESUME DEVBOX_LEDGER_TOOLS \
  DEVBOX_TOKENS DEVBOX_WORKER_MEMORY DEVBOX_CGROUP_ROOT DEVBOX_WORKERS DEVBOX_TRACE_DIR NODE_OPTIONS

PROJ="$TMP/project"
BIN="$TMP/bin"
mkdir -p "$PROJ/.devbox" "$PROJ/src" "$BIN"
printf 'DEVBOX_PROJECT=app\n' >"$PROJ/.devbox/config.env"
ROOT="$(cd "$PROJ" && pwd -P)"
KEY=0123456789abcdef  # gitleaks:allow
CGROUP="$TMP/cgroup"
mkdir -p "$CGROUP"
printf '34359738368\n' >"$CGROUP/memory.max"

# The tools of a traced runner step. devbox-trace-hook.mjs is the vitest
# trace hook; this file checks only that the runner hands it to node.
TOOLS="$TMP/tools"
mkdir -p "$TOOLS"
cp "$REPO/client/share/ledger/vitest-ledger.mjs" "$REPO/client/share/ledger/ledger-core.mjs" \
  "$REPO/client/share/ledger/devbox_ledger.py" "$TOOLS/"
printf '// the trace hook\n' >"$TOOLS/devbox-trace-hook.mjs"
TOOLS_NOHOOK="$TMP/tools-nohook"
mkdir -p "$TOOLS_NOHOOK"
cp "$REPO/client/share/ledger/vitest-ledger.mjs" "$REPO/client/share/ledger/ledger-core.mjs" "$TOOLS_NOHOOK/"

# The strace stub: its argv to STRACE_ARGV, then the log of STRACE_FIXTURE
# with @ROOT@ replaced, into the file of -o. STUB_STRACE_FAIL=1 answers as a
# container that forbids ptrace, STUB_STRACE_NO_BPF=1 as an strace without
# --seccomp-bpf, and STUB_STRACE_CUT=1 drops the log's last newline. The
# command runs with STRACED=1, so a case can make it fail under strace alone.
cat >"$BIN/strace" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$STRACE_ARGV"
if [ "${STUB_STRACE_FAIL-}" = 1 ]; then
  echo "strace: ptrace(PTRACE_TRACEME, ...): Operation not permitted" >&2
  exit 1
fi
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --seccomp-bpf)
      if [ "${STUB_STRACE_NO_BPF-}" = 1 ]; then echo "strace: unrecognized option '--seccomp-bpf'" >&2; exit 1; fi
      shift ;;
    -o) out="$2"; shift 2 ;;
    -e) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
if [ "$out" != /dev/null ]; then
  sed "s|@ROOT@|$FIXTURE_ROOT|g" "$STRACE_FIXTURE" >"$out"
  if [ "${STUB_STRACE_CUT-}" = 1 ]; then printf '100   openat(AT_FDCWD</x>, "y' >>"$out"; fi
fi
STRACED=1 exec "$@"
STUB
# A vitest stub that writes a trace of its own, as the trace hook and the
# reporter would, and records the environment a traced runner step gets.
# VITEST_WORKER_TRACE adds the trace file of a threads-pool worker.
cat >"$BIN/vitest" <<'STUB'
#!/bin/bash
{ printf '%s\n' "$@"; echo --end--; } >>"$ARGV_LOG"
printf 'dir=%s root=%s node_options=%s\n' "${DEVBOX_TRACE_DIR-}" "${DEVBOX_TRACE_ROOT-}" "${NODE_OPTIONS-}" >>"$ENV_LOG"
[ -z "${DEVBOX_TRACE_DIR-}" ] || cp "$VITEST_TRACE" "$DEVBOX_TRACE_DIR/vitest-$$.trace"
[ -z "${DEVBOX_TRACE_DIR-}" ] || [ -z "${VITEST_WORKER_TRACE-}" ] \
  || cp "$VITEST_WORKER_TRACE" "$DEVBOX_TRACE_DIR/vitest-$$-2.trace"
STUB
cat >"$BIN/pytest" <<'STUB'
#!/bin/bash
[ "$*" != -VV ] || exit 0
{ printf '%s\n' "$@"; echo --end--; } >>"$ARGV_LOG"
printf 'dir=%s root=%s pythonpath=%s\n' "${DEVBOX_TRACE_DIR-}" "${DEVBOX_TRACE_ROOT-}" "${PYTHONPATH-}" >>"$ENV_LOG"
[ -z "${DEVBOX_TRACE_DIR-}" ] || printf 'read\ttests/test_a.py\tdata/a.json\n' >"$DEVBOX_TRACE_DIR/pytest-$$.trace"
STUB
chmod +x "$BIN/strace" "$BIN/vitest" "$BIN/pytest"
export STRACE_ARGV="$TMP/strace-argv" ARGV_LOG="$TMP/argv.log" ENV_LOG="$TMP/env.log" FIXTURE_ROOT="$ROOT"

plan_step() {
  printf 'step\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$KEY" "$3" "$4" \
    "$(printf '%s' "$5" | base64 | tr -d '\n')" "${6:--}" "${7:-0}"
}
plan_test() { printf 'test\t%s\t%s\n' "$1" "$2"; }

# run_steps <case> <plan file> <directory> [VAR=value...]: sets OUT, ERR, RC.
run_steps() {
  local case="$1" plan="$2" dir="$3"
  shift 3
  LOGS="$TMP/logs-$case"
  RC=0
  OUT="$(cd "$dir" && env PATH="$BIN:$PATH" DEVBOX_TOKENS=4 DEVBOX_CGROUP_ROOT="$CGROUP" \
    DEVBOX_STEPS_PLAN="$plan" DEVBOX_STEPS_LOGS="$LOGS" "$@" "$STEPS" 2>"$TMP/err")" || RC=$?
  ERR="$(cat "$TMP/err")"
}

# The trace of one step from its transport lines: the chunks joined in
# sequence order, base64 then gzip decoded.
decoded_trace() {
  STEP_NAME="$1" awk '$1 == "devbox-steps:" && $2 == "trace" && $3 == ENVIRON["STEP_NAME"] { print $4, $5 }' <<<"$OUT" \
    | sort -n | awk '{ printf "%s", $2 }' | base64 -d | gzip -dc
}

# ── row D4: a step command's trace ───────────────────────────────────────────
#
# The log holds, in order: a read relative to AT_FDCWD's folder, a stat, a
# stat of a file that does not exist (adding it later must change the key), a
# write-only open (an output), a read under node_modules and one under .git, a
# listed folder, the listed project root, a read relative to a directory
# descriptor, a file outside the project, a path through `..`, a path with a
# quote and one with UTF-8 bytes in octal, a child that prints before the
# clone that made it returns and changes its own folder with chdir, a stat
# of a folder, a failed execve under node_modules, and a duplicate read.

cat >"$TMP/fixture.strace" <<'LOG'
100   execve("/usr/bin/bash", ["bash", "/tmp/devbox-steps.x/build.sh"], 0x7ffd0000 /* 20 vars */) = 0
100   openat(AT_FDCWD<@ROOT@>, "src/a.ts", O_RDONLY|O_CLOEXEC) = 3<@ROOT@/src/a.ts>
100   newfstatat(AT_FDCWD<@ROOT@>, "tsconfig.json", {st_mode=S_IFREG|0644, st_size=10, ...}, 0) = 0
100   statx(AT_FDCWD<@ROOT@>, "src/missing.tsx", AT_STATX_SYNC_AS_STAT, STATX_ALL, 0x7ffd0000) = -1 ENOENT (No such file or directory)
100   openat(AT_FDCWD<@ROOT@>, "dist/out.js", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 4<@ROOT@/dist/out.js>
100   openat(AT_FDCWD<@ROOT@>, "node_modules/typescript/lib/tsc.js", O_RDONLY) = 5<@ROOT@/node_modules/typescript/lib/tsc.js>
100   openat(AT_FDCWD<@ROOT@>, ".git/HEAD", O_RDONLY) = 6<@ROOT@/.git/HEAD>
100   openat(AT_FDCWD<@ROOT@>, "src", O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_DIRECTORY) = 7<@ROOT@/src>
100   getdents64(7<@ROOT@/src>, 0x55550000 /* 4 entries */, 32768) = 112
100   openat(AT_FDCWD<@ROOT@>, ".", O_RDONLY|O_DIRECTORY) = 8<@ROOT@>
100   getdents64(8<@ROOT@>, 0x55550000 /* 9 entries */, 32768) = 300
100   openat(7<@ROOT@/src>, "b.ts", O_RDONLY) = 9<@ROOT@/src/b.ts>
100   openat(AT_FDCWD<@ROOT@>, "/etc/hostname", O_RDONLY) = 10</etc/hostname>
100   openat(AT_FDCWD<@ROOT@>, "src/../package.json", O_RDONLY) = 11<@ROOT@/package.json>
100   openat(AT_FDCWD<@ROOT@>, "src/with\"quote.ts", O_RDONLY) = -1 ENOENT (No such file or directory)
100   openat(AT_FDCWD<@ROOT@>, "src/caf\303\251.ts", O_RDONLY) = -1 ENOENT (No such file or directory)
100   clone(child_stack=NULL, flags=CLONE_CHILD_CLEARTID|CLONE_CHILD_SETTID|SIGCHLD <unfinished ...>
101   chdir("lib")                      = 0
101   open("util.ts", O_RDONLY)         = 3<@ROOT@/lib/util.ts>
100   <... clone resumed>, child_tidptr=0x7f000000) = 101
100   --- SIGCHLD {si_signo=SIGCHLD, si_code=CLD_EXITED, si_pid=101, si_uid=1000, si_status=0} ---
100   stat("README.md", {st_mode=S_IFREG|0644, st_size=10, ...}) = 0
100   execve("./node_modules/.bin/eslint", ["eslint"], 0x7ffd0000 /* 1 var */) = -1 ENOENT (No such file or directory)
100   newfstatat(AT_FDCWD<@ROOT@>, "src", {st_mode=S_IFDIR|0755, st_size=4096, ...}, 0) = 0
100   openat(AT_FDCWD<@ROOT@>, "src/a.ts", O_RDONLY) = 3<@ROOT@/src/a.ts>
LOG
WANT="$(printf '%s\n' \
  $'list\t-\t./' \
  $'list\t-\tsrc/' \
  $'read\t-\tREADME.md' \
  $'read\t-\tlib/util.ts' \
  $'read\t-\tpackage.json' \
  $'read\t-\tsrc/a.ts' \
  $'read\t-\tsrc/b.ts' \
  $'read\t-\tsrc/caf\303\251.ts' \
  $'read\t-\tsrc/missing.tsx' \
  $'read\t-\tsrc/with"quote.ts' \
  $'read\t-\ttsconfig.json' \
  $'setup\t-')"
export STRACE_FIXTURE="$TMP/fixture.strace"

{
  plan_step build run - - 'echo built' - 1
  plan_step lint run - - 'echo linted' - 0
  plan_step kept carry - - 'echo kept' - 1
} >"$TMP/trace.plan"
: >"$STRACE_ARGV"
run_steps trace "$TMP/trace.plan" "$PROJ"
assert_eq "0" "$RC" "a traced step runs: $ERR"
assert_ok "the traced step's command ran under strace" grep -qx 'built' "$LOGS/build.log"
assert_eq "-f -qq -y --seccomp-bpf -e trace=%file,getdents64,?getdents,fchdir,clone,?clone3,?fork,?vfork -o /dev/null true" \
  "$(sed -n 1p "$STRACE_ARGV")" "the probe runs strace with the options of the step, on true"
assert_ok "the step runs under strace -f -qq -y --seccomp-bpf with its log in the trace folder" \
  grep -q "^-f -qq -y --seccomp-bpf -e trace=[^ ]* -o $LOGS/trace/build/strace.log bash " "$STRACE_ARGV"
assert_eq "2" "$(wc -l <"$STRACE_ARGV" | tr -d ' ')" "strace runs twice, the probe and the one traced step: not for a trace 0 step, not for a carried one"
assert_eq "$WANT" "$(decoded_trace build)" \
  "the trace holds each read, stat and listing inside the project, repository-relative, once, and one setup line"
assert_eq "1" "$(grep -c '^devbox-steps: trace build ' <<<"$OUT")" "a small trace is one chunk"
assert_ok "the chunk's sequence number is 1" grep -q '^devbox-steps: trace build 1 [A-Za-z0-9+/=]*$' <<<"$OUT"
assert_eq "0" "$(grep -c '^devbox-steps: trace \(lint\|kept\) ' <<<"$OUT")" "a step with trace 0 and a carried step have no trace lines"
assert_ok "the trace lines come before the result lines" test \
  "$(grep -n '^devbox-steps: trace ' <<<"$OUT" | tail -1 | cut -d: -f1)" -lt "$(grep -n '^devbox-steps: result ' <<<"$OUT" | head -1 | cut -d: -f1)"
assert_fail "the strace log is removed once it is read" test -e "$LOGS/trace/build/strace.log"

# -y prints the project directory with its symlinks resolved: a project
# reached through a symlink gets the same repository-relative trace.
ln -s "$PROJ" "$TMP/link"
plan_step build run - - 'echo built' - 1 >"$TMP/one.plan"
run_steps symlink "$TMP/one.plan" "$TMP/link"
assert_eq "$WANT" "$(decoded_trace build)" "a project reached through a symlink gets the same trace"

# A dir= step starts in its folder, and its trace stays repository-relative.
mkdir -p "$PROJ/service"
cat >"$TMP/dir.strace" <<'LOG'
200   openat(AT_FDCWD<@ROOT@/service>, "app.py", O_RDONLY) = 3<@ROOT@/service/app.py>
200   stat("conf.toml", {st_mode=S_IFREG|0644, st_size=10, ...}) = 0
LOG
plan_step svc run - - 'pwd' service/ 1 >"$TMP/dir.plan"
run_steps dir "$TMP/dir.plan" "$PROJ" STRACE_FIXTURE="$TMP/dir.strace"
assert_ok "a dir= step runs in its folder under strace" grep -qx "$ROOT/service\|$PROJ/service" "$LOGS/svc.log"
assert_eq "$(printf '%s\n' $'read\t-\tservice/app.py' $'read\t-\tservice/conf.toml')" "$(decoded_trace svc)" \
  "a dir= step's reads are relative to the project root, a relative stat to the step's folder"

# 4.0.1 D3 and D3b: a test that runs `git rev-parse` reads the git database
# of the workspace, the `.git` file of a worktree and `.git-common/`, which
# change with every commit, so a commit selected the step. strace follows the
# shell and git, so neither marks the step partial, and every read under
# `.git` or `.git-common` is dropped.
cat >"$TMP/git.strace" <<'LOG'
300   execve("/bin/sh", ["sh", "-c", "git rev-parse --short HEAD"], 0x7ffd0000 /* 20 vars */) = 0
300   execve("/usr/bin/git", ["git", "rev-parse", "--short", "HEAD"], 0x7ffd0000 /* 20 vars */) = 0
300   newfstatat(AT_FDCWD<@ROOT@>, ".git", {st_mode=S_IFREG|0644, st_size=40, ...}, 0) = 0
300   openat(AT_FDCWD<@ROOT@>, ".git", O_RDONLY) = 3<@ROOT@/.git>
300   openat(AT_FDCWD<@ROOT@>, ".git-common/HEAD", O_RDONLY) = 4<@ROOT@/.git-common/HEAD>
300   openat(AT_FDCWD<@ROOT@>, ".git-common/worktrees/app/HEAD", O_RDONLY) = 5<@ROOT@/.git-common/worktrees/app/HEAD>
300   openat(AT_FDCWD<@ROOT@>, ".git-common/refs/heads", O_RDONLY|O_DIRECTORY) = 6<@ROOT@/.git-common/refs/heads>
300   getdents64(6<@ROOT@/.git-common/refs/heads>, 0x55550000 /* 3 entries */, 32768) = 80
300   newfstatat(AT_FDCWD<@ROOT@>, ".git-common", {st_mode=S_IFDIR|0755, st_size=4096, ...}, 0) = 0
300   openat(AT_FDCWD<@ROOT@>, ".github/workflows/ci.yml", O_RDONLY) = 7<@ROOT@/.github/workflows/ci.yml>
300   openat(AT_FDCWD<@ROOT@>, "package.json", O_RDONLY) = 8<@ROOT@/package.json>
LOG
run_steps git "$TMP/one.plan" "$PROJ" STRACE_FIXTURE="$TMP/git.strace"
assert_eq "$(printf '%s\n' $'read\t-\t.github/workflows/ci.yml' $'read\t-\tpackage.json')" "$(decoded_trace build)" \
  "4.0.1 D3b: the strace trace drops every read under .git and .git-common, keeps .github, and sh -c marks nothing partial"

# A log whose last line was cut marks the trace partial.
run_steps cut "$TMP/one.plan" "$PROJ" STUB_STRACE_CUT=1
assert_ok "a trace cut short is marked partial" grep -qx $'partial\t-\ttrace cut short' <<<"$(decoded_trace build)"

# An strace without --seccomp-bpf traces with the plain form.
: >"$STRACE_ARGV"
run_steps nobpf "$TMP/one.plan" "$PROJ" STUB_STRACE_NO_BPF=1
assert_eq "0" "$RC" "a traced step runs with an strace that has no --seccomp-bpf: $ERR"
assert_ok "the step runs under strace without --seccomp-bpf" grep -q "^-f -qq -y -e trace=[^ ]* -o $LOGS/trace/build/strace.log bash " "$STRACE_ARGV"
assert_eq "$WANT" "$(decoded_trace build)" "the plain form gives the same trace"

# ── the transport of a large trace, and a traced runner step ─────────────────

head -c 120000 /dev/urandom | od -An -tx1 | tr -d ' \n' | fold -w 40 \
  | awk '{ printf "read\tsrc/t1.test.ts\tsrc/%s.ts\n", $0 }' >"$TMP/vitest.trace"
printf 'read\tsrc/t1.test.ts\tsrc/shared.ts\nread\tsrc/t1.test.ts\tsrc/shared.ts\n' >>"$TMP/vitest.trace"
export VITEST_TRACE="$TMP/vitest.trace"
plan_step unit run vitest - 'npx vitest run' - 1 >"$TMP/vitest.plan"
cat >"$BIN/npx" <<'STUB'
#!/bin/bash
exec "$@"
STUB
chmod +x "$BIN/npx"
: >"$ARGV_LOG"
: >"$ENV_LOG"
run_steps vitest "$TMP/vitest.plan" "$PROJ" DEVBOX_LEDGER_TOOLS="$TOOLS" NODE_OPTIONS=--max-old-space-size=512
assert_eq "0" "$RC" "a traced vitest step runs: $ERR"
assert_eq "dir=$LOGS/trace/unit root=$PROJ node_options=--import=\"$TOOLS/devbox-trace-hook.mjs\" --max-old-space-size=512" "$(cat "$ENV_LOG")" \
  "a traced vitest step gets DEVBOX_TRACE_DIR, DEVBOX_TRACE_ROOT and the trace hook first in NODE_OPTIONS, which keeps its own options"
assert_eq "$(printf '%s\n' run --reporter=default --reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs --maxWorkers=4)" \
  "$(awk '$0 == "--end--" { exit } { print }' "$ARGV_LOG")" "a traced vitest step gets the reporter with no ledger, for its module graph"
chunks="$(grep -c '^devbox-steps: trace unit ' <<<"$OUT")"
assert_ok "a trace of 6000 random paths goes in more than one chunk ($chunks)" test "$chunks" -gt 1
assert_eq "$(seq 1 "$chunks")" "$(awk '$2 == "trace" && $3 == "unit" { print $4 }' <<<"$OUT")" "the chunks are numbered from 1, in order"
assert_eq "0" "$(awk '$2 == "trace" && length($5) > 65536' <<<"$OUT" | wc -l | tr -d ' ')" "no chunk is longer than 65536 characters"
assert_eq "$(LC_ALL=C sort -u "$TMP/vitest.trace")" "$(decoded_trace unit)" "the chunks join into the sorted, de-duplicated trace"

: >"$ENV_LOG"
: >"$ARGV_LOG"
plan_step py run pytest - 'pytest -q' - 1 >"$TMP/pytest.plan"
run_steps pytest "$TMP/pytest.plan" "$PROJ" DEVBOX_LEDGER_TOOLS="$TOOLS" PYTHONPATH=/opt/site
assert_eq "0" "$RC" "a traced pytest step runs: $ERR"
assert_eq "dir=$LOGS/trace/py root=$PROJ pythonpath=$TOOLS:/opt/site" "$(cat "$ENV_LOG")" \
  "a traced pytest step gets DEVBOX_TRACE_DIR, DEVBOX_TRACE_ROOT and the plug-in on PYTHONPATH with no ledger"
assert_eq $'read\ttests/test_a.py\tdata/a.json' "$(decoded_trace py)" "the plug-in's trace file reaches the client"
# The plug-in writes the trace, so a traced pytest step loads it with no ledger.
assert_eq "$(printf '%s\n' -q -p devbox_ledger)" "$(awk '$0 == "--end--" { exit } { print }' "$ARGV_LOG")" \
  "a traced pytest step gets -p devbox_ledger with no ledger"

# A dir= step runs in its folder, and every path of its trace stays relative
# to the repository root, so DEVBOX_TRACE_ROOT is the root, never the folder.
mkdir -p "$PROJ/service"
for runner in pytest vitest; do
  : >"$ARGV_LOG"
  : >"$ENV_LOG"
  plan_step svc run "$runner" - "$runner -q" service/ 1 >"$TMP/dir-$runner.plan"
  run_steps "dir-$runner" "$TMP/dir-$runner.plan" "$PROJ" DEVBOX_LEDGER_TOOLS="$TOOLS" PYTHONPATH=/opt/site
  assert_eq "0" "$RC" "a traced dir= $runner step runs: $ERR"
  assert_ok "a traced dir= $runner step gets DEVBOX_TRACE_ROOT set to the repository root" \
    grep -q "^dir=$LOGS/trace/svc root=$PROJ " "$ENV_LOG"
  [ "$runner" = vitest ] || assert_eq "$(printf '%s\n' -q -p devbox_ledger)" \
    "$(awk '$0 == "--end--" { exit } { print }' "$ARGV_LOG")" "a traced dir= pytest step gets -p devbox_ledger with no ledger"
done

# ── row A4: a Worker or node child that confirmed (section 5.7) ──────────────

# The reporter's trace holds the tokened partial lines the parent hook writes.
# The worker's trace holds the covered lines the hook in a Worker or child
# writes, in another file, as a real Worker does. a.test.ts has a confirmed
# token; b.test.ts two that no covered line confirms, one with a covered line
# of another token and one whose token is confirmed for another file;
# c.test.ts and d.test.ts a malformed token line, which a covered line of the
# same text must not confirm; z.test.ts a covered line with no partial line.
printf '%s\n' \
  $'read\tsrc/a.test.ts\tsrc/a.ts' \
  $'partial\tsrc/a.test.ts\tworker_threads\ttok-a.0001' \
  $'read\tsrc/b.test.ts\tsrc/b.ts' \
  $'partial\tsrc/b.test.ts\tchild_process\ttok-b.0001' \
  $'partial\tsrc/b.test.ts\tchild_process\ttok-b.0002' \
  $'partial\tsrc/c.test.ts\tworker_threads\ttok/c.0001' \
  $'partial\tsrc/d.test.ts\tworker_threads\ttok-d.0001\textra' \
  $'partial\tsrc/e.test.ts\tchild_process' >"$TMP/token.trace"
printf '%s\n' \
  $'covered\tsrc/a.test.ts\ttok-a.0001' \
  $'read\tsrc/a.test.ts\tsrc/worker.ts' \
  $'covered\tsrc/b.test.ts\ttok-b.9999' \
  $'covered\tsrc/e.test.ts\ttok-b.0002' \
  $'covered\tsrc/c.test.ts\ttok/c.0001' \
  $'covered\tsrc/d.test.ts\ttok-d.0001\textra' \
  $'covered\tsrc/z.test.ts\ttok-z.0001' >"$TMP/token-worker.trace"
run_steps token "$TMP/vitest.plan" "$PROJ" DEVBOX_LEDGER_TOOLS="$TOOLS" \
  VITEST_TRACE="$TMP/token.trace" VITEST_WORKER_TRACE="$TMP/token-worker.trace"
assert_eq "0" "$RC" "a traced vitest step with Worker tokens runs: $ERR"
TOKEN_WANT="$(printf '%s\n' \
  $'partial\tsrc/b.test.ts\tchild_process' \
  $'partial\tsrc/c.test.ts\tworker_threads' \
  $'partial\tsrc/d.test.ts\tworker_threads' \
  $'partial\tsrc/e.test.ts\tchild_process' \
  $'read\tsrc/a.test.ts\tsrc/a.ts' \
  $'read\tsrc/a.test.ts\tsrc/worker.ts' \
  $'read\tsrc/b.test.ts\tsrc/b.ts')"
assert_eq "$TOKEN_WANT" "$(decoded_trace unit)" \
  "the runner drops a confirmed token's partial line and every covered line, keeps each unconfirmed or malformed one as a plain partial line, and sends no token"

# ── row D4b: a step that cannot be traced runs untraced ──────────────────────

# A PATH of every program but strace.
SYSBIN="$TMP/sysbin"
mkdir -p "$SYSBIN"
for f in /usr/local/bin/* /usr/bin/* /bin/*; do
  [ -x "$f" ] && [ "${f##*/}" != strace ] && [ ! -e "$SYSBIN/${f##*/}" ] && ln -s "$f" "$SYSBIN/${f##*/}"
done
mkdir -p "$TMP/bin-nostrace"
RC=0
OUT="$(cd "$PROJ" && env PATH="$TMP/bin-nostrace:$SYSBIN" DEVBOX_TOKENS=4 DEVBOX_CGROUP_ROOT="$CGROUP" \
  DEVBOX_STEPS_PLAN="$TMP/one.plan" DEVBOX_STEPS_LOGS="$TMP/logs-nostrace" "$STEPS" 2>"$TMP/err")" || RC=$?
assert_eq "0" "$RC" "a traced step runs with no strace installed: $(cat "$TMP/err")"
assert_ok "with no strace one line names the step and the reason" grep -qx 'devbox-steps: untraced build strace is not installed' <<<"$OUT"
assert_ok "the step still ran" grep -qx 'built' "$TMP/logs-nostrace/build.log"
assert_eq "0" "$(grep -c '^devbox-steps: trace ' <<<"$OUT")" "an untraced step has no trace lines"

run_steps noattach "$TMP/one.plan" "$PROJ" STUB_STRACE_FAIL=1
assert_eq "0" "$RC" "a traced step runs where strace cannot attach: $ERR"
assert_ok "where strace cannot attach one line names the step and strace's own reason" \
  grep -qx 'devbox-steps: untraced build strace cannot attach: strace: ptrace(PTRACE_TRACEME, ...): Operation not permitted' <<<"$OUT"
assert_ok "the step still ran, untraced" grep -qx 'built' "$LOGS/build.log"
assert_ok "the step log names the reason too" grep -q 'build runs untraced: strace cannot attach' "$LOGS/build.log"
assert_eq "0" "$(grep -c '^devbox-steps: trace ' <<<"$OUT")" "a step strace cannot attach to has no trace lines"

# A traced setuid program loses its privilege: sudo under strace answered
# "effective uid is not 0" (P3). The step runs again untraced.
cp /bin/true "$TMP/suid-prog"
chmod 4755 "$TMP/suid-prog"
printf '300   execve("%s", ["suid-prog"], 0x7ffd0000 /* 1 var */) = 0\n' "$TMP/suid-prog" >"$TMP/suid.strace"
plan_step admin run - - "echo ran; [ -z \"\${STRACED-}\" ]" - 1 >"$TMP/suid.plan"
run_steps suid "$TMP/suid.plan" "$PROJ" STRACE_FIXTURE="$TMP/suid.strace"
assert_eq "0" "$RC" "a step that fails under strace because it runs a setuid program passes untraced: $ERR"
assert_ok "one line names the setuid program" grep -qx "devbox-steps: untraced admin it runs $TMP/suid-prog, which strace stops from gaining its privilege" <<<"$OUT"
assert_eq "2" "$(grep -cx 'ran' "$LOGS/admin.log")" "the step ran twice, traced and then untraced"
assert_eq "0" "$(grep -c '^devbox-steps: trace ' <<<"$OUT")" "a step that ran again untraced has no trace lines"

plan_step bad run - - 'exit 3' - 1 >"$TMP/fail.plan"
run_steps fail "$TMP/fail.plan" "$PROJ" STRACE_FIXTURE="$TMP/dir.strace"
assert_eq "1" "$RC" "a traced step that fails on its own fails"
assert_ok "its code is its own" grep -q '^devbox-steps: result bad fail [0-9]* 3$' <<<"$OUT"
assert_ok "a failed step's trace still reaches the client" grep -q '^devbox-steps: trace bad 1 ' <<<"$OUT"

: >"$ENV_LOG"
run_steps nohook "$TMP/vitest.plan" "$PROJ" DEVBOX_LEDGER_TOOLS="$TOOLS_NOHOOK"
assert_eq "0" "$RC" "a vitest step with trace 1 and no trace hook runs: $ERR"
assert_ok "with no trace hook one line names it" grep -qx 'devbox-steps: untraced unit DEVBOX_LEDGER_TOOLS holds no devbox-trace-hook.mjs' <<<"$OUT"
assert_eq "dir= root= node_options=" "$(cat "$ENV_LOG")" "an untraced vitest step gets no trace folder and no hook"

# ── row R4: the image holds strace, with a probe ─────────────────────────────

assert_ok "Dockerfile.base installs strace on its one apt-get line" \
  grep -qxF "    strace \\" "$REPO/server/workspace/Dockerfile.base"
assert_ok "base.probe checks strace as a program" grep -qx 'strace' "$REPO/server/workspace/base.probe"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
