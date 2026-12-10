#!/bin/bash
# The collector that removes DATABASES, driven with docker and Postgres stubbed.
#
# ensure_workspace_under_lock makes ONE database per workspace and grants it
# CREATEDB, because a project's suite makes more beneath it. Nothing removed
# those: `gc` takes a workspace's own database beside its container, and the
# per-run ones are neither that nor a docker object. MEASURED once: thousands of
# databases in the shared cluster, almost all made beneath a workspace's own.
#
# Hermetic. `docker` is a stub that answers the two listings and stands in for
# psql, and DEVBOX_POOL_DIR points at a temp pool, so nothing here reaches the
# network, a real docker or a real cluster.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
RUNNER="$(cd .. && pwd)/server/bin/devbox-runner"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/pool/grants" "$TMP/pool/meta"

# The cluster's database list, and a log of every statement the verb sends.
cat > "$TMP/dbs.txt" <<'DBS'
ws_laptop_app_alpha_aaaaaa
ws_laptop_app_alpha_aaaaaa_gw0
ws_laptop_app_alpha_aaaaaa_gw1
ws_laptop_app_beta_bbbbbb
ws_laptop_app_beta_bbbbbb_gw0
ws_laptop_app_gone_cccccc_gw0
DBS
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$*" in
  *"ps -a"*)      printf '%s\n' ws-laptop-app-alpha-aaaaaa ws-laptop-app-beta-bbbbbb; exit 0 ;;
  *"volume ls"*)  printf '%s\n' ws-laptop-app-alpha-aaaaaa-home; exit 0 ;;
esac
# psql: either the listing, or a statement arriving on stdin.
case "$*" in
  *"select datname"*) cat "$FAKE_DBS"; exit 0 ;;
  *"-f -"*)           cat >> "$FAKE_SQL_LOG"; exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
export FAKE_DBS="$TMP/dbs.txt" FAKE_SQL_LOG="$TMP/sql.log"
: > "$FAKE_SQL_LOG"

run() { PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$TMP/pool" bash "$RUNNER" "$@" 2>&1; }

# ── with no gate running ─────────────────────────────────────────────────────
out="$(run gc-databases --dry-run)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "a dry run reports the four it would remove" \
  bash -c 'case "$1" in *"would remove 4"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
# alpha and beta each have their own database, and both are known workspaces.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the two workspace databases are kept, never collected" \
  bash -c 'case "$1" in *"kept 2 workspace databases"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
# ws_laptop_app_gone_cccccc_gw0 belongs to a workspace with no container and no
# volume.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "one of them is owned by no workspace on this host" \
  bash -c 'case "$1" in *"(1 of them owned by no workspace here)"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
assert_ok "a dry run sends no statement to the cluster" test ! -s "$FAKE_SQL_LOG"

# ── the drops it actually issues ─────────────────────────────────────────────
: > "$FAKE_SQL_LOG"
out="$(run gc-databases)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "a real pass removes those four" \
  bash -c 'case "$1" in *"removed 4"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
assert_ok "it drops a per-run database it attributed to a workspace" \
  grep -qF 'DROP DATABASE "ws_laptop_app_alpha_aaaaaa_gw0";' "$FAKE_SQL_LOG"
assert_ok "and one whose workspace is gone entirely" \
  grep -qF 'DROP DATABASE "ws_laptop_app_gone_cccccc_gw0";' "$FAKE_SQL_LOG"
# THE case that makes it safe to run unattended.
assert_fail "it never drops a workspace's own database" \
  grep -qF 'DROP DATABASE "ws_laptop_app_alpha_aaaaaa";' "$FAKE_SQL_LOG"
assert_fail "and never the second one either" \
  grep -qF 'DROP DATABASE "ws_laptop_app_beta_bbbbbb";' "$FAKE_SQL_LOG"
# WITH FORCE would take a database out from under a session that is still using
# it, which is the whole residual race between reading the grants and this drop.
assert_fail "no drop ever uses WITH FORCE" grep -qiF 'FORCE' "$FAKE_SQL_LOG"

# ── a live gate protects its workspace ───────────────────────────────────────
#
# A grant, not a container: workspaces run with --restart unless-stopped, so a
# container test protects everything and collects nothing.
: > "$FAKE_SQL_LOG"
echo 16 > "$TMP/pool/grants/$$"
printf '%s %s %s\n' 111 222 laptop-app-alpha-aaaaaa > "$TMP/pool/meta/$$"
out="$(run gc-databases)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the workspace a live grant names is skipped whole" \
  bash -c 'case "$1" in *"2 held by a live gate"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
assert_fail "so neither of its per-run databases is dropped" \
  grep -qF 'DROP DATABASE "ws_laptop_app_alpha_aaaaaa_gw' "$FAKE_SQL_LOG"
assert_ok "while another workspace's are still collected" \
  grep -qF 'DROP DATABASE "ws_laptop_app_beta_bbbbbb_gw0";' "$FAKE_SQL_LOG"

# ── a gate in another lane ───────────────────────────────────────────────────
#
# Since protocol 3 the label is the history slug, lane 1's, and the meta file's
# `container` line names the lane the gate runs in. beta stands for lane 2 of
# alpha's worktree here: its scratch is the gate's, and must be kept with
# lane 1's.
: > "$FAKE_SQL_LOG"
printf '%s %s %s\nmax-seconds 3600\ncontainer %s\n' 111 222 laptop-app-alpha-aaaaaa ws-laptop-app-beta-bbbbbb > "$TMP/pool/meta/$$"
out="$(run gc-databases)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the lane the container line names is held by the live gate too" \
  bash -c 'case "$1" in *"3 held by a live gate"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
assert_fail "so its per-run database is not dropped" \
  grep -qF 'DROP DATABASE "ws_laptop_app_beta_bbbbbb_gw0";' "$FAKE_SQL_LOG"

# ── a grant it cannot name stops the whole pass ──────────────────────────────
#
# The alternative is collecting the scratch of the gate it could not identify.
: > "$FAKE_SQL_LOG"
: > "$TMP/pool/meta/$$"
out="$(run gc-databases)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "an unreadable grant label removes nothing at all" \
  bash -c 'case "$1" in *"because a live grant could not be named"*) exit 0 ;; *) exit 1 ;; esac' _ "$out"
assert_ok "and sends no statement" test ! -s "$FAKE_SQL_LOG"

# ── it names no project ──────────────────────────────────────────────────────
#
# The rule is "longer than an ident the runner made", never a worker suffix, or
# this collector would be one project's and silently wrong for the next.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_fail "the verb assumes no project's worker naming" \
  bash -c 'sed -n "/^cmd_gc_databases()/,/^}/p" "$1" | grep -qiE "_gw|xdist|pytest"' _ "$RUNNER"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
