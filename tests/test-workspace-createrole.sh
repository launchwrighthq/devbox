#!/bin/bash
# The workspace role's CREATEROLE, and gc dropping the roles a workspace made.
#
# A project's integration tests run CREATE ROLE, and died on a devbox with
# `permission denied to create role`. ensure-workspace now gives the workspace
# role CREATEROLE. Roles are cluster-wide, so a role a test made outlives every
# database gc drops, and gc must drop it with the workspace: only the roles this
# workspace's role made, before that role, and nothing for a workspace that
# made none.
#
# Hermetic by default: docker is a stub first on PATH that logs each call's argv,
# and the SQL any psql reads on stdin. The runner is a copy with its absolute
# host paths moved into one mktemp -d, on tests/test-workspace-memory.sh's rule.
#
# The last block runs the same verbs against a real Postgres 16, because "made
# by this workspace" rests on what Postgres 16 writes to pg_auth_members, and a
# stub can only repeat what this file assumes. It runs only with
# DEVBOX_TEST_REAL_POSTGRES=1 and the image already on this machine, on
# tests/test-watchdog.sh's rule. The suite pulls nothing.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
PG_CTR=""
REAL_DOCKER="$(command -v docker 2>/dev/null)" || REAL_DOCKER=""
trap '[ -z "$PG_CTR" ] || "$REAL_DOCKER" rm -f "$PG_CTR" >/dev/null 2>&1
      rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ the fixture ═════════════════════════════════════════════════════════════
FAKE="$TMP/fake"
ETC="$TMP/etc"
STATE="$TMP/state"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$ETC/devbox" "$STATE" "$TMP/pw"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox#$ETC/devbox#g" \
    -e "s#/run/devbox-pool#$STATE/pool#g" \
    -e "s#/run/devbox-locks#$STATE/locks#g" \
    -e "s#/run/devbox-dsn#$STATE/dsn#g" \
    -e "s#/run/devbox-env#$STATE/env#g" \
    -e "s#/run/devbox-rescue-continue#$STATE/rescue-continue#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the runner copy takes no real lock" grep -q "/run/devbox-locks" "$RUNNER"
printf 'DEVBOX_FEATURES="node"\n' >"$ETC/devbox/config"

# The fake docker. Every call's argv is one line of $DOCKER_LOG, and the SQL a
# psql reads on stdin follows it, each line prefixed `sql: `. The answers:
#   FAKE_PW_RC       the exit of `exec ws-* test -f .devbox-pgpassword`, unless
#                    FAKE_REAL_PG is set: then a file under $TMP/pw decides
#   FAKE_TX_RC       the exit of the role transaction (the script that takes
#                    pg_advisory_xact_lock), which then prints FAKE_TX_ERR
#   FAKE_DB_RC       the exit of the database script (the one that sets
#                    devbox_create_db), which then prints FAKE_DB_ERR
#   FAKE_MADE        the roles the made-roles query prints, space-separated
#   FAKE_DBS         the databases the owned-databases query prints
#   FAKE_SHDEP       the databases the pg_shdepend query prints
#   FAKE_PS          the workspaces `ps -a` lists, one per line
#   FAKE_NEW         no workspace container exists, so `run -d` creates one
#                    and prints its id, or fails with FAKE_RUN_RC
# An existing workspace answers 0 to `stat -c %u /etc/passwd`, so ensure-workspace
# keeps it.
# With FAKE_REAL_PG set, every psql in devbox-postgres goes to that container
# through the real docker, and only the workspace containers stay fake.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
nul() { local w; for w in $1; do printf '%s\0' "$w"; done; }
if [ -n "${FAKE_REAL_PG-}" ]; then
  case "$*" in
    "exec -i devbox-postgres "*) shift 3; exec "$REAL_DOCKER" exec -i "$FAKE_REAL_PG" "$@" ;;
    "exec devbox-postgres "*) shift 2; exec "$REAL_DOCKER" exec "$FAKE_REAL_PG" "$@" ;;
    "exec "*" test -f /home/dev/.devbox-pgpassword") test -f "$FAKE_PW_DIR/$2"; exit ;;
    "exec -i "*" bash -c "*) cat >"$FAKE_PW_DIR/$3"; exit 0 ;;
    "exec "*" cat /home/dev/.devbox-pgpassword") cat "$FAKE_PW_DIR/$2"; exit ;;
  esac
fi
case "$*" in
  "exec -i devbox-postgres psql"*)
    sql="$(cat)"
    printf '%s\n' "$sql" | sed 's/^/sql: /' >>"$DOCKER_LOG"
    case "$sql" in
      *pg_advisory_xact_lock*)
        # What psql 16 prints for this script: the SELECT's result, then the
        # NOTICE of a GRANT the role already holds.
        printf ' pg_advisory_xact_lock \n-----------------------\n \n(1 row)\n\n'
        printf 'NOTICE:  role "ws_x" has already been granted membership in role "pg_signal_backend" by role "devbox"\n' >&2
        [ -z "${FAKE_TX_RC-}" ] || { printf 'ERROR:  %s\n' "${FAKE_TX_ERR-}" >&2; exit "$FAKE_TX_RC"; } ;;
      *devbox_create_db*) [ -z "${FAKE_DB_RC-}" ] || { printf 'ERROR:  %s\n' "${FAKE_DB_ERR-}" >&2; exit "$FAKE_DB_RC"; } ;;
    esac
    exit 0 ;;
  *"select r.rolname from made"*) nul "${FAKE_MADE-}"; exit 0 ;;
  *"select datname from pg_database where datdba"*) nul "${FAKE_DBS-}"; exit 0 ;;
  *"from pg_shdepend"*) nul "${FAKE_SHDEP-}"; exit 0 ;;
  "exec "*" test -f /home/dev/.devbox-pgpassword") exit "${FAKE_PW_RC:-0}" ;;
  "exec "*" cat /home/dev/.devbox-pgpassword") printf 'pw\n'; exit 0 ;;
  "exec "*" stat -c %u /etc/passwd") printf '0\n'; exit 0 ;;
  "exec -i "*) cat >/dev/null; exit 0 ;;
  "ps -a"*) printf '%s' "${FAKE_PS-}"; exit 0 ;;
  "volume inspect "*) exit 1 ;;
  "inspect ws-"*) [ -z "${FAKE_NEW-}" ] || exit 1; exit 0 ;;
  "run -d "*)
    if [ -n "${FAKE_RUN_RC-}" ]; then
      echo "docker: Error response from daemon: fixture refusal." >&2
      exit "$FAKE_RUN_RC"
    fi
    printf '%064d\n' 0 | tr 0 c
    exit 0 ;;
  "inspect -f "*) exit 0 ;;
  "inspect "*) exit 0 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
export DOCKER_LOG="$TMP/docker.log" FAKE_PW_DIR="$TMP/pw" REAL_DOCKER

MACHINE_ID="0123456789abcdef0123456789abcdef"
SLUG="laptop-crole-main-a1b2c3"
IDENT="$(devbox_pg_ident "$SLUG")"
run_out=""; run_err=""; run_rc=0
run_runner() {
  : >"$DOCKER_LOG"
  run_out="$(env PATH="$TMP/bin:$PATH" bash "$RUNNER" "$@" 2>"$TMP/run.err")"
  run_rc=$?
  run_err="$(cat "$TMP/run.err")"
  return 0
}
logged() { grep -qxF -- "$1" "$DOCKER_LOG"; }
# The line number of the first log line holding $1, or 0.
line_of() { grep -nF -- "$1" "$DOCKER_LOG" | head -1 | cut -d: -f1 | grep . || echo 0; }

# ── ensure-workspace prints only its own lines (gate fixes 4.0.1, D6) ────────
#
# MEASURED: a gate's terminal showed the new container's id, then psql's
# `pg_advisory_xact_lock` table with `(1 row)`, and a role NOTICE, between the
# client's own lines. None of it is a line of devbox. The stub prints what
# docker and psql print, and the verb keeps it unless the call fails.
CONTAINER_ID="$(printf '%064d' 0 | tr 0 c)"
FAKE_NEW=1 FAKE_PW_RC=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "D6: ensure-workspace creates a new workspace against the noisy stub"
assert_ok "D6: the container was created" grep -q "^run -d --name ws-$SLUG " "$DOCKER_LOG"
for noise in "$CONTAINER_ID" pg_advisory_xact_lock "(1 row)" "NOTICE:"; do
  assert_fail "D6: '$noise' reaches neither stdout nor stderr" contains "$noise" "$run_out$run_err"
done
assert_eq "postgresql+psycopg" "${run_out%%://*}" "D6: stdout is the DSN alone"
FAKE_NEW=1 FAKE_RUN_RC=125 FAKE_PW_RC=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "125" "$run_rc" "D6: a docker run that fails stops the verb with docker's own status"
assert_ok "D6: and its cause still reaches stderr" contains "docker: Error response from daemon: fixture refusal" "$run_err"
FAKE_TX_RC=3 FAKE_TX_ERR="fixture role failure" FAKE_PW_RC=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_ok "D6: a role transaction that fails still prints psql's error" contains "ERROR:  fixture role failure" "$run_err"
assert_ok "D6: and with it what psql printed before the error" contains "NOTICE:" "$run_err"

# ── ensure-workspace: a new role ─────────────────────────────────────────────
#
# A security review on 2026-11-12 found a race: the two refusals, the
# `select 1 from pg_roles` that chose between CREATE ROLE and ALTER ROLE, and
# the statements after it were separate psql calls, so another workspace could
# create ws_<B> between the checks and the choice. The decision and the action
# are one transaction now, and these lines pin its shape.
FAKE_PW_RC=1 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace creates a workspace role"
begin_at="$(line_of "sql: BEGIN;")"; commit_at="$(line_of "sql: COMMIT;")"
assert_eq "1 1" "$(grep -cx "sql: BEGIN;" "$DOCKER_LOG") $(grep -cx "sql: COMMIT;" "$DOCKER_LOG")" \
  "the role statements run in exactly one transaction"
assert_ok "  sent on stdin to a psql that stops at the first error" \
  test "$(sed -n "$((begin_at - 1))p" "$DOCKER_LOG")" = "exec -i devbox-postgres psql -U devbox -d devbox -v ON_ERROR_STOP=1 -q -f -"
# The line number of the first log line holding $1 inside that transaction, or 0.
in_tx() { local n; n="$(line_of "$1")"; if [ "$n" -gt "$begin_at" ] && [ "$n" -lt "$commit_at" ]; then echo "$n"; else echo 0; fi; }
lock_at="$(in_tx "sql: SELECT pg_advisory_xact_lock(hashtext('devbox-role ' || '$IDENT'));")"
exists_at="$(in_tx "SELECT oid INTO rid FROM pg_roles WHERE rolname = '$IDENT';")"
holders_at="$(in_tx "WHERE a.roleid = rid AND a.admin_option AND NOT m.rolsuper;")"
registry_at="$(in_tx "IF NOT EXISTS (SELECT 1 FROM public.devbox_roles g WHERE g.rolname = '$IDENT') THEN")"
create_at="$(in_tx "CREATE ROLE \"$IDENT\" LOGIN CREATEDB CREATEROLE PASSWORD '")"
insert_at="$(in_tx "INSERT INTO public.devbox_roles (rolname, source) VALUES ('$IDENT', 'created') ON CONFLICT (rolname) DO NOTHING;")"
alter_at="$(in_tx "ALTER ROLE \"$IDENT\" WITH CREATEROLE PASSWORD '")"
grant_at="$(in_tx "GRANT pg_signal_backend TO \"$IDENT\";")"
selfgrant_at="$(in_tx "  ALTER ROLE \"$IDENT\" SET createrole_self_grant = 'set, inherit';")"
assert_ok "  the advisory lock on the role's name comes first" test "$lock_at" -gt 0 -a "$lock_at" -lt "$exists_at"
assert_ok "  the existence check precedes the CREATE ROLE" test "$exists_at" -gt 0 -a "$exists_at" -lt "$create_at"
assert_ok "  an existing role is refused unless no non-superuser holds ADMIN OPTION on it" \
  test "$holders_at" -gt "$exists_at" -a "$holders_at" -lt "$alter_at"
assert_ok "  and unless the registry lists it, before the ALTER ROLE" \
  test "$registry_at" -gt "$holders_at" -a "$registry_at" -lt "$alter_at"
assert_ok "  the CREATE ROLE carries CREATEROLE beside LOGIN and CREATEDB" test "$create_at" -gt 0
assert_ok "  and is registered in the same transaction" test "$insert_at" -gt "$create_at"
assert_ok "  a CREATE ROLE that loses a race aborts the transaction with a clear message" \
  grep -q "EXCEPTION WHEN duplicate_object OR unique_violation THEN" "$DOCKER_LOG"
assert_ok "  pg_signal_backend is granted inside it" test "$grant_at" -gt "$insert_at"
assert_ok "  createrole_self_grant is set inside it, after the IF, so on both paths" \
  test "$selfgrant_at" -gt "$alter_at" -a "$selfgrant_at" -lt "$grant_at"
assert_ok "  once" \
  test "$(grep -c "createrole_self_grant" "$DOCKER_LOG")" = 1
assert_fail "  and no role statement travels as a -c argument" \
  grep -qiE "psql -U devbox -d devbox -c (alter|grant|create) " "$DOCKER_LOG"
assert_fail "the password crosses on stdin only, never in an argv" \
  grep -q "PASSWORD" <(grep -v '^sql: ' "$DOCKER_LOG")
assert_ok "the registry is made ready first, seeded only by the run that creates it" \
  test "$(line_of "sql: SELECT pg_advisory_lock(hashtext('devbox_roles'));")" -lt "$begin_at"
db_reg_at="$(line_of "JOIN public.devbox_roles g ON g.rolname = r.rolname WHERE r.rolname = '$IDENT'")"
db_create_at="$(line_of "sql: CREATE DATABASE \"$IDENT\" OWNER \"$IDENT\";")"
db_owner_at="$(line_of "SELECT pg_get_userbyid(d.datdba) INTO owner FROM pg_database d WHERE d.datname = '$IDENT';")"
assert_ok "the database script follows the commit" test "$db_reg_at" -gt "$commit_at"
assert_ok "  re-checks the registry before CREATE DATABASE" test "$db_reg_at" -lt "$db_create_at"
assert_ok "  creates the database only when no database has the name" \
  test "$(sed -n "$((db_create_at - 1))p" "$DOCKER_LOG")" = 'sql: \if :devbox_create_db'
assert_ok "  and refuses unless the role owns the database of that name" test "$db_owner_at" -gt "$db_create_at"
assert_ok "the password file is written last" \
  test "$(line_of "exec -i ws-$SLUG bash -c")" -gt "$db_owner_at"

# ── ensure-workspace: a role that exists ─────────────────────────────────────
#
# A role created before this change keeps its password file, so the CREATE ROLE
# block never runs for it again. The ALTER on every call is what gives it
# CREATEROLE.
FAKE_PW_RC=0 run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "0" "$run_rc" "ensure-workspace converges a workspace whose role exists and is registered"
assert_ok "with ALTER ROLE ... CREATEROLE, and no new password" grep -qx "sql:     ALTER ROLE \"$IDENT\" WITH CREATEROLE;" "$DOCKER_LOG"
assert_ok "  and with createrole_self_grant" grep -qx "sql:   ALTER ROLE \"$IDENT\" SET createrole_self_grant = 'set, inherit';" "$DOCKER_LOG"
assert_fail "and creates no role" grep -q "CREATE ROLE" "$DOCKER_LOG"
assert_ok "  a missing role is refused, naming the password file to remove" \
  grep -q "RAISE EXCEPTION 'role % does not exist, though the password file of its workspace does" "$DOCKER_LOG"
assert_fail "  and the password file is left as it is" grep -q "exec -i ws-$SLUG bash -c" "$DOCKER_LOG"
assert_eq "1" "$(printf '%s\n' "$run_out" | wc -l | tr -d ' ')" \
  "stdout still carries one line, which devbox-verify reads as the DSN, so the ALTER's tag went to stderr"

# ── ensure-workspace: the role transaction refuses ───────────────────────────
#
# Postgres decides now, so the stub answers as the transaction does: psql
# prints the RAISE and exits 3. The real cases are in the last block.
FAKE_TX_RC=3 FAKE_TX_ERR="role $IDENT exists and ws_squatter_abc123 holds ADMIN OPTION on it" FAKE_PW_RC=1 \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "1" "$run_rc" "ensure-workspace stops when the role transaction refuses"
assert_ok "  passing on Postgres's reason" contains "ws_squatter_abc123 holds ADMIN OPTION" "$run_err"
assert_ok "  and saying nothing changed" contains "the transaction that makes $IDENT this workspace's role rolled back, so nothing was changed" "$run_err"
assert_fail "  sends no database script" grep -q "devbox_create_db" "$DOCKER_LOG"
assert_fail "  writes no password file" grep -q "exec -i ws-$SLUG bash -c" "$DOCKER_LOG"
assert_fail "  and prints no DSN" test -n "$run_out"
assert_ok "the script names the holders of ADMIN OPTION and the fix" \
  grep -qF "holds ADMIN OPTION on it, so another workspace created it: refusing to adopt it as this workspace''s role. An operator checks it and runs DROP ROLE \"%\" by hand." "$DOCKER_LOG"
assert_ok "  and a role the registry does not list" \
  grep -qF "exists, and devbox-runner did not create it: public.devbox_roles in the devbox database does not list it." "$DOCKER_LOG"

# ── ensure-workspace: the database script refuses ────────────────────────────
FAKE_DB_RC=3 FAKE_DB_ERR="database $IDENT exists and ws_squatter_abc123 owns it" FAKE_PW_RC=1 \
  run_runner ensure-workspace "$SLUG" "$MACHINE_ID"
assert_eq "1" "$run_rc" "ensure-workspace stops when the database is not the workspace's"
assert_ok "  naming the owner" contains "ws_squatter_abc123 owns it" "$run_err"
assert_ok "  and the database" contains "database $IDENT is not this workspace's database" "$run_err"
assert_fail "  and writes no password file" grep -q "exec -i ws-$SLUG bash -c" "$DOCKER_LOG"

# ── gc: a workspace that made roles ──────────────────────────────────────────
GONE="laptop-crole-gone-d4e5f6"
KEEP="laptop-crole-keep-a7b8c9"
GONE_IDENT="$(devbox_pg_ident "$GONE")"
KEEP_IDENT="$(devbox_pg_ident "$KEEP")"
FAKE_PS="ws-$GONE"$'\n'"ws-$KEEP"$'\n' FAKE_MADE="app_user readonly" FAKE_DBS="$GONE_IDENT app_db" \
  FAKE_SHDEP="devbox $KEEP_IDENT" run_runner gc "$MACHINE_ID" "$KEEP"
assert_eq "0" "$run_rc" "gc completes for a workspace that made two roles"
made_query="$(grep -F "select r.rolname from made" "$DOCKER_LOG" | head -1)"
assert_ok "the made roles are the ones the workspace role holds ADMIN OPTION on" \
  contains "where w.rolname = '$GONE_IDENT' and a.admin_option and a.grantor = 10" "$made_query"
assert_ok "  through the implicit grant at creation, recursively" contains "with recursive made(oid)" "$made_query"
assert_ok "  and never the workspace role itself" contains "r.rolname <> '$GONE_IDENT'" "$made_query"
assert_ok "the databases a made role owns are dropped with the workspace's own" \
  contains "datdba in (select oid from made)" "$(grep -F "select datname from pg_database where datdba" "$DOCKER_LOG")"
assert_ok "  app_db among them" logged "exec devbox-postgres psql -U devbox -d devbox -c drop database if exists \"app_db\""
alter_at="$(grep -nxF "exec devbox-postgres psql -U devbox -d devbox -c alter database \"app_db\" is_template false" "$DOCKER_LOG" | head -1 | cut -d: -f1)"
drop_at="$(grep -nxF "exec devbox-postgres psql -U devbox -d devbox -c drop database if exists \"app_db\"" "$DOCKER_LOG" | head -1 | cut -d: -f1)"
assert_ok "  after its template flag is cleared, which a template database needs before a drop" \
  test -n "$alter_at" -a -n "$drop_at" -a "${alter_at:-0}" -lt "${drop_at:-0}"
assert_ok "DROP OWNED runs in each database pg_shdepend names" \
  logged "exec devbox-postgres psql -U devbox -d dbname='$KEEP_IDENT' -c drop owned by \"$GONE_IDENT\", \"app_user\", \"readonly\""
assert_ok "  and in the admin database for a shared dependency" \
  logged "exec devbox-postgres psql -U devbox -d dbname='devbox' -c drop owned by \"$GONE_IDENT\", \"app_user\", \"readonly\""
assert_ok "the made roles are dropped in one statement" \
  logged "exec devbox-postgres psql -U devbox -d devbox -c drop role if exists \"app_user\",\"readonly\""
made_at="$(line_of "drop role if exists \"app_user\"")"
owner_at="$(line_of "drop role if exists \"$GONE_IDENT\"")"
assert_ok "  before the workspace role is dropped" test "$made_at" -gt 0 -a "$made_at" -lt "$owner_at"
assert_ok "  after the last DROP OWNED" test "$(grep -nF "drop owned by" "$DOCKER_LOG" | tail -1 | cut -d: -f1)" -lt "$made_at"
assert_fail "and nothing is asked about the workspace it keeps" grep -q "$KEEP_IDENT'" <(grep -v "dbname=" "$DOCKER_LOG")

# ── gc: a workspace that made none ───────────────────────────────────────────
FAKE_PS="ws-$GONE"$'\n'"ws-$KEEP"$'\n' FAKE_DBS="$GONE_IDENT" FAKE_SHDEP="devbox" run_runner gc "$MACHINE_ID" "$KEEP"
assert_eq "0" "$run_rc" "gc completes for a workspace that made no role"
assert_eq "1" "$(grep -c "drop role" "$DOCKER_LOG")" "  and drops exactly one role"
assert_ok "  the workspace role, and its registry entry in the same transaction" \
  logged "exec devbox-postgres psql -U devbox -d devbox -c drop role if exists \"$GONE_IDENT\"; delete from public.devbox_roles where rolname = '$GONE_IDENT'"
assert_ok "  with the registry made ready before it" \
  test "$(line_of "sql: SELECT pg_advisory_lock")" -lt "$(line_of "drop role if exists")"
assert_fail "  with no DROP OWNED" grep -q "drop owned" "$DOCKER_LOG"
assert_fail "  and no pg_shdepend query" grep -q "pg_shdepend" "$DOCKER_LOG"

# A dry run leaves the host as it found it, the registry included.
FAKE_PS="ws-$GONE"$'\n'"ws-$KEEP"$'\n' run_runner gc --dry-run "$MACHINE_ID" "$KEEP"
assert_eq "0" "$run_rc" "gc --dry-run completes"
assert_fail "  and sends no SQL, so it creates no registry" grep -q "^sql: " "$DOCKER_LOG"

# ═══ against a real Postgres 16 ══════════════════════════════════════════════
PG_IMAGE="${DEVBOX_TEST_PG_IMAGE:-postgres:16-alpine}"
pg_skip=""
if [ "${DEVBOX_TEST_REAL_POSTGRES:-0}" != 1 ]; then
  pg_skip="set DEVBOX_TEST_REAL_POSTGRES=1 to run it"
elif [ -z "$REAL_DOCKER" ]; then
  pg_skip="no docker on PATH"
elif ! "$REAL_DOCKER" image inspect "$PG_IMAGE" >/dev/null 2>&1; then
  pg_skip="$PG_IMAGE is not on this machine, and the suite pulls nothing"
fi

# One SQL text on stdin, as role $1, in database $2. Errors are part of the answer.
pg_as() { "$REAL_DOCKER" exec -i "$PG_CTR" psql -U "$1" -d "$2" -tAq -f - 2>&1; }
pg_one() { printf '%s\n' "$1" | pg_as devbox devbox; }
role_exists() { [ "$(pg_one "select count(*) from pg_roles where rolname = '$1';")" = 1 ]; }
db_exists() { [ "$(pg_one "select count(*) from pg_database where datname = '$1';")" = 1 ]; }
# The source the registry records for role $1, or nothing.
registered() { pg_one "select source from public.devbox_roles where rolname = '$1';"; }

if [ -n "$pg_skip" ]; then
  printf '  skip the role statements against a real Postgres 16: %s\n' "$pg_skip"
else
  PG_CTR="devbox-croletest-$$"
  # trust, so no password reaches this argv or the container's environment.
  "$REAL_DOCKER" run -d --rm --name "$PG_CTR" -e POSTGRES_USER=devbox -e POSTGRES_DB=devbox \
    -e POSTGRES_HOST_AUTH_METHOD=trust "$PG_IMAGE" >/dev/null
  pg_up=1
  # The entrypoint runs a temporary server for initdb first, so pg_isready
  # alone can answer for a server about to stop.
  for _ in $(seq 120); do
    "$REAL_DOCKER" logs "$PG_CTR" 2>&1 | grep -q 'init process complete' \
      && "$REAL_DOCKER" exec "$PG_CTR" pg_isready -U devbox -q && { pg_up=0; break; }
    sleep 0.5
  done
  assert_eq "0" "$pg_up" "a real $PG_IMAGE starts"
  export FAKE_REAL_PG="$PG_CTR"

  A="laptop-crole-a-a1a1a1"; B="laptop-crole-b-b2b2b2"; C="laptop-crole-c-c3c3c3"; D="laptop-crole-d-d4d4d4"
  WA="$(devbox_pg_ident "$A")"; WB="$(devbox_pg_ident "$B")"; WC="$(devbox_pg_ident "$C")"; WD="$(devbox_pg_ident "$D")"
  OLD="laptop-crole-old-e5e5e5"; SQ="laptop-crole-sq-f6f6f6"; LATE="laptop-crole-late-a7a7a7"
  WOLD="$(devbox_pg_ident "$OLD")"; WSQ="$(devbox_pg_ident "$SQ")"; WLATE="$(devbox_pg_ident "$LATE")"

  # The cluster as the registry finds it on a host that ran the release before
  # it: a workspace role the admin role created, and a ws_ name that workspace
  # took with its CREATEROLE.
  pg_one "create role \"$WOLD\" login createrole;" >/dev/null
  out="$(printf 'create role "%s";\n' "$WSQ" | pg_as "$WOLD" devbox)"
  assert_fail "a workspace role takes a ws_ name before the registry exists" contains "ERROR" "$out"
  assert_fail "there is no registry before the first ensure-workspace" \
    test "$(pg_one "select to_regclass('public.devbox_roles') is not null;")" = t

  for s in "$A" "$B" "$C"; do
    run_runner ensure-workspace "$s" "$MACHINE_ID"
    assert_eq "0" "$run_rc" "ensure-workspace makes the role of ws-$s"
  done
  assert_eq "t" "$(pg_one "select rolcreaterole from pg_roles where rolname = '$WA';")" "  and the role holds CREATEROLE"

  # The registry, which the first of those runs created and seeded.
  assert_eq "created" "$(registered "$WA")" "ensure-workspace registers the role it creates"
  assert_eq "seeded" "$(registered "$WOLD")" "the seed lists a workspace role no other role holds ADMIN OPTION on"
  assert_eq "" "$(registered "$WSQ")" "  and leaves out a ws_ role another workspace holds ADMIN OPTION on"
  assert_eq "$(printf '%s\n' "$WA" "$WB" "$WC" "$WOLD" | LC_ALL=C sort)" \
    "$(pg_one "select rolname from public.devbox_roles;" | LC_ALL=C sort)" \
    "  and lists nothing else, the admin role included"
  for stmt in "select * from public.devbox_roles" \
              "insert into public.devbox_roles (rolname, source) values ('x', 'created')" \
              "delete from public.devbox_roles"; do
    out="$(printf '%s;\n' "$stmt" | pg_as "$WA" devbox)"
    assert_ok "a workspace role is refused on the registry: $stmt" contains "permission denied" "$out"
  done

  run_runner ensure-workspace "$OLD" "$MACHINE_ID"
  assert_eq "0" "$run_rc" "ensure-workspace adopts a seeded role"
  assert_ok "  writes its password file" test -s "$TMP/pw/ws-$OLD"
  assert_eq "f" "$(pg_one "select rolpassword is null from pg_authid where rolname = '$WOLD';")" \
    "  and sets the password the role was created without"
  # A registered role whose password file is gone: the same adoption, with a
  # new password in the same transaction as the checks.
  pw_before="$(pg_one "select rolpassword from pg_authid where rolname = '$WA';")"
  rm -f "$TMP/pw/ws-$A"
  run_runner ensure-workspace "$A" "$MACHINE_ID"
  assert_eq "0" "$run_rc" "ensure-workspace adopts a registered role whose password file is gone"
  assert_ok "  writes a new password file" test -s "$TMP/pw/ws-$A"
  assert_fail "  and gives the role a new password" \
    test "$pw_before" = "$(pg_one "select rolpassword from pg_authid where rolname = '$WA';")"
  # A role the admin role creates by hand after the seed holds no ADMIN OPTION
  # from anyone, so only the registry can refuse it. The seed ran once.
  pg_one "create role \"$WLATE\" login;" >/dev/null
  run_runner ensure-workspace "$LATE" "$MACHINE_ID"
  assert_eq "1" "$run_rc" "ensure-workspace refuses a ws_ role that it did not create, made after the seed"
  assert_ok "  naming it" contains "role $WLATE exists, and devbox-runner did not create it" "$run_err"
  assert_eq "f" "$(pg_one "select rolcreatedb from pg_roles where rolname = '$WLATE';")" "  and leaves that role as it found it"
  assert_eq "" "$(registered "$WLATE")" "  and unregistered"
  run_runner ensure-workspace "$SQ" "$MACHINE_ID"
  assert_eq "1" "$run_rc" "ensure-workspace refuses the ws_ role a workspace took"

  # An existing role without CREATEROLE, as every role was before this change,
  # with its password file already written.
  pg_one "alter role \"$WC\" nocreaterole;" >/dev/null
  run_runner ensure-workspace "$C" "$MACHINE_ID"
  assert_eq "t" "$(pg_one "select rolcreaterole from pg_roles where rolname = '$WC';")" \
    "ensure-workspace gives CREATEROLE to a role that existed without it"

  # Workspace A runs a suite that makes roles: one it creates, one owned by a
  # role it created, and a grandchild that role creates. It shares one of them
  # with B, ADMIN OPTION included. B makes a role of its own, which A grants a
  # privilege in A's database.
  out="$(pg_as "$WA" "$WA" <<SQL
create role app_a login createrole createdb;
create role app_a2;
grant app_a to "$WA" with set true;
set role app_a;
create database app_a_db;
create role grand_a;
reset role;
create table t_a (i int);
grant app_a2 to "$WB" with admin option;
SQL
)"
  assert_fail "a workspace role runs CREATE ROLE, CREATE DATABASE and GRANT for the roles it made" contains "ERROR" "$out"
  out="$(pg_as "$WB" "$WB" <<SQL
create role app_b;
SQL
)"
  assert_fail "a second workspace makes a role of its own" contains "ERROR" "$out"
  out="$(printf 'grant select on t_a to app_b;\n' | pg_as "$WA" "$WA")"
  assert_fail "A grants B's role a privilege in A's database" contains "ERROR" "$out"

  # The boundary, as workspace A.
  for stmt in "alter role \"$WB\" password 'x'" "drop role \"$WB\"" "alter role devbox password 'x'" \
              "drop role devbox" "create role su_a superuser" "create role rep_a replication" \
              "alter role \"$WA\" superuser" "grant \"$WB\" to \"$WA\"" "grant \"$WA\" to app_a" \
              "grant pg_read_server_files to app_a" "grant pg_execute_server_program to app_a" \
              "grant pg_read_all_data to app_a" "grant pg_write_server_files to \"$WA\""; do
    out="$(printf '%s;\n' "$stmt" | pg_as "$WA" "$WA")"
    assert_ok "a workspace role is refused: $stmt" contains "permission denied" "$out"
  done

  # createrole_self_grant. A project's tests create a role, then run SET LOCAL
  # ROLE and DROP OWNED BY on it, and failed with `permission denied to set
  # role` and `permission denied to drop objects`, because Postgres 16 gives
  # the creator ADMIN OPTION only. Here A creates a role and does both with no
  # GRANT of its own. WOLD was adopted, not created, and carries it too.
  for r in "$WA" "$WOLD"; do
    assert_eq "createrole_self_grant=set, inherit" \
      "$(pg_one "select array_to_string(s.setconfig, ' ') from pg_db_role_setting s join pg_roles r on r.oid = s.setrole where r.rolname = '$r' and s.setdatabase = 0;")" \
      "ensure-workspace sets createrole_self_grant on $r"
  done
  out="$(pg_as "$WA" "$WA" <<SQL
create role self_a;
create schema s_self authorization self_a;
begin;
set local role self_a;
create table s_self.t_self (i int);
commit;
drop owned by self_a;
drop role self_a;
SQL
)"
  assert_fail "a workspace role runs SET LOCAL ROLE and DROP OWNED BY on a role it made" contains "ERROR" "$out"
  assert_eq "0" "$(printf "select count(*) from pg_namespace where nspname = 's_self';\n" | pg_as devbox "$WA")" \
    "  and the schema that role owned is gone"
  # The grant reaches only the roles A creates, and opens no predefined role.
  for stmt in "set role \"$WB\"" "set role devbox" "set role pg_read_all_data" \
              "grant pg_read_all_data to \"$WA\""; do
    out="$(printf '%s;\n' "$stmt" | pg_as "$WA" "$WA")"
    assert_ok "a workspace role with createrole_self_grant is still refused: $stmt" contains "permission denied" "$out"
  done

  # C takes the role name D will need before D exists.
  pg_as "$WC" "$WC" <<<"create role \"$WD\" login;" >/dev/null
  run_runner ensure-workspace "$D" "$MACHINE_ID"
  assert_eq "1" "$run_rc" "ensure-workspace refuses a role another workspace made under its name"
  assert_ok "  naming that workspace's role" contains "$WC holds ADMIN OPTION" "$run_err"
  assert_eq "f" "$(pg_one "select rolcreatedb from pg_roles where rolname = '$WD';")" "  and leaves that role as it found it"

  # The race the review of 2026-11-12 found. C creates the role E will need
  # while E's ensure-workspace runs: C's transaction holds the new row
  # uncommitted, E's existence check cannot see it, and E's CREATE ROLE waits
  # on the unique index until C commits. E's transaction must then abort and
  # leave the role as C made it.
  E="laptop-crole-e-e5e5e5"; WE="$(devbox_pg_ident "$E")"
  printf 'begin;\ncreate role "%s" login;\nselect pg_sleep(6);\ncommit;\n' "$WE" | pg_as "$WC" devbox >"$TMP/race.out" &
  race_pid=$!
  race_held=1
  for _ in $(seq 100); do
    [ "$(pg_one "select count(*) from pg_stat_activity where usename = '$WC' and query like '%pg_sleep%' and state = 'active';")" = 1 ] \
      && { race_held=0; break; }
    sleep 0.1
  done
  assert_eq "0" "$race_held" "a workspace holds an uncommitted CREATE ROLE under another workspace's name"
  run_runner ensure-workspace "$E" "$MACHINE_ID"
  wait "$race_pid"
  assert_fail "  the workspace's own transaction commits" contains "ERROR" "$(cat "$TMP/race.out")"
  assert_eq "1" "$run_rc" "ensure-workspace fails closed when another workspace creates its role at the same moment"
  assert_ok "  naming the race" contains "role $WE was created by another session while devbox-runner was creating it" "$run_err"
  assert_ok "  and the fix" contains "runs DROP ROLE \"$WE\" by hand" "$run_err"
  assert_ok "  and that nothing changed" contains "rolled back, so nothing was changed" "$run_err"
  assert_eq "f" "$(pg_one "select rolcreatedb or rolcreaterole or rolpassword is not null from pg_authid where rolname = '$WE';")" \
    "  the role is left as the other workspace made it"
  assert_eq "" "$(registered "$WE")" "  unregistered"
  assert_fail "  with no database" db_exists "$WE"
  assert_fail "  and no password file" test -e "$TMP/pw/ws-$E"
  run_runner ensure-workspace "$E" "$MACHINE_ID"
  assert_ok "  and the next run refuses it by its ADMIN OPTION holder" contains "$WC holds ADMIN OPTION" "$run_err"
  pg_one "drop role \"$WE\";" >/dev/null

  # A database another workspace made under a workspace's name. C holds
  # CREATEDB, so it can make ws_<F> before F exists. The check that preceded
  # this one skipped CREATE DATABASE when the name existed and gave F a DSN
  # into C's database.
  F="laptop-crole-f-f6f6f6"; WF="$(devbox_pg_ident "$F")"
  out="$(printf 'create database "%s";\n' "$WF" | pg_as "$WC" devbox)"
  assert_fail "a workspace takes a database name another workspace will need" contains "ERROR" "$out"
  run_runner ensure-workspace "$F" "$MACHINE_ID"
  assert_eq "1" "$run_rc" "ensure-workspace refuses a database another workspace owns"
  assert_ok "  naming the owner" contains "database $WF exists and $WC owns it" "$run_err"
  assert_eq "$WC" "$(pg_one "select pg_get_userbyid(datdba) from pg_database where datname = '$WF';")" \
    "  and leaves the database as it found it"
  assert_fail "  and writes no password file" test -e "$TMP/pw/ws-$F"
  pg_one "drop database \"$WF\";" >/dev/null
  run_runner ensure-workspace "$F" "$MACHINE_ID"
  assert_eq "0" "$run_rc" "  once an operator drops it, the next run converges"
  assert_eq "$WF" "$(pg_one "select pg_get_userbyid(datdba) from pg_database where datname = '$WF';")" \
    "  with the database owned by the workspace role"
  pg_one "drop database \"$WF\"; drop role \"$WF\"; delete from public.devbox_roles where rolname = '$WF';" >/dev/null

  # B goes first. B holds ADMIN OPTION on app_a2, but A made it.
  FAKE_PS="ws-$A"$'\n'"ws-$B"$'\n'"ws-$C"$'\n' run_runner gc "$MACHINE_ID" "$A" "$C"
  assert_eq "0" "$run_rc" "gc removes workspace B"
  assert_eq "" "$run_err" "  and no statement failed"
  assert_fail "  its role is gone" role_exists "$WB"
  assert_eq "" "$(registered "$WB")" "  and so is its registry entry"
  assert_fail "  the role it made is gone, though it held a privilege in A's database" role_exists app_b
  assert_ok "  a role A made and shared with B is kept" role_exists app_a2
  assert_ok "  A's table is kept" test "$(printf 'select count(*) from t_a;\n' | pg_as devbox "$WA")" = 0
  assert_ok "  C's role and the role C made are kept" role_exists "$WD"

  FAKE_PS="ws-$A"$'\n'"ws-$C"$'\n' run_runner gc "$MACHINE_ID" "$C"
  assert_eq "0" "$run_rc" "gc removes workspace A"
  assert_eq "" "$run_err" "  and no statement failed"
  for r in "$WA" app_a app_a2 grand_a; do
    assert_fail "  role $r is gone" role_exists "$r"
  done
  assert_eq "" "$(registered "$WA")" "  its registry entry is gone"
  assert_eq "created" "$(registered "$WC")" "  and C's entry is kept"
  assert_fail "  the database its role's role owned is gone" db_exists app_a_db
  assert_fail "  its own database is gone" db_exists "$WA"
  assert_ok "  C is untouched" role_exists "$WC"
  assert_ok "  and so is the role C made" role_exists "$WD"
  assert_eq "$(printf '%s\n' devbox "$WC" "$WD" "$WOLD" "$WSQ" "$WLATE" | LC_ALL=C sort)" \
    "$(pg_one "select rolname from pg_roles where rolname !~ '^pg_';" | LC_ALL=C sort)" \
    "  no other role is left in the cluster"

  "$REAL_DOCKER" rm -f "$PG_CTR" >/dev/null 2>&1
  PG_CTR=""
fi

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
