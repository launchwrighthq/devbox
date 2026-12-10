#!/bin/bash
# install.sh must put vector in template1, as the devbox role. MEASURED once:
# every worker of a consuming project failed with `permission denied to create
# extension "vector"`: pgvector is untrusted and a workspace role is no
# superuser. Hermetic, with its own fake ssh.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# FAKE_VECTOR_FAILS=1 answers the template1 statement the way an image without
# pgvector does.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"-d template1"*vector*) [ "${FAKE_VECTOR_FAILS:-0}" = 1 ] && exit 1 ;;
  *"{{.Config.Image}}"*devbox-postgres*) printf 'pgvector/pgvector:pg16' ;;
  *"docker inspect -f"*devbox-postgres*) printf '[postgres -c max_connections=300 -c fsync=off -c synchronous_commit=off -c full_page_writes=off]' ;;
  *"docker inspect devbox-postgres"*) exit 0 ;;
  *DEVBOX_*) printf '' ;;
  *"bash -s"*) cat >/dev/null ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"
cp "$TMP/bin/ssh" "$TMP/bin/scp"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/chown"
chmod +x "$TMP/bin/chown"

out=""
run_install() {
  : >"$TMP/ssh.log"
  out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$TMP/ssh.log" FAKE_VECTOR_FAILS="$1" \
    bash "$REPO/server/install.sh" "${@:2}" --pg-max-connections 300 box 2>/dev/null)"
}

template1_call() { grep -F -- "-d template1" "$TMP/ssh.log"; }

run_install 0
assert_ok "install.sh creates vector in template1" \
  contains "CREATE EXTENSION IF NOT EXISTS vector" "$(template1_call)"
assert_ok "as the devbox role, the only superuser on the box" \
  contains "psql -U devbox -d template1" "$(template1_call)"
assert_ok "and says every new workspace database carries it" \
  contains "vector is in template1" "$out"

# A failure here must say so: a workspace gate that needs vector fails much later,
# with nothing in the deploy output pointing at template1.
run_install 1
assert_ok "a template1 that refuses vector is reported" \
  contains "WARNING: devbox-postgres could not create vector in template1" "$out"
assert_fail "and never reported as done" \
  contains "vector is in template1" "$out"

run_install 0 --dry-run --workspace-image fixture-workspace:latest
assert_ok "the dry run names the template1 step" \
  contains "would create the vector extension in template1" "$out"
assert_fail "and sends no CREATE EXTENSION" template1_call

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
