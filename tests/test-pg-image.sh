#!/bin/bash
# install.sh must say when an existing devbox-postgres runs another image.
#
# It never re-creates that container during a provision, because that drops the
# connections of a running gate. So a host created on postgres:16-alpine kept it
# after the image moved to pgvector/pgvector:pg16, and `CREATE EXTENSION vector`
# failed there with no line in the deploy output saying why.
#
# Hermetic. Its own fake ssh, so no fixture is shared with another file.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"{{.Config.Image}}"*devbox-postgres*) cat "$PG_IMAGE_FILE" 2>/dev/null || true ;;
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
run_with_image() {
  printf '%s' "$1" >"$TMP/pg_image"
  : >"$TMP/ssh.log"
  out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$TMP/ssh.log" PG_IMAGE_FILE="$TMP/pg_image" \
    bash "$REPO/server/install.sh" --pg-max-connections 300 box 2>/dev/null)"
}

run_with_image "postgres:16-alpine"
assert_ok "install.sh asks the host which image devbox-postgres runs" \
  grep -q "{{.Config.Image}}" "$TMP/ssh.log"
assert_ok "a container on the old image is reported" \
  contains "devbox-postgres runs postgres:16-alpine, not pgvector/pgvector:pg16" "$out"
assert_ok "and the report names the repair" \
  contains "docker rm -f devbox-postgres" "$out"
assert_ok "and says the data volume survives it" \
  contains "devbox-pgdata volume is not touched" "$out"
assert_ok "and names the reindex the collation change needs" \
  contains "REINDEX DATABASE" "$out"

run_with_image ""
assert_ok "an image the host did not report is still reported, never read as correct" \
  contains "runs an image this run could not read" "$out"

# A warning that fires on a correct host is one an operator learns to scroll past.
run_with_image "pgvector/pgvector:pg16"
assert_fail "a container already on pgvector/pgvector:pg16 is not reported" \
  contains "WARNING: devbox-postgres runs" "$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
