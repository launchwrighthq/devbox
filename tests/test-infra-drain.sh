#!/bin/bash
# infra/deploy drain, undrain, drain-status and restart, driven against a host
# that does not exist (docs/specs/2026-11-21-host-drain-design.md, section 6).
#
# MEASURED: an operator had to restart shared hosts, and could only wait for
# an idle moment and race the next grant. restart drains, waits for idle, reboots,
# waits for the host and its watchdog, and undrains, in that order, and a
# step that fails leaves the host drained.
#
# A fake ssh plays the host: it keeps the drain, the boot id and the health
# line in files, and logs every remote command in order, with what it read on
# stdin. The copy of infra/deploy under test runs out of a fake checkout, as
# tests/test-infra-deploy.sh builds it, with its boot and health waits cut to
# seconds by rewriting their literal lines.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
mkdir -p "$T/infra" "$T/client/libexec" "$T/lib" "$TMP/bin" "$TMP/host" "$TMP/deployment/targets"
cp "$REPO/infra/read.sh" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$T/client/libexec/"
cp "$REPO/lib/devbox-lib.sh" "$T/lib/"
sed -e 's/^RESTART_BOOT_SECONDS=900$/RESTART_BOOT_SECONDS=3/' \
    -e 's/^RESTART_HEALTH_SECONDS=300$/RESTART_HEALTH_SECONDS=3/' \
    "$REPO/infra/deploy" >"$T/infra/deploy"
assert_ok "the copy under test waits seconds for the boot" grep -qx 'RESTART_BOOT_SECONDS=3' "$T/infra/deploy"
assert_ok "  and for the health line" grep -qx 'RESTART_HEALTH_SECONDS=3' "$T/infra/deploy"
D="$(cd "$TMP/deployment" && pwd -P)"
H="$TMP/host"
EVENTS="$TMP/events.log"
export EVENTS H

# ── the fake host ────────────────────────────────────────────────────────────
#
# $H/drained holds the reason while the host is drained. $H/boot is the boot
# id; a reboot writes a new one after FAKE_DOWN_POLLS reads that find the host
# down ($H/down counts them). The health line is `ok`, `degraded drained ...`
# while drained, or FAKE_HEALTH_AFTER after the undrain. A host named in
# FAKE_DOWN does not answer.
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
args=("$@"); i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in -o) i=$((i + 2)) ;; *) break ;; esac
done
host="${args[$i]}"
cmd="${args[*]:$((i + 1))}"
case " ${FAKE_DOWN-} " in *" $host "*)
  echo "ssh: connect to host $host port 22: Connection timed out" >&2; exit 255 ;;
esac
log() { printf '%s\n' "$*" >>"$EVENTS"; }
case "$cmd" in
  *"drain on"*)
    IFS= read -r reason || true
    log "drain on [$reason]"
    printf '%s\n' "$cmd" >"$H/drain-on.cmd"
    [ -z "${FAKE_DRAIN_ON_RC-}" ] || exit "$FAKE_DRAIN_ON_RC"
    [ -e "$H/drained" ] || printf '%s\n' "$reason" >"$H/drained"
    echo "devbox-runner drain: drained by the operator since 2026-11-21T10:00:00Z: $reason"
    exit 0 ;;
  "devbox-runner drain off")
    log "drain off"; rm -f "$H/drained"; echo "devbox-runner drain: in service again."; exit 0 ;;
  "devbox-runner drain status")
    log "drain status"
    if [ -e "$H/drained" ]; then echo "drained by the operator since 2026-11-21T10:00:00Z: $(cat "$H/drained")"
    else echo "not drained: this host takes new gates"; fi
    echo "grants: ${FAKE_GRANTS:-0} running"; echo "tickets: 0 queued"; exit 0 ;;
  *"drain wait"*)
    IFS= read -r seconds || true
    log "drain wait [$seconds]"
    if [ -n "${FAKE_WAIT_DROP_ONCE-}" ] && [ ! -e "$H/dropped" ]; then : >"$H/dropped"; exit 255; fi
    echo "drain wait: no gate runs on this host after 10s; 0 ticket(s) stay queued for the undrain"
    exit "${FAKE_WAIT_RC:-0}" ;;
  "cat /proc/sys/kernel/random/boot_id")
    if [ -e "$H/rebooting" ]; then
      n=$(( $(cat "$H/down" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$H/down"
      [ "$n" -gt "${FAKE_DOWN_POLLS:-2}" ] || exit 255
      [ -n "${FAKE_NEVER_BACK-}" ] && exit 255
      rm -f "$H/rebooting"
      echo 22222222-2222-2222-2222-222222222222 >"$H/boot"
    fi
    log "boot id"
    cat "$H/boot"; exit 0 ;;
  "systemctl reboot")
    log "reboot"; : >"$H/rebooting"; rm -f "$H/down"; exit 255 ;;
  *"/run/devbox/health"*)
    log "health"
    now=$(date +%s)
    if [ -n "${FAKE_NO_HEALTH-}" ]; then echo "$now "; exit 0; fi
    if [ -e "$H/drained" ]; then echo "$now $now degraded drained by the operator since 2026-11-21T10:00:00Z: $(cat "$H/drained")"
    elif [ -n "${FAKE_HEALTH_AFTER-}" ]; then echo "$now $now $FAKE_HEALTH_AFTER"
    else echo "$now $now ok"; fi
    exit 0 ;;
esac
echo "fake ssh: unexpected command [$cmd]" >&2
exit 99
STUB
chmod +x "$TMP/bin/ssh"

printf '%s\n' 'DEVBOX_DEPLOY_HOST=root@lan1.invalid' 'DEVBOX_FIREWALL=0' >"$D/targets/lan1.env"
printf '%s\n' 'DEVBOX_DEPLOY_HOST=root@vps1.invalid' 'DEVBOX_FIREWALL=1' >"$D/targets/vps1.env"

out=""; err=""; rc=0; events=""
run() {
  : >"$EVENTS"
  out="$(env PATH="$TMP/bin:$PATH" DEVBOX_DEPLOY_DIR="$D" DEVBOX_RESTART_POLL_SECONDS=0 \
    ${R_ENV[@]+"${R_ENV[@]}"} bash "$T/infra/deploy" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  events="$(cat "$EVENTS")"
  return 0
}
R_ENV=()
fresh_host() { rm -f "$H"/*; echo 11111111-1111-1111-1111-111111111111 >"$H/boot"; }
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# The line number of the first event that holds $1, or 0.
at() { local n; n="$(grep -nF -- "$1" "$EVENTS" | head -1 | cut -d: -f1)"; printf '%s' "${n:-0}"; }
in_order() {  # every argument's first event comes after the previous one's
  local prev=0 n a
  for a in "$@"; do n="$(at "$a")"; [ "$n" -gt "$prev" ] || return 1; prev="$n"; done
}

# ═══ drain, undrain, drain-status ════════════════════════════════════════════
fresh_host
run drain lan1 --reason "kernel update"
assert_eq "0" "$rc" "drain lan1 exits 0"
assert_ok "the reason reached the host on stdin" grep -qF 'drain on [kernel update]' "$EVENTS"
assert_fail "  and never the remote command's text" grep -q kernel "$H/drain-on.cmd"
assert_ok "  which is the constant that reads it" grep -q "^bash -c 'IFS= read -r reason" "$H/drain-on.cmd"
assert_ok "and the host's answer is printed" contains "drained by the operator since 2026-11-21T10:00:00Z: kernel update" "$out"
run drain-status lan1
assert_eq "0" "$rc" "drain-status lan1 exits 0"
assert_ok "  and prints the host's status" contains "drained by the operator since 2026-11-21T10:00:00Z: kernel update" "$out"
run undrain lan1
assert_eq "0|drain off" "$rc|$events" "undrain lan1 runs devbox-runner drain off on the host"
run drain lan1
assert_eq "0" "$rc" "drain with no --reason exits 0"
assert_ok "  and sends an empty reason" grep -qF 'drain on []' "$EVENTS"
run undrain lan1

for bad in 'disk, then reboot' "it's" "a\$b"; do
  run drain lan1 --reason "$bad"
  assert_eq "2" "$rc" "drain refuses the reason '$bad' with exit 2"
  assert_eq "" "$events" "  before anything reaches the host"
done
run drain
assert_eq "2" "$rc" "drain with no target is refused"
run drain lan1 vps1
assert_eq "2" "$rc" "drain with two targets is refused: one host at a time"
run drain nosuch
assert_eq "2" "$rc" "drain of a target with no file is refused"
run drain lan1 --yes
assert_eq "2" "$rc" "drain takes no --yes"
run undrain lan1 --reason x
assert_eq "2" "$rc" "undrain takes no --reason"
run drain lan1 --timeout 60
assert_eq "2" "$rc" "drain takes no --timeout"
run restart lan1 --timeout 0
assert_eq "2" "$rc" "restart refuses a timeout of 0"
assert_eq "" "$events" "  before anything reaches the host"
R_ENV=(FAKE_DOWN=root@lan1.invalid)
run drain lan1
assert_eq "3" "$rc" "drain of a host that does not answer exits 3"
R_ENV=(FAKE_DRAIN_ON_RC=2)
run drain lan1
assert_eq "2" "$rc" "a reason the host refuses exits 2"
R_ENV=()

# A target may not take a name of these commands.
printf '%s\n' 'DEVBOX_DEPLOY_HOST=root@x.invalid' 'DEVBOX_FIREWALL=0' >"$D/targets/restart.env"
run --all --dry-run
assert_eq "2" "$rc" "a target file named restart is refused"
assert_ok "  as a command of infra/deploy" contains "refusing the target 'restart': it is a command of infra/deploy" "$err"
rm -f "$D/targets/restart.env"

# ═══ restart without --yes describes and changes nothing ═════════════════════
fresh_host
run restart lan1
assert_eq "4" "$rc" "restart without --yes exits 4"
assert_eq "drain status" "$events" "  and only reads the host's state"
assert_ok "  and prints the plan, the drain first" contains "1. drain the host ('restart by infra/deploy')" "$out"
assert_ok "  the wait with its default timeout" contains "2. wait up to 8100s until no gate runs" "$out"
assert_ok "  the reboot" contains "3. reboot it with systemctl reboot" "$out"
assert_ok "  and the undrain" contains "5. undrain it, and wait up to 3s for the health line to read ok" "$out"
assert_ok "  and says nothing changed" contains "restart needs --yes; nothing was changed" "$err"
run restart lan1 --timeout 600
assert_ok "the plan names a timeout the operator gave" contains "2. wait up to 600s until no gate runs" "$out"

# ═══ restart --yes ═══════════════════════════════════════════════════════════
fresh_host
run restart lan1 --yes
assert_eq "0" "$rc" "restart --yes exits 0"
assert_ok "it drains, waits, reads the boot id, reboots, waits for the new boot and the health line, then undrains" \
  in_order "drain on [restart by infra/deploy]" "drain wait [" "boot id" "reboot" "health" "drain off"
assert_ok "  the wait gets the whole timeout on stdin" grep -qF 'drain wait [8100]' "$EVENTS"
assert_ok "  and the host came back with a new boot id" contains "back, with the boot id 22222222-2222-2222-2222-222222222222" "$out"
assert_ok "  and the health line read ok after the undrain" contains "done: lan1 restarted and back in service" "$out"
assert_fail "  and the host is in service" test -e "$H/drained"
assert_eq "1" "$(grep -c '^reboot$' "$EVENTS")" "  with one reboot"

fresh_host
R_ENV=(FAKE_WAIT_RC=75)
run restart lan1 --yes --timeout 60
assert_eq "5" "$rc" "a host that does not go idle within --timeout exits 5"
assert_ok "  the wait got that timeout" grep -qF 'drain wait [60]' "$EVENTS"
assert_eq "0|0" "$(at reboot)|$(at 'drain off')" "  and nothing was rebooted or undrained"
assert_ok "  and the host stays drained" test -e "$H/drained"
assert_ok "  and the message says so" contains "did not go idle within 60s; it stays drained" "$err"

fresh_host
R_ENV=(FAKE_WAIT_DROP_ONCE=1)
run restart lan1 --yes
assert_eq "0" "$rc" "a wait whose connection dropped connects again and goes on"
assert_eq "2" "$(grep -c '^drain wait ' "$EVENTS")" "  with a second wait"
assert_ok "  and says so" contains "the connection to root@lan1.invalid dropped; connecting again" "$out"

fresh_host
printf 'hardware swap\n' >"$H/drained"
R_ENV=()
run restart lan1 --yes
assert_eq "0" "$rc" "restart of a host drained before exits 0"
assert_eq "0" "$(at 'drain on')" "  and sends no second drain"
assert_eq "0" "$(at 'drain off')" "  and does not undrain it"
assert_ok "  so the host keeps the operator's drain" grep -qx 'hardware swap' "$H/drained"
assert_ok "  and the end says how to put it back" contains "so it stays drained: ./deploy undrain lan1 puts it back" "$out"

fresh_host
R_ENV=(FAKE_NEVER_BACK=1)
run restart lan1 --yes
assert_eq "3" "$rc" "a host that does not come back after the reboot exits 3"
assert_eq "0" "$(at 'drain off')" "  and nothing undrains it"
assert_ok "  and the message says it stays drained" contains "did not answer ssh with a new boot id within 3s; it stays drained" "$err"

fresh_host
R_ENV=(FAKE_NO_HEALTH=1)
run restart lan1 --yes
assert_eq "1" "$rc" "a host whose watchdog writes no health line after the reboot exits 1"
assert_eq "0" "$(at 'drain off')" "  and stays drained"
assert_ok "  and the message names the watchdog" contains "so its watchdog does not run; it stays drained" "$err"

fresh_host
R_ENV=(FAKE_HEALTH_AFTER="degraded disk 97%")
run restart lan1 --yes
assert_eq "1" "$rc" "a host whose health line does not read ok after the undrain exits 1"
assert_ok "  and the message quotes the line" contains "its health line still reads" "$err"
assert_ok "  and names the fault" contains "degraded disk 97%" "$err"
R_ENV=()

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
