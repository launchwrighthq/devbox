#!/bin/bash
# The shared broker: gc-vhosts and broker-check.
#
# MEASURED once: devbox-rabbitmq held dozens of vhosts that test runs had left
# behind, and nothing removed one. The same night the broker reported a running
# node while every quorum queue.declare failed with cluster_not_formed, for over
# an hour after an OOM kill. Several gates failed before a person noticed.
#
# Hermetic. A fake `docker` answers for the broker and RECORDS every argv,
# because half of what this file asserts is that a removal or a restart did NOT
# happen. The runner is driven as a copy whose /etc and /run paths point into
# one mktemp -d, and each redirection is asserted.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

CONFIG="$TMP/etc-config"
IDLE="$TMP/vhost-idle"
HEALTH="$TMP/broker-health"
: >"$CONFIG"
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$TMP/broker"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox/config#$CONFIG#g" \
    -e "s#/run/devbox-vhost-idle#$IDLE#g" \
    -e "s#/run/devbox-broker-health#$HEALTH#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "no real /run/devbox-vhost-idle survives in the copy under test" \
  grep -q "/run/devbox-vhost-idle" "$RUNNER"
assert_fail "and no real /run/devbox-broker-health" grep -q "/run/devbox-broker-health" "$RUNNER"
assert_fail "and no real /etc/devbox/config" grep -q "/etc/devbox/config" "$RUNNER"

# ── the fake broker ──────────────────────────────────────────────────────────
#
# vhosts and conns are files a case writes. conns2, when present, is what the
# SECOND connection listing of a pass answers: the case where a test connects
# between the listing and the removal. `broken` makes every declare fail the way
# the real broker did; FAKE_RESTART_FIXES=1 makes a restart clear it.
B="$TMP/broker"
LOG="$TMP/docker.log"
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$LOG"
case "$1" in
  inspect) [ -e "$B/absent" ] && exit 1; exit 0 ;;
  restart) [ "${FAKE_RESTART_FIXES:-0}" = 1 ] && rm -f "$B/broken"; exit 0 ;;
  exec) ;;
  *) exit 0 ;;
esac
shift
while [ "$#" -gt 0 ] && [ "$1" != "rabbitmqctl" ] && [ "$1" != "rabbitmq-diagnostics" ]; do shift; done
[ "${1-}" = "rabbitmq-diagnostics" ] && exit 0
shift
[ "${1-}" = "-s" ] && shift
case "${1-}" in
  list_vhosts) cat "$B/vhosts" ;;
  list_connections)
    [ -e "$B/conns_fail" ] && exit 1
    n=$(( $(cat "$B/conn_calls" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$B/conn_calls"
    if [ "$n" -ge 2 ] && [ -e "$B/conns2" ]; then cat "$B/conns2"; else cat "$B/conns"; fi ;;
  delete_vhost) grep -vxF "$2" "$B/vhosts" >"$B/v.tmp"; mv "$B/v.tmp" "$B/vhosts" ;;
  eval)
    case "${2-}" in
      *whereis*) if [ -e "$B/dlx_dead" ]; then echo undefined; else echo '<0.123.0>'; fi ;;
      *restart_child*) [ "${FAKE_DLX_RESTART_FIXES:-1}" = 1 ] && rm -f "$B/dlx_dead"; echo '{ok,<0.124.0>}' ;;
      *)
        # A declare fails while the broker is broken, and while the dead-letter
        # supervisor is down, because the probe asks for a dead-letter strategy.
        if [ -e "$B/broken" ] || [ -e "$B/dlx_dead" ]; then
          printf '{protocol_error,internal_error,"Cannot declare quorum queue: cluster_not_formed"}\n'
        else
          printf '{new,{amqqueue,{resource,<<"/">>,queue,<<"devbox-health-check-dlx">>},\n  true}}\n'
        fi ;;
    esac ;;
  list_queues) [ -e "$B/broken" ] || [ -e "$B/dlx_dead" ] || printf 'devbox-health-check-dlx\tquorum\trunning\n' ;;
  delete_queue) ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"

OUT=""
RC=0
run() {
  : >"$LOG"; rm -f "$B/conn_calls"
  RC=0
  OUT="$(env PATH="$TMP/bin:$PATH" LOG="$LOG" B="$B" "$@" 2>&1)" || RC=$?
}
gc() { run "$@" bash "$RUNNER" gc-vhosts; }
log_has() { grep -qF -- "$1" "$LOG"; }
age_idle() { printf '%s %s\n' "$1" "$(( $(date +%s) - $2 ))" >>"$IDLE"; }

vhost_fixture() {
  rm -f "$IDLE" "$B"/conns2 "$B"/conns_fail "$B"/absent
  printf '%s\n' "/" "apptest-aaaaaaaaaaaaaaaa" "apptest-bbbbbbbbbbbbbbbb" "appload-cccccccccccccccc" \
    "keepme" "bad name" >"$B/vhosts"
  printf '%s\n' "/" "/" "apptest-bbbbbbbbbbbbbbbb" >"$B/conns"
}

# ── gc-vhosts ────────────────────────────────────────────────────────────────
vhost_fixture
gc
assert_eq "0" "$RC" "a first pass exits 0"
assert_fail "and removes nothing: no vhost has been seen idle long enough yet" log_has "delete_vhost"
assert_ok "it starts the idle clock of an unused vhost" grep -q "^apptest-aaaaaaaaaaaaaaaa " "$IDLE"
assert_fail "and not of one in use" grep -q "^apptest-bbbbbbbbbbbbbbbb " "$IDLE"
assert_fail "and never of /" grep -q "^/ " "$IDLE"
assert_ok "a name outside the safe set is named and kept" contains "keeping 'bad name'" "$OUT"

vhost_fixture
age_idle apptest-aaaaaaaaaaaaaaaa 25200
age_idle appload-cccccccccccccccc 3600
age_idle keepme 25200
gc env DEVBOX_VHOST_GC_KEEP=keepme
assert_ok "a vhost with no connection for 7h is removed" log_has "delete_vhost apptest-aaaaaaaaaaaaaaaa"
assert_fail "one idle for 1h is kept, under the 6h default" log_has "delete_vhost appload-cccccccccccccccc"
assert_fail "one in DEVBOX_VHOST_GC_KEEP is kept however long it is idle" log_has "delete_vhost keepme"
assert_fail "one in use is kept" log_has "delete_vhost apptest-bbbbbbbbbbbbbbbb"
assert_fail "/ is never removed" log_has "delete_vhost /"
assert_ok "the summary counts it" contains "gc-vhosts: removed 1," "$OUT"
assert_fail "and the removed vhost leaves the idle record" grep -q "^apptest-aaaaaaaaaaaaaaaa " "$IDLE"
assert_ok "the young one keeps its clock" grep -q "^appload-cccccccccccccccc " "$IDLE"

# A test that connects between the listing and the removal keeps its vhost:
# delete_vhost would close that connection and fail the test.
vhost_fixture
age_idle apptest-aaaaaaaaaaaaaaaa 25200
printf '%s\n' "/" "apptest-aaaaaaaaaaaaaaaa" >"$B/conns2"
gc
assert_fail "a vhost that gained a connection since the listing is not removed" \
  log_has "delete_vhost apptest-aaaaaaaaaaaaaaaa"

# A connection on any pass resets the clock.
vhost_fixture
age_idle apptest-bbbbbbbbbbbbbbbb 25200
gc
assert_fail "an old idle record of a vhost now in use is cleared" \
  grep -q "^apptest-bbbbbbbbbbbbbbbb " "$IDLE"

vhost_fixture
age_idle apptest-aaaaaaaaaaaaaaaa 25200
before="$(cat "$IDLE")"
run bash "$RUNNER" gc-vhosts --dry-run
assert_fail "--dry-run removes nothing" log_has "delete_vhost"
assert_ok "and says what it would remove" contains "would remove vhost apptest-aaaaaaaaaaaaaaaa" "$OUT"
assert_eq "$before" "$(cat "$IDLE")" "and leaves the idle record exactly as it was"

vhost_fixture
age_idle apptest-aaaaaaaaaaaaaaaa 25200
: >"$B/conns_fail"
gc
assert_eq "1" "$RC" "a broker that will not list its connections fails the pass"
assert_fail "and nothing is removed on a listing that failed" log_has "delete_vhost"

vhost_fixture
gc env DEVBOX_VHOST_IDLE_HOURS=0
assert_eq "2" "$RC" "DEVBOX_VHOST_IDLE_HOURS=0 is refused: every idle vhost would go on sight"
assert_eq "" "$(cat "$LOG")" "  and the broker was not asked anything"

vhost_fixture
: >"$B/absent"
gc
assert_eq "0" "$RC" "a host with no broker exits 0"
assert_ok "and says so" contains "runs no devbox-rabbitmq" "$OUT"

# ── broker-check ─────────────────────────────────────────────────────────────
check() { run "$@" bash "$RUNNER" broker-check; }
rm -f "$HEALTH" "$B/broken" "$B/absent"
check
assert_eq "0" "$RC" "a broker that makes a quorum queue passes"
assert_ok "the probe queue is deleted again" log_has "delete_queue -p / devbox-health-check-dlx"
assert_ok "the probe asks for rabbit_fifo_dlx_sup by name" log_has "whereis(rabbit_fifo_dlx_sup)"
assert_ok "and declares with the dead-letter strategy a gate's queue carries" log_has "at-least-once"
assert_ok "and with the overflow that strategy requires" log_has "reject-publish"
assert_fail "and the broker is not restarted" log_has "restart"

: >"$B/broken"
check
assert_eq "1" "$RC" "one failed declare fails the pass, so the unit goes red"
assert_ok "and names the broker's answer" contains "cluster_not_formed" "$OUT"
assert_fail "but does not restart: one failure can be a slow moment" log_has "restart"
check
assert_fail "nor does a second" log_has "restart"
check; check
assert_fail "nor a fourth: the default threshold is five passes, ten minutes" log_has "restart -t 60"
check env FAKE_RESTART_FIXES=1
assert_ok "the fifth failure in a row restarts the broker" log_has "restart -t 60 devbox-rabbitmq"
assert_eq "1" "$RC" "and the pass still exits non-zero: a restart is an incident"
assert_ok "and it proves the broker again after the restart" \
  contains "restarted, and a quorum queue was declared, ran and was deleted again" "$OUT"

# The cooldown: a broker that a restart did not fix is not restarted in a loop.
: >"$B/broken"
check; check; check; check; check
assert_fail "five more failures inside the hour do not restart it again" log_has "restart -t 60"
assert_ok "and the report says a person has to look" contains "A person has to look" "$OUT"

# A pass that succeeds clears the count.
rm -f "$HEALTH" "$B/broken"
: >"$B/broken"; check; check
rm -f "$B/broken"; check
assert_eq "0" "$(cut -d' ' -f1 "$HEALTH")" "a passing probe resets the failure count"

# ── the dead-letter supervisor ───────────────────────────────────────────────
#
# MEASURED once: rabbit_fifo_dlx_sup died and stayed down, and
# every dead-lettered quorum declare failed while a plain one still worked.
rm -f "$HEALTH" "$B/broken"
: >"$B/dlx_dead"
check
assert_ok "a dead rabbit_fifo_dlx_sup is restarted on the FIRST pass that sees it" \
  log_has "supervisor:restart_child(rabbit_sup, rabbit_fifo_dlx_sup)"
assert_fail "and the container is not restarted for it: that would drop every connection" \
  log_has "restart -t 60"
assert_eq "1" "$RC" "the pass still exits non-zero, so the outage is on record"
assert_ok "and it proves the broker again after the repair" \
  contains "rabbit_fifo_dlx_sup restarted, and a quorum queue with a dead-letter strategy was declared" "$OUT"
assert_ok "the supervisor runs again" test ! -e "$B/dlx_dead"
assert_eq "0" "$(cut -d' ' -f1 "$HEALTH")" "and a repair that worked leaves no failure counted"
check
assert_eq "0" "$RC" "the next pass is clean"

# A supervisor restart that does not help falls through to the counted path.
rm -f "$HEALTH"
: >"$B/dlx_dead"
check env FAKE_DLX_RESTART_FIXES=0
assert_ok "a supervisor restart that did not repair the broker says so" \
  contains "restarting rabbit_fifo_dlx_sup did not repair the broker" "$OUT"
assert_eq "1" "$(cut -d' ' -f1 "$HEALTH")" "and the pass is counted toward the container restart"
rm -f "$B/dlx_dead"

check env DEVBOX_BROKER_CHECK_FAILURES=0
assert_eq "2" "$RC" "DEVBOX_BROKER_CHECK_FAILURES=0 is refused"

: >"$B/absent"
check
assert_eq "0" "$RC" "a host with no broker has nothing to check"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
