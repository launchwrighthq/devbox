#!/bin/bash
# The batches of a long file list in client/share/steps/devbox-steps.
#
# MEASURED: a vitest step of a few thousand files composed a command over 131072 bytes,
# and `npx vitest run` exited 249 after 4 seconds and printed nothing. npx
# starts the bin through `sh -c` with every argument joined into one string,
# and Linux refuses one argument string over 131072 bytes with E2BIG. The
# runner now splits a list whose command passes BATCH_BYTES into batches and
# runs the step command once per batch.
#
# The risks: a list that fits whose command changes; a batch whose command
# still passes the cap; a file that runs twice or never; a failed batch that
# stops the next one, or a step that passes with a failed batch; a batch that
# loses the plug-in, the worker option, DEVBOX_WORKERS or the trace hook, or
# gets the hook twice; and a later batch that truncates or replaces the ledger
# lines or the trace files of an earlier one. The waves of a runner step that
# starts below its fair share run through the same batches, and carry the
# same risks, with two more: a later wave that does not get the workers freed
# since the first, and a step that runs in waves with no memory pressure.
#
# npx is a stub that joins its arguments into one string for sh -c, as npm's
# npx does, so a list over the cap really fails with E2BIG. vitest is a node
# stub that writes ledger lines and trace files with the real ledger-core.mjs
# writers the reporter and the hook use. node and python3 are required, and a
# missing one FAILS this file, never skips it.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
STEPS="$REPO/client/share/steps/devbox-steps"
TOOLS="$REPO/client/share/ledger"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
unset DEVBOX_STEPS_PLAN DEVBOX_STEPS_LOGS DEVBOX_LEDGER DEVBOX_RESUME DEVBOX_LEDGER_TOOLS \
  DEVBOX_TOKENS DEVBOX_WORKER_MEMORY DEVBOX_CGROUP_ROOT DEVBOX_WORKERS DEVBOX_TRACE_DIR NODE_OPTIONS \
  DEVBOX_STEP_MEMORY DEVBOX_MEMINFO PYTHONPATH

PROJ="$TMP/project"
BIN="$TMP/bin"
mkdir -p "$PROJ/.devbox" "$BIN"
printf 'DEVBOX_PROJECT=app\n' >"$PROJ/.devbox/config.env"
KEY=0123456789abcdef  # a fixture machine id: gitleaks:allow
CGROUP="$TMP/cgroup"
mkdir -p "$CGROUP"
printf '34359738368\n' >"$CGROUP/memory.max"

if command -v node >/dev/null 2>&1; then
  _pass "node is on PATH"
else
  _fail "node is on PATH" "the vitest stub runs the real ledger writers under node; a missing one fails this file"
fi
if command -v python3 >/dev/null 2>&1; then
  _pass "python3 is on PATH"
else
  _fail "python3 is on PATH" "the pytest trace write runs under python3; a missing one fails this file"
fi

cat >"$BIN/npx" <<'STUB'
#!/bin/bash
# As npm's npx: the bin and every argument joined into one string for sh -c.
exec sh -c "$*"
STUB
# One CALLS_LOG line per call, every file argument to FILES_LOG, the ledger
# lines of the reporter's FileRecorder, and with DEVBOX_TRACE_DIR a worker's
# trace through TraceWriter and the reporter's graph through TraceBlockWriter.
# STUB_PID stands for the pid, so two calls can share one as a recycled pid
# would. STUB_FAIL is `<file>:<code>,...`: those files fail, and the call exits
# with the code of its first failed file. STUB_SLEEP is the seconds each call
# takes, so the steps beside it can end while a wave runs.
cat >"$BIN/vitest" <<'STUB'
#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
(async () => {
  if (process.env.STUB_SLEEP) await new Promise((r) => setTimeout(r, Number(process.env.STUB_SLEEP) * 1000));
  const args = process.argv.slice(2);
  const files = args.filter((a) => a !== 'run' && !a.startsWith('--'));
  const opts = args.filter((a) => a.startsWith('--'));
  fs.appendFileSync(process.env.CALLS_LOG,
    `call files=${files.length} opts=${opts.join(' ')} workers=${process.env.DEVBOX_WORKERS ?? ''} node_options=${process.env.NODE_OPTIONS ?? ''}\n`);
  fs.appendFileSync(process.env.FILES_LOG, files.map((f) => `${f}\n`).join(''));
  const fail = new Map((process.env.STUB_FAIL ?? '').split(',').filter(Boolean).map((p) => {
    const i = p.lastIndexOf(':');
    return [p.slice(0, i), Number(p.slice(i + 1))];
  }));
  const core = await import(path.join(process.cwd(), 'node_modules/.devbox-ledger/ledger-core.mjs'));
  let code = 0;
  const rec = process.env.DEVBOX_LEDGER
    ? new core.FileRecorder({ ledger: process.env.DEVBOX_LEDGER, runner: 'vitest', root: core.findProjectRoot(process.cwd()) })
    : null;
  for (const f of files) {
    const failed = fail.has(f);
    if (failed && code === 0) code = fail.get(f);
    if (rec) { rec.begin(f, path.resolve(f)); rec.end(f, failed ? 'fail' : 'pass'); }
  }
  const dir = process.env.DEVBOX_TRACE_DIR;
  if (dir) {
    const pid = Number(process.env.STUB_PID || process.pid);
    const worker = new core.TraceWriter(path.join(dir, core.traceFileName('vitest', pid, 1)));
    const graph = new core.TraceBlockWriter(path.join(dir, core.traceFileName('vitest', pid, 0)));
    for (const f of files) {
      worker.write(`read\t${f}\tdata/fixture.json\n`);
      graph.add(`read\t${f}\tsrc/helper.ts\n`);
    }
    graph.close();
  }
  process.exitCode = code;
})();
STUB
cat >"$BIN/pytest" <<'STUB'
#!/bin/bash
if [ "$*" = -VV ]; then
  printf 'pytest 0.0.0\nregistered third-party plugins:\n  pytest-xdist-0.0.0 at /opt/site/xdist/plugin.py\n'
  exit 0
fi
[ -z "${STUB_SLEEP-}" ] || sleep "$STUB_SLEEP"
n=0
for a in "$@"; do case "$a" in src/*) n=$((n + 1)); printf '%s\n' "$a" >>"$FILES_LOG" ;; esac; done
printf 'call files=%s argv0=%s %s %s %s workers=%s pythonpath=%s\n' "$n" "$1" "$2" "$3" "$4" "${DEVBOX_WORKERS-}" "${PYTHONPATH-}" >>"$CALLS_LOG"
STUB
chmod +x "$BIN/npx" "$BIN/vitest" "$BIN/pytest"

plan_step() {
  printf 'step\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$KEY" "$3" "$4" \
    "$(printf '%s' "$5" | base64 | tr -d '\n')" "${6:--}" "${7:-0}"
}

# write_plan <plan> <runner> <command> <trace> <files file>: one narrow step
# `test` over the files of <files file>, one per line.
write_plan() {
  { plan_step test narrow "$2" - "$3" - "$4"; awk '{ printf "file\ttest\t%s\n", $0 }' "$5"; } >"$1"
}

# run_steps <case> <plan> [VAR=value...]: sets OUT, RC, LOGS, LEDGER and the
# call logs of the stubs, fresh for each case. A case whose ledger a test
# wrote before keeps it.
run_steps() {
  local case="$1" plan="$2"
  shift 2
  LOGS="$TMP/logs-$case"
  LEDGER="$TMP/ledger-$case"
  CALLS_LOG="$TMP/calls-$case" FILES_LOG="$TMP/files-$case"
  [ -f "$LEDGER" ] || printf 'key\t%s\nresume\t0\n' "$KEY" >"$LEDGER"
  : >"$CALLS_LOG"
  : >"$FILES_LOG"
  RC=0
  OUT="$(cd "$PROJ" && env PATH="$BIN:$PATH" DEVBOX_TOKENS=4 DEVBOX_CGROUP_ROOT="$CGROUP" \
    DEVBOX_STEPS_PLAN="$plan" DEVBOX_STEPS_LOGS="$LOGS" DEVBOX_LEDGER="$LEDGER" DEVBOX_LEDGER_TOOLS="$TOOLS" \
    CALLS_LOG="$CALLS_LOG" FILES_LOG="$FILES_LOG" "$@" "$STEPS" 2>"$TMP/err")" || RC=$?
}

# The commands the step log names, without the `devbox-steps: ` prefix.
logged_commands() { sed -n 's/^devbox-steps: \(npx \|vitest \|pytest \)/\1/p' "$LOGS/test.log"; }

# 3000 files of 46 to 47 bytes: a command of about 145000 bytes, over the
# 131072 one argument may hold, so npx fails on it unbatched.
LONG="$TMP/long.list"
for i in $(seq -w 1 3000); do printf 'src/feature-%s/component-%s-module.test.ts\n' "$i" "$i"; done >"$LONG"
FIRST="$(head -1 "$LONG")" LAST="$(tail -1 "$LONG")"

# ── a list that fits runs as one command, unchanged ──────────────────────────

SHORT="$TMP/short.list"
printf '%s\n' src/a.test.ts src/b.test.ts 'src/with space.test.ts' >"$SHORT"
write_plan "$TMP/short.plan" vitest 'vitest run' 0 "$SHORT"
run_steps short "$TMP/short.plan"
assert_eq "0" "$RC" "a list that fits passes"
assert_eq "1" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "a list that fits runs one command"
assert_eq "vitest run --reporter=default --reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs --maxWorkers=3 src/a.test.ts src/b.test.ts src/with\\ space.test.ts" \
  "$(logged_commands)" "the command of a list that fits is the plug-in, the worker option and each file through printf %q, as before batches"
assert_eq "0" "$(grep -c 'batch' "$LOGS/test.log")" "a list that fits writes no batch line"
assert_eq "src/a.test.ts|src/b.test.ts|src/with space.test.ts" "$(paste -sd '|' "$FILES_LOG")" \
  "the runner gets the three files as three words, the one with a space whole"

# ── a list over the budget runs in batches ───────────────────────────────────

write_plan "$TMP/long.plan" vitest 'npx vitest run' 0 "$LONG"
run_steps long "$TMP/long.plan"
assert_eq "0" "$RC" "a list of 3000 files passes through npx, which joins its arguments into one string"
calls="$(wc -l <"$CALLS_LOG" | tr -d ' ')"
assert_eq "2" "$calls" "the 3000 files run in two batches"
assert_eq "$(sort "$LONG")" "$(sort "$FILES_LOG")" "every file runs, and runs once"
assert_eq "$(cat "$LONG")" "$(cat "$FILES_LOG")" "the batches keep the order of the list"
over="$(logged_commands | awk 'length($0) > 98304' | wc -l | tr -d ' ')"
assert_eq "0" "$over" "every batch's command is at most 98304 bytes"
assert_eq "2" "$(grep -c -- '--reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs --maxWorkers=4' "$CALLS_LOG")" \
  "each batch gets the ledger reporter and the worker option of the step"
assert_eq "2" "$(grep -c 'workers=4 node_options=$' "$CALLS_LOG")" "each batch gets DEVBOX_WORKERS and no trace hook"
reason="$(grep '^devbox-steps: test lists ' "$LOGS/test.log")"
bytes="$(sed -n 's/.* a command of \([0-9]*\) bytes.*/\1/p' <<<"$reason")"
assert_eq "devbox-steps: test lists 3000 files, a command of $bytes bytes, over the 98304 this runner allows below the 131072 one argument may hold when a wrapper such as npx joins the command into one, so it runs in 2 batches" \
  "$reason" "the reason line names the list, its bytes and the batch count"
assert_ok "the command of the whole list, $bytes bytes, is over the 131072 one argument may hold" test "${bytes:-0}" -gt 131072
b1="$(sed -n 's/^devbox-steps: test batch 1 of 2, \([0-9]*\) files$/\1/p' "$LOGS/test.log")"
b2="$(sed -n 's/^devbox-steps: test batch 2 of 2, \([0-9]*\) files$/\1/p' "$LOGS/test.log")"
assert_eq "3000" "$((${b1:-0} + ${b2:-0}))" "one start line per batch, whose file counts sum to the list ($b1 + $b2)"
assert_ok "the one step that runs streams its batch lines too" grep -qx "devbox-steps: test batch 2 of 2, $b2 files" <<<"$OUT"
assert_eq "3000" "$(awk -F '\t' '$1 == "file" && $4 == "pass"' "$LEDGER" | wc -l | tr -d ' ')" \
  "the ledger holds a pass line for every file of both batches"
assert_eq "start pass" "$(awk -F '\t' '$1 == "step" { o = o (o == "" ? "" : " ") $3 } END { print o }' "$LEDGER")" \
  "the step writes one start and one pass, not one per batch"
assert_ok "the step's result line passes" grep -q '^devbox-steps: result test pass [0-9]* 0$' <<<"$OUT"

# The whole list as one command, as the runner ran it before batches: the
# words reach npx apart, and npx's one joined string meets the cap.
mapfile -t long_files <"$LONG"
rc=0
(cd "$PROJ" && PATH="$BIN:$PATH" CALLS_LOG=/dev/null FILES_LOG=/dev/null npx vitest run "${long_files[@]}") \
  >/dev/null 2>"$TMP/e2big" || rc=$?
assert_ok "the whole list as one npx command fails here with E2BIG (code $rc)" grep -q 'Argument list too long' "$TMP/e2big"

# ── a failed batch: the next one still runs, and the step fails ─────────────

write_plan "$TMP/fail.plan" vitest 'npx vitest run' 0 "$LONG"
run_steps fail "$TMP/fail.plan" STUB_FAIL="$FIRST:1,$LAST:3"
assert_eq "1" "$RC" "a failed batch fails the gate"
assert_eq "2" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "the second batch runs after the first failed"
assert_eq "3000" "$(sort -u "$FILES_LOG" | wc -l | tr -d ' ')" "every file runs after a failure"
assert_ok "the result line is the first failed batch's code, 1, not the second's, 3" \
  grep -q '^devbox-steps: result test fail [0-9]* 1$' <<<"$OUT"
assert_ok "the log names the first batch's failure" grep -qx 'devbox-steps: test batch 1 of 2 failed with code 1' "$LOGS/test.log"
assert_ok "the log names the second batch's failure" grep -qx 'devbox-steps: test batch 2 of 2 failed with code 3' "$LOGS/test.log"
assert_eq "fail" "$(FILE="$FIRST" awk -F '\t' '$1 == "file" && $3 == ENVIRON["FILE"] { s = $4 } END { print s }' "$LEDGER")" \
  "the ledger records the first batch's failed file"
assert_eq "fail" "$(FILE="$LAST" awk -F '\t' '$1 == "file" && $3 == ENVIRON["FILE"] { s = $4 } END { print s }' "$LEDGER")" \
  "the ledger records the second batch's failed file"
assert_eq "2998" "$(awk -F '\t' '$1 == "file" && $4 == "pass"' "$LEDGER" | wc -l | tr -d ' ')" \
  "the ledger records every other file of both batches as passed"
assert_eq "start fail" "$(awk -F '\t' '$1 == "step" { o = o (o == "" ? "" : " ") $3 } END { print o }' "$LEDGER")" \
  "the step's ledger lines are one start and one fail"

# ── a traced vitest step: both batches' trace files reach the transport ──────
#
# STUB_PID gives both batches one pid, as a recycled pid would, so both write
# to vitest-4242.trace and vitest-4242-1.trace. The writers append, so the
# second batch's lines join the first's.

write_plan "$TMP/trace.plan" vitest 'npx vitest run' 1 "$LONG"
run_steps trace "$TMP/trace.plan" STUB_PID=4242
assert_eq "0" "$RC" "a traced step of 3000 files passes"
assert_eq "2" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "the traced step runs in two batches"
hook="--import=\"$TOOLS/devbox-trace-hook.mjs\""
assert_eq "2" "$(grep -cF "node_options=$hook" "$CALLS_LOG")" \
  "each batch loads the trace hook through NODE_OPTIONS once, not once per earlier batch"
trace="$(awk '$1 == "devbox-steps:" && $2 == "trace" && $3 == "test" { print $4, $5 }' <<<"$OUT" \
  | sort -n | awk '{ printf "%s", $2 }' | base64 -d | gzip -dc)"
assert_eq "3000" "$(grep -c $'\tdata/fixture.json$' <<<"$trace")" "the worker trace lines of both batches survive"
assert_eq "3000" "$(grep -c $'\tsrc/helper.ts$' <<<"$trace")" "the graph trace lines of both batches survive"
assert_ok "the first batch's file is in the trace" grep -qxF "read	$FIRST	data/fixture.json" <<<"$trace"
assert_ok "the second batch's file is in the trace" grep -qxF "read	$LAST	src/helper.ts" <<<"$trace"

# ── a pytest step: the plug-in, -n and PYTHONPATH in each batch ──────────────

write_plan "$TMP/pytest.plan" pytest 'pytest' 0 "$LONG"
run_steps pytest "$TMP/pytest.plan"
assert_eq "0" "$RC" "a pytest step of 3000 files passes"
assert_eq "2" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "the pytest step runs in two batches"
assert_eq "2" "$(grep -c "argv0=-p devbox_ledger -n 4 workers=4 pythonpath=$TOOLS\$" "$CALLS_LOG")" \
  "each batch gets -p devbox_ledger, -n 4, DEVBOX_WORKERS and PYTHONPATH with the tools once"
assert_eq "$(cat "$LONG")" "$(cat "$FILES_LOG")" "the pytest batches run every file once, in order"

# ── a file name over the budget alone runs in a batch of its own ─────────────

HUGE="$TMP/huge.list"
{
  echo src/a-one.test.ts
  printf 'src/%s.test.ts\n' "$(head -c 99000 /dev/zero | tr '\0' x)"
  echo src/z-two.test.ts
} >"$HUGE"
write_plan "$TMP/huge.plan" vitest 'vitest run' 0 "$HUGE"
run_steps huge "$TMP/huge.plan"
assert_eq "0" "$RC" "a list with one file name over the budget passes"
assert_eq "1 1 1" "$(sed -n 's/^call files=\([0-9]*\) .*/\1/p' "$CALLS_LOG" | paste -sd ' ')" \
  "the long name runs alone, between the two short ones, and is not split"
assert_eq "$(cat "$HUGE")" "$(cat "$FILES_LOG")" "each file runs once, the long one whole"

# ── the pytest trace never replaces an earlier run's file ────────────────────
#
# Two batches can meet one pid. The second write of one process stands for a
# later batch whose process got the pid of an earlier one.

T="$TMP/pytest-trace"
rc=0
# -B: the import writes no __pycache__ into client/share/ledger. A .pyc left
# there is binary, and tests/test-no-hardcoded-defaults.sh, which greps every
# file of the payload, then read nothing and failed.
python3 -I -B - "$TOOLS" "$T" >"$TMP/py.out" 2>&1 <<'PY' || rc=$?
import os, sys
sys.path.insert(0, sys.argv[1])
os.environ.pop("DEVBOX_TRACE_DIR", None)
import devbox_ledger
for n in ("first", "second"):
    t = devbox_ledger.Tracer()
    t.lines = lambda root, inipath, n=n: ["read\ttests/test_%s.py\tdata/%s.json\n" % (n, n)]
    t.write(sys.argv[2], "/", None)
print(os.getpid())
PY
assert_eq "0" "$rc" "the pytest trace write runs under python3: $(tail -2 "$TMP/py.out")"
pid="$(tail -1 "$TMP/py.out")"
assert_eq "pytest-$pid-2.trace pytest-$pid.trace" "$(find "$T" -mindepth 1 -printf '%f\n' | LC_ALL=C sort | paste -sd ' ')" \
  "a second write under one pid takes a new name, and leaves no temporary file"
assert_eq "read	tests/test_first.py	data/first.json" "$(cat "$T/pytest-$pid.trace")" "the first run's trace is kept"
assert_eq "read	tests/test_second.py	data/second.json" "$(cat "$T/pytest-$pid-2.trace")" "the second run's trace is its own file"

# ── waves: a runner step that starts below its fair share ────────────────────
#
# MEASURED: a vitest step started with the 2 workers that short steps left of
# the budget, and kept them for over an hour after those steps ended, because
# vitest and pytest-xdist fix their worker count when they start. A runner
# step that starts below its fair share now runs its files in waves, each with
# the workers that fit when it starts.
#
# The plan: `build`, a 3G step without a runner that runs 1 s, a 1-byte `prep`,
# and `test` after prep over 40 files, in a 6 GiB budget on a 4-token grant.
# test's fair share is min(4 tokens, 6 GiB / 1536M, 40 files) = 4 workers, and
# when prep ends build still holds 3 GiB, so test starts with the 2 that fit.
# Wave 1 runs ceil(40 x 2 / (4 x 4)) = 5 files. Each call of a stub takes
# 0.4 s, so build ends within a few waves, well before the eighth, and a later
# wave gets all 4 workers and every file left.
CG10="$TMP/cgroup-10g"
mkdir -p "$CG10"
printf '10737418240\n' >"$CG10/memory.max"
WAVE="$TMP/wave.list"
for i in $(seq -w 1 40); do printf 'src/w%s.test.ts\n' "$i"; done >"$WAVE"
WFIRST="$(head -1 "$WAVE")" WLAST="$(tail -1 "$WAVE")"

# wave_plan <plan> <runner> <command> <trace> <files file> [<mode>]: build,
# prep, and test after prep, a narrow step over the files, or with mode `run`
# a run step whose test lines they are.
wave_plan() {
  local kind=file
  [ "${6:-narrow}" = narrow ] || kind="test"
  {
    plan_step build run - - 'sleep 1'
    printf 'memory\tbuild\t%s\n' 3221225472
    plan_step prep run - - 'true'
    printf 'memory\tprep\t1\n'
    plan_step test "${6:-narrow}" "$2" prep "$3" - "$4"
    KIND="$kind" awk '{ printf "%s\ttest\t%s\n", ENVIRON["KIND"], $0 }' "$5"
  } >"$1"
}
# The --maxWorkers= and workers= of each call, as `<maxWorkers>/<workers>`.
call_workers() { sed -n 's/.*--maxWorkers=\([0-9]*\) workers=\([0-9]*\) .*/\1\/\2/p' "$CALLS_LOG" | paste -sd ' '; }

wave_plan "$TMP/wave.plan" vitest 'npx vitest run' 0 "$WAVE"
run_steps wave "$TMP/wave.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4
assert_eq "0" "$RC" "waves: a step that runs in waves passes"
calls="$(wc -l <"$CALLS_LOG" | tr -d ' ')"
assert_ok "waves: the step ran in 2 to 8 waves ($calls)" test "$calls" -ge 2 -a "$calls" -le 8
assert_eq "call files=5 opts=--reporter=default --reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs --maxWorkers=2 workers=2 node_options=" \
  "$(head -1 "$CALLS_LOG")" "waves: wave 1 runs 5 files with the 2 workers that fit, in --maxWorkers and DEVBOX_WORKERS"
assert_eq "4/4" "$(call_workers | awk '{ print $NF }')" "waves: the last wave gets all 4 workers once build ended ($(call_workers))"
assert_ok "waves: a line says wave 1 starts below the fair share" \
  grep -Eq '^\[[0-9]+ s\] test wave 1: 5 of 40 files left, 2 of its 4 workers$' <<<"$OUT"
assert_ok "waves: a line says a later wave runs every file left at the fair share, and what it reserves" \
  grep -Eq "^\[[0-9]+ s\] test wave $calls: [0-9]+ of [0-9]+ files left, 4 of its 4 workers, reserving 6\.0G$" <<<"$OUT"
assert_ok "waves: the step log names each wave too" grep -qx 'devbox-steps: test wave 1: 5 of 40 files left, 2 of its 4 workers' "$LOGS/test.log"
assert_eq "$(cat "$WAVE")" "$(cat "$FILES_LOG")" "waves: every file runs once, in the order of the list"
assert_eq "40" "$(awk -F '\t' '$1 == "file" && $4 == "pass"' "$LEDGER" | wc -l | tr -d ' ')" \
  "waves: the ledger holds a pass line for every file of every wave"
assert_eq "start pass" "$(awk -F '\t' '$1 == "step" && $2 == "test" { o = o (o == "" ? "" : " ") $3 } END { print o }' "$LEDGER")" \
  "waves: the step writes one start and one pass, not one per wave"
assert_ok "waves: the step's result line passes with code 0" grep -q '^devbox-steps: result test pass [0-9]* 0$' <<<"$OUT"
assert_eq "1" "$(grep -c '^\[[0-9]* s\] test passed' <<<"$OUT")" "waves: one line says the step passed"

# A failed wave: every later wave still runs, and the step fails with the
# first failed wave's code.
wave_plan "$TMP/wave-fail.plan" vitest 'npx vitest run' 0 "$WAVE"
run_steps wave-fail "$TMP/wave-fail.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4 STUB_FAIL="$WFIRST:1,$WLAST:3"
calls="$(wc -l <"$CALLS_LOG" | tr -d ' ')"
assert_eq "1" "$RC" "waves: a failed wave fails the gate"
assert_ok "waves: the failing run still ran in waves ($calls)" test "$calls" -ge 2
assert_eq "$(cat "$WAVE")" "$(cat "$FILES_LOG")" "waves: every file runs once after a wave failed"
assert_ok "waves: the result line is the first failed wave's code, 1, not the last's, 3" \
  grep -q '^devbox-steps: result test fail [0-9]* 1$' <<<"$OUT"
assert_ok "waves: the log names wave 1's failure" grep -qx 'devbox-steps: test wave 1 failed with code 1' "$LOGS/test.log"
assert_ok "waves: the log names the last wave's failure" grep -qx "devbox-steps: test wave $calls failed with code 3" "$LOGS/test.log"
assert_eq "start fail" "$(awk -F '\t' '$1 == "step" && $2 == "test" { o = o (o == "" ? "" : " ") $3 } END { print o }' "$LEDGER")" \
  "waves: the step's ledger lines are one start and one fail"
assert_eq "38" "$(awk -F '\t' '$1 == "file" && $4 == "pass"' "$LEDGER" | wc -l | tr -d ' ')" \
  "waves: the ledger records every other file as passed"

# A traced step in waves: the trace files of every wave reach the transport.
wave_plan "$TMP/wave-trace.plan" vitest 'npx vitest run' 1 "$WAVE"
run_steps wave-trace "$TMP/wave-trace.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4
assert_eq "0" "$RC" "waves: a traced step in waves passes"
assert_ok "waves: the traced step ran in waves" test "$(wc -l <"$CALLS_LOG" | tr -d ' ')" -ge 2
assert_eq "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "$(grep -cF "node_options=$hook" "$CALLS_LOG")" \
  "waves: each wave loads the trace hook once"
trace="$(awk '$1 == "devbox-steps:" && $2 == "trace" && $3 == "test" { print $4, $5 }' <<<"$OUT" \
  | sort -n | awk '{ printf "%s", $2 }' | base64 -d | gzip -dc)"
assert_eq "40" "$(grep -c $'\tdata/fixture.json$' <<<"$trace")" "waves: the worker trace lines of every wave survive"
assert_ok "waves: wave 1's file is in the trace" grep -qxF "read	$WFIRST	src/helper.ts" <<<"$trace"
assert_ok "waves: the last wave's file is in the trace" grep -qxF "read	$WLAST	src/helper.ts" <<<"$trace"

# A pytest step in waves: -n follows the wave's workers.
wave_plan "$TMP/wave-pytest.plan" pytest 'pytest' 0 "$WAVE"
run_steps wave-pytest "$TMP/wave-pytest.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4
assert_eq "0" "$RC" "waves: a pytest step in waves passes"
assert_eq "call files=5 argv0=-p devbox_ledger -n 2 workers=2 pythonpath=$TOOLS" "$(head -1 "$CALLS_LOG")" \
  "waves: pytest wave 1 runs 5 files with -n 2"
assert_ok "waves: the last pytest wave runs with -n 4" grep -q -- '-n 4 workers=4 ' <<<"$(tail -1 "$CALLS_LOG")"
assert_eq "$(cat "$WAVE")" "$(cat "$FILES_LOG")" "waves: the pytest waves run every file once, in order"

# A resumed run step in waves runs only the files its ledger owes: the first
# 10 passed, so the waves share the other 30, and wave 1 runs
# ceil(30 x 2 / 16) = 4 of them.
{
  printf 'key\t%s\nresume\t0\n' "$KEY"
  head -10 "$WAVE" | awk '{ printf "file\tvitest\t%s\tpass\t1\n", $0 }'
} >"$TMP/ledger-wave-resume"
wave_plan "$TMP/wave-resume.plan" vitest 'npx vitest run' 0 "$WAVE" run
run_steps wave-resume "$TMP/wave-resume.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4 DEVBOX_RESUME=1
assert_eq "0" "$RC" "waves: a resumed step in waves passes"
assert_eq "$(tail -n +11 "$WAVE")" "$(cat "$FILES_LOG")" "waves: a resume runs each owed file once, and no passed one"
assert_ok "waves: wave 1 of the resume runs 4 of its 30 files" \
  grep -Eq '^\[[0-9]+ s\] test wave 1: 4 of 30 files left, 2 of its 4 workers$' <<<"$OUT"

# ── no waves without memory pressure ─────────────────────────────────────────
#
# The same plan in the 28 GiB budget of a 32 GiB workspace: test starts at its
# fair share and runs in one go, exactly as before waves.
wave_plan "$TMP/wave-roomy.plan" vitest 'npx vitest run' 0 "$WAVE"
run_steps wave-roomy "$TMP/wave-roomy.plan" STUB_SLEEP=0.4
assert_eq "0" "$RC" "no pressure: the plan passes"
assert_eq "call files=40 opts=--reporter=default --reporter=./node_modules/.devbox-ledger/vitest-ledger.mjs --maxWorkers=4 workers=4 node_options=" \
  "$(cat "$CALLS_LOG")" "no pressure: one call runs every file with the fair share of 4 workers"
assert_eq "0" "$(grep -c ' wave ' <<<"$OUT")" "no pressure: no wave line"
assert_eq "0" "$(grep -c ' wave ' "$LOGS/test.log")" "no pressure: no wave line in the step log"

# A machine whose memory cannot be read has no budget, and runs in one go.
mkdir -p "$TMP/cgroup-none"
run_steps wave-nobudget "$TMP/wave-roomy.plan" DEVBOX_CGROUP_ROOT="$TMP/cgroup-none" DEVBOX_MEMINFO="$TMP/no-meminfo"
assert_eq "0" "$RC" "no budget: the plan passes"
assert_eq "1" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "no budget: one call"

# A command that sets its own workers keeps them in one go, below its share.
wave_plan "$TMP/wave-own.plan" vitest 'npx vitest run --maxWorkers=3' 0 "$WAVE"
run_steps wave-own "$TMP/wave-own.plan" DEVBOX_CGROUP_ROOT="$CG10" STUB_SLEEP=0.4
assert_eq "0" "$RC" "own workers: the plan passes"
assert_eq "1" "$(wc -l <"$CALLS_LOG" | tr -d ' ')" "own workers: a command that sets its own workers is never split into waves"
assert_eq "40" "$(wc -l <"$FILES_LOG" | tr -d ' ')" "own workers: and its one call runs every file"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
