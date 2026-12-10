#!/bin/bash
# `devbox-runner watchdog`, the service that replaced the reconcile timer.
#
# The timer left five gaps. A finding only turned a unit red: it was red on
# almost every pass for days, and nobody was told. A leaked transaction blocked
# a gate for good, three times in one day. A gate in a busy loop had no
# wall-clock limit: test processes spun for hours, up to two days. A host-wide
# fault failed every gate one at a time. Every rule acted
# up to 15 minutes late.
#
# This file drives the host half: the health line and every state it can say,
# the probe and the client reading that exact line, lock waits, alerts and their
# rate limit, the systemd pings, reconcile on every second pass, and the install
# that swaps the reconcile units for the watchdog. tests/test-pool-run-stop.sh
# drives the two gate rules against real processes, and the client's exit 10 is
# driven here against a fake host.
#
# Hermetic. A fake docker, psql, df, curl and systemd-notify sit first on PATH
# and record every call. The runner is a copy whose host paths point into one
# mktemp -d, and each redirection is asserted.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
# shellcheck source=client/libexec/devbox-targets
source "$REPO/client/libexec/devbox-targets"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
# HOLDER is the stand-in gate of the slow reconcile case below. PG_CTR is the
# container of the opt-in real Postgres case, and PG_PIDS its psql clients.
HOLDER=""
PG_CTR=""
PG_PIDS=()
REAL_DOCKER="$(command -v docker 2>/dev/null)" || REAL_DOCKER=""
trap '[ -z "$HOLDER" ] || kill "$HOLDER" 2>/dev/null
      [ "${#PG_PIDS[@]}" -eq 0 ] || kill "${PG_PIDS[@]}" 2>/dev/null
      [ -z "$PG_CTR" ] || "$REAL_DOCKER" rm -f "$PG_CTR" >/dev/null 2>&1
      rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ═══ the fixture ═════════════════════════════════════════════════════════════
FAKE="$TMP/fake"
ETC="$TMP/etc"
POOL="$TMP/pool"
WD="$TMP/wd"
STATE="$TMP/state"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$ETC/devbox" "$POOL/grants" "$POOL/meta" "$WD" "$STATE"
cp "$LIB" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox#$ETC/devbox#g" \
    -e "s#/run/devbox-pool#$POOL#g" \
    -e "s#/run/devbox-locks#$STATE/locks#g" \
    -e "s#/run/devbox-dsn#$STATE/dsn#g" \
    -e "s#/run/devbox-env#$STATE/env#g" \
    -e "s#/run/devbox-broker-health#$STATE/broker-health#g" \
    -e "s#/run/devbox-rescue-continue#$STATE/rescue-continue#g" \
    -e "s#/run/devbox-vhost-idle#$STATE/vhost-idle#g" \
    -e "s#/proc/meminfo#$STATE/meminfo#g" \
    -e "s#/sys/fs/cgroup#$STATE/cgroup#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the runner copy reads no path under this laptop's /run" \
  grep -qE '/run/devbox-(pool|locks|dsn|env|broker)' "$RUNNER"
assert_ok "it reads the fixture broker state, which is the last broker-check result" \
  grep -q "$STATE/broker-health" "$RUNNER"
assert_ok "it reads the fixture MemAvailable" grep -q "$STATE/meminfo" "$RUNNER"
assert_ok "it reads the fixture alert URL" grep -q "$ETC/devbox/alert-url" "$RUNNER"

LOGS="$TMP/logs"
mkdir -p "$LOGS"
export LOGS
# docker: `info` and pg_isready answer FAKE_DOCKER_RC and FAKE_PG_RC, and psql
# keeps its argv and the SQL it read on stdin, then answers FAKE_LOCK_ROWS.
# `inspect` answers FAKE_INSPECT_ID, a container id, only when it is set.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOGS/docker"
# With FAKE_REAL_PG set, the psql that reads SQL on stdin goes to that real
# container, through the real docker at REAL_DOCKER. Every other call stays fake.
if [ -n "${FAKE_REAL_PG-}" ] && [ "${1-} ${2-} ${3-} ${4-}" = "exec -i devbox-postgres psql" ]; then
  shift 3
  exec "$REAL_DOCKER" exec -i "$FAKE_REAL_PG" "$@"
fi
case "${1-}" in
  info) exit "${FAKE_DOCKER_RC:-0}" ;;
  # The first `ps` after FAKE_PS_HANG names a file that exists is a docker CLI
  # that ignores TERM and never returns. It records its pid and its sleep's.
  ps)
    if [ -n "${FAKE_PS_HANG-}" ] && rm "$FAKE_PS_HANG" 2>/dev/null; then
      trap '' TERM
      printf '%s\n' "$$" >"$LOGS/hung.pids"
      sleep 120 </dev/null >/dev/null 2>&1 &
      printf '%s\n' "$!" >>"$LOGS/hung.pids"
      wait "$!"
    fi
    exit 0 ;;
  inspect) [ -n "${FAKE_INSPECT_ID-}" ] || exit 1; printf '%s\n' "$FAKE_INSPECT_ID"; exit 0 ;;
  exec)
    case " $* " in
      *" pg_isready "*) exit "${FAKE_PG_RC:-0}" ;;
      *" psql "*)
        printf '%s\n' "$*" >>"$LOGS/psql.argv"
        cat >>"$LOGS/psql.sql"
        [ -z "${FAKE_LOCK_ROWS-}" ] || printf '%s\n' "$FAKE_LOCK_ROWS"
        exit "${FAKE_PSQL_RC:-0}" ;;
    esac
    exit 0 ;;
esac
exit 0
STUB
cat >"$TMP/bin/df" <<'STUB'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 1000000 500000 500000 %s%% /\n' "${FAKE_DF_PCT:-40}"
STUB
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
{ printf 'ARGV %s\n' "$*"; printf 'STDIN %s\n' "$(cat)"; } >>"$LOGS/curl"
exit "${FAKE_CURL_RC:-0}"
STUB
# It also records the health line at each call, in $LOGS/notify.health, so a
# case can read the epoch every pass wrote.
cat >"$TMP/bin/systemd-notify" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOGS/notify"
printf '%s %s\n' "$*" "$(cat "$WD_HEALTH" 2>/dev/null)" >>"$LOGS/notify.health"
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/df" "$TMP/bin/curl" "$TMP/bin/systemd-notify"

# $1 MemAvailable, $2 SwapTotal and $3 SwapFree, all in kB. A host with no swap
# answers 0 for both swap lines, as the kernel writes them.
meminfo() {
  printf 'MemTotal: 67108864 kB\nMemAvailable: %s kB\nSwapTotal: %s kB\nSwapFree: %s kB\n' \
    "$1" "${2:-0}" "${3:-0}" >"$STATE/meminfo"
}
meminfo 34000000

WD_ENV=()
OUT=""; RC=0
watchdog() {  # $1 passes; WD_ENV adds settings
  : >"$LOGS/docker"; : >"$LOGS/notify"; : >"$LOGS/notify.health"; : >"$LOGS/psql.sql"; : >"$LOGS/psql.argv"
  RC=0
  OUT="$(env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_WATCHDOG_DIR="$WD" \
    DEVBOX_WATCHDOG_INTERVAL_SECONDS=1 DEVBOX_WATCHDOG_PASSES="${1:-1}" LOGS="$LOGS" WD_HEALTH="$WD/health" \
    ${WD_ENV[@]+"${WD_ENV[@]}"} bash "$RUNNER" watchdog 2>&1 </dev/null)" || RC=$?
}
health() { cat "$WD/health" 2>/dev/null; }
# The line without its epoch, which every case below compares.
health_rest() { health | cut -d' ' -f2-; }

# ═══ health ══════════════════════════════════════════════════════════════════
watchdog 1
assert_eq "0" "$RC" "one pass of a healthy host exits 0 when asked for one pass"
assert_eq "ok" "$(health_rest)" "a healthy host writes '<epoch> ok' and no reason"
epoch="$(health | cut -d' ' -f1)"
assert_ok "and the epoch is now" test "$epoch" -ge "$(( $(date +%s) - 10 ))"
assert_eq "" "$(find "$WD" -maxdepth 1 -name '.health*')" "the line is written by rename, so no temporary file is left"

WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_eq "down docker not answering" "$(health_rest)" "docker that does not answer is down"
WD_ENV=(FAKE_PG_RC=2); watchdog 1
assert_eq "down postgres not answering" "$(health_rest)" "pg_isready in devbox-postgres that fails is down"
assert_ok "and pg_isready ran inside devbox-postgres" grep -q 'exec devbox-postgres pg_isready' "$LOGS/docker"

# The disk limit sits ABOVE the rescue trigger. MEASURED: degraded AT the
# trigger, a host refused every gate while gc-rescue was already freeing its
# disk, up to about 9 minutes per crossing.
WD_ENV=(FAKE_DF_PCT=93); watchdog 1
assert_eq "ok" "$(health_rest)" "a root filesystem past DEVBOX_RESCUE_TRIGGER_PCT (92) and under the disk limit (95) is ok"
WD_ENV=(FAKE_DF_PCT=94); watchdog 1
assert_eq "ok" "$(health_rest)" "  and one point under the limit is ok"
WD_ENV=(FAKE_DF_PCT=95); watchdog 1
assert_eq "degraded disk 95%" "$(health_rest)" "a root filesystem at DEVBOX_HEALTH_DISK_MAX_PCT (95) is degraded"
WD_ENV=(FAKE_DF_PCT=99); watchdog 1
assert_eq "degraded disk 99%" "$(health_rest)" "  and one over it is degraded"
assert_fail "  and a limit above the trigger logs nothing about it" contains "ignoring DEVBOX_HEALTH_DISK_MAX_PCT" "$OUT"
WD_ENV=(FAKE_DF_PCT=86 DEVBOX_RESCUE_TRIGGER_PCT=85 DEVBOX_HEALTH_DISK_MAX_PCT=90); watchdog 1
assert_eq "ok" "$(health_rest)" "the limit is settable: 86% with an 85 trigger and a 90 limit is ok"
WD_ENV=(FAKE_DF_PCT=90 DEVBOX_RESCUE_TRIGGER_PCT=85 DEVBOX_HEALTH_DISK_MAX_PCT=90); watchdog 1
assert_eq "degraded disk 90%" "$(health_rest)" "  and 90% is degraded"
printf 'DEVBOX_RESCUE_TRIGGER_PCT=85\nDEVBOX_HEALTH_DISK_MAX_PCT=88\n' >"$ETC/devbox/config"
WD_ENV=(FAKE_DF_PCT=88); watchdog 1
rm -f "$ETC/devbox/config"
assert_eq "degraded disk 88%" "$(health_rest)" "and both are the ones /etc/devbox/config records"
WD_ENV=(FAKE_DF_PCT=95 DEVBOX_RESCUE_TRIGGER_PCT=101); watchdog 1
assert_eq "2" "$RC" "a trigger outside 50 to 99 is refused before the first pass"
for bad in 0 101 095 half; do
  WD_ENV=("DEVBOX_HEALTH_DISK_MAX_PCT=$bad"); watchdog 1
  assert_eq "2" "$RC" "the watchdog refuses DEVBOX_HEALTH_DISK_MAX_PCT=$bad before it starts"
  assert_ok "  and names it" contains "refusing '$bad' as DEVBOX_HEALTH_DISK_MAX_PCT" "$OUT"
done
# A well-formed limit at or below the trigger, as a hand edit records one. Used,
# it brings back the refusals above; refused, it stops the service and every
# client skips the host. The watchdog degrades at 100% instead, and says so.
printf 'DEVBOX_RESCUE_TRIGGER_PCT=85\nDEVBOX_HEALTH_DISK_MAX_PCT=80\n' >"$ETC/devbox/config"
WD_ENV=(FAKE_DF_PCT=90); watchdog 1
assert_eq "0" "$RC" "a recorded limit below the trigger does not stop the watchdog"
assert_eq "ok" "$(health_rest)" "  and the host is not degraded at the trigger or the bad limit"
assert_ok "  and the journal names both values and the limit in use" \
  contains "ignoring DEVBOX_HEALTH_DISK_MAX_PCT=80: it is at or below DEVBOX_RESCUE_TRIGGER_PCT=85" "$OUT"
assert_ok "  at 100%" contains "degrading at 100% (a full disk) instead" "$OUT"
WD_ENV=(FAKE_DF_PCT=99); watchdog 1
assert_eq "ok" "$(health_rest)" "  99% is still ok"
WD_ENV=(FAKE_DF_PCT=100); watchdog 1
assert_eq "degraded disk 100%" "$(health_rest)" "  and a full disk is degraded"
printf 'DEVBOX_RESCUE_TRIGGER_PCT=96\n' >"$ETC/devbox/config"
WD_ENV=(FAKE_DF_PCT=96); watchdog 1
assert_eq "ok" "$(health_rest)" "a trigger past the 95 default takes the same path: 96% is ok"
assert_ok "  and the journal says why" \
  contains "ignoring DEVBOX_HEALTH_DISK_MAX_PCT=95: it is at or below DEVBOX_RESCUE_TRIGGER_PCT=96" "$OUT"
printf 'DEVBOX_RESCUE_TRIGGER_PCT=85\nDEVBOX_HEALTH_DISK_MAX_PCT=85\n' >"$ETC/devbox/config"
WD_ENV=(FAKE_DF_PCT=85); watchdog 1
rm -f "$ETC/devbox/config"
assert_eq "ok" "$(health_rest)" "a limit EQUAL to the trigger is ignored the same way"
WD_ENV=()

meminfo 524288
WD_ENV=(); watchdog 1
assert_eq "degraded memory 512M available" "$(health_rest)" "MemAvailable under DEVBOX_HEALTH_MEM_MIN (1g) is degraded"
WD_ENV=(DEVBOX_HEALTH_MEM_MIN=256m); watchdog 1
assert_eq "ok" "$(health_rest)" "and the floor is settable"
meminfo 34000000

printf '3 0\n' >"$STATE/broker-health"
WD_ENV=(); watchdog 1
assert_eq "degraded broker failing, 3 check(s) in a row" "$(health_rest)" \
  "a broker-check that failed its last passes is degraded"
printf '0 %s\n' "$(( $(date +%s) - 60 ))" >"$STATE/broker-health"
watchdog 1
assert_ok "a broker restarted a minute ago is degraded, because it is restarting" \
  contains "degraded broker restarted" "$(health_rest)"
printf '0 0\n' >"$STATE/broker-health"
watchdog 1
assert_eq "ok" "$(health_rest)" "a broker whose last check passed is ok"
rm -f "$STATE/broker-health"

WD_ENV=(FAKE_PG_RC=2 FAKE_DF_PCT=97); watchdog 1
assert_eq "down postgres not answering, disk 97%" "$(health_rest)" \
  "down wins over degraded, and the reason names every fault"

mv "$POOL" "$POOL.dir"; : >"$POOL"
WD_ENV=(); watchdog 1
rm -f "$POOL"; mv "$POOL.dir" "$POOL"
assert_eq "down pool state unreadable" "$(health_rest)" "a pool state that cannot be listed is down: every acquire would exit 2"
mv "$POOL" "$POOL.dir"
watchdog 1
mv "$POOL.dir" "$POOL"
assert_eq "ok" "$(health_rest)" "and a pool directory a reboot has not made yet is not a fault"

# ── the probe and the client read this exact line ────────────────────────────
#
# gate-root hands the first line of the health file to devbox_probe_line, and
# the client reads the probe line with devbox_probe_parse and devbox_select. The
# line the watchdog wrote is fed through all three, so a format that drifted on
# either side fails here.
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"
probe_fact() {  # $1 seconds after the health epoch
  local line now
  now=$(( $(health | cut -d' ' -f1) + $1 ))
  line="$(devbox_probe_line "$DEVBOX_PROTOCOL_VERSION $FP" "now 0 1 0/20 0/4 0" "$(health)" "$now")"
  printf 'lan1 probe %s\n' "$line"
}
SELECT_TARGETS=(lan1); SELECT_AFFINITY=""; SELECT_RENT=()
SELECT_ACTION=fail; SELECT_LIB="$LIB"; SELECT_MIN=1
watchdog 1
devbox_probe_parse "$(probe_fact 5 | cut -d' ' -f3-)"
assert_eq "ok 5" "$PROBE_HEALTH $PROBE_HEALTH_AGE" "the probe reads the watchdog's ok line, and its age"
assert_eq "pick lan1 2 now 0 0/20 0/4 0" "$(probe_fact 5 | devbox_select | tail -n1)" \
  "and the client sends a gate to a host whose line is fresh"
out="$(probe_fact 91 | devbox_select)"
assert_ok "a line 91 seconds old means the watchdog is not running, and the client skips the host" \
  contains "skip lan1 unhealthy skipped: its health record is 91s old, so its watchdog is not running" "$out"
WD_ENV=(FAKE_DF_PCT=95); watchdog 1
devbox_probe_parse "$(probe_fact 3 | cut -d' ' -f3-)"
assert_eq "degraded|disk 95%" "$PROBE_HEALTH|$PROBE_REASON" "the probe carries a degraded line's reason"
assert_ok "and the skip line names it" \
  contains "skip lan1 unhealthy skipped: degraded (disk 95%)" "$(probe_fact 3 | devbox_select)"
WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_ok "a down host is skipped with its reason" \
  contains "skipped: down (docker not answering)" "$(probe_fact 3 | devbox_select)"
WD_ENV=()

# ═══ lock waits ══════════════════════════════════════════════════════════════
#
# The decision is one SQL statement, so these cases read the statement the fake
# psql received and assert each condition that keeps the terminate narrow: the
# victim is a backend pg_blocking_pids names for a backend waiting on a lock past
# the limit, idle in a transaction past the same limit, in the same database.
watchdog 1
sql="$(cat "$LOGS/psql.sql")"
argv="$(cat "$LOGS/psql.argv")"
assert_ok "the lock-wait SQL reaches psql on stdin" contains "pg_terminate_backend" "$sql"
assert_fail "and never in an argv" contains "pg_terminate_backend" "$argv"
assert_ok "psql reads it with -f -, in devbox-postgres" contains "-i devbox-postgres psql -U devbox -d devbox -v ON_ERROR_STOP=1 -tA -F | -f -" "$argv"
assert_ok "the victim is a backend another backend is blocked by" \
  contains "unnest(pg_blocking_pids(w.pid))" "$sql"
assert_ok "and the blocked backend waits on a lock" contains "w.wait_event_type = 'Lock'" "$sql"
assert_ok "for longer than DEVBOX_LOCK_WAIT_KILL_SECONDS (300), from the lock's own wait start" \
  contains "l.waitstart < now() - make_interval(secs => 300)" "$sql"
assert_ok "the blocker is idle in a transaction" contains "b.state like 'idle in transaction%'" "$sql"
assert_ok "for longer than the same limit" contains "b.state_change < now() - make_interval(secs => 300)" "$sql"
assert_ok "in the same database as the backend it blocks" contains "b.datname = w.datname" "$sql"
assert_ok "the blocked backend logs in as a workspace role, which devbox_pg_ident names ws_<slug>" \
  contains "w.usename like 'ws\\_%'" "$sql"
assert_eq "ws_" "$(devbox_pg_ident demo-ab12cd3 | cut -c1-3)" "  and devbox_pg_ident does name every workspace role that way"
assert_ok "the blocker logs in as that same role, so an operator's transaction in the admin database is never ended" \
  contains "b.usename = w.usename" "$sql"
assert_eq "1" "$(grep -o 'pg_terminate_backend' <<<"$sql" | wc -l | tr -d ' ')" \
  "and the statement terminates nothing else"
assert_ok "the one terminate reads only the blockers found that way" \
  contains "pg_terminate_backend(pid)
         from victims" "$sql"
assert_fail "a pass that finds no blocker reports no termination" contains "terminated backend" "$OUT"
WD_ENV=(FAKE_LOCK_ROWS='4242|ws_proj_ab12cd3|ws_proj_ab12cd3|412|t'); watchdog 1
assert_ok "a terminated blocker is named in the journal with its role, its database and its idle time" \
  contains "watchdog: terminated backend 4242 (role ws_proj_ab12cd3) on database ws_proj_ab12cd3: idle in a transaction for 412s" "$OUT"
WD_ENV=(DEVBOX_LOCK_WAIT_KILL_SECONDS=120); watchdog 1
assert_ok "the limit is settable" contains "make_interval(secs => 120)" "$(cat "$LOGS/psql.sql")"
WD_ENV=(FAKE_PSQL_RC=2); watchdog 1
assert_ok "a Postgres that cannot be asked is said, not taken for no blocker" \
  contains "could not ask devbox-postgres about lock waits" "$OUT"
WD_ENV=()

# ── the statement against a real Postgres 16 (opt-in) ────────────────────────
#
# The cases above read the statement as text, and a stub psql cannot say what
# Postgres does with it. This case runs one pass against a real server: a ws_x
# session holds a lock in an idle transaction, a second ws_x session waits on
# it, and the pass must end the first. A blocker under the devbox role, and one
# under another ws_ role, must survive the same pass. It starts a container, so
# it runs only with DEVBOX_TEST_REAL_POSTGRES=1 and with the image already on
# this machine. The suite pulls nothing.
PG_IMAGE="${DEVBOX_TEST_PG_IMAGE:-postgres:16-alpine}"
pg_skip=""
if [ "${DEVBOX_TEST_REAL_POSTGRES:-0}" != 1 ]; then
  pg_skip="set DEVBOX_TEST_REAL_POSTGRES=1 to run it"
elif [ -z "$REAL_DOCKER" ]; then
  pg_skip="no docker on PATH"
elif ! "$REAL_DOCKER" image inspect "$PG_IMAGE" >/dev/null 2>&1; then
  pg_skip="$PG_IMAGE is not on this machine, and the suite pulls nothing"
fi

# One SQL text on stdin, as the superuser, in the database the sessions use.
pg_admin() { "$REAL_DOCKER" exec -i "$PG_CTR" psql -U devbox -d wsx -tAq -v ON_ERROR_STOP=1 -f - 2>&1; }
# Polls a query that answers t, for at most $2 seconds.
pg_wait() {
  local i
  for ((i = 0; i < $2 * 5; i++)); do
    [ "$(printf '%s\n' "$1" | pg_admin)" = t ] && return 0
    sleep 0.2
  done
  return 1
}
# A psql session that stays open: it reads a FIFO this shell holds open, so
# the backend sits where its SQL left it until pg_end_sessions.
PG_FDS=()
pg_session() {  # $1 role, $2 application name, $3 SQL
  local fifo="$TMP/pg.$2" fd
  rm -f "$fifo"
  mkfifo "$fifo" || return 1
  "$REAL_DOCKER" exec -i -e PGAPPNAME="$2" "$PG_CTR" psql -U "$1" -d wsx -q <"$fifo" >"$TMP/pg.$2.out" 2>&1 &
  PG_PIDS+=("$!")
  exec {fd}>"$fifo"
  PG_FDS+=("$fd")
  printf '%s\n' "$3" >&"$fd"
}
pg_end_sessions() {
  local fd p
  printf '%s\n' "select pg_terminate_backend(pid) from pg_stat_activity where application_name like 'wd\_%';" | pg_admin >/dev/null
  for fd in ${PG_FDS[@]+"${PG_FDS[@]}"}; do exec {fd}>&-; done
  for p in ${PG_PIDS[@]+"${PG_PIDS[@]}"}; do wait "$p" 2>/dev/null; done
  PG_FDS=(); PG_PIDS=()
}
# A blocker under role $1 and a waiter under role $2, then one pass with both
# limits at 1 second. BLOCKER is the blocker's backend pid.
BLOCKER=""
pg_scene() {
  BLOCKER=""
  pg_session "$1" wd_blocker "begin; lock table t in access exclusive mode;" || return 1
  pg_wait "select count(*) = 1 from pg_stat_activity where application_name = 'wd_blocker' and state = 'idle in transaction';" 20 || return 1
  BLOCKER="$(printf '%s\n' "select pid from pg_stat_activity where application_name = 'wd_blocker';" | pg_admin)"
  pg_session "$2" wd_waiter "select count(*) from t;" || return 1
  pg_wait "select count(*) = 1 from pg_stat_activity where application_name = 'wd_waiter' and wait_event_type = 'Lock';" 20 || return 1
  # Both ages must pass the 1-second limit: the wait's and the idle transaction's.
  sleep 2
  WD_ENV=(FAKE_REAL_PG="$PG_CTR" REAL_DOCKER="$REAL_DOCKER" DEVBOX_LOCK_WAIT_KILL_SECONDS=1)
  watchdog 1
  WD_ENV=()
}
blocker_alive() { [ "$(printf '%s\n' "select count(*) = 1 from pg_stat_activity where pid = $BLOCKER;" | pg_admin)" = t ]; }

if [ -n "$pg_skip" ]; then
  printf '  skip the lock-wait statement against a real Postgres 16: %s\n' "$pg_skip"
else
  PG_CTR="devbox-wdtest-$$"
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
  "$REAL_DOCKER" exec -i "$PG_CTR" psql -U devbox -d devbox -v ON_ERROR_STOP=1 -q -f - >/dev/null 2>&1 <<'SQL'
create role ws_x login;
create role ws_y login;
create database wsx;
\c wsx
create table t (i int);
grant all on t to ws_x, ws_y;
SQL
  assert_eq "t" "$(printf '%s\n' "select count(*) = 2 from pg_roles where rolname in ('ws_x', 'ws_y');" | pg_admin)" \
    "  with two workspace roles and a table they share"

  pg_scene ws_x ws_x
  assert_ok "a ws_x session holds a lock in an idle transaction" test -n "$BLOCKER"
  assert_ok "one pass ends that blocker of a ws_x backend that waited past the limit" \
    pg_wait "select count(*) = 0 from pg_stat_activity where pid = ${BLOCKER:-0};" 10
  assert_ok "  and names it in the journal" contains "watchdog: terminated backend $BLOCKER (role ws_x) on database wsx" "$OUT"
  assert_ok "the waiter then gets its lock and goes on" \
    pg_wait "select count(*) = 0 from pg_stat_activity where application_name = 'wd_waiter' and wait_event_type = 'Lock';" 10
  pg_end_sessions

  pg_scene devbox ws_x
  assert_ok "a blocker under the devbox role holds the lock a ws_x backend waits on" test -n "$BLOCKER"
  assert_ok "  and the pass leaves it alone" blocker_alive
  assert_fail "  and ends nothing" contains "terminated backend" "$OUT"
  pg_end_sessions

  pg_scene ws_y ws_x
  assert_ok "a blocker under another workspace role, ws_y, holds the lock a ws_x backend waits on" test -n "$BLOCKER"
  assert_ok "  and the pass leaves it alone" blocker_alive
  assert_fail "  and ends nothing" contains "terminated backend" "$OUT"
  pg_end_sessions

  "$REAL_DOCKER" rm -f "$PG_CTR" >/dev/null 2>&1
  PG_CTR=""
fi

# ═══ swap ════════════════════════════════════════════════════════════════════
#
# Every host gets swap since protocol 3, so a memory peak pages and slows a gate
# where it once killed a worker. A host that keeps paging is one whose headroom
# is too low for its gates, and clients stop sending it new gates.
meminfo 34000000 1000000 400000
WD_ENV=(); watchdog 1
assert_eq "degraded swap 60%" "$(health_rest)" \
  "swap 60% in use, past DEVBOX_HEALTH_SWAP_MAX_PCT (50), is degraded"
meminfo 34000000 1000000 600000
watchdog 1
assert_eq "ok" "$(health_rest)" "swap 40% in use is ok"
WD_ENV=(DEVBOX_HEALTH_SWAP_MAX_PCT=70); meminfo 34000000 1000000 400000; watchdog 1
assert_eq "ok" "$(health_rest)" "and the percentage is settable"
WD_ENV=(); meminfo 34000000 0 0; watchdog 1
assert_eq "ok" "$(health_rest)" "a host with no swap is not degraded by it"
printf 'MemTotal: 67108864 kB\nMemAvailable: 34000000 kB\n' >"$STATE/meminfo"
watchdog 1
assert_eq "degraded swap unreadable" "$(health_rest)" "a meminfo with no swap lines is a reading that failed, never ok"
meminfo 34000000
for bad in 0 101 050 half; do
  WD_ENV=("DEVBOX_HEALTH_SWAP_MAX_PCT=$bad"); watchdog 1
  assert_eq "2" "$RC" "the watchdog refuses DEVBOX_HEALTH_SWAP_MAX_PCT=$bad before it starts"
  assert_ok "  and names it" contains "DEVBOX_HEALTH_SWAP_MAX_PCT" "$OUT"
done
WD_ENV=()

# ═══ the gate's clock starts at go ═══════════════════════════════════════════
#
# D10 of docs/specs/2026-11-13-late-binding-queue-design.md. A run holds its
# grant through its sync and its setup, and the client writes `go` when the gate
# starts, which the pool records as `go <epoch>` in meta/<pid>. The wall clock
# and the stall rule count from that line, and a grant with no such line is one
# whose gate has not started, so neither rule judges it. The stop itself is
# driven against real processes in tests/test-pool-run-stop.sh; here the
# watchdog's call to `devbox-pool stop` is recorded by a stub.
cat >"$TMP/bin/devbox-pool" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOGS/pool"
STUB
chmod +x "$TMP/bin/devbox-pool"
GO_ID="$(printf 'd%.0s' $(seq 64))"
mkdir -p "$STATE/cgroup/system.slice/docker-$GO_ID.scope"
printf 'usage_usec 1000\n' >"$STATE/cgroup/system.slice/docker-$GO_ID.scope/cpu.stat"
bash -c 'sleep 300; :' _ ws-prep </dev/null >/dev/null 2>&1 &
HOLDER=$!
g_st="$(sed 's/.*) //' "/proc/$HOLDER/stat" | awk '{print $20}')"
printf '4\n' >"$POOL/grants/$HOLDER"
# The holder has lived 3 seconds by the first pass, and the watchdog never
# counts past a holder's own lifetime. A limit of 2 seconds is past it.
sleep 3
g_now="$(date +%s)"
grant_meta() { printf '%s %s ws-prep\nmax-seconds 2\ncontainer ws-prep\n' "$g_st" "$((g_now - 100))" >"$POOL/meta/$HOLDER"; }
grant_meta
: >"$LOGS/pool"
WD_ENV=(FAKE_INSPECT_ID="$GO_ID"); watchdog 1
assert_eq "" "$(cat "$LOGS/pool")" \
  "a grant 100 seconds old with no go line is not stopped: its gate has not started"
assert_fail "and the stall rule keeps no CPU sample for it" test -e "$WD/cpu/$HOLDER.$g_st"
grant_meta; printf 'go %s\n' "$g_now" >>"$POOL/meta/$HOLDER"
watchdog 1
assert_eq "" "$(cat "$LOGS/pool")" \
  "a grant 100 seconds old whose go came now is inside its 2-second limit: the limit counts from go"
assert_ok "and the stall rule samples it from go on" test -e "$WD/cpu/$HOLDER.$g_st"
grant_meta; printf 'go %s\n' "$((g_now - 50))" >>"$POOL/meta/$HOLDER"
watchdog 1
assert_ok "a gate 3 seconds past its go, with a 2-second limit, is stopped" \
  grep -qE "^stop $HOLDER $g_st it ran [0-9]+s, past its DEVBOX_GATE_MAX_SECONDS of 2s$" "$LOGS/pool"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null; HOLDER=""
rm -f "$POOL/grants"/* "$POOL/meta"/* "$WD/cpu"/* "$TMP/bin/devbox-pool"
WD_ENV=()

# ═══ the loop: pings, and reconcile on every second pass ════════════════════
watchdog 2
assert_eq "" "$(cat "$LOGS/notify")" "with no NOTIFY_SOCKET there is nobody to ping, so nothing is sent"
WD_ENV=(NOTIFY_SOCKET="$TMP/notify.sock"); watchdog 2
assert_eq "$(printf 'READY=1\nWATCHDOG=1\nWATCHDOG=1')" "$(cat "$LOGS/notify")" \
  "READY=1 after the first pass, then WATCHDOG=1 after each pass"
WD_ENV=(); watchdog 4
assert_eq "2" "$(grep -c "^ps -a --filter name=^ws-" "$LOGS/docker")" \
  "reconcile runs on every second pass: twice in four"
assert_ok "with the timer's three flags" \
  contains "reconcile: --kill-orphans, so work with no grant" "$OUT"
# The quotes hold source text to find in the runner, never an expansion.
# shellcheck disable=SC2016
assert_ok "and every docker call of a pass, reconcile's included, carries the pass's limit" \
  grep -qF 'docker() { timeout -k 5 "$WATCHDOG_CALL_SECONDS" docker "$@"; }' "$RUNNER"

# ── a slow reconcile does not hold the loop ──────────────────────────────────
#
# Inline, reconcile held the pass for as long as it slept: DEVBOX_IDLE_SAMPLE_SECONDS
# for each grant past the cap, DEVBOX_KILL_GRACE_SECONDS for each orphan. Six
# gates past their first hour put 60 seconds between two health lines, and a
# client reads a line older than 90 seconds as a host whose watchdog is not
# running. One stuck grant here makes reconcile sample for 6 seconds while the
# loop runs a pass a second. Inline, two pings would be 6 seconds apart.
FAKE_ID="$(printf 'c%.0s' $(seq 64))"
mkdir -p "$STATE/cgroup/system.slice/docker-$FAKE_ID.scope"
printf 'usage_usec 1000\n' >"$STATE/cgroup/system.slice/docker-$FAKE_ID.scope/cpu.stat"
bash -c 'sleep 300; :' _ ws-slow </dev/null >/dev/null 2>&1 &
HOLDER=$!
h_st="$(sed 's/.*) //' "/proc/$HOLDER/stat" | awk '{print $20}')"
printf '4\n' >"$POOL/grants/$HOLDER"
printf '%s %s slow\n' "$h_st" "$(( $(date +%s) - 100 ))" >"$POOL/meta/$HOLDER"
sleep 2
WD_ENV=(NOTIFY_SOCKET="$TMP/notify.sock" FAKE_INSPECT_ID="$FAKE_ID" DEVBOX_MAX_GRANT_SECONDS=1 DEVBOX_IDLE_SAMPLE_SECONDS=6)
watchdog 6
WD_ENV=()
assert_ok "reconcile sampled the stuck grant for 6 seconds" \
  contains "whose workspace did no work over 6s" "$OUT"
pings="$(grep '^WATCHDOG=1 ' "$LOGS/notify.health" | awk '{print $2}')"
assert_eq "6" "$(grep -c . <<<"$pings")" "every one of six passes sent its ping while reconcile slept"
# shellcheck disable=SC2016  # $1 is awk's first field, not a shell parameter
assert_ok "and every pass wrote a fresh health line: no two pings are more than 3 seconds apart" \
  awk 'NR > 1 && $1 - prev > 3 { bad = 1 } { prev = $1 } END { exit bad }' <<<"$pings"
assert_ok "so the health epoch advanced while reconcile ran" \
  test "$(tail -n1 <<<"$pings")" -ge "$(( $(head -n1 <<<"$pings") + 3 ))"
assert_eq "1" "$(grep -c "^ps -a --filter name=^ws-" "$LOGS/docker")" \
  "at most one reconcile runs at a time: pass 4 and pass 6 start none"
assert_ok "and the journal says why" \
  contains "watchdog: reconcile from pass 2 is still running, so pass 4 starts none" "$OUT"
assert_ok "the run waits for the reconcile in flight and reports its status" \
  contains "watchdog: reconcile from pass 2 ended with status 1" "$OUT"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null; HOLDER=""
rm -f "$POOL/grants"/* "$POOL/meta"/* "$WD/cpu"/*

# ── a reconcile that never ends is stopped ───────────────────────────────────
#
# At most one reconcile runs at a time, so one that never ends starts no other.
# The reconcile unit this service replaced set TimeoutStartSec=5min for that
# reason: one hung pass would silence the reconciler for the life of the box.
# Here the first `docker ps` ignores TERM and sleeps 120 seconds, past the
# 20-second `timeout` and past a 2-second DEVBOX_WATCHDOG_RECONCILE_SECONDS.
printf 'https://alerts.example/devbox-hung-topic\n' >"$ETC/devbox/alert-url"
rm -f "$WD/alert-stop" "$LOGS/hung.pids"; : >"$LOGS/curl"; : >"$STATE/ps-hang"
WD_ENV=(FAKE_PS_HANG="$STATE/ps-hang" DEVBOX_WATCHDOG_RECONCILE_SECONDS=2 DEVBOX_KILL_GRACE_SECONDS=1)
# 20 passes, not 10. MEASURED under heavy load: 10 passes ended
# before the TERM, KILL and reap lines of pass 2's reconcile, and 3 assertions
# below failed in the full suite while the file alone passed. The run stops at
# the last pass, so a short run tests the machine's load, not the watchdog.
watchdog 20
WD_ENV=()
rm -f "$ETC/devbox/alert-url" "$WD/alert-stop"
assert_fail "the hung docker ps ran" test -e "$STATE/ps-hang"
assert_ok "a reconcile past its bound is named in the journal" \
  contains "watchdog: reconcile from pass 2 has run" "$OUT"
assert_ok "  with the bound it passed" contains "past DEVBOX_WATCHDOG_RECONCILE_SECONDS (2s), so it is stopped" "$OUT"
assert_ok "an alert says so" grep -q "reconcile from pass 2 ran past 2s and was stopped" "$LOGS/curl"
assert_ok "its process tree gets TERM" \
  grep -qE '^watchdog: reconcile from pass 2: TERM to [1-9][0-9]* process\(es\)$' <<<"$OUT"
assert_ok "and what ignored TERM gets KILL after DEVBOX_KILL_GRACE_SECONDS" \
  grep -qE '^watchdog: reconcile from pass 2: KILL to [1-9][0-9]* process\(es\) still running 1s after TERM$' <<<"$OUT"
assert_ok "the stopped reconcile is reaped with its status" \
  contains "watchdog: reconcile from pass 2 ended with status 143" "$OUT"
hung=()
[ ! -r "$LOGS/hung.pids" ] || mapfile -t hung <"$LOGS/hung.pids"
assert_eq "2" "${#hung[@]}" "the hung docker recorded itself and its sleep"
for p in ${hung[@]+"${hung[@]}"}; do
  assert_fail "  and pid $p, which ignored TERM, is gone" kill -0 "$p"
done
assert_ok "a later pass starts a new reconcile" \
  test "$(grep -c "^ps -a --filter name=^ws-" "$LOGS/docker")" -ge 2

# ── settings are refused before the first pass ───────────────────────────────
for bad in DEVBOX_LOCK_WAIT_KILL_SECONDS=5m DEVBOX_GATE_STALL_SECONDS=0 DEVBOX_HEALTH_MEM_MIN=lots \
           DEVBOX_WATCHDOG_INTERVAL_SECONDS=0 DEVBOX_WATCHDOG_INTERVAL_SECONDS=61 DEVBOX_WATCHDOG_INTERVAL_SECONDS=180 \
           DEVBOX_IDLE_CPU_PCT=0 DEVBOX_WATCHDOG_RECONCILE_SECONDS=5m; do
  WD_ENV=("$bad"); watchdog 1
  assert_eq "2" "$RC" "the watchdog refuses $bad before it starts"
  assert_ok "  and names it" contains "${bad%%=*}" "$OUT"
done
# The ceiling is the client's 90-second health limit less the time of a pass.
WD_ENV=(DEVBOX_WATCHDOG_INTERVAL_SECONDS=61); watchdog 1
assert_ok "an interval over 60 is refused with the client's 90-second limit named" \
  contains "a client skips a host whose health line is older than 90 seconds" "$OUT"
WD_ENV=(DEVBOX_WATCHDOG_INTERVAL_SECONDS=60); watchdog 1
assert_eq "0" "$RC" "an interval of 60 is accepted"
WD_ENV=()
rc=0; env PATH="$TMP/bin:$PATH" bash "$RUNNER" watchdog extra >/dev/null 2>&1 || rc=$?
assert_eq "2" "$rc" "the watchdog takes no argument"

# ═══ alerts ══════════════════════════════════════════════════════════════════
URL="https://alerts.example/devbox-secret-topic"
: >"$LOGS/curl"
WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_eq "" "$(cat "$LOGS/curl")" "with no /etc/devbox/alert-url no alert is sent"

printf '%s\n' "$URL" >"$ETC/devbox/alert-url"
rm -f "$WD/alert-health"
WD_ENV=(); watchdog 1
assert_eq "" "$(cat "$LOGS/curl")" "a host that starts ok sends nothing"
WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "a health change sends one alert"
assert_ok "with curl --config -, so the URL is read from stdin" grep -q '^ARGV --config - ' "$LOGS/curl"
assert_ok "and the URL is on stdin, as a config line" grep -qF "STDIN url = \"$URL\"" "$LOGS/curl"
assert_fail "and never in curl's argv" grep -q "^ARGV.*devbox-secret-topic" "$LOGS/curl"
assert_ok "the line names the change and its reason" \
  grep -q '^ARGV.*health ok to down (docker not answering)' "$LOGS/curl"
assert_fail "and the URL appears nowhere in the watchdog's own output" contains "devbox-secret-topic" "$OUT"
watchdog 1
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "the same state on the next pass sends nothing"
WD_ENV=(); watchdog 1
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "a change back inside ten minutes is held: at most one alert per kind per 10 minutes"
read -r a_t a_state <"$WD/alert-health"
printf '%s %s\n' "$((a_t - 601))" "$a_state" >"$WD/alert-health"
watchdog 1
assert_eq "2" "$(grep -c '^ARGV' "$LOGS/curl")" "once the window is over, the state the host is in then is sent"
assert_ok "and it names the change from the last state an alert named" grep -q '^ARGV.*health down to ok' "$LOGS/curl"

# A send that fails is not recorded as sent. The channel is often unreachable at
# the moment the host degrades, and a change recorded anyway was never sent: a
# host that went down and stayed down told nobody, which is the silent-alert gap
# again.
rm -f "$WD/alert-health"; : >"$LOGS/curl"
WD_ENV=(FAKE_DOCKER_RC=1 FAKE_CURL_RC=22); watchdog 1
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "a health change tries its alert"
assert_ok "the journal says the alert did not send" contains "watchdog: the alert did not send" "$OUT"
assert_fail "and the change is not recorded as alerted" test -e "$WD/alert-health"
WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_eq "2" "$(grep -c '^ARGV' "$LOGS/curl")" "the next pass sends it again, and the channel now answers"
assert_ok "as the same change" test "$(grep '^ARGV' "$LOGS/curl" | tail -n1 | grep -c 'health ok to down (docker not answering)')" -eq 1
assert_eq "down" "$(cut -d' ' -f2 "$WD/alert-health")" "and only a sent alert is recorded"
WD_ENV=()

printf 'http://alerts.example/plain\n' >"$ETC/devbox/alert-url"
rm -f "$WD/alert-health"; : >"$LOGS/curl"
WD_ENV=(FAKE_DOCKER_RC=1); watchdog 1
assert_eq "" "$(cat "$LOGS/curl")" "a URL that is not https is not used"
assert_ok "and the journal says why" contains "does not hold an https URL" "$OUT"
printf 'https://alerts.example/a"b\n' >"$ETC/devbox/alert-url"
rm -f "$WD/alert-health"
watchdog 1
assert_eq "" "$(cat "$LOGS/curl")" "a URL with a quote, which would end the config line, is not used"
WD_ENV=()

# ── a stopped gate alerts too, at most once per 10 minutes ───────────────────
#
# The stop itself is driven against real processes in tests/test-pool-run-stop.sh.
# Here the alert functions are lifted out of the runner copy and called as the
# gate rule calls them, so the window is driven without a gate.
printf '%s\n' "$URL" >"$ETC/devbox/alert-url"
fn() { awk "/^$1\\(\\) \\{/,/^\\}/" "$RUNNER"; }
stop_alert() {
  env PATH="$TMP/bin:$PATH" LOGS="$LOGS" bash -c "
    WATCHDOG_DIR='$WD'; ALERT_URL_FILE='$ETC/devbox/alert-url'; ALERT_EVERY_SECONDS=600; WATCHDOG_CALL_SECONDS=20
    $(fn wd_log); $(fn watchdog_alert_send); $(fn watchdog_stop_alert)
    watchdog_stop_alert \"\$1\"" _ "$1"
}
assert_ok "the stop alert functions were found in the runner" test -n "$(fn watchdog_stop_alert)"
rm -f "$WD/alert-stop"; : >"$LOGS/curl"
stop_alert "stopped the gate in ws-a: it ran 3601s"
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "a stopped gate sends one alert"
assert_ok "naming the workspace and the reason" grep -q '^ARGV.*stopped the gate in ws-a: it ran 3601s' "$LOGS/curl"
stop_alert "stopped the gate in ws-b: it ran 3700s"
stop_alert "stopped the gate in ws-c: it ran 3800s"
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "two more stops inside ten minutes are held"
stop_alert ""
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "and a pass with no stop sends nothing while the window lasts"
read -r s_t s_held <"$WD/alert-stop"
assert_eq "2" "$s_held" "the held stops are counted"
printf '%s %s\n' "$((s_t - 601))" "$s_held" >"$WD/alert-stop"
stop_alert ""
assert_eq "2" "$(grep -c '^ARGV' "$LOGS/curl")" "once the window is over, the next pass sends the count of held stops"
assert_ok "and points at the journal for their reasons" \
  grep -q '^ARGV.*2 gate(s) stopped since the last alert: journalctl -u devbox-watchdog' "$LOGS/curl"
rm -f "$WD/alert-stop"; : >"$LOGS/curl"
FAKE_CURL_RC=22 stop_alert "stopped the gate in ws-d: it ran 3601s"
assert_eq "1" "$(grep -c '^ARGV' "$LOGS/curl")" "a stop alert that fails was tried once"
assert_eq "0 1" "$(cat "$WD/alert-stop")" "and its stop is held, with no epoch of a sent alert"
stop_alert ""
assert_eq "2" "$(grep -c '^ARGV' "$LOGS/curl")" "so the next pass sends it, as a count"
assert_ok "naming the stop that did not send" \
  grep -q '^ARGV.*1 gate(s) stopped since the last alert' "$LOGS/curl"
rm -f "$ETC/devbox/alert-url"

# ═══ the client: exit 10 ═════════════════════════════════════════════════════
#
# The pool exits 79 and prints the reason when the watchdog stops a run. The
# client maps that pair, and only that pair, to its own exit 10.
mkdir -p "$TMP/proj/.devbox" "$TMP/home" "$TMP/xdg"
git -C "$TMP/proj" init -q
: >"$TMP/proj/.devbox/exclude"
write_config() {
  {
    echo "DEVBOX_PROJECT=demo"
    echo "DEVBOX_WANT_TOKENS=4"
    echo "DEVBOX_MIN_TOKENS=1"
    echo "DEVBOX_SETUP=:"
    printf '%s\n' "$@"
  } >"$TMP/proj/.devbox/config.env"
  echo "verify -- true" >"$TMP/proj/.devbox/steps"
}
write_config
printf 'DEVBOX_TARGETS=fakehost\nDEVBOX_TARGET_FAKEHOST=fakehost\nDEVBOX_TARGET_FAKEHOST_HOSTKEY=%s\nDEVBOX_GATE_PASSWORD=fixture-gate-password\n' "$GATE_STUB_PIN" >"$TMP/proj/.devbox.env"
FAKE_PROTO="$DEVBOX_PROTOCOL_VERSION"
FAKE_FP="$FP"
SSH_LOG="$LOGS/ssh"
export FAKE_PROTO FAKE_FP SSH_LOG
{ gate_stub_head; cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s %s\n' "$FAKE_PROTO" "$FAKE_FP"; exit 0 ;;
  "queue-estimate "*) printf 'now 0 1 0/20 0/4 0\n'; exit 0 ;;
  "ensure-workspace "*) printf 'postgresql://fixture:fixture@fixture/fixture\n'; exit 0 ;;
  # Protocol 3: `lock <wait> <lane slug>...` takes the first lane, and `run` in
  # hold mode says `held` on stderr at once, then reads the client's go, its
  # env header and the gate's stdin, and ends as the gate ends.
  "lock "*) read -r _ _ lane _ <<<"$GATE_CMD"; printf 'LOCKED %s\n' "$lane"; cat >/dev/null; exit 0 ;;
  "oom-count "*) printf '0\n'; exit 0 ;;
  "run "*)
    printf 'devbox-pool: held 4 4\n' >&2
    cat >/dev/null
    [ -z "${FAKE_RUN_ERR-}" ] || printf '%s\n' "$FAKE_RUN_ERR" >&2
    exit "${FAKE_RUN_RC:-0}" ;;
  *) exit 0 ;;
esac
STUB
} >"$TMP/bin/ssh"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/rsync"
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"
verify() {
  : >"$SSH_LOG"
  RC=0
  OUT="$(cd "$TMP/proj" && env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/xdg" \
    DEVBOX_LOCK_WAIT=5 FAKE_RUN_RC="${FAKE_RUN_RC:-0}" FAKE_RUN_ERR="${FAKE_RUN_ERR-}" \
    bash "$REPO/client/libexec/devbox-verify" 2>&1)" || RC=$?
}
REASON="it ran 3601s, past its DEVBOX_GATE_MAX_SECONDS of 3600s"
FAKE_RUN_RC=79 FAKE_RUN_ERR="devbox-pool: the watchdog stopped this gate: $REASON"
verify
assert_eq "10" "$RC" "a gate the watchdog stopped exits 10"
assert_ok "and the client names the reason the pool printed" \
  contains "devbox verify: the watchdog on fakehost stopped this gate: $REASON" "$OUT"
assert_ok "and says it is not a test result to rerun unchanged" contains "this is not a test result. Do not rerun the gate unchanged" "$OUT"
assert_ok "the run verb carried the default wall-clock limit, 7200" \
  grep -qE 'devbox-gate@fakehost run [^ ]+ demo 4 1 0 7200 verify [^ ]+ [0-9a-f]+\.[0-9]+$' "$SSH_LOG"
FAKE_RUN_RC=79 FAKE_RUN_ERR=""
verify
assert_eq "79" "$RC" "a gate that exits 79 of its own, with no watchdog line, keeps its own status"
assert_fail "and is never called a watchdog stop" contains "the watchdog on fakehost stopped" "$OUT"
FAKE_RUN_RC=1 FAKE_RUN_ERR="devbox-pool: the watchdog stopped this gate: $REASON"
verify
assert_eq "1" "$RC" "a watchdog line beside another status is not exit 10"
FAKE_RUN_RC=0 FAKE_RUN_ERR=""

write_config "DEVBOX_GATE_MAX_SECONDS=7200"
verify
assert_eq "0" "$RC" "a project may set DEVBOX_GATE_MAX_SECONDS"
assert_ok "and the run verb carries it" grep -qE 'devbox-gate@fakehost run [^ ]+ demo 4 1 0 7200 verify [^ ]+ [0-9a-f]+\.[0-9]+$' "$SSH_LOG"
for bad in 14401 0 1h 03600; do
  write_config "DEVBOX_GATE_MAX_SECONDS=$bad"
  verify
  assert_eq "2" "$RC" "DEVBOX_GATE_MAX_SECONDS=$bad is refused"
  assert_ok "  by name, with the file to fix" \
    contains "refusing DEVBOX_GATE_MAX_SECONDS '$bad' from $TMP/proj/.devbox/config.env" "$OUT"
  assert_eq "" "$(cat "$SSH_LOG")" "  before anything reaches a host"
done
write_config

# ═══ install.sh swaps the reconcile units for the watchdog ═══════════════════
UNITS="$REPO/server/systemd"
assert_fail "the repository carries no devbox-reconcile.timer" test -e "$UNITS/devbox-reconcile.timer"
assert_fail "and no devbox-reconcile.service" test -e "$UNITS/devbox-reconcile.service"
unit="$(grep -v '^#' "$UNITS/devbox-watchdog.service")"
for line in "Type=notify" "ExecStart=/usr/local/bin/devbox-runner watchdog" "WatchdogSec=180" \
            "Restart=always" "RestartSec=10" "NotifyAccess=all" "WantedBy=multi-user.target"; do
  assert_ok "devbox-watchdog.service carries $line" grep -qxF "$line" <<<"$unit"
done
assert_fail "and no Environment= line: /etc/devbox/config is the one home of every limit" \
  grep -q '^Environment=' <<<"$unit"

SSH_INST_LOG="$LOGS/inst-ssh"; SCP_LOG="$LOGS/inst-scp"; SSH_N="$TMP/ssh.n"; REMOTE_DIR="$TMP/remote"
mkdir -p "$TMP/instbin" "$REMOTE_DIR"
export SSH_INST_LOG SCP_LOG SSH_N REMOTE_DIR
cat >"$TMP/instbin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_INST_LOG"
case "$*" in
  *"cap %s"*) printf 'cap \njobs 3\ntotal 33554432\n' ;;
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    cat >"$REMOTE_DIR/$n.in" ;;
esac
exit 0
FAKE
cat >"$TMP/instbin/scp" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SCP_LOG"
exit 0
FAKE
chmod +x "$TMP/instbin/ssh" "$TMP/instbin/scp"
run_install() {
  : >"$SSH_INST_LOG"; : >"$SCP_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  OUT="$(env PATH="$TMP/instbin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)"; RC=$?
}
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq "0" "$RC" "the dry run completes"
assert_ok "the plan deploys the watchdog unit" \
  contains "would deploy server/systemd/devbox-watchdog.service to /etc/systemd/system" "$OUT"
assert_ok "and enables and restarts it, saying what it does" \
  contains "would enable and restart devbox-watchdog.service, which runs 'devbox-runner watchdog'" "$OUT"
assert_ok "and retires the reconcile timer and service" \
  contains "would disable, stop and remove devbox-reconcile.timer devbox-reconcile.service" "$OUT"
assert_fail "and deploys no reconcile unit" contains "server/systemd/devbox-reconcile" "$OUT"
assert_ok "and creates the pool's stopped/ directory" contains "/run/devbox-pool/stopped" "$OUT"

run_install --workspace-image fixture-workspace:latest box
assert_eq "0" "$RC" "a full install completes against the fake host"
assert_ok "the watchdog unit is copied into /etc/systemd/system" \
  grep -q '/etc/systemd/system/devbox-watchdog.service.tmp' "$SCP_LOG"
assert_ok "and enabled and restarted, so a new devbox-runner takes over" \
  grep -qF "systemctl daemon-reload && systemctl enable 'devbox-watchdog.service' && systemctl restart 'devbox-watchdog.service'" "$SSH_INST_LOG"
assert_fail "no reconcile unit is copied" grep -q 'devbox-reconcile' "$SCP_LOG"
assert_fail "and no reconcile timer is enabled" grep -q "enable 'devbox-reconcile" "$SSH_INST_LOG"
assert_ok "the retire script is sent with the two unit names as its arguments" \
  grep -qxF -- "-o BatchMode=yes -o ConnectTimeout=10 box bash -s -- devbox-reconcile.timer devbox-reconcile.service" "$SSH_INST_LOG"
RETIRE=""
for f in "$REMOTE_DIR"/*.in; do grep -q 'disable --now' "$f" && RETIRE="$(cat "$f")"; done
assert_ok "and its script was sent on stdin" test -n "$RETIRE"
order="$(grep -nE 'bash -s -- devbox-reconcile|enable .devbox-watchdog' "$SSH_INST_LOG" | cut -d: -f1 | tr '\n' ' ')"
read -r first second <<<"$order"
assert_ok "the reconcile units are retired before the watchdog starts" test "${first:-0}" -lt "${second:-0}"
assert_ok "and the verification reports the watchdog and its health line" \
  grep -q '/run/devbox/health' "$SSH_INST_LOG"

# Replayed against a fake /etc/systemd/system and a fake systemctl.
SYS="$TMP/sys"
mkdir -p "$SYS/units" "$TMP/sysbin"
cat >"$TMP/sysbin/systemctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOGS/systemctl"
STUB
chmod +x "$TMP/sysbin/systemctl"
replay_retire() {
  : >"$LOGS/systemctl"
  printf '%s\n' "$RETIRE" | sed "s#/etc/systemd/system#$SYS/units#g" >"$TMP/retire.sh"
  OUT="$(env PATH="$TMP/sysbin:$PATH" LOGS="$LOGS" bash "$TMP/retire.sh" devbox-reconcile.timer devbox-reconcile.service 2>&1)"; RC=$?
}
: >"$SYS/units/devbox-reconcile.timer"; : >"$SYS/units/devbox-reconcile.service"; : >"$SYS/units/devbox-volume-gc.timer"
replay_retire
assert_eq "0" "$RC" "the retire script succeeds on a host that carries both units"
assert_fail "the timer is removed" test -e "$SYS/units/devbox-reconcile.timer"
assert_fail "and the service" test -e "$SYS/units/devbox-reconcile.service"
assert_ok "and no other unit is touched" test -e "$SYS/units/devbox-volume-gc.timer"
assert_ok "the timer is disabled and stopped first" grep -qxF "disable --now devbox-reconcile.timer" "$LOGS/systemctl"
assert_ok "then the service" grep -qxF "disable --now devbox-reconcile.service" "$LOGS/systemctl"
assert_ok "and systemd reloads its units" grep -qxF "daemon-reload" "$LOGS/systemctl"
assert_ok "and the operator is told" contains "devbox-reconcile.timer disabled, stopped and removed" "$OUT"
replay_retire
assert_eq "0" "$RC" "a second install finds nothing to retire and succeeds"
assert_eq "" "$(cat "$LOGS/systemctl")" "and touches systemd not at all"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
