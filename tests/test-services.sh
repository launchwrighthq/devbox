#!/bin/bash
# The declared services of the learned-selection spec, D8 and D8a: postgres,
# redis, rabbitmq and minio. The config keys and their refusals, the workspace
# text of devbox_services run against stub servers, and the docker containers
# of --local run against a stub docker. No test here needs a real server.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
# shellcheck source=client/libexec/devbox-config
source "$REPO/client/libexec/devbox-config"
# The workspace text and the local half; devbox-config loads it on demand.
devbox_services_load || exit 1

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
RUN=0123456789abcdef.4242
NAME=devbox-run-0123456789abcdef-4242
BASE='DEVBOX_PROJECT=p
DEVBOX_SETUP=:'
printf 'verify -- :\n' >"$TMP/steps"

# ── the config keys ──────────────────────────────────────────────────────────

# Each case parses in a subshell, so no value leaks into the next one. Prints
# DEVBOX_SERVICES|DEVBOX_NEEDS_POSTGRES|DEVBOX_DB_URL_VAR|DEVBOX_WORKER_MEMORY_BYTES
# and then the variable of each slot.
parse() {
  printf '%s\n%s\n' "$BASE" "$1" >"$TMP/config.env"
  (
    devbox_config_parse "$TMP/config.env" || exit
    printf '%s|%s|%s|%s' "$DEVBOX_SERVICES" "$DEVBOX_NEEDS_POSTGRES" "$DEVBOX_DB_URL_VAR" "$DEVBOX_WORKER_MEMORY_BYTES"
    for slot in $DEVBOX_SERVICE_SLOTS; do printf '|%s' "$(devbox_service_var "$slot")"; done
  )
}
DEFAULTS='DATABASE_URL|REDIS_URL|AMQP_URL|S3_ENDPOINT_URL|S3_BUCKET|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY'

assert_eq "|0||1610612736|$DEFAULTS" "$(parse '')" \
  "no key: no service, no database, and a worker needs 1536M"
assert_eq "postgres redis rabbitmq minio|1|DATABASE_URL|1610612736|$DEFAULTS" \
  "$(parse 'DEVBOX_SERVICES=postgres redis rabbitmq minio')" \
  "all four services are read, and postgres sets the two names the DSN path reads"
assert_eq "|0||1610612736|$DEFAULTS" "$(DEVBOX_SERVICES=redis DEVBOX_NEEDS_POSTGRES=1 parse '')" \
  "an exported DEVBOX_SERVICES or DEVBOX_NEEDS_POSTGRES is not read: the committed file alone declares"

err="$(parse 'DEVBOX_SERVICES=postgres kafka' 2>&1)"; rc=$?
assert_eq 2 "$rc" "an unknown service is refused"
assert_ok "and the refusal names it and the four services" \
  contains "'kafka' is no service; write some of postgres redis rabbitmq minio" "$err"
err="$(parse 'DEVBOX_SERVICES=redis redis' 2>&1)"; rc=$?
assert_eq 2 "$rc" "a service named twice is refused"
assert_ok "and the refusal says so" contains "DEVBOX_SERVICES names redis twice" "$err"

assert_eq "postgres rabbitmq minio|1|TEST_DB|1610612736|TEST_DB|REDIS_URL|BROKER|S3_ENDPOINT_URL|BUCKET|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY" \
  "$(parse 'DEVBOX_SERVICES=postgres rabbitmq minio
DEVBOX_SERVICE_ENV=postgres=TEST_DB rabbitmq=BROKER minio-bucket=BUCKET')" \
  "DEVBOX_SERVICE_ENV renames a variable, and the postgres name is the one the DSN goes to"

for bad in 'kafka=X' 'postgres' 'redis=1X' 'redis=A-B'; do
  err="$(parse "DEVBOX_SERVICES=postgres redis
DEVBOX_SERVICE_ENV=$bad" 2>&1)"; rc=$?
  assert_eq 2 "$rc" "DEVBOX_SERVICE_ENV '$bad' is refused"
  assert_ok "and the refusal quotes it" contains "refusing DEVBOX_SERVICE_ENV '$bad'" "$err"
done
err="$(parse 'DEVBOX_SERVICES=postgres
DEVBOX_SERVICE_ENV=minio-bucket=B' 2>&1)"; rc=$?
assert_eq 2 "$rc" "a name for a service the project does not declare is refused"
assert_ok "and the refusal names the service" contains "DEVBOX_SERVICES does not name minio" "$err"
err="$(parse 'DEVBOX_SERVICES=postgres redis
DEVBOX_SERVICE_ENV=redis=DATABASE_URL' 2>&1)"; rc=$?
assert_eq 2 "$rc" "two services on one variable are refused, because the second URL would replace the first"
assert_ok "and the refusal names the variable" contains "two services export DATABASE_URL" "$err"
err="$(parse 'DEVBOX_SERVICES=redis
DEVBOX_SERVICE_ENV=redis=A redis=B' 2>&1)"; rc=$?
assert_eq 2 "$rc" "one name set twice is refused"

# Release 4.0 refuses the older keys beside the new ones too, and an exported
# DEVBOX_DB_URL_VAR is replaced: no database means no name, whatever the shell held.
# tests/test-devbox-config.sh holds the refusal line of each key.
for old in 'DEVBOX_NEEDS_POSTGRES=1' 'DEVBOX_DB_URL_VAR=APP_DB'; do
  err="$(parse "DEVBOX_SERVICES=postgres
$old" 2>&1)"; rc=$?
  assert_eq 2 "$rc" "$old beside postgres in DEVBOX_SERVICES is refused"
  assert_ok "and the refusal names the key" contains "${old%%=*} is no longer read" "$err"
done
assert_eq "redis|0|" "$(DEVBOX_DB_URL_VAR=APP_DB parse 'DEVBOX_SERVICES=redis' | cut -d'|' -f1-3)" \
  "an exported DEVBOX_DB_URL_VAR is no database name when DEVBOX_SERVICES names no postgres"

assert_eq "2147483648" "$(parse 'DEVBOX_WORKER_MEMORY=2G' | cut -d'|' -f4)" "DEVBOX_WORKER_MEMORY=2G is 2 GiB in bytes"
assert_eq "524288000" "$(parse 'DEVBOX_WORKER_MEMORY=500M' | cut -d'|' -f4)" "and 500M is 500 MiB"
for bad in 0 1.5G 2T 0512M 1234567890G ''; do
  err="$(parse "DEVBOX_WORKER_MEMORY=$bad" 2>&1)"; rc=$?
  assert_eq 2 "$rc" "DEVBOX_WORKER_MEMORY='$bad' is refused before bash arithmetic reads it"
done
assert_ok "and the refusal shows the form" contains "write a whole number with K, M or G, such as 1536M" "$err"

# DEVBOX_STEP_MEMORY, what a step without a runner reserves of the memory
# budget (docs/specs/2026-11-16-step-memory-budget-design.md, D2 and R1).
step_mem() {
  printf '%s\n%s\n' "$BASE" "$1" >"$TMP/config.env"
  ( devbox_config_parse "$TMP/config.env" || exit; printf '%s' "$DEVBOX_STEP_MEMORY_BYTES" )
}
assert_eq "2147483648" "$(step_mem '')" "no DEVBOX_STEP_MEMORY: a step without a runner reserves 2G"
assert_eq "3221225472" "$(step_mem 'DEVBOX_STEP_MEMORY=3G')" "DEVBOX_STEP_MEMORY=3G is 3 GiB in bytes"
assert_eq "2147483648" "$(DEVBOX_STEP_MEMORY=9G step_mem '')" \
  "R1: an exported DEVBOX_STEP_MEMORY is ignored, because only the committed file sets it"
for bad in 0 1.5G lots ''; do
  err="$(step_mem "DEVBOX_STEP_MEMORY=$bad" 2>&1)"; rc=$?
  assert_eq 2 "$rc" "DEVBOX_STEP_MEMORY='$bad' is refused before bash arithmetic reads it"
done
assert_ok "  naming the key" contains "refusing DEVBOX_STEP_MEMORY" "$err"

# ── the hooks ────────────────────────────────────────────────────────────────

hooks_of() {  # $1 the config lines; prints the hooks script
  printf '%s\n%s\n' "$BASE" "$1" >"$TMP/config.env"
  ( devbox_config_parse "$TMP/config.env" && RUN_ID="$RUN" devbox_hooks_script )
}
h="$(hooks_of 'DEVBOX_SERVICES=redis')"
assert_ok "a project with a service gets devbox_services in its hooks" contains "devbox_services() {" "$h"
assert_ok "and the worker memory as a byte count" contains "export DEVBOX_WORKER_MEMORY=1610612736" "$h"
assert_ok "and the step memory as a byte count" contains "export DEVBOX_STEP_MEMORY=2147483648" "$h"
assert_fail "a project with no service gets no devbox_services" contains "devbox_services()" "$(hooks_of '')"
rc=0; ( printf '%s\nDEVBOX_SERVICES=redis\n' "$BASE" >"$TMP/config.env"; devbox_config_parse "$TMP/config.env"; RUN_ID='' devbox_hooks_script ) >/dev/null 2>&1 || rc=$?
assert_eq 1 "$rc" "hooks with a service and no run id fail, because the run id names the vhost and the bucket"

# The step runner's devbox_verify calls devbox_services before the runner, and
# a service that fails stops the gate with 3 before any step. The runner is a
# stub that says it ran.
printf '#!/bin/bash\necho runner-ran\n' >"$TMP/runner"
steps_text="$(DEVBOX_STEPS_RUNNER="$TMP/runner" devbox_steps_hooks local "$TMP/steps-home" "$TMP/plan" "$RUN" 1)"
out="$(bash -c "$steps_text"$'\n''devbox_services() { echo services-up; }; devbox_verify' 2>&1)"
assert_eq $'services-up\nrunner-ran' "$out" "devbox_verify brings the services up, then starts the runner"
out="$(bash -c "$steps_text"$'\n''devbox_services() { echo down >&2; return 3; }; devbox_verify' 2>&1)"; rc=$?
assert_eq 3 "$rc" "a service that fails ends the gate with 3"
assert_eq "down" "$out" "and no step runs"
out="$(bash -c "$steps_text"$'\n''devbox_verify' 2>&1)"
assert_eq "runner-ran" "$out" "a gate with no devbox_services runs the runner as before"

# A remote gate's stdin ends with devbox_services_first, and gate-root's entry
# then runs devbox_environment and devbox_verify, word for word. The
# environment sees what the services export, and they start once.
entry='devbox_environment && devbox_verify'
svc_stub='devbox_services() { echo services-up; export SVC_URL=postgresql+psycopg://svc; }'
# shellcheck disable=SC2016  # the stub's text, expanded by the gate bash it is sent to
env_stub='devbox_environment() { export APP_URL="${SVC_URL/#postgresql+psycopg:/postgresql:}"; echo "env-sees=${APP_URL:-none}"; }'
out="$(bash -c 'eval "$(cat)" && '"$entry" 2>&1 <<<"$steps_text"$'\n'"$svc_stub"$'\n'"$env_stub"$'\n'"$(devbox_services_first)")"
assert_eq $'services-up\nenv-sees=postgresql://svc\nrunner-ran' "$out" \
  "the services start before DEVBOX_ENVIRONMENT, which sees their exports, and start once"
out="$(bash -c 'eval "$(cat)" && '"$entry" 2>&1 <<<"$steps_text"$'\n''devbox_services() { echo down >&2; return 3; }'$'\n'"$env_stub"$'\n'"$(devbox_services_first)")"; rc=$?
assert_eq 3 "$rc" "a service that fails before the environment ends the gate with 3"
assert_eq "down" "$out" "and neither the environment nor a step runs"
out="$(bash -c 'eval "$(cat)" && '"$entry" 2>&1 <<<"$steps_text"$'\n'"$env_stub"$'\n'"$(devbox_services_first)")"
assert_eq $'env-sees=none\nrunner-ran' "$out" "a gate with no services runs the environment and the runner as before"

# ── the workspace half against stub servers ─────────────────────────────────
#
# Each stub logs its argv, one line per call, to $LOG/<name>. curl also logs
# its stdin, where the S3 keys cross. REDIS_DOWN, RABBIT_DOWN and MINIO_DOWN
# make one service never answer, and FAST_SLEEP turns sleep into nothing, so
# the 60 tries of a wait take no time.
STUB="$TMP/bin"
LOG="$TMP/log"
mkdir -p "$STUB" "$LOG"
export LOG
stub() {  # $1 the name, $2 the body after the logging line
  # shellcheck disable=SC2016  # the stub text is expanded when the stub runs, never here
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$LOG/%s"\n%s\n' "$1" "$2" >"$STUB/$1"
  chmod +x "$STUB/$1"
}
stub pg_isready 'exit 0'
# shellcheck disable=SC2016  # the stub bodies are expanded when a stub runs
stub redis-server ': >"$LOG/redis-up"'
# shellcheck disable=SC2016
stub redis-cli '[ -z "${REDIS_DOWN:-}" ] && { [ -n "${REDIS_RUNNING:-}" ] || [ -e "$LOG/redis-up" ]; } && echo PONG'
# shellcheck disable=SC2016
stub pgrep 'case "$*" in *redis-server*) { [ -n "${REDIS_RUNNING:-}" ] || [ -e "$LOG/redis-up" ]; } ;; *) exit 1 ;; esac'
stub pkill 'exit 1'
stub minio 'exit 0'
# shellcheck disable=SC2016
# Real curl reads stdin only for `-K -`, so the stub does too: a cat on every call
# blocked the suite until its 120 s limit whenever run-tests.sh's stdin was an open pipe.
stub curl 'case " $* " in *" -K - "*) printf "stdin %s\n" "$(cat)" >>"$LOG/curl" ;; esac
case "$*" in
  *15672*) [ -z "${RABBIT_DOWN:-}" ] ;;
  *9000*) [ -z "${MINIO_DOWN:-}" ] ;;
esac'
# shellcheck disable=SC2016
printf '#!/bin/bash\n[ -n "${FAST_SLEEP:-}" ] || exec /bin/sleep "$@"\n' >"$STUB/sleep"
chmod +x "$STUB/sleep"

hook_of() {  # $1 the services, $2 DEVBOX_SERVICE_ENV
  ( DEVBOX_SERVICES="$1" DEVBOX_SERVICE_ENV="${2-}" DEVBOX_SERVICES_LOCAL=0 devbox_services_hook "$RUN" )
}
# Runs the hook the way the hooks script does, in a fresh bash, then prints
# each named variable. TMPDIR places the MinIO data directory.
ws_run() {  # $1 the hook, the rest the variables to print
  local hook="$1"
  shift
  rm -rf "${LOG:?}"/* "$TMP/ws-tmp"
  mkdir -p "$TMP/ws-tmp"
  PATH="$STUB:$PATH" TMPDIR="$TMP/ws-tmp" DATABASE_URL="postgresql://role:pw-secret@127.0.0.1:5435/db" \
    bash -c "$hook"$'\n''devbox_services || exit; for v in "$@"; do printf "%s=%s\n" "$v" "${!v-unset}"; done' _ "$@"
}
# The watcher ends the run once the gate process is gone, about 2 s later.
wait_for_log() {  # $1 the file, $2 the text
  local n=0
  while ! grep -qF -- "$2" "$1" 2>/dev/null && [ "$n" -lt 60 ]; do /bin/sleep 0.1; n=$((n + 1)); done
  grep -qF -- "$2" "$1" 2>/dev/null
}

out="$(ws_run "$(hook_of 'postgres redis rabbitmq minio')" DATABASE_URL REDIS_URL AMQP_URL S3_ENDPOINT_URL S3_BUCKET AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY)"; rc=$?
assert_eq 0 "$rc" "all four services answer, so devbox_services returns 0"
assert_ok "postgres is the DSN the target gave" contains "DATABASE_URL=postgresql://role:pw-secret@127.0.0.1:5435/db" "$out"
assert_eq "-q -t 4 -h 127.0.0.1 -p 5435" "$(cat "$LOG/pg_isready")" \
  "postgres is waited for by its host and port alone, so the DSN's password reaches no argv"
assert_ok "redis is started when none runs" grep -q -- "--maxmemory-policy noeviction --maxmemory 1gb --latency-monitor-threshold 100 --daemonize yes" "$LOG/redis-server"
assert_ok "and exported" contains "REDIS_URL=redis://127.0.0.1:6379" "$out"
assert_ok "rabbitmq gets the run's own vhost, named from the run id" \
  grep -qF -- "-X PUT http://127.0.0.1:15672/api/vhosts/$NAME" "$LOG/curl"
assert_ok "guest is granted that vhost" grep -qF -- "http://127.0.0.1:15672/api/permissions/$NAME/guest" "$LOG/curl"
assert_ok "and AMQP_URL names it" contains "AMQP_URL=amqp://guest:guest@127.0.0.1:5672/$NAME" "$out"
assert_ok "minio is started" grep -q "^server --quiet --address 127.0.0.1:9000 $TMP/ws-tmp/devbox-minio/data" "$LOG/minio"
assert_ok "the run's bucket is made with a signed request" \
  grep -qF -- "--aws-sigv4 aws:amz:us-east-1:s3 -X PUT http://127.0.0.1:9000/$NAME" "$LOG/curl"
assert_ok "and exported with the endpoint" contains $'S3_ENDPOINT_URL=http://127.0.0.1:9000\nS3_BUCKET='"$NAME" "$out"
key="$(sed -n 's/^AWS_ACCESS_KEY_ID=//p' <<<"$out")"
secret="$(sed -n 's/^AWS_SECRET_ACCESS_KEY=//p' <<<"$out")"
assert_ok "the access key is fresh hex" test "${#key}" -eq 24
assert_ok "and the secret too" test "${#secret}" -eq 48
assert_ok "the keys reach curl on its stdin" grep -qF "stdin user = \"$key:$secret\"" "$LOG/curl"
assert_fail "and never its argv" grep -v '^stdin' "$LOG/curl" -e "$secret"
assert_ok "when the gate ends, the vhost is deleted" \
  wait_for_log "$LOG/curl" "-X DELETE http://127.0.0.1:15672/api/vhosts/$NAME"
assert_ok "this run's minio is stopped" wait_for_log "$LOG/pkill" "-x minio"
n=0; while [ -e "$TMP/ws-tmp/devbox-minio" ] && [ "$n" -lt 30 ]; do /bin/sleep 0.1; n=$((n + 1)); done
assert_fail "and its data directory goes, with the bucket in it" test -e "$TMP/ws-tmp/devbox-minio"

out="$(ws_run "$(hook_of 'redis rabbitmq minio' 'rabbitmq=BROKER_URL minio=S3_URL minio-bucket=BUCKET')" BROKER_URL S3_URL BUCKET AMQP_URL)"
assert_ok "DEVBOX_SERVICE_ENV names reach the workspace" contains "BROKER_URL=amqp://guest:guest@127.0.0.1:5672/$NAME" "$out"
assert_ok "minio's endpoint too" contains "S3_URL=http://127.0.0.1:9000" "$out"
assert_ok "and its bucket" contains "BUCKET=$NAME" "$out"
assert_ok "and the default name stays unset" contains "AMQP_URL=unset" "$out"

out="$(REDIS_RUNNING=1 ws_run "$(hook_of redis)" REDIS_URL)"
assert_ok "a redis that runs is not started again" test ! -e "$LOG/redis-server"

# ── D8a: a service that does not answer ─────────────────────────────────────
out="$(FAST_SLEEP=1 REDIS_DOWN=1 ws_run "$(hook_of 'redis')" 2>&1)"; rc=$?
assert_eq 3 "$rc" "a redis that never answers fails the gate with 3"
assert_ok "and names it" contains "devbox verify: service redis did not answer in 60 s" "$out"
assert_eq 60 "$(wc -l <"$LOG/redis-cli" | tr -d ' ')" "after 60 tries"
out="$(FAST_SLEEP=1 RABBIT_DOWN=1 ws_run "$(hook_of 'postgres rabbitmq')" 2>&1)"; rc=$?
assert_eq 3 "$rc" "a broker that never answers fails the gate with 3"
assert_ok "and names it" contains "devbox verify: service rabbitmq did not answer in 60 s" "$out"
out="$(FAST_SLEEP=1 MINIO_DOWN=1 ws_run "$(hook_of 'minio')" 2>&1)"; rc=$?
assert_eq 3 "$rc" "a minio that never answers fails the gate with 3"
assert_ok "and names it" contains "devbox verify: service minio did not answer in 60 s" "$out"
out="$(DATABASE_URL='' PATH="$STUB:$PATH" bash -c "$(hook_of postgres)"$'\n''devbox_services' 2>&1)"; rc=$?
assert_eq 3 "$rc" "postgres with no DSN in the gate's environment fails with 3"
assert_ok "and says the target gave no database" contains "service postgres: the gate's environment has no DATABASE_URL" "$out"
mv "$STUB/minio" "$STUB/minio.off"
out="$(ws_run "$(hook_of minio)" 2>&1)"; rc=$?
mv "$STUB/minio.off" "$STUB/minio"
assert_eq 3 "$rc" "a workspace without minio fails with 3"
assert_ok "and names the missing feature" contains "the host's image lacks the minio feature" "$out"
assert_eq "" "$(DEVBOX_SERVICES=redis DEVBOX_SERVICES_LOCAL=1 devbox_services_hook "$RUN")" \
  "a gate whose services devbox_services_local_up started gets no workspace text"

# ── the local half: --local and CI ───────────────────────────────────────────
DOCK="$TMP/dock"
mkdir -p "$DOCK"
cp "$STUB/curl" "$STUB/sleep" "$DOCK/"
# A stub docker: no container exists until `run`, each published port is
# 127.0.0.1:55000, and every exec answers. DOCKER_DOWN makes redis-cli never
# answer. RABBIT_STARTING=N is a broker whose node answers ping at once and
# whose rabbit app runs from check_running call N+1. Before that, check_running
# and rabbitmqctl fail as the real broker does.
# shellcheck disable=SC2016
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >>"$LOG/docker"' \
  'env | grep "^MINIO_ROOT_" >>"$LOG/docker-env"' \
  'checks="$(cat "$LOG/rabbit-checks" 2>/dev/null || echo 0)"' \
  'case "$1" in' \
  '  info) exit 0 ;;' \
  '  inspect) exit 1 ;;' \
  '  port) echo 127.0.0.1:55000 ;;' \
  '  exec) case "$*" in' \
  '    *redis-cli*) [ -z "${DOCKER_DOWN:-}" ] && echo PONG ;;' \
  '    *check_running*) checks=$((checks + 1)); echo "$checks" >"$LOG/rabbit-checks"' \
  '      [ "$checks" -gt "${RABBIT_STARTING:-0}" ] || exit 69 ;;' \
  '    *rabbitmqctl*) [ -z "${RABBIT_STARTING:-}" ] || [ "$checks" -gt "$RABBIT_STARTING" ] ||' \
  '      { echo "Error: this command requires the '"'rabbit'"' app to be running on the target node" >&2; exit 69; } ;;' \
  '  esac ;;' \
  'esac' 'exit 0' >"$DOCK/docker"
chmod +x "$DOCK/docker"

local_run() {  # $1 the services; prints the variables, then down's verdict
  rm -rf "${LOG:?}"/*
  ( DEVBOX_SERVICES="$1"; DEVBOX_SERVICE_ENV=""; PATH="$DOCK:$PATH"
    devbox_services_local_up "$RUN" || exit
    printf '%s\n' "local=$DEVBOX_SERVICES_LOCAL" "DATABASE_URL=${DATABASE_URL-}" "REDIS_URL=${REDIS_URL-}" \
      "AMQP_URL=${AMQP_URL-}" "S3_ENDPOINT_URL=${S3_ENDPOINT_URL-}" "S3_BUCKET=${S3_BUCKET-}"
    printf 'hooks-services=%s\n' "$(devbox_services_hook "$RUN")"
    devbox_services_local_down "$RUN" && echo down-ok )
}
rc=0
# A PATH that holds no docker is the case under test.
# shellcheck disable=SC2123
err="$( DEVBOX_SERVICES='postgres rabbitmq'; PATH="$TMP/empty"; devbox_services_local_up "$RUN" 2>&1)" || rc=$?
assert_eq 2 "$rc" "with no docker, a gate on this machine that declares services is refused with 2"
assert_ok "and the refusal names the services" contains "starts postgres rabbitmq in docker, and docker is not available here" "$err"
# shellcheck disable=SC2123  # a PATH with no docker, as above
assert_eq 0 "$( DEVBOX_SERVICES=''; PATH="$TMP/empty"; devbox_services_local_up "$RUN"; echo $?)" \
  "a project with no service needs no docker"

# Nothing listens on 5672 or 15672, as on a CI runner.
_devbox_services_local_listening() { return 1; }
out="$(local_run 'postgres redis rabbitmq minio')"; rc=$?
assert_eq 0 "$rc" "all four services come up in docker"
assert_ok "postgres is the run's own database on the published port, in a host DSN's scheme" \
  contains "DATABASE_URL=postgresql+psycopg://postgres@127.0.0.1:55000/devbox_run_0123456789abcdef_4242" "$out"
assert_ok "the postgres server gets a host's max_connections" \
  grep -qE '^run -d -q --name devbox-services-postgres .* -c max_connections=300$' "$LOG/docker"
assert_ok "rabbitmq publishes 5672 and 15672 at the fixed loopback ports a host's workspace has" \
  grep -qE '^run -d -q --name devbox-services-rabbitmq .*-p 127.0.0.1:5672:5672 -p 127.0.0.1:15672:15672 ' "$LOG/docker"
assert_ok "made in the shared container" grep -qF 'exec devbox-services-postgres psql -q -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -c CREATE DATABASE "devbox_run_0123456789abcdef_4242"' "$LOG/docker"
assert_ok "redis is a container of this run" grep -q "^run -d -q --name devbox-services-redis-0123456789abcdef-4242 -p 127.0.0.1::6379 redis:" "$LOG/docker"
assert_ok "and exported" contains "REDIS_URL=redis://127.0.0.1:55000" "$out"
assert_ok "rabbitmq gets the run's vhost" grep -qF "exec -u rabbitmq devbox-services-rabbitmq rabbitmqctl -q add_vhost $NAME" "$LOG/docker"
assert_ok "and AMQP_URL names it" contains "AMQP_URL=amqp://guest:guest@127.0.0.1:55000/$NAME" "$out"
assert_ok "minio is a container of this run, its keys passed by name" \
  grep -q "^run -d -q --name devbox-services-minio-0123456789abcdef-4242 -e MINIO_ROOT_USER -e MINIO_ROOT_PASSWORD " "$LOG/docker"
secret="$(sed -n 's/^MINIO_ROOT_PASSWORD=//p' "$LOG/docker-env" | head -n1)"
assert_ok "the secret reaches docker's environment" test "${#secret}" -eq 48
assert_fail "and no docker argv" grep -qF -- "$secret" "$LOG/docker"
assert_ok "the bucket is made with a signed request" grep -qF -- "-X PUT http://127.0.0.1:55000/$NAME" "$LOG/curl"
assert_ok "and exported" contains $'S3_ENDPOINT_URL=http://127.0.0.1:55000\nS3_BUCKET='"$NAME" "$out"
assert_ok "up marks the gate local" contains "local=1" "$out"
assert_ok "so the hooks carry no workspace services" contains $'hooks-services=\n' "$out"
assert_ok "down drops the database" grep -qF 'DROP DATABASE IF EXISTS "devbox_run_0123456789abcdef_4242" WITH (FORCE)' "$LOG/docker"
assert_ok "deletes the vhost" grep -qF "rabbitmqctl -q delete_vhost $NAME" "$LOG/docker"
assert_ok "removes this run's redis" grep -qx "rm -f devbox-services-redis-0123456789abcdef-4242" "$LOG/docker"
assert_ok "and its minio" grep -qx "rm -f devbox-services-minio-0123456789abcdef-4242" "$LOG/docker"
_devbox_services_local_listening() { [ "$1" = 5672 ]; }
out="$(local_run rabbitmq)"
assert_ok "with 5672 taken on this machine, both ports go to random ones" \
  grep -qE '^run -d -q --name devbox-services-rabbitmq .*-p 127.0.0.1::5672 -p 127.0.0.1::15672 ' "$LOG/docker"
_devbox_services_local_listening() { return 1; }
assert_fail "and leaves the shared containers for the next gate" grep -q "^rm -f devbox-services-postgres" "$LOG/docker"
assert_ok "down reports success" contains "down-ok" "$out"

out="$(FAST_SLEEP=1 DOCKER_DOWN=1 local_run 'redis' 2>&1)"; rc=$?
assert_eq 3 "$rc" "a local redis that never answers fails with 3"
assert_ok "and names it" contains "devbox verify: service redis did not answer in 60 s" "$out"

out="$(FAST_SLEEP=1 RABBIT_STARTING=3 local_run rabbitmq 2>&1)"; rc=$?
assert_eq 0 "$rc" "a broker whose node answers before its rabbit app runs comes up"
assert_ok "and AMQP_URL names the vhost" contains "AMQP_URL=amqp://guest:guest@127.0.0.1:55000/$NAME" "$out"
assert_eq 4 "$(grep -c 'rabbitmq-diagnostics -q check_running$' "$LOG/docker")" \
  "the wait asks check_running until the rabbit app runs, because ping passes before it"
assert_eq "check_running add_vhost" \
  "$(grep -oE 'check_running$|add_vhost' "$LOG/docker" | tail -n2 | tr '\n' ' ' | sed 's/ $//')" \
  "and add_vhost runs only after check_running passes"
out="$(FAST_SLEEP=1 RABBIT_STARTING=999 local_run rabbitmq 2>&1)"; rc=$?
assert_eq 3 "$rc" "a broker whose rabbit app never runs fails with 3"
assert_ok "and names it" contains "devbox verify: service rabbitmq did not answer in 60 s" "$out"
assert_fail "and no vhost is made" grep -qF "add_vhost" "$LOG/docker"

# ── the minio feature ────────────────────────────────────────────────────────
FEATURES="$REPO/server/workspace/features"
release="$(sed -n 's/^ARG MINIO_RELEASE=//p' "$FEATURES/minio.Dockerfile")"
assert_ok "the minio feature pins a release" test -n "$release"
assert_eq "minio=$release" "$(grep -v '^#' "$FEATURES/minio.probe")" \
  "the probe reads back exactly the release the fragment pins"
assert_eq "pgsty/minio:$release" "$DEVBOX_SERVICES_IMAGE_MINIO" \
  "and --local runs the same release as the workspace"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "the download is checked against the pinned sha256 before it is used" \
  grep -qF 'echo "${MINIO_SHA256}  /tmp/minio.tar.gz" | sha256sum -c -' "$FEATURES/minio.Dockerfile"
render_out="$(bash "$REPO/server/workspace/render.sh" "$FEATURES" "$REPO/server/workspace/Dockerfile.base" minio 2>&1)"; rc=$?
assert_eq 0 "$rc" "render.sh renders the minio feature"
assert_ok "and the rendered file installs the binary" contains "install -m 0755 /tmp/minio /usr/local/bin/minio" "$render_out"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
