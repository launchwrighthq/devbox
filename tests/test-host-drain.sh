#!/bin/bash
# `devbox-runner drain`, the operator's way to take one host out of service
# (docs/specs/2026-11-21-host-drain-design.md): the drain file and its
# status, the watchdog's health line while drained, alone and beside another
# fault, the prompt rewrite of that line, and `drain wait` returning on idle
# and timing out with its own code.
#
# MEASURED: an operator had to restart shared hosts, and could only wait for
# an idle moment and race the next grant.
#
# Hermetic. The runner is a copy whose /etc/devbox, /run/devbox-pool and
# /proc/meminfo point into one mktemp -d, as tests/test-watchdog.sh builds it.
# docker and df are stubs, and devbox-pool is a stub that answers each
# snapshot from a numbered file, so a case scripts what the pool shows on
# each read. tests/test-pool-drain.sh drives the real pool on a drain.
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
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

FAKE="$TMP/fake"
ETC="$TMP/etc"
POOL="$TMP/pool"
WD="$TMP/wd"
STATE="$TMP/state"
SNAP="$TMP/snap"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/bin" "$ETC/devbox" "$POOL" "$WD" "$STATE" "$SNAP"
cp "$LIB" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/etc/devbox#$ETC/devbox#g" \
    -e "s#/run/devbox-pool#$POOL#g" \
    -e "s#/run/devbox-locks#$STATE/locks#g" \
    -e "s#/run/devbox-broker-health#$STATE/broker-health#g" \
    -e "s#/proc/meminfo#$STATE/meminfo#g" \
    -e "s#/sys/fs/cgroup#$STATE/cgroup#g" \
    "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
DRAIN="$ETC/devbox/drain"
assert_eq "1" "$(grep -c "^DRAIN_FILE=$DRAIN\$" "$RUNNER")" "the runner copy reads the fixture's drain file"
assert_eq "1" "$(grep -c '^DRAIN_FILE=/etc/devbox/drain$' "$REPO/server/bin/devbox-runner")" \
  "  through the one DRAIN_FILE line devbox-pool also has"

cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "${1-}" in
  info) exit "${FAKE_DOCKER_RC:-0}" ;;
  exec) case " $* " in *" pg_isready "*) exit 0 ;; esac; exit 0 ;;
esac
exit 0
STUB
cat >"$TMP/bin/df" <<'STUB'
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 1000000 500000 500000 %s%% /\n' "${FAKE_DF_PCT:-40}"
STUB
# devbox-pool snapshot: read number n answers $SNAP/<n>, else $SNAP/default,
# and logs each read. A missing default answers nothing and exits 1, as a pool
# that timed out.
cat >"$TMP/bin/devbox-pool" <<'STUB'
#!/bin/bash
[ "${1-}" = snapshot ] || exit 2
n=$(( $(cat "$SNAP/count" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$SNAP/count"
if [ -e "$SNAP/$n" ]; then cat "$SNAP/$n"; exit 0; fi
[ -e "$SNAP/default" ] || exit 1
cat "$SNAP/default"
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/df" "$TMP/bin/devbox-pool"
printf 'MemTotal: 67108864 kB\nMemAvailable: 34000000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' >"$STATE/meminfo"

IDLE_SNAP='pool 0 16 0 6 0 60'
BUSY_SNAP="$IDLE_SNAP
grant 4242 99 8 $(( $(date +%s) - 300 )) laptop-app-main-a1b2c3 7200 600 5 0123456789abcdef-r1 ws-laptop-app-main-a1b2c3-l2
ticket 1 4343 $(( $(date +%s) - 40 )) 4 1 laptop-app-other-d4e5f6 - -"
snaps() {  # each argument is the answer of one read, in order; the last one repeats
  local i=0 s
  rm -f "$SNAP"/*
  for s in "$@"; do i=$((i + 1)); printf '%s\n' "$s" >"$SNAP/$i"; done
  [ "$#" -eq 0 ] || printf '%s\n' "${!#}" >"$SNAP/default"
}
reads() { cat "$SNAP/count" 2>/dev/null || echo 0; }

OUT=""; ERR=""; RC=0
runner() {
  RC=0
  OUT="$(env PATH="$TMP/bin:$PATH" SNAP="$SNAP" DEVBOX_POOL_DIR="$POOL" DEVBOX_WATCHDOG_DIR="$WD" \
    DEVBOX_DRAIN_POLL_SECONDS=1 ${R_ENV[@]+"${R_ENV[@]}"} bash "$RUNNER" "$@" 2>"$TMP/err" </dev/null)" || RC=$?
  ERR="$(cat "$TMP/err")"
}
R_ENV=()
watchdog() {
  RC=0
  env PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_WATCHDOG_DIR="$WD" \
    DEVBOX_WATCHDOG_INTERVAL_SECONDS=1 DEVBOX_WATCHDOG_PASSES=1 ${R_ENV[@]+"${R_ENV[@]}"} \
    bash "$RUNNER" watchdog >/dev/null 2>&1 </dev/null || RC=$?
}
health() { cat "$WD/health" 2>/dev/null; }
health_rest() { health | cut -d' ' -f2-; }
# 1763719200 is 2025-11-21T10:00:00Z.
DRAIN_TEXT="drained by the operator since 2025-11-21T10:00:00Z: kernel update"

# ═══ the library's rule ══════════════════════════════════════════════════════
assert_ok "an empty reason is a reason" devbox_drain_reason_ok ""
assert_ok "words of letters, digits and . _ : / + - are a reason" devbox_drain_reason_ok "disk v2.1 sda/sdb +raid10 at 10:00 ok_now"
assert_ok "100 characters are a reason" devbox_drain_reason_ok "$(printf 'x%.0s' $(seq 100))"
assert_fail "101 are not" devbox_drain_reason_ok "$(printf 'x%.0s' $(seq 101))"
assert_fail "two spaces between words are not" devbox_drain_reason_ok "disk  swap"
assert_fail "a leading space is not" devbox_drain_reason_ok " disk"
assert_fail "a comma is not, because the health line joins its reasons with one" devbox_drain_reason_ok "disk,swap"
assert_fail "a newline is not" devbox_drain_reason_ok "$(printf 'disk\nswap')"
assert_fail "no file is no drain" devbox_drain_read "$TMP/no-such-drain"
printf '1763719200 kernel update\n' >"$TMP/d1"
devbox_drain_read "$TMP/d1"
assert_eq "1763719200|kernel update|$DRAIN_TEXT" "$DRAIN_SINCE|$DRAIN_REASON|$(devbox_drain_text "$TMP/d1")" \
  "a drain file reads as its epoch and its reason, and its words name both"
: >"$TMP/d1"
assert_ok "an empty drain file still drains" devbox_drain_read "$TMP/d1"
assert_eq "-" "$DRAIN_SINCE" "  as a drain that does not parse"
printf '1763719200\n' >"$TMP/d1"
devbox_drain_read "$TMP/d1"
assert_eq "drained by the operator since 2025-11-21T10:00:00Z" "$(devbox_drain_text "$TMP/d1")" \
  "a drain with no reason names its time alone"
rm -f "$TMP/d1"

# ═══ drain on, off and the file ══════════════════════════════════════════════
snaps "$IDLE_SNAP"
runner drain on kernel update
assert_eq "0" "$RC" "drain on exits 0"
read -r d_epoch d_reason <"$DRAIN"
assert_ok "the drain file holds the epoch it was set" test "$d_epoch" -ge "$(( $(date +%s) - 10 ))"
assert_eq "kernel update" "$d_reason" "  and the operator's reason"
assert_eq "" "$(find "$ETC/devbox" -name 'drain.tmp')" "  written by rename, so no temporary file is left"
assert_ok "and the command says what the drain does" contains "Running gates go on, the pool grants nothing new" "$OUT"
assert_ok "  and that only drain off lifts it" contains "A reboot keeps the drain; only 'devbox-runner drain off' lifts it" "$OUT"
before="$(cat "$DRAIN")"
runner drain on another reason
assert_eq "0" "$RC" "drain on a drained host exits 0"
assert_eq "$before" "$(cat "$DRAIN")" "  and keeps the first drain's time and reason"
assert_ok "  and says so" contains "already drained by the operator since" "$OUT"
runner drain off
assert_eq "0" "$RC" "drain off exits 0"
assert_fail "  and removes the drain file" test -e "$DRAIN"
runner drain off
assert_eq "0|devbox-runner drain: not drained; nothing changed" "$RC|$(head -1 <<<"$OUT")" \
  "drain off on a host in service changes nothing"
runner drain on
assert_eq "0" "$RC" "drain on with no reason exits 0"
assert_ok "  and the file holds the epoch alone" grep -qE '^[0-9]+$' "$DRAIN"
runner drain off
for bad in 'disk, then reboot' "it's" 'a*b' "$(printf 'x%.0s' $(seq 101))"; do
  runner drain on "$bad"
  assert_eq "2" "$RC" "drain on refuses the reason '${bad:0:20}' with exit 2"
  assert_fail "  and writes no drain file" test -e "$DRAIN"
done
assert_ok "the refusal names the rule" contains "with no comma" "$ERR"
runner drain
assert_eq "2" "$RC" "drain with no subcommand is a usage error"
runner drain wait 0
assert_eq "2" "$RC" "a wait of 0 seconds is refused"
if [ "$(id -u)" -ne 0 ]; then
  chmod 0555 "$ETC/devbox"
  runner drain on maintenance
  assert_eq "1" "$RC" "drain on that cannot write the file exits 1"
  assert_ok "  and says the host still takes new gates" contains "cannot write $DRAIN, so this host still takes new gates" "$ERR"
  chmod 0755 "$ETC/devbox"
fi

# ═══ drain status ════════════════════════════════════════════════════════════
printf '1763719200 kernel update\n' >"$DRAIN"
printf '1763719230 degraded %s\n' "$DRAIN_TEXT" >"$WD/health"
snaps "$BUSY_SNAP"
runner drain status
assert_eq "0" "$RC" "drain status exits 0"
assert_eq "$DRAIN_TEXT" "$(sed -n 1p <<<"$OUT")" "its first line names the drain, since when and why"
assert_eq "health: 1763719230 degraded $DRAIN_TEXT" "$(sed -n 2p <<<"$OUT")" "  then the health line"
assert_eq "grants: 1 running" "$(sed -n 3p <<<"$OUT")" "  then the running grants"
assert_ok "  each by pid, workspace and tokens" grep -qE '^  grant: pid 4242, ws-laptop-app-main-a1b2c3-l2, 8 tokens, granted 30[0-9]s ago, run 0123456789abcdef-r1$' <<<"$OUT"
assert_eq "tickets: 1 queued" "$(sed -n 5p <<<"$OUT")" "  then the queued tickets"
assert_ok "  each by position and want" grep -qE '^  ticket 1: pid 4343, laptop-app-other-d4e5f6, wants 4, queued 4[0-9]s ago$' <<<"$OUT"
rm -f "$DRAIN" "$WD/health"
snaps
runner drain status
assert_eq "1" "$RC" "drain status exits 1 when the pool gives no snapshot"
assert_eq "not drained: this host takes new gates" "$(sed -n 1p <<<"$OUT")" "  and its first line says the host is in service"
assert_ok "  and says the health file is missing" contains "health: no $WD/health" "$OUT"
assert_ok "  and that the grants are unknown" contains "grants: unknown" "$OUT"

# ═══ the watchdog's health line while drained ════════════════════════════════
watchdog
assert_eq "ok" "$(health_rest)" "a healthy host in service writes ok"
printf '1763719200 kernel update\n' >"$DRAIN"
watchdog
assert_eq "degraded $DRAIN_TEXT" "$(health_rest)" "a healthy drained host is degraded, and the reason names the drain"
R_ENV=(FAKE_DF_PCT=97); watchdog
assert_eq "degraded $DRAIN_TEXT, disk 97%" "$(health_rest)" "a drained host with a full disk names both, the drain first"
R_ENV=(FAKE_DOCKER_RC=1); watchdog
assert_eq "down $DRAIN_TEXT, docker not answering" "$(health_rest)" \
  "a drained host whose docker is down stays down, the more severe state, and names both"
R_ENV=()
printf 'not a drain, really\n' >"$DRAIN"
watchdog
assert_eq "degraded drained by the operator; $DRAIN does not read as <epoch> <reason>" "$(health_rest)" \
  "a drain file that does not parse still drains the host"
printf '1763719200 kernel update\n' >"$DRAIN"
watchdog

# The probe and the client read that line as they read any degraded line.
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"
SELECT_TARGETS=(lan1); SELECT_AFFINITY=""; SELECT_RENT=(); SELECT_ACTION=fail; SELECT_LIB="$LIB"; SELECT_MIN=1
probe_out="$(devbox_probe_line "$DEVBOX_PROTOCOL_VERSION $FP" "unknown - 0 0/16 0/6 0" "$(health)" "$(( $(health | cut -d' ' -f1) + 3 ))")"
devbox_probe_parse "$probe_out"
assert_eq "degraded|$DRAIN_TEXT" "$PROBE_HEALTH|$PROBE_REASON" "the probe carries the drain's words with no protocol change"
assert_ok "and the client skips the host with them" \
  contains "skip lan1 unhealthy skipped: degraded ($DRAIN_TEXT)" "$(printf 'lan1 probe %s\n' "$probe_out" | devbox_select)"
rm -f "$DRAIN"

# ═══ the prompt rewrite of the health line ═══════════════════════════════════
printf '1763719000 ok\n' >"$WD/health"
runner drain on kernel update
assert_ok "drain on rewrites the health line at once, with the watchdog's epoch kept" \
  grep -qE '^1763719000 degraded drained by the operator since [0-9T:-]+Z: kernel update$' "$WD/health"
assert_eq "" "$(find "$WD" -name '.health*')" "  by rename, from a temporary file of its own"
assert_ok "  and says what the line is now" contains "health line now: 1763719000 degraded drained by the operator" "$OUT"
runner drain off
assert_eq "1763719000 ok" "$(health)" "drain off puts back ok when the drain was the only reason"
printf '1763719000 degraded disk 97%%\n' >"$WD/health"
runner drain on
assert_ok "drain on beside another fault puts the drain first and keeps the fault" \
  grep -qE '^1763719000 degraded drained by the operator since [0-9T:-]+Z, disk 97%$' "$WD/health"
runner drain off
assert_eq "1763719000 degraded disk 97%" "$(health)" "  and drain off leaves the fault degraded"
printf '1763719000 down docker not answering\n' >"$WD/health"
runner drain on
assert_ok "drain on a down host keeps it down" \
  grep -qE '^1763719000 down drained by the operator since [0-9T:-]+Z, docker not answering$' "$WD/health"
runner drain off
assert_eq "1763719000 down docker not answering" "$(health)" "  and drain off keeps it down"
rm -f "$WD/health"
runner drain on
assert_eq "0" "$RC" "drain on with no health line yet exits 0"
assert_fail "  and writes no health line, which only the watchdog may start" test -e "$WD/health"
assert_ok "  and says the watchdog's next line brings the drain" contains "until the watchdog writes one, with the drain in it" "$OUT"
runner drain off

# ═══ drain wait ══════════════════════════════════════════════════════════════
snaps "$IDLE_SNAP"
runner drain wait 30
assert_eq "2" "$RC" "drain wait on a host that is not drained is refused with exit 2"
assert_ok "  and says why" contains "this host is not drained, so a new gate may start here at any moment" "$ERR"
printf '1763719200 kernel update\n' >"$DRAIN"
snaps "$IDLE_SNAP"
runner drain wait 30
assert_eq "0" "$RC" "drain wait on an idle drained host exits 0"
assert_eq "2" "$(reads)" "  after two reads of the pool that both show no grant"
assert_ok "  and says so" contains "drain wait: no gate runs on this host after" "$OUT"
snaps "$BUSY_SNAP" "$BUSY_SNAP" "$IDLE_SNAP"
runner drain wait 30
assert_eq "0" "$RC" "drain wait returns 0 once the running gate ends"
assert_ok "  and named the gate it waited for" contains "grant: pid 4242, ws-laptop-app-main-a1b2c3-l2" "$OUT"
assert_ok "  and printed its progress" contains "drain wait: 1 grant(s) run, 1 ticket(s) queued after 0s" "$OUT"
snaps "$IDLE_SNAP" "$BUSY_SNAP" "$IDLE_SNAP"
runner drain wait 30
assert_eq "0" "$RC" "a grant that shows between two idle reads restarts the count"
assert_eq "4" "$(reads)" "  so the wait ends only after two idle reads in a row"
snaps "$BUSY_SNAP"
start="$SECONDS"
runner drain wait 2
assert_eq "75" "$RC" "drain wait with a gate still running past its seconds exits 75"
assert_ok "  within a few seconds of the limit" test "$((SECONDS - start))" -le 6
assert_ok "  and says the host stays drained" contains "1 grant(s) still run after" "$ERR"
assert_ok "  and names the limit" contains "the wait of 2s; the host stays drained" "$ERR"
assert_ok "  and the drain is still on" test -e "$DRAIN"
snaps "$BUSY_SNAP" "$BUSY_SNAP"
( sleep 1.5; rm -f "$DRAIN" ) &
runner drain wait 30
wait
assert_eq "1" "$RC" "drain wait exits 1 when the drain is lifted while it waits"
assert_ok "  and says new gates may start" contains "the drain was lifted after" "$ERR"

# ═══ no gate verb reaches it ═════════════════════════════════════════════════
assert_fail "devbox-gate accepts no drain verb" grep -qw drain "$REPO/server/bin/devbox-gate"
assert_fail "gate-root runs no drain" grep -qw drain "$REPO/server/libexec/gate-root"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
