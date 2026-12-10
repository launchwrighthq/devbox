#!/bin/bash
# The four tuned Postgres settings must live on the CONTAINER'S COMMAND LINE, and
# install.sh must say so when they do not.
#
# ALTER SYSTEM writes postgresql.auto.conf, and that file lives INSIDE the data
# directory. The repair install.sh itself recommends for a corrupt cluster replaces
# that directory, so it takes every setting recorded there with it. A container
# created by install.sh's own `docker run` carries the four on its command line
# instead, and a command line survives a data-directory replacement.
#
# MEASURED once: devbox-postgres was created before any of these settings
# existed, so its Cmd was ["postgres"] and all four lived only in auto.conf.
# Replacing the data directory to repair a damaged cluster reset max_connections
# to postgres:16-alpine's factory 100, the exact number behind a connection-slot
# exhaustion incident, and turned fsync, synchronous_commit and full_page_writes
# back ON. The cap was caught within the hour because gates failed on it. The
# other three were not: durability returning does not fail a gate, it makes it
# about four times slower, and nothing reports that.
#
# install.sh may not fix this during a provision, because re-creating the container
# drops the connections of whatever gate is using the database right now. So it
# REPORTS, and these cases hold that report to naming every setting at risk and the
# repair, and to staying silent on a host that is already correct.
#
# Hermetic. Its own fake ssh, so no fixture is shared with another file.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/remote"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# The fake answers the Cmd probe from a file, and every other read-back as a host
# that records nothing. PG_CMD_FILE is passed on the environment the same way
# SSH_LOG is, which the fake proves it receives by writing to it on every call.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"docker inspect -f"*devbox-postgres*) cat "$PG_CMD_FILE" 2>/dev/null || true ;;
  *"docker inspect devbox-postgres"*) exit 0 ;;
  *DEVBOX_PG_MAX_CONNECTIONS*) printf '' ;;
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
run_with_cmd() {
  printf '%s' "$1" >"$TMP/pg_cmd"
  : >"$TMP/ssh.log"
  out="$(env PATH="$TMP/bin:$PATH" SSH_LOG="$TMP/ssh.log" PG_CMD_FILE="$TMP/pg_cmd" \
    bash "$REPO/server/install.sh" --pg-max-connections 300 box 2>/dev/null)"
}

# The probe has to actually be sent, or every assertion below passes vacuously
# against an empty answer.
run_with_cmd "[postgres]"
assert_ok "install.sh asks the host for devbox-postgres's command line" \
  grep -q "docker inspect -f" "$TMP/ssh.log"

# ── a container carrying none of them ────────────────────────────────────────
assert_ok "a container whose command line carries none of the four is reported" \
  contains "does not carry these on its command line" "$out"
for setting in "max_connections=300" "fsync=off" "synchronous_commit=off" "full_page_writes=off"; do
  assert_ok "and the report names $setting, so an operator knows what is at risk" \
    contains "$setting" "$out"
done
assert_ok "and it names the repair" \
  contains "docker rm -f devbox-postgres" "$out"
assert_ok "and says the data volume survives that repair, or nobody would run it" \
  contains "devbox-pgdata volume is not touched" "$out"

# ── a container already carrying all four ────────────────────────────────────
#
# The whole value of the report is that it stops. A warning that also fires on a
# correct host is a warning an operator learns to scroll past.
run_with_cmd "[postgres -c max_connections=300 -c fsync=off -c synchronous_commit=off -c full_page_writes=off]"
assert_fail "a container that already carries all four is not reported" \
  contains "does not carry these on its command line" "$out"

# ── drift: the right settings, the wrong cap ─────────────────────────────────
run_with_cmd "[postgres -c max_connections=100 -c fsync=off -c synchronous_commit=off -c full_page_writes=off]"
assert_ok "a command line carrying the WRONG cap is reported rather than accepted" \
  contains "does not carry these on its command line" "$out"
assert_ok "and the report names the cap this run resolved, not the one on the container" \
  contains "max_connections=300" "$out"
assert_fail "and it does not name the three that are already correct" \
  contains "list: fsync=off" "$out"

# ── one setting missing ──────────────────────────────────────────────────────
run_with_cmd "[postgres -c max_connections=300 -c fsync=off -c synchronous_commit=off]"
assert_ok "a command line missing only full_page_writes is still reported" \
  contains "full_page_writes=off" "$out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
