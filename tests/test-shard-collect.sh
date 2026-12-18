#!/bin/bash
# The test files of a pytest shard come from pytest's own collection.
#
# MEASURED in a consumer's CI: `devbox verify --local --step <step> --shard
# <i>/<n>` split every test_*.py under the step's folder, by the name rule, and
# handed each shard's files to pytest. pytest runs every file it is handed and
# reads no testpaths, --ignore or collect_ignore for it, so test files outside
# testpaths and test files that a conftest ignores ran, and failed on modules
# that only another environment holds. Two of eleven jobs were red; the
# unsharded step, where pytest chose its files, was green on a devbox.
#
# The end-to-end cases run a copy of this client whose step runner is a stub
# that logs the plan, as tests/test-verify-learn.sh does. The step command is
# a fake pytest that collects by the two rules of the incident, testpaths in
# pytest.ini and collect_ignore in a conftest.py. A real pytest runs the same
# fixture too when python3 or DEVBOX_TEST_PYTHON imports it; the output names
# which ran.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 PYTHONDONTWRITEBYTECODE=1
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the collection's output, read by devbox-plan ─────────────────────────────

# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
# shellcheck source=client/libexec/devbox-plan
source "$REPO/client/libexec/devbox-plan"

U="$TMP/unit"
mkdir -p "$U/svc/tests/sub" "$U/other"
for f in svc/tests/test_a.py svc/tests/sub/test_p.py other/test_x.py; do printf 'x\n' >"$U/$f"; done
declare -gA STEP_DIR=([test]=svc/ [rootstep]="")
# collected <rc> <output>: devbox_plan_collected for step test in $U.
collected() {
  local rc=0
  printf '%s' "$2" >"$TMP/collect.out"
  unset PLAN_COLLECTED
  (cd "$U" && devbox_plan_collected "${STEP:-test}" "$1" "$TMP/collect.out" && printf '%s' "$PLAN_COLLECTED") >"$TMP/collected" || rc=$?
  return "$rc"
}

collected 0 $'svc/tests/sub/test_p.py::test_p[a::b]\nsvc/tests/sub/test_p.py::test_p[c d]\nsvc/tests/test_a.py::test_a\n\n3 tests collected in 0.01s\n'
assert_eq "svc/tests/sub/test_p.py
svc/tests/test_a.py" "$(cat "$TMP/collected")" \
  "item lines become their files, once each and sorted, with the path before the first ::"
collected 0 $'tests/test_a.py::test_a\ntests/sub/test_p.py::test_p[x]\n\n2 tests collected in 0.01s\n'
assert_eq "svc/tests/sub/test_p.py
svc/tests/test_a.py" "$(cat "$TMP/collected")" \
  "a node id relative to a rootdir in the step's folder is made relative to the checkout root"
collected 0 $'  warnings summary line with a::b\nsvc/tests/test_a.py::test_a\n\n1 test collected in 0.01s\n'
assert_eq "svc/tests/test_a.py" "$(cat "$TMP/collected")" "an indented line is no item line"
collected 5 $'\nno tests collected in 0.01s\n'
assert_eq "0:" "$?:$(cat "$TMP/collected")" "exit 5, no test collected, is an empty list"
collected 0 $'\n0 tests\n'; rc=$?
assert_eq 1 "$rc" "exit 0 with no item line does not parse, and is refused"
collected 2 $'svc/tests/test_a.py::test_a\nERROR svc/tests/test_b.py\nInterrupted: 1 error during collection\n'; rc=$?
assert_eq 1 "$rc" "exit 2, a collection error, is refused"
collected 4 $'ERROR: file or directory not found: x\n'; rc=$?
assert_eq 1 "$rc" "exit 4, a usage error, is refused"
collected 0 $'svc/tests/test_gone.py::test_a\n'; rc=$?
assert_eq 1 "$rc" "an item whose file does not exist is refused"
collected 0 $'other/test_x.py::test_x\n'; rc=$?
assert_eq 1 "$rc" "an item outside the step's folder is refused, since the runner names files from that folder"
STEP=rootstep collected 0 $'other/test_x.py::test_x\nsvc/tests/test_a.py::test_a\n'
assert_eq "other/test_x.py
svc/tests/test_a.py" "$(cat "$TMP/collected")" "a step with no dir= takes every file of the checkout"

# ── end to end on this laptop, with the stub runner ──────────────────────────

DBX="$TMP/dbx"
mkdir -p "$DBX"
cp -r "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$DBX/"
cat >"$DBX/client/share/steps/devbox-steps" <<'RUNNER'
#!/bin/bash
# A stub of the step runner, for tests/test-shard-collect.sh: it logs the
# plan and runs nothing.
set -u
names=()
while IFS=$'\t' read -r kind name a _; do
  case "$kind" in
    step) names+=("$name"); printf 'plan %s %s\n' "$name" "$a" >>"$FAKE_RUNNER_LOG" ;;
    file|test) printf '%s %s %s\n' "$kind" "$name" "$a" >>"$FAKE_RUNNER_LOG" ;;
  esac
done <"$DEVBOX_STEPS_PLAN"
for n in "${names[@]}"; do printf 'devbox-steps: result %s pass 1 0\n' "$n"; done
RUNNER

# The fake pytest: a collection by testpaths of pytest.ini and collect_ignore
# of each conftest.py from the folder it runs in, printed as pytest prints it
# at --verbosity=-1. FAKE_COLLECT_RC and FAKE_COLLECT_OUT replace its answer,
# and with FAKE_NEED_ENV set it fails as a pytest of a venv that is not there
# until DEVBOX_ENVIRONMENT and the setup ran.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/fake-pytest" <<'PY'
#!/bin/bash
printf '%s|%s\n' "$PWD" "$*" >>"$FAKE_PYTEST_LOG"
case " $* " in *" --collect-only "*) ;; *) exit 0 ;; esac
if [ -n "${FAKE_NEED_ENV-}" ] && { [ "${FAKE_ENV-}" != on ] || [ ! -f "$FAKE_NEED_ENV" ]; }; then
  echo "E   ModuleNotFoundError: No module named 'fixture_env'"
  exit 4
fi
if [ -n "${FAKE_COLLECT_RC-}" ]; then printf '%s' "${FAKE_COLLECT_OUT-}"; exit "$FAKE_COLLECT_RC"; fi
read -r -a tp <<<"$(sed -n 's/^testpaths *= *//p' pytest.ini 2>/dev/null)"
[ "${#tp[@]}" -gt 0 ] || tp=(.)
n=0
while IFS= read -r f; do
  f="${f#./}"
  d="$f"
  while [ "$d" != . ]; do
    d="$(dirname "$d")"
    if [ -f "$d/conftest.py" ]; then
      for ign in $(sed -n 's/^collect_ignore *= *\[\(.*\)\]/\1/p' "$d/conftest.py" | tr -d "\"'" | tr ',' ' '); do
        case "$f" in "${d#./}/$ign"/*|"${d#./}/$ign") continue 3 ;; esac
      done
    fi
  done
  printf '%s::test_one\n%s::test_two\n' "$f" "$f"
  n=$((n + 2))
done < <(find "${tp[@]}" -type f \( -name 'test_*.py' -o -name '*_test.py' \) | LC_ALL=C sort)
if [ "$n" = 0 ]; then printf '\nno tests collected in 0.01s\n'; exit 5; fi
printf '\n%s tests collected in 0.01s\n' "$n"
PY
chmod +x "$TMP/bin/fake-pytest"

CO="$TMP/co"
mkdir -p "$CO/.devbox" "$CO/svc/tests/extra" "$CO/svc/archive/old" "$CO/web"
git -C "$CO" init -q
: >"$CO/.devbox/exclude"
printf '[pytest]\ntestpaths = tests\naddopts = -v\n' >"$CO/svc/pytest.ini"
printf 'collect_ignore = ["extra"]\n' >"$CO/svc/tests/conftest.py"
for f in a b c; do printf 'def test_one():\n    pass\n\n\ndef test_two():\n    pass\n' >"$CO/svc/tests/test_$f.py"; done
printf 'import absent_module_one\n\n\ndef test_one():\n    pass\n' >"$CO/svc/tests/extra/test_extra.py"
printf 'import absent_module_two\n\n\ndef test_one():\n    pass\n' >"$CO/svc/archive/old/test_old.py"
printf 'w\n' >"$CO/web/a.test.ts"
printf 'w\n' >"$CO/web/b.test.ts"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
steps_file() {
  cat >"$CO/.devbox/steps" <<EOF
test runner=pytest dir=svc/ -- $1 -q
web runner=vitest dir=web/ -- true
EOF
}
steps_file "$TMP/bin/fake-pytest"
mkdir -p "$TMP/home" "$TMP/run" "$TMP/tmp"

out="" rc=0
verify() {
  rc=0
  : >"$TMP/runner.log"; : >"$TMP/pytest.log"
  out="$(cd "$CO" && env PATH="$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" \
    FAKE_RUNNER_LOG="$TMP/runner.log" FAKE_PYTEST_LOG="$TMP/pytest.log" bash "$DBX/client/libexec/devbox-verify" "$@" 2>&1)" || rc=$?
}
shard_files() { awk '$1 == "file" && $2 == "test" { print $3 }' "$TMP/runner.log"; }
collects() { grep -c -- '--collect-only' "$TMP/pytest.log"; }

echo "-- a pytest shard under --local splits the files pytest collects"
union=""
for i in 1 2; do
  verify --local --full --step test --shard "$i/2"
  assert_eq 0 "$rc" "shard $i of 2 runs"
  union+="$(shard_files)"$'\n'
  assert_fail "shard $i holds no file outside testpaths" grep -qx 'file test svc/archive/old/test_old.py' "$TMP/runner.log"
  assert_fail "shard $i holds no file of collect_ignore" grep -qx 'file test svc/tests/extra/test_extra.py' "$TMP/runner.log"
  assert_fail "and no such file in its test lines either" grep -qE '^test test svc/(archive|tests/extra)/' "$TMP/runner.log"
done
assert_eq "svc/tests/test_a.py
svc/tests/test_b.py
svc/tests/test_c.py" "$(printf '%s' "$union" | grep . | LC_ALL=C sort)" \
  "every collected file lands in exactly one shard, and the union is the collected list"
assert_eq "$CO/svc|-q --collect-only --verbosity=-1" "$(grep -- '--collect-only' "$TMP/pytest.log")" \
  "pytest collects in the step's folder, with the step's own command and no file argument"

echo "-- exit 5, no test collected"
FAKE_COLLECT_RC=5 FAKE_COLLECT_OUT=$'\nno tests collected in 0.01s\n' verify --local --full --step test --shard 1/2
assert_eq 0 "$rc" "a collection of no test fails nothing"
assert_eq "" "$(shard_files)" "and the shard runs no file"
assert_fail "the runner was not even started" grep -q '^plan ' "$TMP/runner.log"

echo "-- a collection that fails stops the plan"
FAKE_COLLECT_RC=2 FAKE_COLLECT_OUT=$'ERROR svc/tests/test_broken.py\nInterrupted: 1 error during collection\n' \
  verify --local --full --step test --shard 1/2
assert_eq 1 "$rc" "a collection error fails the shard with 1"
assert_ok "with a line that names the step and pytest's code" \
  contains "devbox verify: pytest could not list the test files of step test for shard 1/2: it exited 2" "$out"
assert_ok "and pytest's last lines" contains "Interrupted: 1 error during collection" "$out"
assert_eq "" "$(cat "$TMP/runner.log")" "and no step ran, by the name rule or any other"
FAKE_COLLECT_RC=0 FAKE_COLLECT_OUT=$'collected nothing that reads as an item\n' verify --local --full --step test --shard 2/2
assert_eq 1 "$rc" "an exit 0 whose output names no test file fails the shard too"
assert_ok "and says the output did not parse" contains "listed no test file" "$out"
assert_eq "" "$(cat "$TMP/runner.log")" "with no step run"

echo "-- the collection runs after the setup, in DEVBOX_ENVIRONMENT"
cp "$CO/.devbox/config.env" "$TMP/config.keep"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_ENVIRONMENT=export FAKE_ENV=on\nDEVBOX_SETUP=touch %s/setup-done\n' \
  "$TMP" >"$CO/.devbox/config.env"
FAKE_NEED_ENV="$TMP/setup-done" verify --local --setup --full --step test --shard 1/2
assert_eq 0 "$rc" "a pytest that exists only after the setup and in the environment collects"
assert_eq 2 "$(shard_files | grep -c .)" "and its shard runs its part"
cp "$TMP/config.keep" "$CO/.devbox/config.env"

echo "-- what does not ask pytest"
verify --local --plan --step test --shard 1/2
assert_eq 0 "$rc" "--plan of a pytest shard runs"
assert_eq 0 "$(collects)" "and runs no pytest"
assert_ok "and one line says its list is the name rule" contains "splits the test files of pytest's file name rule" "$out"
verify --local --full --step web --shard 1/1
assert_eq 0 "$rc" "a vitest shard runs"
assert_eq 0 "$(collects)" "and asks no pytest"
assert_eq "web/a.test.ts web/b.test.ts" "$(awk '$1 == "file" && $2 == "web" { print $3 }' "$TMP/runner.log" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" \
  "its files are the name rule's, as before"
verify --local --full --step test
assert_eq 0 "$(collects)" "a pytest step with no --shard asks no pytest: pytest chooses its own files"

# ── a real pytest, when one is importable ────────────────────────────────────

PYTHON=""
for candidate in python3 "${DEVBOX_TEST_PYTHON-}"; do
  [ -n "$candidate" ] || continue
  if "$candidate" -c 'import pytest' >/dev/null 2>&1; then PYTHON="$candidate"; break; fi
done
if [ -z "$PYTHON" ]; then
  echo "  shard collect: no python3 or DEVBOX_TEST_PYTHON imports pytest, so the real pytest run did not happen; the fake pytest above covers the rules"
else
  echo "  shard collect: also a real pytest $("$PYTHON" -c 'import pytest; print(pytest.__version__)')"
  steps_file "$(command -v "$PYTHON") -m pytest -p no:cacheprovider"
  union=""
  for i in 1 2 3; do
    verify --local --full --step test --shard "$i/3"
    assert_eq 0 "$rc" "real pytest: shard $i of 3 runs"
    union+="$(shard_files)"$'\n'
  done
  assert_eq "svc/tests/test_a.py
svc/tests/test_b.py
svc/tests/test_c.py" "$(printf '%s' "$union" | grep . | LC_ALL=C sort)" \
    "real pytest: the shards hold each collected file once, and no file outside testpaths or of collect_ignore"
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
