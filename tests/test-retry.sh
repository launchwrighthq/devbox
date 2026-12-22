#!/bin/bash
# retry=1 of a runner step: its failed test files run once more, alone, and a
# file that passes then is flaky. The real client, the real step runner and the
# real ledger plug-ins run here, behind a stub of vitest and one of pytest that
# call the plug-ins as each runner does.
#
# The risk is a green that was not earned: a retry that hides a crash, an error
# no file names or a file that never ran, and a flaky file kept as a pass.
# node and python3 are required, and a missing one fails this file.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT DEVBOX_STRICT_TREE DEVBOX_LEDGER DEVBOX_LEDGER_STEP DEVBOX_LEDGER_TOOLS \
  DEVBOX_RESUME DEVBOX_TRACE_DIR DEVBOX_TOKENS NODE_OPTIONS
export PYTHONDONTWRITEBYTECODE=1

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
for tool in node python3; do assert_ok "$tool is on PATH" command -v "$tool"; done

CO="$TMP/co" BIN="$TMP/bin"
mkdir -p "$BIN" "$TMP/home" "$TMP/run" "$TMP/tmp" "$TMP/seen" "$CO/.devbox" "$CO/web/t" "$CO/py" "$CO/lib"

# A test file holds one word: pass, flaky (fails its first run), fail, skip,
# open (the runner dies in it), error (passes, and the run has an error no file
# owns). BAIL=1 stops a run at its first failed file. Each run appends its
# files to RAN as one line.
cat >"$TMP/vitest-sim.mjs" <<'EOF'
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const args = process.argv.slice(2).filter((a) => a !== 'run');
const reporter = args.filter((a) => a.startsWith('--reporter=./')).map((a) => a.slice(11))[0];
let files = args.filter((a) => !a.startsWith('-'));
if (!files.length) files = fs.readdirSync('t').sort().map((f) => `t/${f}`);
const { default: Reporter } = await import(pathToFileURL(path.resolve(reporter)));
const r = new Reporter();
const ctx = { version: process.env.VITEST_SIM ?? '4.0.0', config: { root: process.cwd() }, state: { idMap: new Map() }, projects: [] };
const old = ctx.version.startsWith('2');
r.onInit(ctx);
fs.appendFileSync(process.env.RAN, `${files.join(' ')}\n`);
const errors = [], modules = [];
let failed = false;
for (const f of files) {
  const word = fs.readFileSync(f, 'utf8').trim(), seen = path.join(process.env.SEEN_DIR, path.basename(f));
  const abs = path.resolve(f), task = { filepath: abs };
  task.file = task; ctx.state.idMap.set(abs, task);
  let state = word === 'error' || word === 'open' ? 'pass' : word;
  if (word === 'flaky') { state = fs.existsSync(seen) ? 'pass' : 'fail'; fs.writeFileSync(seen, ''); }
  const m = { moduleId: abs, state: () => ({ pass: 'passed', fail: 'failed', skip: 'skipped' })[state] };
  modules.push(m);
  if (old) r.onTaskUpdate([[abs, { state: 'run' }]]); else r.onTestModuleStart(m);
  if (word === 'open') process.exit(1);
  if (word === 'error') errors.push(new Error('late'));
  if (old) r.onTaskUpdate([[abs, { state }]]); else r.onTestModuleEnd(m);
  if (process.env.DEVBOX_TRACE_DIR) {
    fs.appendFileSync(`${process.env.DEVBOX_TRACE_DIR}/sim-${process.pid}.trace`, `read\tweb/${f}\tlib/${path.basename(f)}\nread\t-\tbase.txt\n`);
  }
  if (state === 'fail') { failed = true; if (process.env.BAIL) break; }
}
const stopped = failed && Boolean(process.env.BAIL);
if (old) { ctx.isCancelling = stopped; r.onFinished([], errors); }
else r.onTestRunEnd([], errors, stopped ? 'interrupted' : failed ? 'failed' : 'passed');
console.log(`sim ran ${files.length}`);
process.exit(failed || errors.length ? 1 : 0);
EOF

cat >"$BIN/pytest" <<'EOF'
#!/usr/bin/env python3
import glob, os, sys, types
args = sys.argv[1:]
if args == ["-VV"]:
    sys.exit(0)
files = [a for i, a in enumerate(args) if not a.startswith("-") and args[i - 1] != "-p"] or sorted(glob.glob("py/test_*.py"))
if "--collect-only" in args:
    print("\n".join("%s::test_a" % f for f in files))
    sys.exit(0)
trace = os.environ.pop("DEVBOX_TRACE_DIR", None)
import devbox_ledger
plugins = []
config = types.SimpleNamespace(rootpath=os.getcwd(), hook=types.SimpleNamespace(pytest_deselected=lambda items: None),
                               pluginmanager=types.SimpleNamespace(register=lambda p, name: plugins.append(p)))
devbox_ledger.pytest_configure(config)
plugin = plugins[0]
session = types.SimpleNamespace(shouldfail=False, shouldstop=False)
with open(os.environ["RAN"], "a") as out:
    out.write(" ".join(files) + "\n")
words = {f: open(f).read().strip() for f in files}
failed = False
for f in [f for f in files if words[f] == "collect"]:
    plugin.pytest_collectreport(types.SimpleNamespace(failed=True, nodeid=f))
    failed = True
items = [types.SimpleNamespace(nodeid=f + "::test_a") for f in files if words[f] != "collect"]
plugin.pytest_collection_modifyitems(session, config, items)
for item in items:
    f = item.nodeid.split("::")[0]
    word, seen = words[f], os.path.join(os.environ["SEEN_DIR"], os.path.basename(f))
    bad = word == "fail" or (word == "flaky" and not os.path.exists(seen))
    open(seen, "w").close()
    for when in ("setup", "call", "teardown"):
        plugin.pytest_runtest_logreport(types.SimpleNamespace(nodeid=item.nodeid, when=when, failed=bad and when == "call"))
        if word == "open":
            os._exit(1)
    if trace:
        with open(os.path.join(trace, "sim-%d.trace" % os.getpid()), "a") as out:
            out.write("read\t%s\tlib/%s\nread\t-\tbase.txt\n" % (f, os.path.basename(f)))
    if bad:
        failed = True
        if os.environ.get("BAIL"):
            session.shouldfail = "stopping after 1 failures"
            break
plugin.pytest_sessionfinish(session)
sys.exit(1 if failed else 0)
EOF
chmod +x "$BIN/pytest"

git -C "$CO" init -q -b main
printf 'node_modules/\n' >"$CO/.gitignore"
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
steps() {
  printf 'web runner=vitest dir=web/ %s -- node %s/vitest-sim.mjs run\npy runner=pytest %s -- pytest\n' "$1" "$TMP" "$1" >"$CO/.devbox/steps"
}
steps retry=1
for f in a b c; do echo pass >"$CO/web/t/$f.test.ts"; echo x >"$CO/lib/$f.test.ts"; done
for f in a b c; do echo pass >"$CO/py/test_$f.py"; echo x >"$CO/lib/test_$f.py"; done
echo base >"$CO/base.txt"
git -C "$CO" add .
git -C "$CO" commit -qm one

rc=0 out="" ran=""
# gate [args...]: one gate; `ran` holds the files of each run, runs split by |.
gate() {
  rc=0
  : >"$TMP/ran"
  out="$(cd "$CO" && env PATH="$BIN:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" RAN="$TMP/ran" \
    SEEN_DIR="$TMP/seen" bash "$REPO/client/bin/devbox" verify --local "$@" 2>&1)" || rc=$?
  ran="$(paste -sd'|' "$TMP/ran")"
}
fresh() { rm -f "$TMP/seen/"*.ts "$TMP/seen/"*.py; }
field() { (cd "$CO" && source "$REPO/client/libexec/devbox-record" && grep "^$1" "$(devbox_record_newest main)") | tr '\t' ' '; }
states() { field file | grep "^file $1 " | awk '{ print $4, $5 ($7 == "" ? "" : "/" $7) }' | sort | paste -sd'|'; }
devbox() { (cd "$CO" && bash "$REPO/client/bin/devbox" "$@"); }

echo "-- a flaky file, vitest"
gate --step py
echo flaky >"$CO/web/t/b.test.ts"
gate --step web
assert_eq "0 t/a.test.ts t/b.test.ts t/c.test.ts|t/b.test.ts" "$rc $ran" "the failed file runs again, alone, and the gate is green"
assert_eq "web/t/a.test.ts pass|web/t/b.test.ts flaky/fail|web/t/c.test.ts pass" "$(states web)" "the record says flaky, with the first outcome"
assert_ok "the step reads pass" grep -qE '^step web [0-9a-f]+ pass ' <<<"$(field step)"
assert_ok "a line says what runs again" grep -q 'web runs its 1 failed files again, alone, with 1 workers' <<<"$out"
assert_ok "and a line names the flaky file" grep -q 'web flaky, failed and then passed alone: web/t/b.test.ts' <<<"$out"
assert_eq "devbox: flaky web web/t/b.test.ts|devbox: partial pass" "$(tail -n 2 <<<"$out" | sed 's/ (.*//' | paste -sd'|')" "it stands before the verdict, which stays last"
assert_eq "    1  web  web/t/b.test.ts" "$(devbox flaky | sed 's/  last in.*//')" "devbox flaky counts it"
assert_eq '["web/t/b.test.ts"] []' "$(devbox result --json | python3 -c 'import json, sys
s = json.load(sys.stdin)["steps"][0]; print(json.dumps(s["flaky_files"]), json.dumps(s["failed_files"]))')" "devbox result --json names it, and no failed file"
gate --plan
assert_ok "the step does not carry, and only the flaky file is selected" grep -qE '^  web/t/b.test.ts  flaky' <<<"$out"
assert_eq 1 "$(grep -c '^  web/' <<<"$out")" "alone"
gate --failed
assert_eq "0 " "$rc $ran" "--failed has nothing to run"
gate
assert_eq "0 t/b.test.ts" "$rc $ran" "the next gate runs that file, which passes"
gate
assert_eq "0 " "$rc $ran" "and then the step carries"

echo "-- a flaky file, pytest"
echo flaky >"$CO/py/test_b.py"
fresh
gate --step py --full
assert_eq "0 py/test_a.py py/test_b.py py/test_c.py|py/test_b.py" "$rc $ran" "the failed file runs again, alone, and the gate is green"
assert_eq "py/test_a.py pass|py/test_b.py flaky/fail|py/test_c.py pass" "$(states py)" "the record says flaky"

echo "-- a file that fails again"
echo flaky >"$CO/web/t/a.test.ts"; echo fail >"$CO/web/t/b.test.ts"
fresh
gate --step web
assert_eq "1 t/a.test.ts t/b.test.ts|t/a.test.ts t/b.test.ts" "$rc $ran" "the failed files run once more, and once only"
assert_eq "web/t/a.test.ts flaky/fail|web/t/b.test.ts fail/fail" "$(states web)" "one is flaky and the other failed"
assert_ok "the failures line names the failed one alone" grep -qF '"failedFiles": ["web/t/b.test.ts"]' <<<"$out"
gate --plan
assert_eq "web/t/a.test.ts flaky|web/t/b.test.ts failed" "$(grep '^  web/' <<<"$out" | awk '{ print $1, $2 }' | paste -sd'|')" "the next plan takes both, with their reasons"
echo fail >"$CO/py/test_b.py"
gate --step py
assert_eq "1 py/test_b.py|py/test_b.py" "$rc $ran" "pytest: a file that fails twice is red"

echo "-- no retry"
steps retry=0
fresh
echo flaky >"$CO/web/t/b.test.ts"; echo pass >"$CO/web/t/a.test.ts"; echo flaky >"$CO/py/test_b.py"
gate --full
assert_eq 1 "$rc" "with retry=0 a flaky file is red"
assert_eq "2" "$(grep -c . "$TMP/ran")" "and nothing runs twice"
steps retry=1
for word in open error; do
  fresh
  echo "$word" >"$CO/web/t/c.test.ts"
  gate --step web --full
  assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "vitest: a run that also holds '$word' gets no retry"
done
echo skip >"$CO/web/t/c.test.ts"
fresh
gate --step web --full
assert_eq "0 2" "$rc $(grep -c . "$TMP/ran")" "vitest: a skipped file beside it does not stop the retry"
for v in 4.0.0 2.1.0; do
  fresh
  export VITEST_SIM=$v
  BAIL=1 gate --step web --full
  assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "vitest $v: a run that --bail stopped gets no retry"
  echo error >"$CO/web/t/c.test.ts"
  fresh
  gate --step web --full
  assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "vitest $v: an unhandled error gets no retry"
  echo skip >"$CO/web/t/c.test.ts"
  fresh
  gate --step web --full
  assert_eq "0 2" "$rc $(grep -c . "$TMP/ran")" "vitest $v: the flaky file alone gets one"
done
unset VITEST_SIM
for word in open collect; do
  fresh
  echo "$word" >"$CO/py/test_c.py"
  gate --step py --full
  assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "pytest: a run that also holds '$word' gets no retry"
done
echo pass >"$CO/py/test_c.py"
fresh
BAIL=1 gate --step py --full
assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "pytest: a run that -x stopped gets no retry"

echo "-- a shard, and both steps at once"
fresh
echo flaky >"$CO/py/test_a.py"
gate --step py --shard 1/3
assert_eq "0 py/test_a.py|py/test_a.py" "$rc $ran" "a shard retries its own file"
fresh
gate --full
assert_eq "0 4" "$rc $(grep -c . "$TMP/ran")" "two steps that run at once each retry their own files"
assert_eq "web/t/b.test.ts flaky/fail" "$(states web | tr '|' '\n' | grep flaky)" "vitest in its record lines"
assert_eq "py/test_a.py flaky/fail|py/test_b.py flaky/fail" "$(states py | tr '|' '\n' | grep flaky | paste -sd'|')" "pytest in its own"
assert_eq 2 "$(grep -cE '^== (web|py): ' <<<"$out")" "and the log of each is printed, though both passed"

echo "-- the step runner on a resumed gate, as a target runs it"
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
{
  printf 'step\tweb\trun\t%064d\tvitest\t-\t%s\tweb/\t1\n' 0 "$(b64 "node $TMP/vitest-sim.mjs run")"
  for f in a b c; do printf 'test\tweb\tweb/t/%s.test.ts\n' "$f"; done
  printf 'retry\tweb\t1\n'
} >"$TMP/plan"
runner() {
  rc=0
  : >"$TMP/ran"
  out="$(cd "$CO" && env PATH="$BIN:$PATH" RAN="$TMP/ran" SEEN_DIR="$TMP/seen" DEVBOX_STEPS_PLAN="$TMP/plan" DEVBOX_STEPS_LOGS="$TMP/logs" \
    DEVBOX_LEDGER="$TMP/ledger" DEVBOX_LEDGER_TOOLS="$REPO/client/share/ledger" DEVBOX_TOKENS=4 "$@" bash "$REPO/client/share/steps/devbox-steps" 2>&1)" || rc=$?
  ran="$(paste -sd'|' "$TMP/ran")"
}
echo pass >"$CO/web/t/c.test.ts"
stopped() { printf 'step\tweb\tstart\nfile\tvitest\tweb/t/a.test.ts\tstart\nfile\tvitest\tweb/t/a.test.ts\tpass\t1\nfile\tvitest\tweb/t/b.test.ts\tstart\nfile\tvitest\tweb/t/b.test.ts\tfail\t1\n' >"$TMP/ledger"; }
stopped
runner DEVBOX_RESUME=1
assert_eq "0 t/b.test.ts t/c.test.ts" "$rc $ran" "a file that failed before the stop runs once in the resume"
assert_ok "and that run is its retry, so its pass is flaky" grep -qxF "$(printf 'retry\tvitest\tweb/t/b.test.ts')" "$TMP/ledger"
stopped
echo fail >"$CO/web/t/b.test.ts"
runner DEVBOX_RESUME=1
assert_eq "1 t/b.test.ts t/c.test.ts" "$rc $ran" "a second failure there is red, with no third run"
stopped
printf 'retry\tvitest\tweb/t/b.test.ts\nfile\tvitest\tweb/t/b.test.ts\tstart\n' >>"$TMP/ledger"
runner DEVBOX_RESUME=1
assert_eq "1 1" "$rc $(grep -c '^retry' "$TMP/ledger")" "a stop during the retry leaves the one retry to the resume"
rm -f "$TMP/ledger"; : >"$TMP/ledger"
runner
assert_eq "1 2" "$rc $(grep -c . "$TMP/ran")" "without a resume the first pass and the retry run"
runner DEVBOX_LEDGER=
assert_eq "1 1" "$rc $(grep -c . "$TMP/ran")" "with no ledger there is no retry"
assert_eq "$(printf 'devbox-steps: result web fail')" "$(grep -o 'devbox-steps: result web fail' <<<"$out")" "and the result line keeps its form"
printf 'retry\tweb\t2\n' >>"$TMP/plan"
runner
assert_eq 2 "$rc" "a second retry line is refused"

echo "-- the steps file"
steps retry=2
gate --plan
assert_eq "2 1" "$rc $(grep -c 'retry must be 0 or 1, not "2"' <<<"$out")" "retry=2 refuses the file"
printf 'lint retry=1 -- true\n' >"$CO/.devbox/steps"
gate --plan
assert_eq "2 1" "$rc $(grep -c 'retry=1 needs runner=vitest or runner=pytest' <<<"$out")" "retry=1 without a runner refuses the file"

echo "$TESTS_RUN $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
