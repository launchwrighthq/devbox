#!/bin/bash
# infra/deploy init, and the ./deploy wrapper it writes.
#
# devbox holds code and no state. init writes one operator's deployment
# directory from infra/template/: the wrapper, DEVBOX_VERSION, the master
# .env.example and a .env.production with a new gate password at mode 0600, an
# example target and the CI workflow.
# DEVBOX_VERSION pins the tag and the sha of the checkout init ran from. The
# wrapper clones devbox at that tag into .devbox/, refuses any commit but the
# pinned one, and runs its infra/deploy with DEVBOX_DEPLOY_DIR set. One scratch
# Git repository is both the checkout init runs from and, through
# DEVBOX_SOURCE, the public one, so no test reaches the network.
#
# The template's .env.example is checked against the env layout rule here, in
# awk, so the suite needs no other tool: a master opens with a generated block,
# then blocks of one `# Title` header and their keys, one empty line between two
# blocks, at most one comment line above a key, and no comment on a key line.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
skip() { printf '  skip %s\n' "$1"; }

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
TMP="$(cd "$TMP" && pwd -P)"

T="$TMP/checkout"
mkdir -p "$T/client/libexec"
cp -R "$REPO/infra" "$T/"
cp "$REPO/client/libexec/devbox-config" "$T/client/libexec/"
cp "$REPO/deploy.sh" "$REPO/VERSION" "$T/"
VERSION="$(tr -d '[:space:]' <"$REPO/VERSION")"
TEMPLATE="$REPO/infra/template"
# GIT_* from a calling hook would point these commands at another repository.
g() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$T" -c user.name=fixture \
  -c user.email=fixture@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false \
  -c core.hooksPath=/dev/null "$@"; }
g init -q
g add -A
g commit -q -m "fixture at v$VERSION"
g tag "v$VERSION"
SHA_A="$(g rev-parse HEAD)"

out=""; err=""; rc=0
run() {
  out="$(env -u DEVBOX_DEPLOY_DIR bash "$T/infra/deploy" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
# Every file under $1, as paths relative to it, in name order.
files_of() { (cd "$1" && find . -type f | sed 's|^\./||' | LC_ALL=C sort); }

# ── init writes the template ─────────────────────────────────────────────────
N="$TMP/deployment"
run init "$N"
assert_eq "0" "$rc" "init <dir> exits 0, with DEVBOX_DEPLOY_DIR unset"
template_files="$(files_of "$TEMPLATE")"
assert_eq "$(printf '%s\n' deploy README.md .gitignore .env.example targets/example.env.example .github/workflows/deploy.yml | LC_ALL=C sort)" \
  "$template_files" "the template holds the wrapper, the README, the master, the example target and the workflow, and nothing else"
# A rented server installs the server half itself now, so a template that still
# held the snapshot config would hand a new operator a file no command reads.
assert_fail "the template holds no Hetzner snapshot config" test -e "$TEMPLATE/hetzner"
assert_fail "and init wrote none" test -e "$N/hetzner"
assert_fail "infra/read.sh no longer reads hetzner/snapshot.env" grep -qE 'snapshot\.env|SNAPSHOT' "$REPO/infra/read.sh"
while IFS= read -r f; do
  assert_ok "init wrote $f as the template holds it" cmp -s "$TEMPLATE/$f" "$N/$f"
done <<<"$template_files"
assert_eq "$(printf '%s\n' "$template_files" .env.production DEVBOX_VERSION | LC_ALL=C sort)" "$(files_of "$N")" \
  "and DEVBOX_VERSION and .env.production beside them, and nothing else"
assert_ok "the wrapper is executable" test -x "$N/deploy"
assert_eq "v$VERSION $SHA_A" "$(cat "$N/DEVBOX_VERSION")" \
  "DEVBOX_VERSION is the tag of this checkout's VERSION and the sha of its HEAD"

assert_eq "600" "$(stat -c %a "$N/.env.production")" ".env.production is mode 0600"
pw="$(sed -n 's/^DEVBOX_GATE_PASSWORD=//p' "$N/.env.production")"
assert_ok "with a gate password of 32 or more characters from [A-Za-z0-9]" grep -qE '^[A-Za-z0-9]{32,}$' <<<"$pw"
assert_fail "the password is never printed" contains "$pw" "$out$err"
# The plain file: the master's headers and keys, in the master's order, every
# key but the gate password empty, and no top block and no key comment.
want="$(awk 'NR == 1, /^$/ { next } /^# / { if (!h) print; h = 1; next } /^$/ { h = 0; print; next } /=/ { h = 1; sub(/=.*/, "="); print }' "$TEMPLATE/.env.example")"
assert_eq "$want" "$(sed 's/^DEVBOX_GATE_PASSWORD=.*/DEVBOX_GATE_PASSWORD=/' "$N/.env.production")" \
  ".env.production holds the master's blocks and keys, in order, with no comment"
assert_ok "and names the next steps" contains "copy targets/example.env.example to targets/<name>.env" "$out"

git -C "$N" init -q
assert_ok "the directory's .gitignore ignores .env.production" git -C "$N" check-ignore -q .env.production
assert_ok "and .devbox/, where ./deploy clones devbox" git -C "$N" check-ignore -q .devbox/infra/deploy
assert_fail "and no file of the template" git -C "$N" check-ignore -q .env.example

# ── init refuses ─────────────────────────────────────────────────────────────
before="$(cat "$N/.env.production")"
run init "$N"
assert_eq "2" "$rc" "init refuses a directory that exists and is not empty"
assert_ok "and says why" contains "exists and is not empty" "$err"
assert_eq "$before" "$(cat "$N/.env.production")" "and the gate password is unchanged"
mkdir -p "$TMP/other"
: >"$TMP/other/notes.txt"
run init "$TMP/other"
assert_eq "2" "$rc" "init refuses a directory that holds any file"
assert_ok "and writes nothing into it" test ! -e "$TMP/other/.env.production" -a ! -e "$TMP/other/deploy"
: >"$TMP/a-file"
run init "$TMP/a-file"
assert_eq "2" "$rc" "init refuses a path that is a file"
run init
assert_eq "2" "$rc" "init with no directory exits 2"
run init "$TMP/x" "$TMP/y"
assert_eq "2" "$rc" "init with two directories exits 2"
assert_ok "and creates neither" test ! -e "$TMP/x" -a ! -e "$TMP/y"
printf 'an uncommitted line\n' >>"$T/infra/README.md"
run init "$TMP/dirty"
assert_eq "2" "$rc" "init refuses a checkout with uncommitted changes to tracked files"
assert_ok "and says its HEAD does not describe the code" contains "does not describe this code" "$err"
assert_ok "and writes nothing" test ! -e "$TMP/dirty"
g checkout -q -- infra/README.md
mkdir -p "$TMP/nogit"
cp -R "$T/infra" "$T/VERSION" "$TMP/nogit/"
mkdir -p "$TMP/nogit/client/libexec"
cp "$T/client/libexec/devbox-config" "$TMP/nogit/client/libexec/"
out="$(env -u DEVBOX_DEPLOY_DIR -u GIT_DIR -u GIT_WORK_TREE bash "$TMP/nogit/infra/deploy" init "$TMP/nogit-dir" 2>"$TMP/err")"; rc=$?
err="$(cat "$TMP/err")"
assert_eq "2" "$rc" "init refuses a copy of devbox that is not a Git checkout"
assert_ok "and says it has no commit to pin" contains "has no commit to pin" "$err"
mkdir -p "$TMP/empty"
run init "$TMP/empty"
assert_eq "0" "$rc" "init takes a directory that exists and is empty"
assert_fail "two inits make two gate passwords" \
  test "$pw" = "$(sed -n 's/^DEVBOX_GATE_PASSWORD=//p' "$TMP/empty/.env.production")"

# ── the template's .env.example and the env layout rule ─────────────────────
#
# One finding per line, `<line> <rule> <what>`, and nothing for a clean file.
layout_findings() {
  awk '
    function title_bad(t) { return t !~ /^[^ ].*[^ :]$|^[^ :]$/ || t ~ /  |─|═|=|--/ || split(t, w, " ") > 3 }
    { lines[NR] = $0 }
    END {
      n = NR
      if (lines[1] !~ /^#/) print 1, "L5", "the master opens with a generated # block"
      i = 1
      while (i <= n && lines[i] ~ /^#/) i++
      if (lines[i] != "") print i, "L5", "one empty line follows the generated block"
      i++
      expect_header = 1; keys = 0
      for (; i <= n; i++) {
        l = lines[i]
        if (l == "") {
          if (expect_header) print i, "L2", "an empty line where a block should start"
          if (keys == 0 && !expect_header) print i, "L3", "a block with no key"
          expect_header = 1; keys = 0; continue
        }
        if (expect_header) {
          if (l !~ /^# / || title_bad(substr(l, 3))) print i, "L1", "a header is # and a title of 1 to 3 words"
          expect_header = 0; continue
        }
        if (l ~ /^#/) {
          if (lines[i + 1] !~ /^[A-Za-z_][A-Za-z0-9_]*=/) print i, "L6", "a comment line sits directly above a key"
          continue
        }
        if (l !~ /^[A-Za-z_][A-Za-z0-9_]*=/) { print i, "L3", "a line that is not KEY=value"; continue }
        keys++
        v = l; sub(/^[^=]*=/, "", v)
        if (v ~ /[ \t]#/) print i, "L7", "a comment on a key line"
      }
      if (lines[n] == "") print n, "L2", "the file ends in an empty line"
      if (keys == 0) print n, "L3", "the last block has no key"
    }
  ' "$1"
  [ -z "$(tail -c 1 "$1")" ] || echo "end L2 the file does not end in a newline"
}
assert_eq "" "$(layout_findings "$TEMPLATE/.env.example")" "infra/template/.env.example follows the env layout rule"
printf '# generated\n\n# Gate\n# one\n# two\nDEVBOX_GATE_PASSWORD=\n\n\n# Two Words Too Many\nA=1 # note\n' >"$TMP/bad.env"
bad="$(layout_findings "$TMP/bad.env")"
for rule in L1 L2 L6 L7; do
  assert_ok "the layout check finds $rule in a file that breaks it, so its silence above means something" \
    grep -q " $rule " <<<"$bad"
done
assert_eq "# Gate
# Alerts
# Hetzner
# CI" "$(awk 'NR == 1, /^$/ { next } prev == "" && /^# / { print } { prev = $0 }' "$TEMPLATE/.env.example")" \
  "the master's blocks are Gate, Alerts, Hetzner and CI, in that order"
assert_eq "DEVBOX_GATE_PASSWORD DEVBOX_ALERT_URL HCLOUD_TOKEN DEVBOX_DEPLOY_SSH_KEY TAILSCALE_AUTHKEY" \
  "$(sed -nE 's/^([A-Z_][A-Z0-9_]*)=.*/\1/p' "$TEMPLATE/.env.example" | tr '\n' ' ' | sed 's/ $//')" \
  "and hold every key the tool reads, in that order"
tool_keys="$(ROOT="$REPO" bash -c '. "$ROOT/infra/read.sh"; printf "%s\n" $INFRA_ENV_TOOL_KEYS' | tr '\n' ' ' | sed 's/ $//')"
assert_eq "DEVBOX_GATE_PASSWORD DEVBOX_ALERT_URL HCLOUD_TOKEN DEVBOX_DEPLOY_SSH_KEY TAILSCALE_AUTHKEY" "$tool_keys" \
  "infra/read.sh reads the same keys"

# ── no secrets file, target, snapshot config or deploy workflow in devbox ────
if tracked="$(git -C "$REPO" ls-files 2>/dev/null)" && [ -n "$tracked" ]; then
  assert_eq "infra/template/.env.example" "$(grep -E '(^|/)\.env' <<<"$tracked" || true)" \
    "the one tracked env file is the template's master"
  assert_eq "" "$(grep -E '^infra/(targets|hetzner)/' <<<"$tracked" || true)" "nothing is tracked under infra/targets/ or infra/hetzner/"
  assert_fail "no deploy workflow is tracked at the root" has_line ".github/workflows/deploy.yml" "$tracked"
  assert_eq "" "$(grep -E '(^|/)\.env\.ci' <<<"$tracked" || true)" "no .env.ci file is tracked"
else
  skip "this tree is not a Git checkout, so the tracked files were not listed"
fi

# ── ./deploy, from the new directory ─────────────────────────────────────────
#
# The public repository, played by the checkout init ran from: the real infra/
# at the tag of VERSION, and a stub infra/deploy at a second tag that prints
# what it was given.
SRC="$T"
cat >"$SRC/infra/deploy" <<'STUB'
#!/bin/bash
printf 'stub infra/deploy: DEVBOX_DEPLOY_DIR=%s args=%s\n' "${DEVBOX_DEPLOY_DIR-unset}" "$*"
STUB
g commit -q -am "a stub infra/deploy"
g tag v0.0.1
SHA_B="$(g rev-parse HEAD)"

# GITHUB_ACTIONS is unset unless a case sets it, because CI runs this suite and
# the wrapper refuses DEVBOX_SOURCE there.
wrap() {
  out="$(cd "$N" && env -u DEVBOX_DEPLOY_DIR -u GITHUB_ACTIONS -u GIT_DIR -u GIT_WORK_TREE DEVBOX_SOURCE="$SRC" ./deploy "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
wrap --dry-run
assert_eq "2" "$rc" "./deploy --dry-run at the pinned sha reaches infra/deploy, which asks for a target"
assert_ok "and prints its usage" contains "usage: infra/deploy init <dir>" "$err"
assert_ok "it cloned devbox at DEVBOX_VERSION into .devbox/" \
  test "$(git -C "$N/.devbox" describe --tags --exact-match HEAD 2>/dev/null)" = "v$VERSION"
wrap --all --dry-run
assert_eq "2" "$rc" "./deploy --all --dry-run with no target exits 2"
assert_ok "and names the targets/ of this directory, so DEVBOX_DEPLOY_DIR is set to it" \
  contains "$N/targets holds no <name>.env file" "$err"
assert_fail "and never the DEVBOX_DEPLOY_DIR refusal" contains "DEVBOX_DEPLOY_DIR is not set" "$err"

printf 'v0.0.1 %s\n' "$SHA_B" >"$N/DEVBOX_VERSION"
wrap lan1 --dry-run
assert_eq "0" "$rc" "a new tag in DEVBOX_VERSION is fetched again"
assert_eq "stub infra/deploy: DEVBOX_DEPLOY_DIR=$N args=lan1 --dry-run" "$out" \
  "and runs that tag's infra/deploy with DEVBOX_DEPLOY_DIR and every argument"
wrap lan1 --dry-run
assert_eq "0" "$rc" "a second run from the cached .devbox/ at the pinned sha runs too"
printf 'v%s %s\n' "$VERSION" "$SHA_A" >"$N/DEVBOX_VERSION"
wrap --all --dry-run
assert_ok "moving back fetches the first tag again" contains "$N/targets holds no <name>.env file" "$err"

for bad in main "v$VERSION" "v$VERSION ${SHA_A:0:12}" "v$VERSION ${SHA_A^^}" "$SHA_A v$VERSION" "v$VERSION $SHA_A extra"; do
  printf '%s\n' "$bad" >"$N/DEVBOX_VERSION"
  wrap --dry-run
  assert_eq "2" "$rc" "DEVBOX_VERSION '$bad', not '<tag> <40-hex sha>', exits 2"
  assert_ok "and names the file and what it holds" contains "DEVBOX_VERSION holds '$bad'" "$err"
done
printf 'v9.9.9 %s\n' "$SHA_A" >"$N/DEVBOX_VERSION"
wrap --dry-run
assert_eq "2" "$rc" "a tag the source does not hold exits 2"
assert_ok "and says so" contains "could not fetch devbox v9.9.9" "$err"

# ── the pinned sha ───────────────────────────────────────────────────────────
#
# A moved tag: v0.0.1 now names a commit after the one DEVBOX_VERSION pins, as
# it would after someone removed the tag ruleset and pushed the tag again.
printf '#!/bin/bash\necho "moved code ran"\n' >"$SRC/infra/deploy"
g commit -q -am "code nobody reviewed"
g tag -f v0.0.1 >/dev/null
SHA_C="$(g rev-parse HEAD)"
printf 'v0.0.1 %s\n' "$SHA_B" >"$N/DEVBOX_VERSION"
wrap lan1 --dry-run
assert_eq "2" "$rc" "a fresh clone of a moved tag, at another sha than the pin, exits 2"
assert_eq "" "$out" "and runs nothing of it"
assert_ok "and names the sha it fetched" contains "$SHA_C" "$err"
assert_ok "and the sha DEVBOX_VERSION pins" contains "$SHA_B" "$err"
assert_ok "and keeps no clone of it" test ! -e "$N/.devbox"

# The cache: a .devbox/ that a wrapper without this check cloned from the
# moved tag, or that someone changed in place. The source's tag then moves back
# to the pinned sha, so a fresh clone would pass, and only the check of the
# cache refuses.
git clone --quiet --depth 1 --branch v0.0.1 -c advice.detachedHead=false "file://$SRC" "$N/.devbox"
g tag -f v0.0.1 "$SHA_B" >/dev/null
wrap lan1 --dry-run
assert_eq "2" "$rc" "a cached .devbox/ at the moved tag, at another sha than the pin, exits 2"
assert_eq "" "$out" "and runs nothing of it"
assert_ok "and names both shas" contains "is commit $SHA_C, but DEVBOX_VERSION pins $SHA_B" "$err"
assert_eq "$SHA_C" "$(git -C "$N/.devbox" rev-parse HEAD)" "and it checked the cache, not a new clone"

rm -rf "$N/.devbox"
wrap lan1 --dry-run
assert_eq "0" "$rc" "with the tag back at the pinned sha, a fresh clone runs"
assert_eq "stub infra/deploy: DEVBOX_DEPLOY_DIR=$N args=lan1 --dry-run" "$out" "and runs the pinned code"

# ── DEVBOX_SOURCE under GITHUB_ACTIONS ───────────────────────────────────────
rm -rf "$N/.devbox"
for ga in true ""; do
  out="$(cd "$N" && env -u DEVBOX_DEPLOY_DIR GITHUB_ACTIONS="$ga" DEVBOX_SOURCE="$SRC" ./deploy lan1 --dry-run 2>"$TMP/err")"; rc=$?
  err="$(cat "$TMP/err")"
  assert_eq "2" "$rc" "DEVBOX_SOURCE with GITHUB_ACTIONS='$ga' exits 2"
  assert_eq "" "$out" "and runs nothing"
  assert_ok "and says why" contains "DEVBOX_SOURCE is set under GITHUB_ACTIONS" "$err"
  assert_ok "and fetches nothing" test ! -e "$N/.devbox"
done

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
