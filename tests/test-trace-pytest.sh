#!/bin/bash
# The read trace of the pytest plugin: docs/specs/2026-11-14-learned-selection-design.md
# sections 5.1, 5.4 and 5.6, and row D1 of its section 15 for pytest.
#
# The risk this file guards is a test file whose recorded reads miss a file it
# depends on: the client then carries it when that file changes, and the gate
# goes green on a test that never ran against the change. The recorded case is
# a module cache. Under xdist `--dist loadfile` a worker imports a helper for
# its first test file only, so a tracer that gave each open to the code running
# at that moment gave the helper's data file to that one test file.
#
# python3 is required, and a missing one FAILS this file. The plugin is driven
# through fake pytest objects always, with real imports, opens and listings
# under the live audit hook. A real pytest with pytest-xdist also runs the
# fixture, in two workers, in one worker and with no xdist, when python3 or the
# interpreter that DEVBOX_TEST_PYTHON names imports both; the output names
# which ran.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
TOOLS="$REPO/client/share/ledger"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
unset DEVBOX_LEDGER DEVBOX_RESUME DEVBOX_TRACE_DIR DEVBOX_TRACE_ROOT
# Importing devbox_ledger from client/share/ledger would write a __pycache__
# beside it, inside the payload both packages ship.
export PYTHONDONTWRITEBYTECODE=1

# The lines of every trace file in a directory, sorted and de-duplicated, as
# the runner joins them.
joined() { cat "$1"/*.trace 2>/dev/null | LC_ALL=C sort -u; }
# has <lines file> <kind> <owner> [<path>]: exactly that line is present.
has() {
  if [ "$#" -eq 4 ]; then
    grep -qxF "$2"$'\t'"$3"$'\t'"$4" "$1"
  else
    grep -qxF "$2"$'\t'"$3" "$1"
  fi
}

if command -v python3 >/dev/null 2>&1; then
  _pass "python3 is on PATH"
else
  _fail "python3 is on PATH" "the trace tests need python3; a missing one fails this file, never skips it"
fi

# ── the fixture ──────────────────────────────────────────────────────────────
#
# helper.py reads data/table.txt when it is imported. test_a.py and test_b.py
# both import it, so only the first of them misses the module cache.

F="$TMP/proj"
mkdir -p "$F/tests" "$F/data/dir" "$F/.venv/lib" "$F/notes" "$F/bin"
printf '[pytest]\n' >"$F/pytest.ini"
printf 'table\n' >"$F/data/table.txt"
printf 'run\n' >"$F/data/run.txt"
printf 'conf\n' >"$F/data/conf.txt"
printf 'shared\n' >"$F/data/shared.txt"
printf 'local\n' >"$F/data/local.txt"
printf 'c\n' >"$F/data/c.txt"
printf 'venv\n' >"$F/.venv/lib/site.txt"
printf 'unread\n' >"$F/notes/unread.md"
printf 'outside\n' >"$TMP/outside.txt"
: >"$F/data/dir/one"
printf '#!/bin/sh\nexit 0\n' >"$F/bin/repo-tool"
chmod +x "$F/bin/repo-tool"
cat >"$F/tests/conftest.py" <<'PYF'
import os

CONF = open(os.path.join(os.path.dirname(__file__), "..", "data", "conf.txt")).read()
PYF
cat >"$F/tests/helper.py" <<'PYF'
import os

HERE = os.path.dirname(os.path.abspath(__file__))
TABLE = open(os.path.join(HERE, "..", "data", "table.txt")).read()


def value():
    return TABLE


def run_data():
    with open(os.path.join(HERE, "..", "data", "run.txt")) as handle:
        return handle.read()
PYF
cat >"$F/tests/test_a.py" <<'PYF'
from helper import value


def test_a():
    assert value() == "table\n"
PYF
cat >"$F/tests/test_b.py" <<'PYF'
import helper


def test_b():
    assert helper.run_data() == "run\n"
PYF
cat >"$F/tests/test_c.py" <<'PYF'
import os


def test_c():
    with open(os.path.join(os.path.dirname(__file__), "..", "data", "c.txt")) as handle:
        assert handle.read() == "c\n"
PYF
# Section 5.4: a child whose program lies outside the repository, whose words
# name no repository path and no interpreter, reads no repository file.
cat >"$F/tests/test_d.py" <<'PYF'
import os
import subprocess


def test_d():
    subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, check=False)
    subprocess.run(["true"], check=True)
    subprocess.run(["cat", os.environ["TRACE_TEST_OUTSIDE"]], capture_output=True, check=True)
PYF
# Each child here may read a repository file, and the reason names its program.
cat >"$F/tests/test_i.py" <<'PYF'
import os
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def test_i():
    assert os.system("true >/dev/null") == 0
    subprocess.run(["cat", "data/c.txt"], cwd=ROOT, capture_output=True, check=True)
    subprocess.run(["head", "-c1", "data/c.txt"], cwd=os.path.dirname(ROOT), capture_output=True, check=False)
    subprocess.run(["/usr/bin/env", "python3", "-c", "pass"], check=True)
    path = os.path.join(ROOT, "bin") + os.pathsep + os.environ["PATH"]
    subprocess.run(["repo-tool"], env=dict(os.environ, PATH=path), check=True)
PYF
# 4.0.1 D3, D3a and D3b: the shell of one plain command is judged by the
# command it runs, a program under .venv/ stays partial, and the git database
# is no input. Each child of test_k may read a repository file, and its reason
# names the program the plugin judged. test_l runs a binary and a script under
# .venv/: a binary there can read repository files where no trace sees them,
# as esbuild's build() does, so neither may make its test file complete.
mkdir -p "$F/.venv/bin" "$F/.git-common/refs/heads" "$F/.github"
cp "$(type -P true)" "$F/.venv/bin/fast-tool"
printf '#!/bin/sh\nexit 0\n' >"$F/.venv/bin/script-tool"
chmod +x "$F/.venv/bin/script-tool"
printf 'gitdir: /nowhere/.git-common/worktrees/app\n' >"$F/.git"
printf 'ref: refs/heads/main\n' >"$F/.git-common/HEAD"
printf '0123\n' >"$F/.git-common/refs/heads/main"
printf 'on: push\n' >"$F/.github/ci.yml"
cat >"$F/tests/test_j.py" <<'PYF'
import os
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def test_j():
    os.system("git rev-parse --short HEAD")
    subprocess.run("git rev-parse HEAD", shell=True, capture_output=True, check=False)
    subprocess.run(["bash", "-c", "git rev-parse HEAD"], capture_output=True, check=False)
    open(os.path.join(ROOT, ".git")).read()
    open(os.path.join(ROOT, ".git-common", "HEAD")).read()
    os.listdir(os.path.join(ROOT, ".git-common", "refs", "heads"))
    open(os.path.join(ROOT, ".github", "ci.yml")).read()
PYF
cat >"$F/tests/test_k.py" <<'PYF'
import os
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def test_k():
    subprocess.run('cat "data/c.txt"', shell=True, cwd=ROOT, capture_output=True, check=False)
    subprocess.run(["bash", "-c", "cat data/*.txt"], cwd=ROOT, capture_output=True, check=False)
    subprocess.run(["sh", "-c", "head -c1 data/c.txt"], cwd=ROOT, capture_output=True, check=True)
PYF
cat >"$F/tests/test_l.py" <<'PYF'
import os
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def test_l():
    subprocess.run([os.path.join(ROOT, ".venv", "bin", "fast-tool"), "--version"], check=True)
    subprocess.run([os.path.join(ROOT, ".venv", "bin", "script-tool")], check=True)
PYF
cat >"$F/tests/test_e.py" <<'PYF'
import os


def test_e():
    assert os.listdir(os.path.join(os.path.dirname(__file__), "..", "data", "dir")) == ["one"]
PYF
cat >"$F/tests/test_h.py" <<'PYF'
import os

ROOT = os.path.join(os.path.dirname(__file__), "..")


def test_h():
    open(os.path.join(ROOT, ".venv", "lib", "site.txt")).read()
    open(os.environ["TRACE_TEST_OUTSIDE"]).read()
    with open(os.path.join(ROOT, "data", "written.txt"), "w") as handle:
        handle.write("x")
PYF
printf '# no test here\n' >"$F/tests/test_empty.py"
export TRACE_TEST_OUTSIDE="$TMP/outside.txt"

# ── the plugin through fake pytest objects ───────────────────────────────────

cat >"$TMP/trace-driver.py" <<'PY'
import importlib
import os
import sys
import types

tools, proj, mode = sys.argv[1:4]
sys.path.insert(0, tools)
sys.path.insert(0, os.path.join(proj, "tests"))
import devbox_ledger  # noqa: E402


def out(key, value):
    sys.stdout.write("%s=%s\n" % (key, value))


class File:
    def __init__(self, path):
        self.path = path


devbox_ledger.pytest = types.SimpleNamespace(File=File)


class PluginManager:
    def __init__(self):
        self.registered = []

    def register(self, plugin, name):
        self.registered.append(plugin)


class Config:
    rootpath = proj
    inipath = os.path.join(proj, "pytest.ini")

    def __init__(self):
        self.pluginmanager = PluginManager()


class Report:
    def __init__(self, result):
        self.passed = True
        self.result = result


class Outcome:
    def __init__(self, result):
        self.excinfo = None
        self.report = Report(result)

    def get_result(self):
        return self.report


def finish(gen, value=None):
    try:
        gen.send(value)
    except StopIteration:
        return
    raise AssertionError("a hook wrapper yielded twice")


def collect(plugin, name, has_tests=True):
    path = os.path.join(proj, "tests", name + ".py")
    gen = plugin.pytest_make_collect_report(File(path))
    next(gen)
    # pytest imports a test module by name, from its own code.
    module = importlib.import_module(name)
    finish(gen, Outcome(["item"] if has_tests else []))
    return module


# A session fixture and a function fixture, as pytest's FixtureDef shows them.
SHARED = types.SimpleNamespace(argname="shared", scope="session")
LOCAL = types.SimpleNamespace(argname="local", scope="function")


def run(plugin, name, module, set_up=()):
    info = types.SimpleNamespace(name2fixturedefs={"shared": [SHARED], "local": [LOCAL]})
    item = types.SimpleNamespace(path=os.path.join(proj, "tests", name + ".py"), _fixtureinfo=info)
    gen = plugin.pytest_runtest_protocol(item, None)
    next(gen)
    # pytest sets a fixture up inside the protocol of the first test that asks
    # for it, and serves a session fixture from its cache afterwards.
    for fixturedef in set_up:
        setup = plugin.pytest_fixture_setup(fixturedef, None)
        next(setup)
        open(os.path.join(proj, "data", fixturedef.argname + ".txt")).read()
        finish(setup)
    getattr(module, "test_" + name.split("_", 1)[1])()
    finish(gen)


config = Config()
devbox_ledger.pytest_configure(config)
out("registered", len(config.pluginmanager.registered))
if mode == "off":
    out("tracer", "none" if devbox_ledger._TRACER is None else "started")
    sys.exit(0)
plugin = config.pluginmanager.registered[0]

if mode == "broken":
    def explode(path):
        raise RuntimeError("classify failed")

    devbox_ledger._TRACER.classify = explode
    os.chdir(proj)
    module = collect(plugin, "test_c")
    run(plugin, "test_c", module)
    plugin.pytest_unconfigure(config)
    sys.exit(0)

# pytest imports the conftest before it collects.
importlib.import_module("conftest")
modules = {}
for name in ("test_a", "test_b", "test_c", "test_d", "test_e", "test_h", "test_i", "test_j", "test_k", "test_l", "test_g"):
    modules[name] = collect(plugin, name if name != "test_g" else "test_c")
collect(plugin, "test_empty", has_tests=False)
out("helper_once", sum(1 for m in sys.modules.values() if getattr(m, "__name__", "") == "helper"))
for name in ("test_a", "test_b", "test_c", "test_d", "test_e", "test_h", "test_i", "test_j", "test_k", "test_l"):
    run(plugin, name, modules[name], (SHARED, LOCAL) if name == "test_c" else ())
# A read by nobody: the session's own.
open(os.path.join(proj, "pytest.ini")).read()
for line in devbox_ledger._TRACER.lines(os.path.dirname(proj), None):
    if line.startswith("read\tproj/tests/test_a.py\t"):
        out("parent_root", line.rstrip("\n").split("\t")[2])
        break
plugin.pytest_unconfigure(config)
out("pid", os.getpid())
PY

T="$TMP/trace-fake"
rc=0
DEVBOX_TRACE_DIR="$T" python3 "$TMP/trace-driver.py" "$TOOLS" "$F" on >"$TMP/fake.out" 2>"$TMP/fake.err" || rc=$?
assert_eq "0" "$rc" "the trace driver runs under plain python3: $(tail -3 "$TMP/fake.err")"
echo "  pytest trace: driven through fake pytest objects"
pid="$(sed -n 's/^pid=//p' "$TMP/fake.out")"
assert_ok "the process writes \$DEVBOX_TRACE_DIR/pytest-<pid>.trace" test -f "$T/pytest-$pid.trace"
assert_eq "pytest-$pid.trace" "$(cd "$T" && ls)" "the process leaves one trace file and no temporary file"
L="$TMP/fake.lines"
joined "$T" >"$L"
assert_eq "1" "$(sed -n 's/^helper_once=//p' "$TMP/fake.out")" "the fixture imports helper once, so test_b's import is a cache hit"
assert_ok "D1: test_a, the first importer, lists the data file helper read at import" has "$L" read tests/test_a.py data/table.txt
assert_ok "D1: test_b, a module-cache hit, lists the data file helper read at import" has "$L" read tests/test_b.py data/table.txt
assert_ok "test_b lists helper.py, the module it imports" has "$L" read tests/test_b.py tests/helper.py
assert_ok "a read a helper makes while a test runs belongs to that test" has "$L" read tests/test_b.py data/run.txt
assert_fail "a read made while test_b runs is not given to test_a" has "$L" read tests/test_a.py data/run.txt
assert_ok "each test file lists itself" has "$L" read tests/test_c.py tests/test_c.py
assert_ok "a test's own read at run time is recorded" has "$L" read tests/test_c.py data/c.txt
assert_fail "a test that imports no helper does not get the helper's data" has "$L" read tests/test_c.py data/table.txt
assert_ok "every test file reaches the conftest pytest applies to it" has "$L" read tests/test_c.py tests/conftest.py
assert_ok "every test file reaches the conftest's own reads" has "$L" read tests/test_e.py data/conf.txt
assert_ok "every test file lists the pytest config file" has "$L" read tests/test_d.py pytest.ini
assert_ok "a listed directory is a list line ending in /" has "$L" list tests/test_e.py data/dir/
assert_fail "section 5.4: git rev-parse HEAD, true and a cat of a file outside the root mark nothing partial" \
  grep -q $'^partial\ttests/test_d.py\t' "$L"
assert_ok "section 5.4: os.system runs the shell, an interpreter, so it marks partial, and the reason names the command" \
  has "$L" partial tests/test_i.py "child process (os.system true)"
assert_ok "section 5.4: cat of a repository file relative to the child's directory marks partial" \
  has "$L" partial tests/test_i.py "child process (subprocess.Popen cat)"
assert_ok "section 5.4: a word that names a repository file relative to the root marks partial" \
  has "$L" partial tests/test_i.py "child process (subprocess.Popen head)"
assert_ok "section 5.4: /usr/bin/env python3 -c names an interpreter, so it marks partial" \
  has "$L" partial tests/test_i.py "child process (subprocess.Popen env)"
assert_ok "section 5.4: a program that resolves inside the repository through PATH marks partial" \
  has "$L" partial tests/test_i.py "child process (subprocess.Popen repo-tool)"
assert_fail "4.0.1 D3: os.system, shell=True and bash -c of one plain git command mark nothing partial" \
  grep -q $'^partial\ttests/test_j.py\t' "$L"
assert_eq "read	.github/ci.yml" "$(awk -F '\t' '$2 == "tests/test_j.py" && $3 ~ /^\.git/ { print $1 "\t" $3 }' "$L")" \
  "4.0.1 D3b: reads of .git and .git-common leave no line, and .github is kept"
assert_ok "4.0.1 D3: shell=True of a command with a quote stays partial" has "$L" partial tests/test_k.py "child process (subprocess.Popen sh)"
assert_ok "4.0.1 D3: bash -c of a command with a glob stays partial" has "$L" partial tests/test_k.py "child process (subprocess.Popen bash)"
assert_ok "4.0.1 D3: sh -c of one plain command is judged by it, and the reason names it" \
  has "$L" partial tests/test_k.py "child process (subprocess.Popen head)"
assert_ok "4.0.1 D3a: a binary under .venv/ stays partial, though no word names a repository file" \
  has "$L" partial tests/test_l.py "child process (subprocess.Popen fast-tool)"
assert_ok "4.0.1 D3a: a script under .venv/ stays partial" \
  has "$L" partial tests/test_l.py "child process (subprocess.Popen script-tool)"
assert_fail "4.0.1 D3a: a program under .venv/ gives its test file no setup line in place of the partial" \
  has "$L" setup tests/test_l.py
assert_eq "tests/test_i.py
tests/test_k.py
tests/test_l.py" "$(awk -F '\t' '$1 == "partial" { print $2 }' "$L" | sort -u)" "only the tests whose children may read the repository are partial"
assert_ok "a read under .venv/ that no distribution installed is a setup line with the .venv/ folder" \
  has "$L" setup tests/test_h.py .venv/
assert_fail "a read under .venv/ leaves no read line" grep -q $'^\\(read\\|list\\)\t.*\t.venv/' "$L"
assert_fail "a read outside the repository root is dropped" grep -q 'outside.txt' "$L"
assert_fail "a file opened for writing is not a read" grep -q 'written.txt' "$L"
assert_ok "a test file with no test still gets its lines" has "$L" read tests/test_empty.py tests/test_empty.py
assert_fail "a test file collected but never run here gets no line" grep -q $'\ttests/test_g.py\t' "$L"
assert_ok "a session fixture's read reaches the test that set it up" has "$L" read tests/test_c.py data/shared.txt
assert_ok "a session fixture's read reaches a later test served from pytest's cache" has "$L" read tests/test_e.py data/shared.txt
assert_ok "a function fixture's read belongs to the test that ran it" has "$L" read tests/test_c.py data/local.txt
assert_fail "a function fixture's read is not given to another test" has "$L" read tests/test_e.py data/local.txt
assert_fail "a fixture's node is never written as a path" grep -q '<fixture' "$L"
assert_ok "a read no test file owns is the session's, owner -" has "$L" read - pytest.ini
assert_fail "the import system's own listings are not recorded" has "$L" list tests/test_a.py tests/
assert_fail "no path is absolute" grep -q $'\t/' "$L"
assert_eq "proj/data/conf.txt" "$(sed -n 's/^parent_root=//p' "$TMP/fake.out")" \
  "every path is relative to the root the plugin is given"
bad="$(awk -F '\t' '
  ($1 == "read" || $1 == "list") && NF == 3 { next }
  $1 == "setup" && (NF == 2 || (NF == 3 && $3 ~ /\/$/)) { next }
  $1 == "partial" && NF == 3 { next }
  { print }' "$L")"
assert_eq "" "$bad" "every line is one of the four kinds of section 5.6, tab-separated"

T2="$TMP/trace-root"
DEVBOX_TRACE_DIR="$T2" DEVBOX_TRACE_ROOT="$TMP" python3 "$TMP/trace-driver.py" "$TOOLS" "$F" on >/dev/null 2>"$TMP/root.err"
joined "$T2" >"$TMP/root.lines"
assert_ok "DEVBOX_TRACE_ROOT replaces pytest's rootdir as the root" has "$TMP/root.lines" read proj/tests/test_b.py proj/data/table.txt
assert_ok "with DEVBOX_TRACE_ROOT a file outside pytest's rootdir is kept" grep -q 'outside.txt' "$TMP/root.lines"

T3="$TMP/trace-broken"
rc=0
DEVBOX_TRACE_DIR="$T3" python3 "$TMP/trace-driver.py" "$TOOLS" "$F" broken >/dev/null 2>"$TMP/broken.err" || rc=$?
assert_eq "0" "$rc" "a trace that fails does not fail the tests"
assert_eq "" "$(ls "$T3" 2>/dev/null)" "a trace that failed writes no trace file, so its test files run again"
assert_ok "a trace that failed says so on stderr" grep -q 'devbox_ledger: the read trace stopped' "$TMP/broken.err"

rc=0
python3 "$TMP/trace-driver.py" "$TOOLS" "$F" off >"$TMP/off.out" 2>&1 || rc=$?
assert_eq "0" "$rc" "the driver runs with DEVBOX_TRACE_DIR unset"
assert_eq "none" "$(sed -n 's/^tracer=//p' "$TMP/off.out")" "with DEVBOX_TRACE_DIR unset no trace starts"
assert_eq "0" "$(sed -n 's/^registered=//p' "$TMP/off.out")" "with DEVBOX_TRACE_DIR and DEVBOX_LEDGER unset the plugin registers nothing"

# ── the distributions a test file imported ───────────────────────────────────
#
# pytest opens the metadata of every installed distribution at each start, to
# find its plugins. A trace that counts those reads selects every test file for
# any change of the lock file, and one that misses an import carries a test
# file over the new version of a library it runs on.

D="$TMP/dists"
SITE="$D/.venv/lib/python3/site-packages"
mkdir -p "$D/.devbox" "$D/tests" "$SITE"
: >"$D/.devbox/config.env"
# dist <name> <version> <file>...: one installed distribution, its files
# already written, with the RECORD its installer leaves.
dist() {
  local name="$1" info="$SITE/$1-$2.dist-info" file
  shift 2
  mkdir -p "$info"
  printf 'Metadata-Version: 2.1\nName: %s\nVersion: 1.0\n' "$name" >"$info/METADATA"
  printf '[pytest11]\nx_%s = nowhere_%s\n' "$name" "$name" >"$info/entry_points.txt"
  for file in "$@"; do printf '%s,sha256=x,1\n' "$file"; done >"$info/RECORD"
  printf '%s-1.0.dist-info/RECORD,,\n' "$name" >>"$info/RECORD"
}
module() { mkdir -p "$(dirname "$SITE/$1")"; printf '%s\n' "${@:2}" >"$SITE/$1"; }
module _pytest/__init__.py ''
module _pytest/outcomes.py 'def importorskip(name):' '    try:' '        return __import__(name)' '    except ImportError:' '        return None'
module _pytest/loader.py 'import importlib.metadata' 'def scan():' '    return [ep for d in importlib.metadata.distributions() for ep in d.entry_points]' \
  'def load(name):' '    return __import__(name)'
dist pytest 1.0 _pytest/__init__.py _pytest/outcomes.py _pytest/loader.py ../../../bin/pytest
module plug.py 'import plugdep'; dist pytest_plug 1.0 plug.py
module plugdep.py ''; dist plug.dep 1.0 plugdep.py
module yamlish/__init__.py 'import lazy'; dist PyYamlish 1.0 yamlish/__init__.py
module lazy.py 'def go():' '    import undeclared' '    return undeclared'; dist Lazy_Lib 1.0 lazy.py
module undeclared.py ''; dist undeclared 1.0 undeclared.py
module withdata/__init__.py ''; module withdata/table.txt 'x'; dist withdata 1.0 withdata/__init__.py withdata/table.txt
module skipped.py ''; dist skipped 1.0 skipped.py
module versioned.py ''; dist versioned 1.0 versioned.py
module spec_only.py ''; dist spec-only 1.0 spec_only.py
module optional.py 'try:' '    import not_installed' 'except ImportError:' '    pass'; dist optional 1.0 optional.py
module norecord.py ''; mkdir -p "$SITE/norecord-1.0.dist-info"
module ns/one.py ''; dist ns_one 1.0 ns/one.py
module ns/two.py ''; dist ns_two 1.0 ns/two.py
module '_virtualenv.py' ''
module never.py ''; dist never 1.0 never.py

T_D() { printf '%s\n' "${@:2}" >"$D/tests/test_$1.py"; }
T_D none 'def go():' '    pass'
T_D scan 'import importlib.metadata as m' 'def go():' '    assert [d.metadata["Name"] for d in m.distributions()]' '    assert list(m.entry_points())'
T_D list 'import os, _virtualenv' 'def go():' '    os.listdir(os.path.dirname(_virtualenv.__file__))'
T_D direct 'import helper' 'def go():' '    pass'
T_D second 'from helper import yamlish' 'def go():' '    pass'
T_D lazy 'import lazy' 'def go():' '    lazy.go()'
T_D data 'import os, sys' 'def go():' '    open(os.path.join(os.environ["TRACE_TEST_SITE"], "withdata", "table.txt")).read()'
T_D metadata 'import os, sys' 'def go():' '    open(os.path.join(os.environ["TRACE_TEST_SITE"], "never-1.0.dist-info", "METADATA")).read()'
T_D skip 'from _pytest.outcomes import importorskip' 'def go():' '    importorskip("skipped")' '    importorskip("absent")'
T_D version 'import importlib.metadata as m' 'def go():' '    m.version("Versioned")'
T_D find 'import importlib.util' 'def go():' '    assert importlib.util.find_spec("spec_only")'
T_D absent 'import importlib' 'def go():' '    try:' '        importlib.import_module("absent")' '    except ImportError:' '        pass'
T_D optional 'import optional' 'def go():' '    pass'
T_D norecord 'import norecord' 'def go():' '    pass'
T_D ns 'import ns.two' 'def go():' '    pass'
printf 'import yamlish\n' >"$D/tests/helper.py"

cat >"$TMP/dist-driver.py" <<'PY'
import os
import sys

tools, proj, with_site = sys.argv[1:4]
site = os.environ["TRACE_TEST_SITE"]
if with_site == "site":
    sys.path.insert(0, site)
sys.path[:0] = [tools, os.path.join(proj, "tests")]
if with_site == "site":
    # `uv run pytest` starts pytest through its script, the __main__ module.
    entry = type(sys)("entry_script")
    entry.__file__ = os.path.join(proj, ".venv", "bin", "pytest")
    sys.modules["entry_script"] = entry
    import _pytest.loader  # noqa: E402
    import _pytest.outcomes  # noqa: E402
import devbox_ledger  # noqa: E402

tracer = devbox_ledger._TRACER
if with_site == "site":
    # The session: the entry point scan, then one plugin.
    assert _pytest.loader.scan()
    _pytest.loader.load("plug")
for name in sys.argv[4:]:
    path = os.path.join(proj, "tests", "test_%s.py" % name)
    previous = tracer.enter(path)
    __import__("test_" + name).go()
    tracer.leave(previous)
    tracer.ran.add(path)
tracer.write(os.environ["DEVBOX_TRACE_DIR"], proj, None)
PY
export TRACE_TEST_SITE="$SITE"
# dists <lines file> <owner>: the setup folders of one owner, on one line.
dists() { awk -F '\t' -v o="$2" '$1 == "setup" && $2 == o { sub(/^\.venv\/site-packages\//, "", $3); print ($3 == "" ? "(none)" : $3) }' "$1" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'; }
rc=0
DEVBOX_TRACE_DIR="$TMP/trace-dists" python3 "$TMP/dist-driver.py" "$TOOLS" "$D" site \
  none scan list direct second lazy data metadata skip version find absent optional norecord ns 2>"$TMP/dists.err" || rc=$?
assert_eq "0" "$rc" "the distribution driver runs: $(tail -3 "$TMP/dists.err")"
LD="$TMP/dists.lines"
joined "$TMP/trace-dists" >"$LD"
assert_eq "plug-dep/ pytest-plug/ pytest/" "$(dists "$LD" -)" "the session names pytest, also for its script in .venv/bin, a loaded plugin and what the plugin imports, and no scanned distribution"
assert_eq "" "$(dists "$LD" tests/test_none.py)" "a test file that imports no library names no distribution"
assert_eq "" "$(dists "$LD" tests/test_scan.py)" "a scan of every distribution's metadata counts for no distribution"
assert_eq "" "$(dists "$LD" tests/test_list.py)" "a listing of the site folder counts for no distribution"
assert_eq "lazy-lib/ pyyamlish/ undeclared/" "$(dists "$LD" tests/test_direct.py)" \
  "an import through a repository module names the distribution, and each one it uses"
assert_eq "lazy-lib/ pyyamlish/ undeclared/" "$(dists "$LD" tests/test_second.py)" "a module-cache hit names the same distributions"
assert_eq "lazy-lib/ undeclared/" "$(dists "$LD" tests/test_lazy.py)" "an import inside a library function names the undeclared distribution"
assert_eq "withdata/" "$(dists "$LD" tests/test_data.py)" "a read of a distribution's data file names it"
assert_eq "never/" "$(dists "$LD" tests/test_metadata.py)" "a direct read of a distribution's metadata names it"
assert_eq "?/ pytest/ skipped/" "$(dists "$LD" tests/test_skip.py)" "importorskip names the module it found, and marks the one it did not find"
assert_eq "versioned/" "$(dists "$LD" tests/test_version.py)" "importlib.metadata.version names its one distribution"
assert_eq "spec-only/" "$(dists "$LD" tests/test_find.py)" "find_spec names the distribution it found"
assert_eq "?/" "$(dists "$LD" tests/test_absent.py)" "an import that repository code tries and that fails leaves the unknown mark"
assert_eq "not-installed/ optional/" "$(dists "$LD" tests/test_optional.py)" "an import that a library tries and that fails names the missing distribution"
assert_eq ".venv/" "$(dists "$LD" tests/test_norecord.py)" "a module of a distribution with no RECORD stands for every package"
assert_eq "ns-two/" "$(dists "$LD" tests/test_ns.py)" "a module of a shared namespace folder names its own distribution only"
DEVBOX_TRACE_DIR="$TMP/trace-nosite" python3 "$TMP/dist-driver.py" "$TOOLS" "$D" none absent 2>/dev/null
joined "$TMP/trace-nosite" >"$TMP/nosite.lines"
assert_eq ".venv/" "$(dists "$TMP/nosite.lines" tests/test_absent.py)" "an interpreter with no site folder of the project names no distribution"

# ── a real pytest with pytest-xdist, when one is importable ──────────────────

PYTHON=""
for candidate in python3 "${DEVBOX_TEST_PYTHON-}"; do
  [ -n "$candidate" ] || continue
  if "$candidate" -c 'import pytest, xdist' >/dev/null 2>&1; then
    PYTHON="$candidate"
    break
  fi
done
if [ -z "$PYTHON" ]; then
  echo "  pytest trace: no python3 or DEVBOX_TEST_PYTHON imports pytest and xdist, so the real xdist runs did not happen; the fake driver above covers the cache hit"
else
  echo "  pytest trace: also a real pytest $("$PYTHON" -c 'import pytest, xdist; print(pytest.__version__ + ", pytest-xdist " + xdist.__version__)')"
  rm -f "$F/data/written.txt"
  cat >>"$F/tests/conftest.py" <<'PYF'


def pytest_runtest_call(item):
    with open(os.environ["TRACE_TEST_WORKERS"], "a") as handle:
        handle.write("%s %s\n" % (item.nodeid.split("::")[0], os.environ.get("PYTEST_XDIST_WORKER", "-")))


import pytest


@pytest.fixture(scope="session")
def shared():
    with open(os.path.join(os.path.dirname(__file__), "..", "data", "shared.txt")) as handle:
        return handle.read()
PYF
  printf '\n\ndef test_shared(shared):\n    assert shared == "shared\\n"\n' | tee -a "$F/tests/test_a.py" >>"$F/tests/test_b.py"
  export TRACE_TEST_WORKERS
  # real <name> <pytest options...>: run the fixture, then keep its joined lines
  # in $TMP/<name>.lines and the worker of each file in $TMP/<name>.workers.
  real() {
    local name="$1"; shift
    TRACE_TEST_WORKERS="$TMP/$name.workers"
    : >"$TRACE_TEST_WORKERS"
    (cd "$F" && DEVBOX_TRACE_DIR="$TMP/$name" PYTHONPATH="$TOOLS" \
      "$PYTHON" -m pytest -q -p no:cacheprovider -p devbox_ledger "$@" tests/test_a.py tests/test_b.py >"$TMP/$name.out" 2>&1)
    joined "$TMP/$name" >"$TMP/$name.lines"
  }
  worker_of() { awk -v f="$2" '$1 == f { print $2; exit }' "$TMP/$1.workers"; }

  real two -n 2 --dist loadfile; rc=$?
  assert_eq "0" "$rc" "real pytest, two workers: the fixture passes"
  [ "$rc" = 0 ] || tail -5 "$TMP/two.out"
  wa="$(worker_of two tests/test_a.py)" wb="$(worker_of two tests/test_b.py)"
  if [ -n "$wa" ] && [ -n "$wb" ] && [ "$wa" != "$wb" ]; then
    _pass "real pytest, two workers: test_a and test_b ran in different workers ($wa, $wb)"
  else
    _fail "real pytest, two workers: test_a and test_b ran in different workers" "workers: '$wa' and '$wb'"
  fi
  assert_eq "3" "$(find "$TMP/two" -name 'pytest-*.trace' | wc -l | tr -d ' ')" \
    "real pytest, two workers: the controller and each worker write their own trace file"
  assert_ok "D1, real xdist, two workers: test_a lists the helper's data file" has "$TMP/two.lines" read tests/test_a.py data/table.txt
  assert_ok "D1, real xdist, two workers: test_b lists the helper's data file" has "$TMP/two.lines" read tests/test_b.py data/table.txt

  real one -n 1 --dist loadfile; rc=$?
  assert_eq "0" "$rc" "real pytest, one worker: the fixture passes"
  [ "$rc" = 0 ] || tail -5 "$TMP/one.out"
  assert_eq "gw0 gw0" "$(worker_of one tests/test_a.py) $(worker_of one tests/test_b.py)" \
    "real pytest, one worker: test_a and test_b ran in the same worker"
  assert_ok "D1, real xdist, one worker: test_a lists the helper's data file" has "$TMP/one.lines" read tests/test_a.py data/table.txt
  assert_ok "D1, real xdist, one worker: test_b, a module-cache hit, lists the helper's data file" has "$TMP/one.lines" read tests/test_b.py data/table.txt
  assert_ok "real xdist, one worker: test_a lists the session fixture's data file" has "$TMP/one.lines" read tests/test_a.py data/shared.txt
  assert_ok "real xdist, one worker: test_b, served from the fixture cache, lists it too" has "$TMP/one.lines" read tests/test_b.py data/shared.txt

  real plain -p no:xdist; rc=$?
  assert_eq "0" "$rc" "real pytest, no xdist: the fixture passes"
  [ "$rc" = 0 ] || tail -5 "$TMP/plain.out"
  # xdist loads its own libraries, so the session's distributions differ.
  assert_eq "$(grep -v $'^setup\t-\t' "$TMP/two.lines")" "$(grep -v $'^setup\t-\t' "$TMP/plain.lines")" \
    "real pytest: two workers and one process record the same lines"
  assert_eq "$(grep -v $'^setup\t-\t' "$TMP/one.lines")" "$(grep -v $'^setup\t-\t' "$TMP/plain.lines")" \
    "real pytest: one worker and one process record the same lines"
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
