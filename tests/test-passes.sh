#!/bin/bash
# The pass store of client/libexec/devbox-passes, end to end on this laptop: a
# test file and a step carry from the clean pass of any live branch, in any
# worktree, and the record says why each other one runs.
#
# Every gate is a real `devbox-verify --local` over the stub step runner. The
# `test` step runs a small runner of its own: a test file is a list of lines,
# `read <path>`, and it fails when a file it reads is absent or holds BROKEN.
# So a result here depends on content alone, as a real test's does.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

DBX="$TMP/dbx"
mkdir -p "$DBX" "$TMP/home" "$TMP/run" "$TMP/tmp"
cp -r "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$DBX/"
cp ./step-runner-stub.sh "$DBX/client/share/steps/devbox-steps"

# The runner of the `test` step. With no `file` line in the plan it runs every
# test file, as pytest does with no path.
cat >"$TMP/pytest-sim" <<'EOF'
#!/bin/bash
: >"$FAKE_TRACES/test.trace"
mapfile -t files < <(awk -F'\t' '$1 == "file" && $2 == "test" { print $3 }' "$DEVBOX_STEPS_PLAN")
[ "${#files[@]}" -gt 0 ] || files=(tests/test_*.py)
rc=0
for f in "${files[@]}"; do
  out=pass
  printf 'file\tpytest\t%s\tstart\n' "$f" >>"$DEVBOX_LEDGER"
  while read -r word path; do
    case "$word" in
      read)
        if [ -e "$path" ]; then printf 'read\t%s\t%s\n' "$f" "$path"; else printf 'read\t%s\t%s\n' "$f" "$path"; out=fail; fi >>"$FAKE_TRACES/test.trace"
        ! grep -q BROKEN "$path" 2>/dev/null || out=fail ;;
      session) printf 'setup\t-\t%s\n' "$path" >>"$FAKE_TRACES/test.trace" ;;
      list) printf 'list\t%s\t%s\n' "$f" "$path" >>"$FAKE_TRACES/test.trace" ;;
      setup) printf 'setup\t%s\t%s\n' "$f" "$path" >>"$FAKE_TRACES/test.trace" ;;
      partial) printf 'partial\t%s\ta child started with a clean env\n' "$f" >>"$FAKE_TRACES/test.trace" ;;
    esac
  done <"$f"
  printf 'file\tpytest\t%s\t%s\t1\n' "$f" "$out" >>"$DEVBOX_LEDGER"
  echo "$f" >>"$FAKE_RAN"
  [ "$out" = pass ] || rc=1
done
[ -z "${FAKE_DURING-}" ] || env -u FAKE_DURING -u DEVBOX_LEDGER -u DEVBOX_STEPS_PLAN bash "$FAKE_DURING"
exit "$rc"
EOF
printf 'read\t-\tsrc/lint.cfg\nread\t-\tsrc/a.py\n' >"$TMP/lint.trace"

CO="$TMP/co"
# fresh: a new repository at CO, on branch main, with no record and no map.
fresh() {
  rm -rf "$CO" "$TMP"/wt-*
  mkdir -p "$CO/.devbox" "$CO/src" "$CO/tests"
  git -C "$CO" init -q -b main
  : >"$CO/.devbox/exclude"
  printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
  # shellcheck disable=SC2016 # the step's own shell expands it
  printf 'lint -- echo lint >>"$FAKE_RAN"\ntest runner=pytest -- bash %s\n' "$TMP/pytest-sim" >"$CO/.devbox/steps"
  local f
  for f in a b c; do
    echo "v1 $f" >"$CO/src/$f.py"
    echo "read src/$f.py" >"$CO/tests/test_$f.py"
  done
  echo "v1" >"$CO/src/lint.cfg"
  echo "notes" >"$CO/notes.md"
  commit "$CO"
}
commit() { git -C "$1" add -A && git -C "$1" commit -qm change; }
# worktree <name>: a checkout of a new branch <name> at $TMP/wt-<name>.
worktree() { git -C "$CO" worktree add -q -b "$1" "$TMP/wt-$1"; }

out="" rc=0
gate_env=()
# gate <checkout> [args...]: one gate there; `ran` then says what ran.
gate() {
  local dir="$1" traces
  shift
  rc=0
  traces="$(mktemp -d "$TMP/tr.XXXXXX")"
  cp "$TMP/lint.trace" "$traces/lint.trace"
  : >"$dir.ran"
  out="$(cd "$dir" && env HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" FAKE_RUNNER_LOG="$TMP/runner.log" \
    FAKE_TRACES="$traces" FAKE_RAN="$dir.ran" ${gate_env[@]+"${gate_env[@]}"} \
    bash "$DBX/client/libexec/devbox-verify" --local "$@" 2>&1)" || rc=$?
  ran="$(sed 's|^tests/test_||; s|\.py$||' "$dir.ran" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
}
why() { rc=0; out="$(cd "$CO" && env HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" bash "$DBX/client/bin/devbox" why "$@" 2>&1)" || rc=$?; }
P="$CO/.git/devbox/passes"
branches() { find "$P/branches" -type f | wc -l; }
record() { (cd "${1:-$CO}" && source "$REPO/client/libexec/devbox-record" && cat "$(devbox_record_newest "$(devbox_record_branch)")"); }
field() { record "${2:-$CO}" | grep "^$1" | tr '\t' ' '; }
# lose_records: every record and every map goes, and the store stays.
lose_records() { rm -rf "$CO/.git/devbox/records" "$CO/.git/devbox/maps"; }

echo "-- the passes of two branches in two worktrees"
fresh
gate "$CO"
assert_eq "0 a b c lint" "$rc $ran" "the first gate of main runs every test file and passes"
assert_ok "and writes the store in the git common dir" test -f "$P/names" -a -f "$P/trees" -a -f "$P/steps/test"
worktree side
echo "v2" >>"$TMP/wt-side/src/a.py"
gate "$TMP/wt-side"
assert_eq "0 a lint" "$rc $ran" "a branch that changed one source runs the test that read it"
gate "$CO"
assert_eq "0 " "$rc $ran" "main again carries all from its own pass, whatever the other branch wrote"
echo "v2" >>"$CO/src/c.py"
gate "$CO"
assert_eq "0 c" "$rc $ran" "and after an edit it runs the reader of that edit, not the test the other branch ran"
assert_ok "in the store of the main checkout" test ! -e "$CO/.git/worktrees/wt-side/devbox"
commit "$TMP/wt-side"
git -C "$CO" merge -q side
gate "$CO"
assert_eq "0 " "$rc $ran" "after a merge, main carries each test from its own pass or that of the branch it merged"
echo "more" >>"$CO/notes.md"
echo "v3" >>"$CO/src/b.py"
gate "$CO"
assert_eq "0 b" "$rc $ran" "an edit runs the one test that read it, and the step that did not read it carries"

echo "-- a pass outlives its record"
lose_records
gate "$CO"
assert_eq "0 " "$rc $ran" "with every record and map gone, an unchanged tree runs nothing"
assert_eq "devbox: green (2 steps: 0 ran, 2 carried)" "$(tail -n 1 <<<"$out")" "and the verdict counts both as carried"
assert_ok "the record says that a stored pass answers" grep -q '^plan test carried stored-pass none$' <<<"$(field plan)"
lose_records
echo "v4" >>"$CO/src/c.py"
gate "$CO"
assert_eq "0 c" "$rc $ran" "with them gone, an edit runs its reader alone"
assert_ok "as a selection that names the path" grep -q '^why test tests/test_c.py read src/c.py$' <<<"$(field why)"

echo "-- one pass of two branches is one entry"
fresh
gate "$CO"
worktree side
gate "$TMP/wt-side"
assert_eq "0 " "$rc $ran" "a new branch at the same content carries"
assert_eq 3 "$(grep -c '^file' "$P/steps/test")" "three test files have three passes, not six"
assert_eq 2 "$(branches)" "and two branches name them"
lines="$(wc -l <"$P/names")"
echo "v2" >>"$TMP/wt-side/src/a.py"
gate "$TMP/wt-side"
assert_eq "4 $lines" "$(grep -c '^file' "$P/steps/test") $(wc -l <"$P/names")" "a changed source adds one pass and no path"

echo "-- the passes of a deleted branch go"
git -C "$CO" worktree remove --force "$TMP/wt-side"
git -C "$CO" branch -qD side
gate "$CO"
assert_eq "1 3" "$(branches) $(grep -c '^file' "$P/steps/test")" "the next gate of main drops the branch and the pass only it named"
assert_eq 1 "$(grep -c '^tree' "$P/trees")" "with the tree of that pass"
lose_records
gate "$CO"
assert_eq "0 " "$rc $ran" "main keeps its own"
lose_records
echo "v2" >>"$CO/src/a.py"
gate "$CO"
assert_eq "0 a lint" "$rc $ran" "and the content of the deleted branch has no pass now"

echo "-- a failed run stores no pass"
fresh
gate "$CO"
echo BROKEN >>"$CO/src/a.py"
gate "$CO"
assert_eq "1 a lint" "$rc $ran" "a broken source fails its test"
assert_eq 3 "$(grep -c '^file' "$P/steps/test")" "which adds no pass"
gate "$CO"
assert_eq "1 a" "$rc $ran" "the failed file runs again on the same content"
assert_ok "with the reason failed" grep -q '^why test tests/test_a.py failed -$' <<<"$(field why)"
worktree other
gate "$TMP/wt-other"
assert_eq "0 " "$rc $ran" "another branch at the good content carries"
echo BROKEN >>"$TMP/wt-other/src/a.py"
gate "$TMP/wt-other"
assert_eq "1 a" "$rc $ran" "and at the broken content it runs the file, since no branch passed there"
git -C "$CO" checkout -q -- src/a.py
echo "v2" >>"$CO/src/c.py"
gate "$CO"
assert_eq "0 a c" "$rc $ran" "the failed file of a branch runs once more there, also at a content that passed before"
gate "$CO"
assert_eq "0 " "$rc $ran" "then it carries"

echo "-- what a pass does not cover"
fresh
echo "list src/" >>"$CO/tests/test_a.py"
gate "$CO"
lose_records
echo x >"$CO/src/new.py"
gate "$CO"
assert_eq "0 a" "$rc $ran" "a test file that listed a folder runs when the folder holds another entry"
lose_records
rm "$CO/src/new.py" "$CO/src/b.py"
gate "$CO"
assert_eq "1 a b" "$rc $ran" "a test file that read a file which is gone runs, and so does the one that listed its folder"
lose_records
git -C "$CO" checkout -q -- src/b.py
sed -i 's|^lint -- |lint -- : ; |' "$CO/.devbox/steps"
gate "$CO"
assert_ok "a step whose line changed runs" grep -qw lint <<<"$ran"
assert_ok "with that reason and the steps file" grep -q '^plan lint full step-line ' <<<"$(field plan)"
fresh
echo "read src/gone.py" >>"$CO/tests/test_a.py"
echo x >"$CO/src/gone.py"
gate "$CO"
rm "$CO/src/gone.py"
echo "read src/a.py" >"$CO/tests/test_a.py"
gate "$CO"
assert_eq "0 a" "$rc $ran" "a test whose own file and read file changed runs"
fresh
gate "$CO"
echo "partial" >>"$CO/tests/test_a.py"
gate "$CO"
lose_records
echo "v2" >>"$CO/src/c.py"
gate "$CO"
assert_eq "0 a c" "$rc $ran" "a test file whose reads are partial runs when another input of its step differs"
assert_ok "and says so" grep -q '^why test tests/test_a.py partial src/c.py$' <<<"$(field why)"
lose_records
printf '[pytest]\n' >"$CO/pytest.ini"
gate "$CO"
assert_eq "0 a b c" "$rc $ran" "a new runner configuration runs every test file"
assert_ok "in full, for that reason" grep -q '^plan test full runner-config pytest.ini$' <<<"$(field plan)"
lose_records
echo "read src/a.py" >"$CO/tests/test_new.py"
gate "$CO"
assert_eq "0 a new" "$rc $ran" "a new test file runs, and so does the file with partial reads"
lose_records
rm "$CO/tests/test_new.py"
gate "$CO"
assert_eq "0 a" "$rc $ran" "a deleted one runs nothing of its own"
sed -i 's|^test runner=pytest|test runner=pytest rerun=always|' "$CO/.devbox/steps"
gate "$CO"
assert_eq "0 a b c" "$rc $ran" "rerun=always runs in full whatever the store holds"
assert_ok "and says why" grep -q '^plan test full always none$' <<<"$(field plan)"
gate "$CO" --full
assert_eq "0 a b c lint" "$rc $ran" "--full reads no stored pass"
assert_ok "and its reason is the flag" grep -q '^plan lint full flag none$' <<<"$(field plan)"

echo "-- lock files and the packages a test read"
fresh
pkgs() { # pkgs <version of one> <version of two>
  printf 'lockfileVersion: 9.0\n\npackages:\n\n  one@%s:\n    resolution: {integrity: sha512-a%s}\n\n  two@%s:\n    resolution: {integrity: sha512-b%s}\n' "$1" "$1" "$2" "$2" >"$CO/pnpm-lock.yaml"
}
pkgs 1.0.0 1.0.0
printf 'setup node_modules/one/\n' >>"$CO/tests/test_a.py"
printf 'setup node_modules/two/\n' >>"$CO/tests/test_b.py"
gate "$CO"
assert_eq "0 a b c lint" "$rc $ran" "the first gate with a lock file runs all"
git -C "$CO" add -A && git -C "$CO" commit -qm lock
worktree locked
pkgs 1.0.0 2.0.0
gate "$CO"
first="$ran"
gate "$TMP/wt-locked"
assert_eq "0 " "$rc $ran" "the branch with the old lock file carries from the pass of main on it"
assert_ok "after main ran the test that read the changed package" grep -qw b <<<"$first"
assert_fail "and not the test that read another one" grep -qw a <<<"$first"

echo "-- uv.lock and the distributions a test imported"
fresh
dists() { # dists <version of alpha> <version of beta> <version of pytest>
  printf 'version = 1\nrequires-python = ">=3.12"\n'
  local d
  for d in "alpha $1" "beta $2" "pytest $3"; do
    printf '\n[[package]]\nname = "%s"\nversion = "%s"\nsource = { registry = "https://pypi.org/simple" }\n' "${d% *}" "${d#* }"
  done
}
dists 1 1 8 >"$CO/uv.lock"
printf 'session .venv/site-packages/pytest/\nsetup .venv/site-packages/alpha/\n' >>"$CO/tests/test_a.py"
printf 'setup .venv/site-packages/beta/\n' >>"$CO/tests/test_b.py"
gate "$CO"
assert_eq "0 a b c lint" "$rc $ran" "the first gate with a uv.lock runs all"
commit "$CO"
worktree pins
gate "$TMP/wt-pins"
lose_records
dists 1 2 8 >"$CO/uv.lock"
gate "$CO"
assert_eq "b" "$(tr ' ' '\n' <<<"$ran" | grep -v lint | tr '\n' ' ' | sed 's/ $//')" "a changed distribution runs the test that imported it, from the store alone"
gate "$TMP/wt-pins"
assert_eq "0 " "$rc $ran" "the branch with the old uv.lock carries"
lose_records
dists 1 2 9 >"$CO/uv.lock"
gate "$CO"
assert_eq "a b c" "$(tr ' ' '\n' <<<"$ran" | grep -v lint | tr '\n' ' ' | sed 's/ $//')" "another pytest runs every test"

echo "-- a detached checkout"
fresh
gate "$CO"
git -C "$CO" worktree add -q --detach "$TMP/wt-loose"
echo "v2" >>"$TMP/wt-loose/src/a.py"
gate "$TMP/wt-loose"
assert_eq "0 a lint" "$rc $ran" "a detached worktree reads the passes of the branches"
gate "$TMP/wt-loose"
assert_eq "0 " "$rc $ran" "and keeps its own"
commit "$TMP/wt-loose"
echo "v3" >>"$TMP/wt-loose/src/b.py"
gate "$TMP/wt-loose"
assert_eq "0 b 2" "$rc $ran $(branches)" "on a new commit it still keeps one set, under its worktree"
git -C "$CO" worktree remove --force "$TMP/wt-loose"
gate "$CO"
assert_eq 1 "$(branches)" "which goes with the worktree"

echo "-- a store file that cannot be read"
fresh
gate "$CO"
lose_records
printf 'garbage\n' >"$P/steps/test"
gate "$CO"
assert_eq "0 a b c" "$rc $ran" "the plan goes without a broken file, and the other step carries"
assert_ok "one line names it" grep -q "could not read the stored passes in .*/steps/test (.*), so it is now .*/steps/test.bad" <<<"$out"
assert_eq 1 "$(grep -c 'could not read the stored passes' <<<"$out")" "and only one"
assert_ok "the broken file is kept beside the new one" test -f "$P/steps/test.bad" -a -f "$P/steps/test"
lose_records
gate "$CO"
assert_eq "0 " "$rc $ran" "the next gate reads the new file"
lose_records
sed -i '$d' "$P/names"
gate "$CO"
assert_eq "0 a b c lint" "$rc $ran" "a names file cut short makes every stored pass unknown"
lose_records
gate "$CO"
assert_eq "0 " "$rc $ran" "and the gate after it wrote a whole store again"

echo "-- a step file older than the names file"
# A plan takes no lock, so it can read a step file and then a names file from
# which a gate that ended in between dropped the paths of that step file.
fresh
gate "$CO"
lose_records
grep -v 'src/a.py$' "$P/names" >"$TMP/names" && cp "$TMP/names" "$P/names"
echo BROKEN >>"$CO/src/a.py"
gate "$CO"
assert_eq "1 a b c lint" "$rc $ran" "a pass whose read has no name in the names file matches nothing"

echo "-- a branch file that goes while a plan reads the store"
# Another gate removes the file of a deleted branch between the listing and
# the read of it. The awk here does so once.
fresh
gate "$CO"
worktree side
gate "$TMP/wt-side"
lose_records
mkdir -p "$TMP/shim"
cat >"$TMP/shim/awk" <<EOF
#!/bin/bash
case " \$* " in *" phase=trees "*" phase=names "*" phase=man "*)
  if [ ! -e "$TMP/shim/done" ]; then touch "$TMP/shim/done"; rm -- "\$(grep -l "side" "$P"/branches/*)"; fi ;;
esac
exec "$(command -v awk)" "\$@"
EOF
chmod +x "$TMP/shim/awk"
gate_env=(PATH="$TMP/shim:$PATH")
gate "$CO"
gate_env=()
assert_ok "the file went during the plan" test -e "$TMP/shim/done"
assert_eq "0 " "$rc $ran" "the plan reads the store again and carries"
assert_fail "with no error line" grep -qE 'awk:|could not' <<<"$out"

echo "-- the map of another branch names other reads"
fresh
gate "$CO"
worktree side
echo "read src/c.py" >"$TMP/wt-side/tests/test_b.py"
gate "$TMP/wt-side"
assert_eq "0 b" "$rc $ran" "a branch whose test reads another file writes the one map they share"
gate "$CO"
assert_eq "0 " "$rc $ran" "main carries from its stored pass"
echo BROKEN >>"$CO/src/b.py"
gate "$CO"
assert_eq "1 b" "$rc $ran" "and the read that the map no longer names still runs its test"
fresh
echo "read src/b.py" >>"$CO/tests/test_a.py"
commit "$CO"
gate "$CO"
worktree side
echo "read src/a.py" >"$TMP/wt-side/tests/test_a.py"
gate "$TMP/wt-side"
rm -rf "$P"
gate "$CO"
assert_eq "0 " "$rc $ran" "with no store, main carries by the key of its record"
echo "v2" >>"$CO/src/b.py"
gate "$CO"
assert_eq "0 a b" "$rc $ran" "and keeps no pass with the reads of the other branch"

echo "-- another gate writes the map while this one runs"
fresh
gate "$CO"
worktree side
echo "read src/c.py" >"$TMP/wt-side/tests/test_b.py"
cat >"$TMP/during" <<EOF
cd "$TMP/wt-side" && mkdir "$TMP/tr.during" && FAKE_TRACES="$TMP/tr.during" FAKE_RAN="$TMP/during.ran" \
  bash "$DBX/client/libexec/devbox-verify" --local >"$TMP/during.out" 2>&1
EOF
echo "v2" >>"$CO/src/a.py"
gate_env=(FAKE_DURING="$TMP/during")
gate "$CO"
gate_env=()
assert_eq "0 a lint tests/test_b.py" "$rc $ran $(grep test "$TMP/during.ran")" "each gate runs the test of its own change"
echo BROKEN >>"$CO/src/b.py"
gate "$CO"
assert_eq "1 b" "$rc $ran" "the first gate keeps no key over the reads of the second"

echo "-- a test file that comes back"
fresh
gate "$CO"
worktree side
rm "$TMP/wt-side/tests/test_c.py"
echo "v2" >>"$TMP/wt-side/src/a.py"
gate "$TMP/wt-side"
printf 'read src/c.py\nread src/none.py\n' >"$TMP/wt-side/tests/test_c.py"
gate "$TMP/wt-side"
assert_eq "1 c" "$rc $ran" "a test file whose path the last full run ran, and which another gate took from the map, runs"

echo "-- CI keeps no store"
fresh
gate_env=(CI=1)
gate "$CO" --no-setup
gate_env=()
assert_eq "0 a b c lint" "$rc $ran" "a CI job runs its gate"
assert_fail "and writes no store" test -e "$P"

echo "-- two gates at the same time"
fresh
worktree one
worktree two
echo "one" >>"$TMP/wt-one/src/a.py"
echo "two" >>"$TMP/wt-two/src/b.py"
(gate "$TMP/wt-one"; exit "$rc") & p1=$!
(gate "$TMP/wt-two"; exit "$rc") & p2=$!
wait "$p1"; r1=$?
wait "$p2"; r2=$?
assert_eq "0 0" "$r1 $r2" "two gates of two worktrees pass"
lose_records
gate "$TMP/wt-one"
assert_eq "0 " "$rc $ran" "the first keeps every pass"
lose_records
gate "$TMP/wt-two"
assert_eq "0 " "$rc $ran" "and so does the second"
assert_eq "" "$(find "$CO/.git/devbox" -name '*.tmp' -o -name 'passes.lock*')" "no lock and no part of a file stays"
mkdir "$CO/.git/devbox/passes.lock"
sh -c 'echo $$' >"$CO/.git/devbox/passes.lock/pid"
echo "three" >>"$TMP/wt-two/src/c.py"
gate "$TMP/wt-two"
lose_records
gate "$TMP/wt-two"
assert_eq "0 " "$rc $ran" "the lock of a process that is gone is taken over"

echo "-- devbox why"
fresh
gate "$CO"
run="$(field run | cut -d' ' -f2)"
worktree side
why test tests/test_a.py
assert_eq 0 "$rc" "why answers for a test file"
assert_ok "with the branch, the run and the target of its pass" grep -q "^nearest pass of tests/test_a.py in step test: branch main, run $run, target local, stored " <<<"$out"
assert_ok "and that nothing differs" grep -q '^  its inputs match this tree$' <<<"$out"
echo "v2" >>"$CO/src/a.py"
rm "$CO/src/b.py"
why test tests/test_a.py
assert_eq "  reason read, paths that differ: 1
  changed  src/a.py" "$(tail -n +3 <<<"$out")" "a changed read is the one path named"
why test
assert_ok "a step names each path" grep -q '^  changed  src/a.py$' <<<"$out"
assert_ok "with one that is gone" grep -q '^  deleted  src/b.py$' <<<"$out"
why lint
assert_eq "  reason inputs, paths that differ: 1
  changed  src/a.py" "$(tail -n +3 <<<"$out")" "a step with no runner names its input"
assert_eq 1 "$(find "$CO/.git/devbox/records" -name '*.record' | wc -l)" "why ran no gate"
why lint tests/test_a.py
assert_eq 2 "$rc" "a test file of a step with no runner is refused"
why nosuch
assert_eq 2 "$rc" "and so is a step the gate does not have"
why
assert_eq 2 "$rc" "and no step at all"
why test tests/test_none.py
assert_eq 1 "$rc" "a file with no stored pass exits 1"
assert_ok "and says so" grep -q "^devbox why: no stored pass of tests/test_none.py in step test in " <<<"$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
