#!/bin/bash
# The shared library must exist exactly once in this repository.
#
# Two copies that can drift is the failure this project exists to stop
# repeating, and it is the case this test exists for. Client and server compute
# devbox_slug and devbox_pg_ident with the same code, and they must: a slug is a
# one-way hash of a laptop path, so the server cannot derive it. When the two
# halves disagree, devbox_pg_ident truncates two different slugs onto ONE
# Postgres role while their container names stay distinct, which the library's
# own comment records as already having happened once.
#
# So nothing here compares bytes between copies. It asserts there is only one
# copy to compare, that install.sh deploys THAT file, and that both packages
# carry it.
#
# A build is the one place that does make a second copy, so the last two cases
# build the npm tarball and the wheel and compare the copy inside each against
# the one source, byte for byte.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

# ── one file, and only one ───────────────────────────────────────────────────
#
# The whole tree is searched, not just lib/. A second copy under packaging/,
# vendor/ or a stray backup is exactly the drift this test refuses, wherever it
# sits. .git holds every historical revision and node_modules holds other
# people's packages, so neither is this repository's own source.
copies="$(cd "$REPO" && find . -path './.claude/worktrees' -prune -o \( -name .git -o -name node_modules \) -prune \
  -o -name 'devbox-lib.sh' -print | sed 's|^\./||' | sort)"

assert_eq "1" "$(printf '%s\n' "$copies" | grep -c .)" \
  "the repository holds exactly one devbox-lib.sh"
assert_eq "lib/devbox-lib.sh" "$copies" \
  "and it is lib/devbox-lib.sh, the one source both halves ship"

# ── install.sh deploys that file and no other ────────────────────────────────
#
# Comment lines are dropped first: install.sh explains deploy_file at length
# above the definition, and prose about the library is not a call that deploys
# one.
lib_deploys="$(grep -v '^[[:space:]]*#' "$REPO/server/install.sh" \
  | grep 'deploy_file' | grep 'devbox-lib.sh')"

assert_eq "1" "$(printf '%s\n' "$lib_deploys" | grep -c .)" \
  "install.sh deploys devbox-lib.sh exactly once"
# The expected value is install.sh's own source text, where $ROOT is a literal
# that install.sh expands at run time. Expanding it here compares nothing: this
# file assigns REPO and never ROOT, so set -u aborts the whole file on the unset
# variable before any assertion runs.
# shellcheck disable=SC2016
assert_eq '"$ROOT/lib/devbox-lib.sh"' "$(printf '%s\n' "$lib_deploys" | awk '{print $2}')" \
  "install.sh deploys the one source path, addressed from the repo root"
# The destination is half of the resolution contract: every executable looks
# beside itself first and here second, so a deploy that landed anywhere else
# would leave a provisioned server with no library at all.
assert_eq "/usr/local/lib/devbox/devbox-lib.sh" \
  "$(printf '%s\n' "$lib_deploys" | awk '{print $3}')" \
  "install.sh deploys it where every executable looks for it"

# Every executable that sources the library must know both places it can be:
# beside the checkout or package, and on a provisioned server. One that knows
# only the first is a runner that cannot start after install.sh put it there.
#
# The idiom is matched as a pattern, not as one spelling of it. `source
# "$DEVBOX_LIB"`, `source "${DEVBOX_LIB}"` and `. "$DEVBOX_LIB"` are the same
# line to bash, and a selector keyed to the first drops the other two out of
# this check without saying so.
lib_sourcers="$(grep -rlE '(^|[[:blank:]])(source|[.])[[:blank:]]+"?[$][{]?DEVBOX_LIB([}]|"|$)' \
  "$REPO/client" "$REPO/server" | sed "s|$REPO/||" | sort)"

# Both halves ship several of these, so a short list means the pattern above
# stopped matching rather than that an executable went away. The loop below
# judges this list, and a list of nothing would report ok while reading nothing.
assert_ok "the library sourcer list is populated, so nothing below passes vacuously" \
  test "$(printf '%s\n' "$lib_sourcers" | grep -c .)" -ge 4

# The same set counted from the other side. Every executable that resolves the
# library into DEVBOX_LIB goes on to source it, so the two lists are the same
# list; when they differ, the pattern above missed a file rather than the file
# having stopped sourcing anything.
lib_resolvers="$(grep -rlE '^[[:blank:]]*DEVBOX_LIB=' "$REPO/client" "$REPO/server" \
  | sed "s|$REPO/||" | sort)"
assert_eq "$lib_resolvers" "$lib_sourcers" \
  "every executable that resolves DEVBOX_LIB is one the sourcing pattern matches"

missing_fallback=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  grep -q '/usr/local/lib/devbox/devbox-lib.sh' "$REPO/$f" \
    || missing_fallback="$missing_fallback $f"
done <<<"$lib_sourcers"
assert_eq "" "$missing_fallback" \
  "every executable that sources the library also names the server's copy"

# ── both packages carry it ───────────────────────────────────────────────────
#
# Parsed with awk rather than a JSON or TOML reader: this suite runs wherever
# bash does, and a test that needs jq installed is a test that gets skipped.
npm_files="$(awk '/"files": \[/,/\]/' "$REPO/package.json")"
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
npm_ships() { grep -q "\"$1\"" <<<"$npm_files"; }
assert_ok "the npm files list ships lib/" npm_ships "lib/"

py_ships() { grep -qE "^\"$1\" = \"devbox_client/$1\"" "$REPO/pyproject.toml"; }
assert_ok "the wheel maps lib/ into the distribution" py_ships "lib"

sdist_ships() { awk '/^include = \[/,/\]/' "$REPO/pyproject.toml" | grep -q '"lib"'; }
assert_ok "the sdist ships lib/ too, so a source build has it" sdist_ships

# ── and the BUILT artifacts really contain it ────────────────────────────────
#
# The three assertions above read the manifests as text, which is a promise
# rather than a result. A renamed force-include key, or a files entry that packs
# an empty directory, keeps all three green while the wheel a `pip install`
# unpacks puts client/bin/devbox two levels above no lib/ at all, and then every
# subcommand dies on its first line. So both artifacts are built and opened.
#
# Each build writes into a private directory and nothing into the checkout. A
# missing build tool reports a skip, never an assertion: this suite runs
# wherever bash does, and a skip counted as a pass is the failure this whole
# file is about. A tool that IS here and fails to build is a failure. The build
# backend counts as part of the tool: a hatchling this machine has never cached
# is a tool that is missing, not a project that fails to build.
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# Prints and moves on. It touches neither counter, so the runner's totals stay
# a count of checks that actually ran.
skip() { printf '  skip %s\n' "$1"; }

lib_sha="$(sha256sum "$REPO/lib/devbox-lib.sh" | awk '{print $1}')"
# A sum this file failed to compute compares equal to another sum it failed to
# compute, and both artifact checks below would then pass on two empty strings.
is_sha256() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }
assert_ok "the one source library has a readable sha256 to compare against" \
  is_sha256 "$lib_sha"

# ── the npm tarball ──────────────────────────────────────────────────────────
if command -v npm >/dev/null 2>&1; then
  # --pack-destination keeps the tarball out of the checkout. The build runs no
  # install hook, because this package deliberately declares none.
  tgz="$(cd "$REPO" && npm pack --silent --pack-destination "$TMP" 2>"$TMP/npm.err")"
  if [ -n "$tgz" ] && [ -f "$TMP/$tgz" ]; then
    tgz_files="$(tar -tzf "$TMP/$tgz")"
    assert_eq "1" "$(printf '%s\n' "$tgz_files" | grep -cx 'package/lib/devbox-lib.sh')" \
      "the built npm tarball carries lib/devbox-lib.sh, exactly once"
    assert_eq "$lib_sha" \
      "$(tar -xzOf "$TMP/$tgz" package/lib/devbox-lib.sh | sha256sum | awk '{print $1}')" \
      "and the copy inside the tarball is byte for byte the one source"
  else
    assert_ok "npm pack builds a tarball: $(tail -1 "$TMP/npm.err")" false
  fi
else
  skip "npm is absent, so the npm tarball is not built here"
fi

# ── the wheel ────────────────────────────────────────────────────────────────
#
# uv first because it needs no environment prepared by hand; python -m build is
# the same artifact from whatever interpreter is already here.
wheel_builder=""
command -v uv >/dev/null 2>&1 && wheel_builder="uv"
[ -n "$wheel_builder" ] || { python3 -c 'import build' 2>/dev/null && wheel_builder="build"; }

if [ -z "$wheel_builder" ]; then
  skip "neither uv nor python -m build is here, so the wheel is not built"
else
  # Both builders resolve the PEP 517 backend, hatchling, before they build
  # anything, and both download it by default. A suite that downloads is a suite
  # that fails on a plane, in a locked-down runner, and in a workspace with no
  # egress, which the hermetic contract at the top of this file forbids. So uv
  # reads its cache only, and build uses the interpreter that is already here
  # instead of a fresh venv it fills from PyPI.
  if [ "$wheel_builder" = "uv" ]; then
    (cd "$REPO" && uv build --offline --wheel --out-dir "$TMP") >"$TMP/wheel.log" 2>&1
  else
    (cd "$REPO" && python3 -m build --no-isolation --wheel --outdir "$TMP") >"$TMP/wheel.log" 2>&1
  fi
  # The glob is resolved once. An unmatched glob would otherwise be handed on as
  # a literal path and read as a wheel that is merely unreadable.
  whl="$(find "$TMP" -maxdepth 1 -name '*.whl' | head -1)"
  if [ -z "$whl" ]; then
    # A backend this machine has not cached is a missing build tool, exactly
    # like an absent uv, so it reports a skip and touches no counter. uv names
    # `build-system.requires` and says the package was not found in the cache;
    # build --no-isolation reports missing dependencies, a backend that is not
    # available, or the import error under it. Every other build failure stays
    # an assertion: a builder that IS here and cannot build this project is the
    # result this case exists to report.
    if grep -qE 'build-system\.requires|not found in the cache|Missing dependencies|is not available|No module named' \
      "$TMP/wheel.log"; then
      skip "$wheel_builder cannot read the wheel's build backend from its cache, and the network is not this suite's to use"
    else
      assert_ok "$wheel_builder builds a wheel: $(tail -1 "$TMP/wheel.log")" false
    fi
  else
    # unzip is the short path; a wheel is a zip, and python reads one without it.
    if command -v unzip >/dev/null 2>&1; then
      whl_files="$(unzip -Z1 "$whl")"
      whl_lib_sha="$(unzip -p "$whl" devbox_client/lib/devbox-lib.sh | sha256sum | awk '{print $1}')"
    else
      whl_files="$(python3 -c 'import sys,zipfile;print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$whl")"
      whl_lib_sha="$(python3 -c 'import sys,zipfile;sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read(sys.argv[2]))' \
        "$whl" devbox_client/lib/devbox-lib.sh | sha256sum | awk '{print $1}')"
    fi
    # The path matters as much as the presence: every executable in the wheel
    # sits at devbox_client/<half>/bin, and resolves the library two levels up.
    assert_eq "1" "$(printf '%s\n' "$whl_files" | grep -cx 'devbox_client/lib/devbox-lib.sh')" \
      "the built wheel carries the library at devbox_client/lib/devbox-lib.sh"
    assert_eq "$lib_sha" "$whl_lib_sha" \
      "and the copy inside the wheel is byte for byte the one source"
  fi
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
