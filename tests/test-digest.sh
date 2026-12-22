#!/bin/bash
# The digest rules of client/libexec/devbox-digest: which edits of a
# package.json, a pyproject.toml or another manifest file a test can see.
#
# Two risks. A field that counts and is not read carries a test over a real
# change. A field that does not count and changes the digest runs a whole suite
# for a new script. Both formats are parsed in awk, so the odd forms are here.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT DEVBOX_DIGEST_RULES

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
# shellcheck source=client/libexec/devbox-plan
source "$REPO/client/libexec/devbox-plan"

W="$TMP/files"
mkdir -p "$W" && cd "$W" || exit 1
DEVBOX_DIGEST_RULES=""
# digest <path>: the digest line's hash of one file, or `whole`.
digest() {
  local out
  out="$(devbox_map_unpinned <(sha256sum -- "$1"))" || { echo failed; return; }
  [ -n "$out" ] && printf '%s\n' "${out:0:12}" || echo whole
}
# edit <same|other> <path> <sed expression> <what>: one edit of the file, then back.
edit() {
  local before after
  before="$(digest "$2")"
  cp -- "$2" "$TMP/keep"
  sed -i "$3" "$2"
  cmp -s -- "$TMP/keep" "$2" && _fail "$4" "the edit changed nothing"
  after="$(digest "$2")"
  if [ "$1" = same ]; then assert_eq "$before" "$after" "$4"; else assert_ok "$4" test "$before" != "$after" -a "$after" != failed; fi
  cp -- "$TMP/keep" "$2"
}

echo "-- package.json"
cat >package.json <<'EOF'
{
  "name": "app",
  "version": "1.0.0",
  "description": "an app, with \"quotes\" and a brace }",
  "type": "module",
  "scripts": {
    "build": "tsc -b && echo \"}\"",
    "test": "vitest"
  },
  "keywords": ["a", "b"],
  "exports": {
    ".": { "import": "./a.mjs", "require": "./a.cjs" },
    "./sub": ["./b.mjs", null]
  },
  "devDependencies": {
    "@launchwrighthq/devbox-client": "github:launchwrighthq/devbox-client#v1.0.0",
    "left-pad": "^1.0.0"
  },
  "pnpm": { "overrides": { "x": "1.0.0" }, "patched": true }
}
EOF
assert_ok "a package.json has a digest" test "$(digest package.json)" != whole
edit same package.json 's/"test": "vitest"/"test": "vitest run", "lint": "eslint ."/' "a new script changes nothing"
edit same package.json 's/an app/the app/' "nor does the description"
edit same package.json 's/"a", "b"/"a", "c"/' "nor a field no rule names"
edit same package.json 's/^  //; s/: /:/' "nor the white space"
edit same package.json 's/#v1.0.0/#v1.1.0/' "nor the pin of the devbox client"
edit other package.json 's/"left-pad": "^1.0.0"/"left-pad": "^1.0.1"/' "a dependency range does"
edit other package.json 's/"left-pad"/"left-pac"/' "and a dependency name"
edit other package.json 's/"type": "module"/"type": "commonjs"/' "and the type"
edit other package.json 's/"require": /"default": /' "and a condition of exports"
edit other package.json 's/{ "import": "\.\/a.mjs", "require": "\.\/a.cjs" }/{ "require": ".\/a.cjs", "import": ".\/a.mjs" }/' "and the order of the conditions, which decides the file a tool takes"
edit other package.json 's/b.mjs", null/b.mjs", ".\/c.mjs"/' "and an item of a list"
edit other package.json 's/"x": "1.0.0"/"x": "1.0.1"/' "and a pnpm override"
edit other package.json 's/"patched": true/"patched": false/' "and a value that is no string"
edit other package.json 's/"version": "1.0.0"/"version": "1.0.1"/' "and the version"
one="$(digest package.json)"
mkdir -p sub && tr -d '\n' <package.json >sub/package.json
assert_eq "$one" "$(digest sub/package.json)" "a file of one line has the same digest"
# shellcheck disable=SC2016 # sed reads the $
for broken in 's/^}$//' 's/"name": "app",/"name": "app"/' 's/"name": "app",/\/\/ note/' 's/"left-pad": "^1.0.0"/"left-pad": "^1.0.0",/' 's/"type"/"\\u0074ype"/' '$a x'; do
  cp package.json "$TMP/keep"
  sed -i "$broken" package.json
  assert_eq whole "$(digest package.json)" "a file that the parser does not take as JSON counts as a whole ($broken)"
  cp "$TMP/keep" package.json
done

echo "-- pyproject.toml"
cat >pyproject.toml <<'EOF'
# a comment
[build-system]
requires = ["hatchling"]

[project]
name = "app"
description = "an app"   # another comment
dependencies = [
    "left-pad>=1.0", # with a comment, and a ] bracket
    'devbox-client @ git+https://example.invalid/devbox-client@v1.0.0',
    "right-pad",
]
[project.scripts]
serve = "app:main"

[dependency-groups]
dev = ["pytest>=8"]

[tool.pytest.ini_options]
testpaths = ["tests"]
filterwarnings = '''
error
ignore::UserWarning
'''

[tool.uv.sources]
devbox-client = { git = "https://example.invalid/devbox-client", tag = "v1.0.0" }
part = { path = "modules/part", editable = true }

[[tool.uv.index]]
name = "one"
[[tool.uv.index]]
name = "two"

[tool.ruff]
line-length = 100
exclude = [
  "a",
]
EOF
assert_ok "a pyproject.toml has a digest" test "$(digest pyproject.toml)" != whole
edit same pyproject.toml 's/line-length = 100/line-length = 120/' "a table of another tool changes nothing"
edit same pyproject.toml 's/serve = "app:main"/serve = "app:run"\nother = "app:x"/' "nor does a script"
edit same pyproject.toml 's/"an app"/"the app"/' "nor the description"
edit same pyproject.toml 's/# a comment/# note/; s/ # with .*//' "nor a comment"
edit same pyproject.toml 's/client@v1.0.0/client@v1.1.0/; s/tag = "v1.0.0"/tag = "v1.1.0"/' "nor the pin of the devbox client"
edit other pyproject.toml 's/left-pad>=1.0/left-pad>=1.1/' "a dependency does"
edit other pyproject.toml 's/"right-pad"/"right-pad2"/' "and one after the client's own"
edit other pyproject.toml 's/pytest>=8/pytest>=9/' "and a dependency group"
edit other pyproject.toml 's/testpaths = \["tests"\]/testpaths = ["tests", "more"]/' "and a pytest option"
edit other pyproject.toml 's/ignore::UserWarning/ignore::FutureWarning/' "and a line of a long string"
edit other pyproject.toml 's/editable = true/editable = false/' "and a key of an inline table"
edit other pyproject.toml 's/name = "two"/name = "three"/' "and an entry of an array of tables"
edit other pyproject.toml 's/hatchling/setuptools/' "and the build system"
printf '[project]\nname = "a"\ndescription = "one"\nurls."x.y" = 1979-05-27 07:32:00\n' >sub/pyproject.toml
edit other sub/pyproject.toml 's/07:32/07:33/' "a dotted and quoted key and a date are read"
for broken in 's/^name = "app"/name "app"/' 's/^requires = .*/requires = ["a"/' "s/^'''\$//" 's/^\[project\]$/[project/' 's/^serve = .*/serve = "a" "b"/'; do
  cp pyproject.toml "$TMP/keep"
  sed -i "$broken" pyproject.toml
  assert_eq whole "$(digest pyproject.toml)" "a file that the parser does not take as TOML counts as a whole ($broken)"
  cp "$TMP/keep" pyproject.toml
done

echo "-- DEVBOX_DIGEST_RULES"
DEVBOX_DIGEST_RULES="package.json:+scripts pyproject.toml:+tool.ruff,-tool.uv.index"
edit other package.json 's/"test": "vitest"/"test": "vitest run"/' "a + adds a field to the default ones"
edit other package.json 's/"left-pad": "^1.0.0"/"left-pad": "^1.0.1"/' "which still count"
edit other pyproject.toml 's/line-length = 100/line-length = 120/' "a + adds a tool's table"
edit same pyproject.toml 's/name = "two"/name = "three"/' "a - takes a part of a table out"
edit other pyproject.toml 's/editable = true/editable = false/' "and leaves the rest of it"
DEVBOX_DIGEST_RULES="./package.json:*"
assert_eq whole "$(digest package.json)" "a * counts the whole file"
assert_ok "and ./ names the file at the root alone" test "$(digest sub/package.json)" != whole
DEVBOX_DIGEST_RULES="package.json:scripts.build"
edit other package.json 's/tsc -b/tsc/' "plain names replace the default fields"
edit same package.json 's/"left-pad": "^1.0.0"/"left-pad": "^1.0.1"/' "so a dependency no longer counts"
DEVBOX_DIGEST_RULES="sub/*.json:-stamp"
printf '{"stamp": 1, "v": 1}\n' >sub/data.json
edit same sub/data.json 's/"stamp": 1/"stamp": 2/' "another file with a - rule counts all but that field"
edit other sub/data.json 's/"v": 1/"v": 2/' "and every other field"
cp sub/data.json data.json
assert_eq whole "$(digest data.json)" "a file outside the pattern has no digest"
DEVBOX_DIGEST_RULES=""
assert_eq whole "$(digest sub/data.json)" "and neither has a file with no rule"
assert_fail "a file that cannot be read is an error, never an empty digest" devbox_map_unpinned <(printf '%064d  %s\n' 0 gone/package.json) 2>/dev/null

echo "-- what the plan does with it"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
DBX="$TMP/dbx" CO="$TMP/co"
mkdir -p "$DBX" "$TMP/home" "$TMP/run" "$TMP/tmp"
cp -r "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$DBX/"
cp "$REPO/tests/step-runner-stub.sh" "$DBX/client/share/steps/devbox-steps"
cat >"$TMP/runner-sim" <<'EOF'
#!/bin/bash
# runner-sim <step> <test file>...: each test file is a list of the paths it reads.
step="$1"; shift
printf 'read\t-\tbase.txt\n' >"$FAKE_TRACES/$step.trace"
mapfile -t files < <(awk -F'\t' -v s="$step" '$1 == "file" && $2 == s { print $3 }' "$DEVBOX_STEPS_PLAN")
[ "${#files[@]}" -gt 0 ] || files=("$@")
for f in "${files[@]}"; do
  printf 'file\tvitest\t%s\tstart\nfile\tvitest\t%s\tpass\t1\n' "$f" "$f" >>"$DEVBOX_LEDGER"
  while read -r path; do printf 'read\t%s\t%s\n' "$f" "$path"; done <"$f" >>"$FAKE_TRACES/$step.trace"
  echo "$f" >>"$FAKE_RAN"
done
EOF
rc=0 out="" ran=""
gate() {
  local traces
  rc=0
  traces="$(mktemp -d "$TMP/tr.XXXXXX")"
  printf 'read\t-\tpackage.json\nread\t-\tsrc/a.ts\n' | tee "$traces/tsc.trace" "$traces/check.trace" >/dev/null
  : >"$TMP/ran"
  out="$(cd "$CO" && env HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" FAKE_RUNNER_LOG="$TMP/runner.log" \
    FAKE_TRACES="$traces" FAKE_RAN="$TMP/ran" PATH="$TMP/bin:$PATH" bash "$DBX/client/libexec/devbox-verify" --local 2>&1)" || rc=$?
  ran="$(LC_ALL=C sort "$TMP/ran" | tr '\n' ' ' | sed 's/ $//')"
}
mkdir -p "$TMP/bin" "$CO/.devbox" "$CO/src" "$CO/named"
# shellcheck disable=SC2016 # the stub expands it when it runs
printf '#!/bin/bash\necho tsc >>"$FAKE_RAN"\n' >"$TMP/bin/tsc"
chmod +x "$TMP/bin/tsc"
git -C "$CO" init -q -b main
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
# shellcheck disable=SC2016 # the step's own shell expands it
{
  printf 'tsc -- tsc -p tsconfig.json\n'
  printf 'check -- echo check >>"$FAKE_RAN"\n'
  printf 'unit runner=vitest dir=src/ -- bash %s unit src/a.test.ts src/b.test.ts\n' "$TMP/runner-sim"
  printf 'named runner=vitest dir=named/ inputs=named/,package.json -- bash %s named named/n.test.ts\n' "$TMP/runner-sim"
} >"$CO/.devbox/steps"
cp "$W/package.json" "$CO/package.json"
echo a >"$CO/src/a.ts"
echo base >"$CO/base.txt"
echo package.json >"$CO/src/a.test.ts"
echo src/a.ts >"$CO/src/b.test.ts"
echo package.json >"$CO/named/n.test.ts"
git -C "$CO" add -A && git -C "$CO" commit -qm one
gate
assert_eq "0 check named/n.test.ts src/a.test.ts src/b.test.ts tsc" "$rc $ran" "the first gate runs all"
[ "$rc" = 0 ] || printf '%s\n' "$out"
sed -i 's/"test": "vitest"/"test": "vitest run"/' "$CO/package.json"
gate
assert_eq "0 check named/n.test.ts" "$rc $ran" \
  "a new script runs the plain command that read the file and the step that names it, and neither the other tests nor tsc"
gate
assert_eq "0 " "$rc $ran" "and then all carry"
rm -rf "$CO/.git/devbox/records" "$CO/.git/devbox/maps"
sed -i 's/"test": "vitest run"/"test": "vitest watch"/' "$CO/package.json"
gate
assert_eq "0 check named/n.test.ts" "$rc $ran" "the stored passes answer the same way with no record and no map"
sed -i 's/"left-pad": "^1.0.0"/"left-pad": "^1.0.1"/' "$CO/package.json"
gate
assert_eq "0 check named/n.test.ts src/a.test.ts tsc" "$rc $ran" "a dependency runs each reader of the file"
# A record and a store of a client with other rules: the same file is the same.
sed -i 's/^[0-9a-f]\{64\}  package.json$/'"$(printf '%064d' 7)"'  package.json/' "$CO"/.git/devbox/records/*.unpinned
gate
assert_eq "0 " "$rc $ran" "a digest of other rules on the same content runs nothing"
printf 'x\n' >>"$CO/src/a.ts"
gate
assert_eq "0 check src/b.test.ts tsc" "$rc $ran" "a file that the store carried and the new map does not hold runs when its input changes"
printf 'DEVBOX_DIGEST_RULES="package.json:+scripts"\n' >>"$CO/.devbox/config.env"
gate
sed -i 's/"test": "vitest watch"/"test": "vitest"/' "$CO/package.json"
gate
assert_eq "0 check named/n.test.ts src/a.test.ts tsc" "$rc $ran" "a rule of the project that counts scripts runs each reader of the file"

declare -A STEP_CMD=() STEP_RUNNER=() STEP_INPUTS=()
for c in "tsc" "tsc -b" "pnpm exec tsc -p x" "npx tsc --noEmit" "node_modules/.bin/tsc -b"; do
  STEP_CMD[s]="$c"
  assert_ok "\`$c\` is a single tsc" _devbox_plan_digest_step s
done
# shellcheck disable=SC2016 # a command line that is compared, never run
for c in "pnpm tsc" "pnpm typecheck" "tsc && node check.mjs" "tsc; pnpm lint" 'tsc $(cat args)' "tscx" "node tsc" "eslint ."; do
  STEP_CMD[s]="$c"
  assert_fail "\`$c\` counts the whole file" _devbox_plan_digest_step s
done

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
