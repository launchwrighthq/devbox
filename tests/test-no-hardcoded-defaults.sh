#!/bin/bash
# No default in the shipped source may name anybody's machine, and no package
# and no tracked file is an env file.
#
# An image named after one host is wrong on every other host, and a gc host
# that defaults to somebody's box is a gc run against somebody else's
# workspaces. The live devbox keeps its own image name in /etc/devbox/config,
# which install.sh writes, so nothing here has to name it.
#
# Where the line is drawn: a line whose first non-blank character is # is prose,
# and a comment cannot set a default. Everything else in a shipped file is code.
# package.json's own prose lives in its "//" array, whose entries are lone
# quoted strings, so those count as prose too.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
skip() { printf '  skip %s\n' "$1"; }

# The payload is what both packages carry: client/, server/ and lib/, the two
# manifests, and the python console script, which is shipped code even though it
# sits under packaging/.
#
# README.md is in the list because package.json's files entry and the sdist
# include both ship it. It is the page a registry renders, so a machine name in
# one of its examples is published exactly as widely as one in the code.
#
# deploy.sh is named on its own because it is the one shipped executable that
# sits at the repository root, outside every directory this find walks. It is
# also the file with the most reason to name a machine: it is the console command
# a deployer runs against one, and every instance value reaches it from a config
# file instead.
mapfile -t PAYLOAD < <(
  find "$REPO/client" "$REPO/server" "$REPO/lib" -type f | sort
  printf '%s\n' "$REPO/deploy.sh" "$REPO/package.json" "$REPO/pyproject.toml" \
                "$REPO/packaging/python/devbox_client/__init__.py" \
                "$REPO/README.md"
)
assert_ok "the payload file list is populated, so nothing below passes vacuously" \
  test "${#PAYLOAD[@]}" -ge 8

# Every shipped line that is not prose, with no filename, for extracting values.
code_lines() {
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*"[^"]*",?[[:space:]]*$/ { next }
    { print }
  ' "${PAYLOAD[@]}"
}

# ── the workspace image default ──────────────────────────────────────────────
#
# Collected rather than checked one file at a time: devbox-runner and
# devbox-image-check each carry a default, and a third file added later has to
# be caught by the same assertion. The pattern only takes image-shaped values,
# so `${DEVBOX_WORKSPACE_IMAGE:-}` and the "unset in /etc/devbox/config" message
# in install.sh are not read as image defaults.
img_defaults="$(code_lines \
  | grep -oE 'DEVBOX_WORKSPACE_IMAGE:-[A-Za-z0-9._/@-]+:[A-Za-z0-9._-]+' \
  | sed 's/^DEVBOX_WORKSPACE_IMAGE:-//' | sort -u)"
assert_eq "devbox-workspace-base:latest" "$img_defaults" \
  "every DEVBOX_WORKSPACE_IMAGE default in the payload is devbox-workspace-base:latest"

# The same invariant from the other direction: any workspace image literal at
# all, whatever variable it is attached to. install.sh's own fallback is written
# on current_image, not on DEVBOX_WORKSPACE_IMAGE, and the grep above misses it.
# The match starts at an alphanumeric so the dash of a `:-` default is not read
# as part of the image name.
img_literals="$(code_lines \
  | grep -oE '[A-Za-z0-9][A-Za-z0-9._-]*workspace-base:[A-Za-z0-9._-]+' | sort -u)"
assert_eq "devbox-workspace-base:latest" "$img_literals" \
  "no shipped line of code names a workspace image other than devbox-workspace-base:latest"

# ── no laptop path ───────────────────────────────────────────────────────────
#
# /home/dev is the workspace container's own home, created by the image and
# mounted from the workspace volume, so it is part of the protocol rather than a
# path on anyone's machine. Any OTHER /home/<user> is one developer's checkout
# hardcoded into a published tool.
homes="$(code_lines | grep -oE '/home/[A-Za-z0-9._-]+' | sort -u)"
assert_eq "/home/dev" "$homes" \
  "the only absolute /home path in the payload is the container's own /home/dev"

# ── no env file ships ────────────────────────────────────────────────────────
#
# An env file holds a deployment's secrets: the gate password and the provider
# tokens. A files entry or an include line that widened to the repository root
# would publish one with the next release. So the manifests are read as text,
# the client export's own lists with them, and the npm file list is built when
# npm is here. Every entry of a JSON or TOML list, one per line, unquoted.
# Parsed with awk, as tests/test-shipped-lib-identity.sh parses them, so the
# suite needs no jq.
npm_files="$(awk '/"files": \[/,/\]/' "$REPO/package.json" | grep -oE '"[^"]*"' | tr -d '"' | grep -vx files)"
sdist_include="$(awk '/^include = \[/,/\]/' "$REPO/pyproject.toml" | grep -oE '"[^"]*"' | tr -d '"')"
wheel_map="$(awk '/^\[tool\.hatch\.build\.targets\.wheel\.force-include\]/{f=1;next} /^\[/{f=0} f' "$REPO/pyproject.toml" \
  | grep -oE '^"[^"]*"' | tr -d '"')"
export_npm="$(grep -E '^NPM_FILES=' "$REPO/tools/export-client.sh" | grep -oE '"[^"]*"' | tr -d '"')"
export_sdist="$(grep -E '^SDIST_INCLUDE=' "$REPO/tools/export-client.sh" | grep -oE '"[^"]*"' | tr -d '"')"

assert_ok "the npm files list was read, so nothing below passes on an empty list" \
  grep -qx 'client/' <<<"$npm_files"
assert_ok "the sdist include list was read" grep -qx 'client' <<<"$sdist_include"
assert_ok "the wheel's force-include map was read" grep -qx 'client' <<<"$wheel_map"
assert_ok "the client export's npm list was read" grep -qx 'client/' <<<"$export_npm"
assert_ok "the client export's sdist list was read" grep -qx 'client' <<<"$export_sdist"

ships_env() { grep -qE '(^|/)\.env' <<<"$1"; }
# infra/ is the operator's tooling, and its template holds the master of a
# deployment's secrets file. An entry that names infra/, or one as wide as the
# repository root, would carry it into a client package.
ships_infra() { grep -qE '^(infra(/.*)?|\.|\./|\*.*|/)$' <<<"$1"; }
for list in npm_files sdist_include wheel_map export_npm export_sdist; do
  assert_fail "$list ships no .env file" ships_env "${!list}"
  assert_fail "$list ships no infra/" ships_infra "${!list}"
done

if command -v npm >/dev/null 2>&1; then
  packed="$(cd "$REPO" && npm pack --dry-run --json 2>/dev/null | grep -oE '"path": *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  if [ -n "$packed" ]; then
    assert_ok "npm pack lists client/bin/devbox, so the list is real" grep -qx 'client/bin/devbox' <<<"$packed"
    assert_fail "npm pack ships no .env file" grep -qE '(^|/)\.env' <<<"$packed"
    assert_fail "npm pack ships nothing under infra/" grep -qE '^infra/' <<<"$packed"
  else
    assert_ok "npm pack --dry-run lists the package's files" false
  fi
else
  skip "npm is absent, so the npm file list is not built here"
fi

# The repository itself tracks no env file but an .example, which holds key
# names only. A secrets file is ignored in the checkout that holds it, and
# `git add -f` is the one step that would publish it.
if git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  tracked="$(git -C "$REPO" ls-files)"
  assert_ok "git ls-files lists this test, so the list is real" \
    grep -qx 'tests/test-no-hardcoded-defaults.sh' <<<"$tracked"
  assert_eq "" "$(grep -E '(^|/)\.env' <<<"$tracked" | grep -vE '\.example$')" \
    "no tracked file is an env file, other than an .example"
else
  skip "$REPO is not a git work tree, so the tracked files are not listed"
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
