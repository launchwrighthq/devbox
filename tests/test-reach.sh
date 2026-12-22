#!/bin/bash
# `devbox reach` and the reach-budget check of a gate, through the real client
# with a stub of the step runner, so the maps and the pass store are those a
# gate writes.
#
# The risk is a budget that stays green while one import makes every test read
# a path, and one that turns red for a new test that reads what all tests read.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT DEVBOX_STRICT_TREE DEVBOX_REACH_GATE

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

DBX="$TMP/dbx" CO="$TMP/co"
mkdir -p "$DBX" "$TMP/home" "$TMP/run" "$TMP/tmp"
cp -r "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$DBX/"
cp ./step-runner-stub.sh "$DBX/client/share/steps/devbox-steps"

# runner-sim <step> <dir>: each test file is a list of the paths it reads, and
# setup.txt of its folder lists what every one of them reads.
cat >"$TMP/runner-sim" <<'EOF'
#!/bin/bash
step="$1" dir="$2"
printf 'read\t-\t%s/own.txt\nsetup\t-\tnode_modules/tool/\n' "$dir" >"$FAKE_TRACES/$step.trace"
mapfile -t files < <(awk -F'\t' -v s="$step" '$1 == "file" && $2 == s { print $3 }' "$DEVBOX_STEPS_PLAN")
[ "${#files[@]}" -gt 0 ] || files=("$dir"/*.test.ts)
for f in "${files[@]}"; do
  printf 'file\tvitest\t%s\tstart\nfile\tvitest\t%s\tpass\t1\n' "$f" "$f" >>"$DEVBOX_LEDGER"
  while read -r path; do
    kind=read
    case "$path" in node_modules/*) kind=setup ;; */) kind=list ;; esac
    printf '%s\t%s\t%s\n' "$kind" "$f" "$path" >>"$FAKE_TRACES/$step.trace"
  done < <(cat "$f" "$dir/setup.txt"; echo "$dir/setup.txt")
done
EOF

rc=0 out="" err=""
verify() {
  local traces
  rc=0
  traces="$(mktemp -d "$TMP/tr.XXXXXX")"
  printf 'read\t-\tdocs.txt\n' >"$traces/lint.trace"
  out="$(cd "$CO" && env HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" FAKE_RUNNER_LOG="$TMP/runner.log" \
    FAKE_TRACES="$traces" "${EXTRA[@]}" bash "$DBX/client/bin/devbox" verify --local "$@" 2>"$TMP/err")" || rc=$?
  err="$(cat "$TMP/err")"
}
EXTRA=(DEVBOX_X=1)
reach() { rc=0; out="$(cd "$CO/${SUB-}" && bash "$DBX/client/bin/devbox" reach "$@" 2>&1)" || rc=$?; }
field() { (cd "$CO" && source "$REPO/client/libexec/devbox-record" && grep "^$1" "$(devbox_record_newest "$(devbox_record_branch)")") | tr '\t' ' '; }

mkdir -p "$CO/.devbox" "$CO/web" "$CO/api" "$CO/lib"
git -C "$CO" init -q -b main
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
{
  printf 'lint -- true\n'
  printf 'web runner=vitest dir=web/ -- bash %s web web\n' "$TMP/runner-sim"
  printf 'api runner=vitest dir=api/ -- bash %s api api\n' "$TMP/runner-sim"
} >"$CO/.devbox/steps"
for f in all most one wide text; do echo "$f" >"$CO/lib/$f.txt"; done
echo d >"$CO/docs.txt"
for d in web api; do echo own >"$CO/$d/own.txt"; echo lib/all.txt >"$CO/$d/setup.txt"; done
for f in a b c d; do echo lib/most.txt >"$CO/web/$f.test.ts"; done
printf 'lib/one.txt\nlib/text.txt\nlib/\nnode_modules/x/i.js\n' >"$CO/web/d.test.ts"
for f in a b; do echo node_modules/x/i.js >"$CO/api/$f.test.ts"; done
git -C "$CO" add . && git -C "$CO" commit -qm one

echo "-- no map"
for args in lib/all.txt --hubs "--hubs --save"; do
  # shellcheck disable=SC2086  # the words of one case
  reach $args
  assert_eq "1 no devbox test map under $CO/.git/devbox/maps: run the gate once" "$rc $out" "reach $args exits 1 and says so"
done

echo "-- a path"
verify
assert_eq "0" "$rc" "the gate passes"
assert_fail "with no .devbox/reach.json it checks no budget" grep -q reach-budget <<<"$out$err$(field step)"
reach lib/all.txt lib/most.txt lib/none.txt
assert_eq "0|6 lib/all.txt  web 4  api 2|3 lib/most.txt  web 3|0 lib/none.txt" "$rc|$(paste -sd'|' <<<"$out")" "the readers of each path, the step with the most first"
reach web/own.txt
assert_eq "4 web/own.txt  web 4" "$out" "a path the step's own process read reaches every test file of it"
reach lib/ ./lib/one.txt "$CO/lib/one.txt"
assert_eq "1 lib/  web 1|1 lib/one.txt  web 1|1 lib/one.txt  web 1" "$(paste -sd'|' <<<"$out")" "a folder counts its listings, and a path takes any spelling"
SUB=lib reach one.txt
assert_eq "1 lib/one.txt  web 1" "$out" "a path is relative to the folder of the call"
reach docs.txt
assert_eq "0 docs.txt" "$out" "a step with no runner has no test files"

reach web/a.test.ts
assert_eq "1 web/a.test.ts  web 1" "$out" "a test file reads itself"

echo "-- the hubs"
reach --hubs --step web
assert_eq "web: 4 test files, a median of 3 paths each, 4 hubs| readers  hub|       4  lib/all.txt|       4  web/own.txt|       4  web/setup.txt|       3  lib/most.txt|   paths  test file|       5  web/d.test.ts|       3  web/a.test.ts|       3  web/b.test.ts|       3  web/c.test.ts" \
  "$(paste -sd'|' <<<"$out")" "one step: the median, the hubs and the widest test files"
assert_fail "no setup folder is a hub" grep -q node_modules <<<"$out"
reach --hubs
assert_eq "web: 4|api: 2" "$(grep -oE '^(web|api): [0-9]+' <<<"$out" | paste -sd'|')" "without --step, each step with test files"
reach --hubs --step lint
assert_eq 2 "$rc" "a step with no runner is refused"

echo "-- the passes of one branch"
git -C "$CO" checkout -q -b side
printf 'lib/most.txt\nlib/wide.txt\n' >"$CO/web/a.test.ts"
verify
reach --branch side lib/wide.txt lib/most.txt
assert_eq "0|1 lib/wide.txt  web 1|1 lib/most.txt  web 1" "$rc|$(paste -sd'|' <<<"$out")" "--branch counts what that branch ran alone"
reach --branch main lib/wide.txt lib/most.txt lib/all.txt web/own.txt
assert_eq "0 lib/wide.txt|3 lib/most.txt  web 3|6 lib/all.txt  web 4  api 2|4 web/own.txt  web 4" "$(paste -sd'|' <<<"$out")" "and main keeps its own reading"
reach --hubs --branch main --step web
assert_ok "with the hubs of that branch" grep -qx 'web: 4 test files, a median of 3 paths each, 4 hubs' <<<"$out"
reach --branch nosuch lib/all.txt
assert_eq "1 1" "$rc $(grep -c 'branch nosuch wrote no pass' <<<"$out")" "a branch with no pass exits 1"
git -C "$CO" checkout -q -- web && git -C "$CO" checkout -q main

echo "-- the saved reading"
reach --hubs --check
assert_eq 2 "$rc" "--check with no saved reading exits 2"
verify --full
reach --hubs --save --step web
assert_eq "0 wrote .devbox/reach.json: 4 hubs of 1 steps" "$rc $out" "--save --step writes one step"
reach --hubs --save
assert_eq '{
  "steps": {
    "api": {
      "testFiles": 2,
      "hubs": {
        "api/own.txt": 2,
        "api/setup.txt": 2,
        "lib/all.txt": 2
      }
    },
    "web": {
      "testFiles": 4,
      "hubs": {
        "lib/all.txt": 4,
        "lib/most.txt": 3,
        "web/own.txt": 4,
        "web/setup.txt": 4
      }
    }
  }
}' "$(cat "$CO/.devbox/reach.json")" "--save writes the test files and the hubs of each step, sorted"
cp "$CO/.devbox/reach.json" "$TMP/saved.json"
reach --hubs --save --step api
assert_ok "--save --step keeps the other steps" cmp -s "$TMP/saved.json" "$CO/.devbox/reach.json"
reach --hubs --check
assert_eq "0 reach-budget: green, 2 steps checked" "$rc $out" "the reading matches itself"
tr -d ' \n' <"$TMP/saved.json" >"$CO/.devbox/reach.json"
reach --hubs --check
assert_eq 0 "$rc" "the check reads the file in another layout"
sed -i 's/"api"/"old"/' "$CO/.devbox/reach.json"
reach --hubs --check
assert_eq "0 green  api  has no entry in .devbox/reach.json|reach-budget: green, 1 steps checked" "$rc $(paste -sd'|' <<<"$out")" "a step with no entry is green and named"
echo '{"steps": [' >"$CO/.devbox/reach.json"
reach --hubs --check
assert_eq 2 "$rc" "a file that is no reading exits 2"
cp "$TMP/saved.json" "$CO/.devbox/reach.json"

echo "-- the check of a gate"
verify --plan
assert_fail "--plan does not run it" grep -q reach-budget <<<"$out$err"
verify
assert_eq "0 devbox: green" "$rc $(tail -n 1 <<<"$out" | grep -o '^devbox: green')" "a gate of today's reading is green"
assert_eq "step reach-budget - pass" "$(field 'step.reach-budget' | cut -d' ' -f1-4)" "with the step reach-budget in its record"
for f in e f; do echo lib/most.txt >"$CO/web/$f.test.ts"; done
verify
assert_eq "0 1" "$rc $(grep -c 'reach-budget: green' <<<"$out")" "new test files that read the saved hubs are green"
printf 'lib/all.txt\nlib/wide.txt\n' >"$CO/web/setup.txt"
verify
assert_eq 1 "$rc" "an import in the setup file that every test then reads is red"
assert_ok "it names the step, the path and both counts" grep -qx 'red  web  lib/wide.txt  is a new hub: 6 of 6 test files read it' <<<"$out"
assert_eq 'devbox: red (reach-budget failed)|verify: failures {"reach-budget": {"code": 1, "attributable": false, "failedFiles": []}}' \
  "$(tail -n 2 <<<"$out" | paste -sd'|')" "the verdict and the failures line name it"
assert_eq "plan reach-budget full reach lib/wide.txt" "$(field 'plan.reach-budget')" "the record holds the path"
assert_ok "devbox result --log prints it" grep -q '^red  web  lib/wide.txt' <<<"$(cd "$CO" && bash "$DBX/client/bin/devbox" result --log reach-budget)"
EXTRA=(DEVBOX_STRICT=1)
verify
assert_eq "1 0" "$rc $(grep -c '^web  *\(pass\|fail\)' <<<"$out")" "the next gate, whose steps all carry, stays red, with the gate's own code under strict"
EXTRA=(DEVBOX_X=1)
verify --failed
assert_ok "--failed names the check to run" grep -q 'devbox reach --hubs --check does' <<<"$err"
verify --step web --full
assert_eq "0 0" "$rc $(grep -c reach-budget <<<"$out$err")" "a gate of named steps skips it"
EXTRA=(CI=1 DEVBOX_NO_SETUP=1)
verify --full
assert_eq "0 1" "$rc $(grep -c 'reach-budget skipped' <<<"$err")" "a CI job skips it with one line"
EXTRA=(DEVBOX_X=1)
reach --hubs --save
verify
assert_eq 0 "$rc" "--save accepts the wider reading"

echo "-- a saved hub that grows"
echo lib/one.txt >"$CO/web/a.test.ts"
verify
assert_eq 0 "$rc" "a hub that loses a reader is green"
reach --hubs --save
echo lib/most.txt >"$CO/web/a.test.ts"
verify
assert_eq "1 red  web  lib/most.txt  saved with 4 readers of 6 test files, now 5 of 6" "$rc $(grep '^red ' <<<"$out")" "one that gains a reader with no new test file is red"
echo lib/one.txt >"$CO/web/a.test.ts"
verify
assert_eq "0 plan web carried pass none" "$rc $(field 'plan.web')" "a revert of the edit is green, although the map holds the reads of the edit"
echo lib/most.txt >"$CO/web/a.test.ts"
verify
assert_eq "1 red  web  lib/most.txt  saved with 4 readers of 6 test files, now 5 of 6" "$rc $(grep '^red ' <<<"$out")" "and the edit again is red, although its step carries"
rm -rf "$CO/.git/devbox/maps"
reach --hubs --check
assert_eq 1 "$rc" "with no map at all the command exits 1"
printf 'reach-budget -- true\n' >>"$CO/.devbox/steps"
verify --plan
assert_eq 2 "$rc" "a project step of that name is refused"

echo "-- arguments"
for args in "" "--hubs lib/a" "--save lib/a" "--step web lib/a" "--hubs --save --check" "--hubs --save --branch main" "--nope"; do
  # shellcheck disable=SC2086  # the words of one case
  reach $args
  assert_eq 2 "$rc" "reach $args is refused"
done

echo "$TESTS_RUN $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
