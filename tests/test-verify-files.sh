#!/bin/bash
# What a caller names on `devbox verify`: --step with a trailing `*`, --file,
# --failed and --plan --json, through the real client with a stub of the step
# runner.
#
# The risk is a green that was not earned: a run of some test files must never
# read as a pass of their step, in the record, the map, the pass store or the
# ledger. So each case that names files ends in a plain gate.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT DEVBOX_STRICT_TREE

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

DBX="$TMP/dbx" CO="$TMP/co"
mkdir -p "$DBX" "$TMP/home" "$TMP/run" "$TMP/tmp"
cp -r "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$DBX/"
cp ./step-runner-stub.sh "$DBX/client/share/steps/devbox-steps"

# runner-sim <step> <vitest|pytest> <default test file>...: a test file is a
# list of the paths it reads, and one that reads a file holding BROKEN fails.
# CRASH=<step> exits 1 before any file, OPEN=<file> ends in that file.
cat >"$TMP/runner-sim" <<'EOF'
#!/bin/bash
step="$1" runner="$2"; shift 2
printf 'read\t-\tbase.txt\n' >"$FAKE_TRACES/$step.trace"
[ "${CRASH-}" != "$step" ] || exit 1
mapfile -t files < <(awk -F'\t' -v s="$step" '$1 == "file" && $2 == s { print $3 }' "$DEVBOX_STEPS_PLAN")
[ "${#files[@]}" -gt 0 ] || files=("$@")
rc=0
for f in "${files[@]}"; do
  out=pass
  printf 'file\t%s\t%s\tstart\n' "$runner" "$f" >>"$DEVBOX_LEDGER"
  echo "$f" >>"$FAKE_RAN"
  [ "${OPEN-}" != "$f" ] || exit 1
  while read -r path; do
    printf 'read\t%s\t%s\n' "$f" "$path" >>"$FAKE_TRACES/$step.trace"
    ! grep -q BROKEN "$path" || out=fail
  done <"$f"
  printf 'file\t%s\t%s\t%s\t1\n' "$runner" "$f" "$out" >>"$DEVBOX_LEDGER"
  [ "$out" = pass ] || rc=1
done
exit "$rc"
EOF

rc=0 out="" err="" ran=""
# verify [args...]: one gate in the checkout; `ran` then says what ran.
verify() {
  local traces
  rc=0
  traces="$(mktemp -d "$TMP/tr.XXXXXX")"
  printf 'read\t-\tbase.txt\n' | tee "$traces/types:a.trace" "$traces/types:b.trace" "$traces/lint.trace" >/dev/null
  : >"$TMP/ran"
  out="$(cd "$CO" && env HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" FAKE_RUNNER_LOG="$TMP/runner.log" \
    FAKE_TRACES="$traces" FAKE_RAN="$TMP/ran" bash "$DBX/client/libexec/devbox-verify" --local "$@" 2>"$TMP/err")" || rc=$?
  err="$(cat "$TMP/err")"
  ran="$(LC_ALL=C sort "$TMP/ran" | tr '\n' ' ' | sed 's/ $//')"
}
field() { (cd "$CO" && source "$REPO/client/libexec/devbox-record" && grep "^$1" "$(devbox_record_newest "$(devbox_record_branch)")") | tr '\t' ' '; }
records() { find "$CO/.git/devbox/records" -name '*.record' 2>/dev/null | wc -l; }

mkdir -p "$CO/.devbox" "$CO/src/deep" "$CO/py" "$CO/lib"
git -C "$CO" init -q -b main
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
# shellcheck disable=SC2016 # the step's own shell expands it
{
  printf 'types:a -- echo types:a >>"$FAKE_RAN"\n'
  printf 'types:b -- echo types:b >>"$FAKE_RAN"\n'
  printf 'lint -- echo lint >>"$FAKE_RAN"; ! grep -q BROKEN base.txt\n'
  printf 'unit runner=vitest dir=src/ -- bash %s unit vitest src/a.test.ts src/b.test.ts\n' "$TMP/runner-sim"
  printf 'deep runner=vitest dir=src/deep/ -- bash %s deep vitest src/deep/d.test.ts\n' "$TMP/runner-sim"
  printf 'py runner=pytest -- bash %s py pytest py/test_p.py\n' "$TMP/runner-sim"
} >"$CO/.devbox/steps"
for f in a b d p; do echo ok >"$CO/lib/$f"; done
echo base >"$CO/base.txt"
echo lib/a >"$CO/src/a.test.ts"; echo lib/b >"$CO/src/b.test.ts"
echo lib/d >"$CO/src/deep/d.test.ts"; echo lib/p >"$CO/py/test_p.py"
git -C "$CO" add -A && git -C "$CO" commit -qm one
ALL="lint py/test_p.py src/a.test.ts src/b.test.ts src/deep/d.test.ts types:a types:b"

echo "-- before any gate"
verify --plan --file src/deep/d.test.ts
assert_eq "0|deep  select 1 files  1 test files named with --file|  src/deep/d.test.ts  named" "$rc|$(tr '\n' '|' <<<"$out" | sed 's/|$//')" \
  "with no map, a file of two folders goes to the step of the deeper one"
verify --failed
assert_eq "0 |0" "$rc $ran|$(records)" "--failed with no record of the branch runs nothing and exits 0"
assert_ok "and says so" grep -qx 'devbox verify: branch main has no record of a gate, so there is nothing to run' <<<"$err"

echo "-- --step with a trailing *"
verify --step 'types:*'
assert_eq "0 types:a types:b" "$rc $ran" "a trailing * runs each step that starts with the rest"
assert_eq "scope partial" "$(field scope)" "and the record is partial"
verify --plan --step 'types:*' --step types:b --step lint
assert_eq "types:a types:b lint" "$(awk '{ print $1 }' <<<"$out" | tr '\n' ' ' | sed 's/ $//')" "a step named twice is planned once"
verify --step 'types:*' --shard 1/1
assert_eq "0 " "$rc $ran" "the shard 1/1 of a group with no runner is the whole group, and both carry"
verify --plan --step '*' --shard 1/1
assert_eq "2" "$rc" "a group that holds a runner step takes no shard"
verify --step 'nothing:*'
assert_eq "2 |devbox verify: no step named 'nothing:*' in this gate" "$rc $ran|$err" "a pattern that names no step exits 2 and names it"

echo "-- --file"
verify
assert_eq "0 lint py/test_p.py src/a.test.ts src/b.test.ts src/deep/d.test.ts" "$rc $ran" "a plain gate runs the rest"
verify
assert_eq "0 " "$rc $ran" "and then all carry"
verify --file src/a.test.ts --file ./py/test_p.py --file "$CO/src/a.test.ts"
assert_eq "0 py/test_p.py src/a.test.ts" "$rc $ran" "--file runs exactly the named files, whatever carries"
assert_eq "scope partial|plan unit selected named=1 none
plan py selected named=1 none|why py py/test_p.py named -
why unit src/a.test.ts named -" "$(field scope)|$(field plan)|$(field why)" "the record names them, with the reason named"
verify
assert_eq "0 " "$rc $ran" "and the full gate after it still carries"
for f in src/a.ts src/none.test.ts lib/a; do
  verify --file src/a.test.ts --file "$f"
  assert_eq "2 " "$rc $ran" "--file $f, which no runner step owns, exits 2 and runs nothing"
  assert_ok "and names it" grep -qF -- "--file names $f, and " <<<"$err"
done
verify --step lint --file src/b.test.ts
assert_eq "0 src/b.test.ts" "$rc $ran" "--step beside --file adds a step, which may carry"
assert_eq "2" "$(field step | wc -l)" "and the record holds both"

echo "-- a pass of some files is no pass of the step"
echo BROKEN >"$CO/lib/b"
verify --file src/a.test.ts
assert_eq "0 src/a.test.ts" "$rc $ran" "a named file passes while another one would fail"
verify --plan
assert_ok "the next gate still selects the other one" grep -qx '  src/b.test.ts  read lib/b' <<<"$out"
rm -rf "$CO/.git/devbox/records" "$CO/.git/devbox/maps"
verify --plan
assert_ok "from the stored passes alone too" grep -qx '  src/b.test.ts  read lib/b' <<<"$out"
verify --file src/a.test.ts
verify
assert_eq "1 src/b.test.ts" "$rc $ran" "and a map that holds the named file alone does not carry the step"

echo "-- --failed"
echo ok >"$CO/lib/b"
verify --full
echo BROKEN >"$CO/lib/b"
echo BROKEN >"$CO/base.txt"
OPEN=src/deep/d.test.ts verify --full
assert_eq "1 $ALL" "$rc $ran" "a gate with failures of each kind"
verify --plan --failed
assert_eq "0|lint  run  failed in run|unit  select 1 files|  src/b.test.ts  failed|deep  select 1 files|  src/deep/d.test.ts  unfinished" \
  "$rc|$(sed 's/  1 failed and.*//; s/ in run .*/ in run/' <<<"$out" | tr '\n' '|' | sed 's/|$//')" \
  "--failed plans the failed and the unfinished files and the failed step with no runner"
echo base >"$CO/base.txt"
verify --failed
assert_eq "1 lint src/b.test.ts src/deep/d.test.ts" "$rc $ran" "and runs them"
assert_eq "scope partial" "$(field scope)" "under a partial record"
echo ok >"$CO/lib/b"
verify --failed
assert_eq "0 src/b.test.ts" "$rc $ran" "the next --failed runs what that one left red"
n="$(records)"
verify --failed
assert_eq "0 |$n" "$rc $ran|$(records)" "with nothing red left it runs nothing, exits 0 and writes no record"
assert_ok "and says so" grep -q '^devbox verify: run .*, holds no failed step and no failed or unfinished test file to run, so there is nothing to run$' <<<"$err"
verify --plan --json --failed
assert_eq "0|[]" "$rc|$(tr -d '\n' <<<"$out")" "and its plan as data is an empty list"
CRASH=py verify --step py --full
assert_eq "1 " "$rc $ran" "a runner that ends before its first file"
verify --failed
assert_eq "0 py/test_p.py" "$rc $ran" "runs as a whole, since its record names no file"
verify
assert_eq 0 "$rc" "a plain gate ends green"
git -C "$CO" checkout -q -b side
verify --failed
assert_eq "0 " "$rc $ran" "another branch's record says nothing of this one"
assert_ok "and the line names this branch" grep -q 'branch side has no record' <<<"$err"
git -C "$CO" checkout -q --detach
verify --failed
assert_eq "2 " "$rc $ran" "a detached HEAD has no record of its own, so --failed exits 2"
git -C "$CO" checkout -q main

echo "-- --plan --json"
echo more >>"$CO/lib/a"; echo more >>"$CO/base.txt"
verify --plan --json
assert_eq 0 "$rc" "--plan --json exits 0"
assert_eq "[|]" "$(sed -n '1p;$p' <<<"$out" | tr '\n' '|' | sed 's/|$//')" "it prints one list"
assert_eq '{"step":"lint","action":"run","plan":"full","reason":"inputs","firstDiff":"base.txt","files":[]},' \
  "$(grep '"step":"lint"' <<<"$out")" "with one object per step on its own line"
verify
echo more >>"$CO/lib/a"
verify --plan --json
assert_eq '{"step":"unit","action":"select","plan":"selected","reason":"read=1","firstDiff":"lib/a","files":[{"path":"src/a.test.ts","reason":"read","firstDiff":"lib/a"}]},' \
  "$(grep '"step":"unit"' <<<"$out")" "a selected step lists its files, each with its reason"
assert_eq '{"step":"py","action":"carry","plan":"carried","reason":"pass","firstDiff":null,"files":[]}' "$(grep '"step":"py"' <<<"$out")" \
  "a carried step has no first difference"
if command -v python3 >/dev/null 2>&1; then
  assert_eq "types:a types:b lint unit deep py" "$(python3 -I -c 'import json, sys; print(*[s["step"] for s in json.load(sys.stdin)])' <<<"$out")" "a JSON parser reads it"
fi
verify --plan --json --file src/b.test.ts
assert_eq '{"step":"unit","action":"select","plan":"selected","reason":"named=1","firstDiff":null,"files":[{"path":"src/b.test.ts","reason":"named","firstDiff":null}]}' \
  "$(grep '"step"' <<<"$out")" "a named file has the reason named"

echo "-- what does not go together"
for args in "--json" "--file" "--failed --step lint" "--failed --file src/a.test.ts" "--file src/a.test.ts --full" "--failed --fresh" \
  "--file src/a.test.ts --step unit --shard 1/2" "--run --file src/a.test.ts -- true" "--run --failed -- true"; do
  read -ra words <<<"$args"
  rc=0
  err="$(cd "$CO" && bash "$DBX/client/libexec/devbox-verify" "${words[@]}" 2>&1)" || rc=$?
  assert_eq 2 "$rc" "$args is refused"
  assert_ok "with a line of devbox" grep -qE '^devbox (verify|run): ' <<<"$err"
done

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
