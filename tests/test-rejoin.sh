#!/bin/bash
# A waiting run probes the targets it skipped again, and joins one that answers
# (docs/specs/2026-11-15-rejoin-skipped-targets-design.md, D1 to D4), a run
# with no eligible target waits for an unhealthy one to clear (docs/targets.md
# section 4.3, the W cases), and a client older than its checkout's pin says so
# (D5).
#
# MEASURED before it: a run queued for minutes on one host whose cores were
# mostly busy, while other hosts of its list idled with no queue. The selection
# ran once, and a target it skipped for a reason that lasted seconds was never
# asked again. And many worktrees ran a client several releases older than
# their project's pin, with nothing to tell anyone.
#
# A fake ssh plays three targets, lan1, vps1 and vps2, with the lane lock and
# the held run of tests/gate-stub-hold.sh. Each master open is a timed line in
# OPEN_LOG, and every argv a line in SSH_LOG, so a case counts the probes each
# target got and reads when they came.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# devbox verify holds its join lines until a grant or DEVBOX_JOIN_QUIET_SECONDS,
# and drops them at a grant within that time. These cases read the join lines
# of runs granted at once, so 0 shows each line as its target is joined.
# tests/test-late-binding.sh proves the hold.
export DEVBOX_JOIN_QUIET_SECONDS=0
# Every case runs the gate of one unchanged tree again, and the client carries
# a step from the last complete record of its key, so a second case would run
# nothing. DEVBOX_RERUN=full runs every step each time.
export DEVBOX_RERUN=full
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/probes" "$TMP/lanes" "$TMP/tickets" "$TMP/once"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
PROTO="$DEVBOX_PROTOCOL_VERSION"
FP="$(sha256sum <"$REPO/lib/devbox-lib.sh" | cut -d' ' -f1)"
HOLD_LOG="$TMP/hold.log"
SSH_LOG="$TMP/ssh.log"
OPEN_LOG="$TMP/open.log"
KEYSCAN_LOG="$TMP/keyscan.log"
export HOLD_LOG SSH_LOG KEYSCAN_LOG
export FAKE_OPEN_LOG="$OPEN_LOG" FAKE_VERSION="$PROTO $FP" FAKE_LANES="$TMP/lanes" FAKE_TICKETS="$TMP/tickets"

# The three fake hosts, at RFC 5737 addresses.
A_LAN1=192.0.2.10
A_VPS1=192.0.2.11
A_VPS2=192.0.2.12

{ gate_stub_head; gate_stub_hold; cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
  "check-requires "*)
    case " ${FAKE_REQUIRES_FAIL-} " in *" $GATE_HOST "*)
      echo "missing: $GATE_CMD"; exit 1 ;;
    esac ;;
  "ensure-workspace "*) printf 'postgresql://fixture:fixture@fixture/fixture\n' ;;
  "setup "*) while IFS= read -r _; do :; done ;;
  "oom-count "*) printf '0\n' ;;
  "lock "*) _hold_lock ;;
  "run "*)
    _hold_run
    while IFS= read -r _; do :; done
    _hold_log gate
    printf 'GATE RAN ON %s\n' "$GATE_HOST" ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
cat >"$TMP/bin/rsync" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
: >"$CO/.devbox/exclude"
write_config() {
  printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
  printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
  printf '%s\n' "$@" >>"$CO/.devbox/config.env"
}
write_config
# Every case probes again each second, unless it names its own keys. The
# 20-second ceiling ends a case whose late target is never joined with exit 8,
# where a broken probe would otherwise hold the file until its time limit.
write_env() {
  local -a keys=("$@")
  [ "$#" -gt 0 ] || keys=(DEVBOX_REJOIN_SECONDS=1 DEVBOX_MAX_QUEUE_WAIT=20)
  {
    echo 'DEVBOX_TARGETS=lan1,vps1,vps2'
    echo "DEVBOX_TARGET_LAN1=$A_LAN1"; echo "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN"
    echo "DEVBOX_TARGET_VPS1=$A_VPS1"; echo "DEVBOX_TARGET_VPS1_HOSTKEY=$GATE_STUB_PIN"
    echo "DEVBOX_TARGET_VPS2=$A_VPS2"; echo "DEVBOX_TARGET_VPS2_HOSTKEY=$GATE_STUB_PIN"
    echo 'DEVBOX_GATE_PASSWORD=fixture-gate-password'
    printf '%s\n' "${keys[@]}"
  } >"$CO/.devbox.env"
}
write_env

out=""; rc=0
reset_logs() {
  : >"$HOLD_LOG"; : >"$SSH_LOG"; : >"$OPEN_LOG"; : >"$KEYSCAN_LOG"
  rm -f "$TMP/tickets/"* "$TMP/probes/"* "$TMP/once/"* "$CO/.git/devbox/last-target" "$TMP/run/devbox/unreachable-"*
}
# $1 the program under client/libexec, then its arguments.
run_client() {
  local prog="$1"
  shift
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_LOCK_WAIT=30 bash "$REPO/client/libexec/$prog" "$@" 2>&1)" || rc=$?
}
verify() { reset_logs; run_client devbox-verify "$@"; }
# The master opens of one host, and the probe verbs it answered.
opens() { awk -v h="$1" '$2 == h' "$OPEN_LOG" | wc -l | tr -d ' '; }
probes() { grep -c "devbox-gate@$1 probe " "$SSH_LOG" || true; }
# The time of the master open number $2 of host $1, and of its first event $2.
open_time() { awk -v h="$1" -v n="$2" '$2 == h && ++i == n { print $1; exit }' "$OPEN_LOG"; }
event_time() { awk -v h="$1" -v e="$2" '$2 == h && $3 == e { print $1; exit }' "$HOLD_LOG"; }
# $3 <= $2 - $1 < $4, in seconds with fractions.
gap_ok() { awk -v a="$1" -v b="$2" -v lo="$3" -v hi="$4" 'BEGIN { d = b - a; exit !(a != "" && b != "" && d >= lo && d < hi) }'; }
# A probe line of this client's protocol, with $2 the queue estimate and $3
# the health, a fresh `ok` unless named.
probe_line() {
  devbox_probe_line "${1:-$PROTO $FP}" "$2" "$(date +%s) ${3:-ok}" "$(date +%s)"
}
# A ticket goes when the host sees its session gone, a poll after the client
# killed that ssh, so the count is read once no ticket is left or after 3 s.
tickets_left() {
  local i=0
  while [ "$i" -lt 30 ] && [ -n "$(find "$TMP/tickets" -type f)" ]; do sleep 0.1; i=$((i + 1)); done
  find "$TMP/tickets" -type f | wc -l | tr -d ' '
}

# ═══ D1, D2: an unreachable target that answers again is joined ═════════════
#
# vps2 times out once, at the selection, and answers every probe after it.
# lan1 and vps1 never grant. The run joins vps2 at the next pass, and the gate
# runs there.
reset_logs
: >"$TMP/once/$A_VPS2"
FAKE_UNREACHABLE_ONCE="$TMP/once" FAKE_GRANT="$A_LAN1:never $A_VPS1:never" run_client devbox-verify
assert_eq "0" "$rc" "D1: a run that skipped vps2 completes"
assert_ok "D1: the selection skipped vps2 as unreachable" contains "==> devbox: vps2 unreachable (no answer in 3s)" "$out"
assert_eq "2" "$(opens "$A_VPS2")" "D1: vps2 got a second probe, though the unreachable cache held its first"
assert_ok "D1: within one interval of the joins ($(open_time "$A_VPS2" 1), $(open_time "$A_VPS2" 2))" \
  gap_ok "$(open_time "$A_VPS2" 1)" "$(open_time "$A_VPS2" 2)" 0 3
assert_ok "D2: the late target is named" contains "==> devbox: vps2 answered again, so this run joins it too" "$out"
assert_ok "D2: and joined with its pool state" contains "==> devbox: queuing on vps2: 0/20 tokens, 0/4 jobs, 0 waiting: this ask fits now" "$out"
assert_ok "D2: the gate runs on vps2, the first that granted" contains "GATE RAN ON $A_VPS2" "$out"
assert_ok "D2: the grant names the joins it ended" \
  grep -qE '^==> devbox: granted 4 tokens on vps2 lane 1 after [0-9]+s \(also asked lan1, vps1\)$' <<<"$out"
assert_eq "0" "$(tickets_left)" "D2: the joins of lan1 and vps1 ended, and no queue keeps a ticket"
assert_eq "1" "$(probes "$A_LAN1")" "D1: a joined target is not probed again"

# ═══ D1: an unhealthy target that turns healthy is joined ════════════════════
reset_logs
probe_line "" "now 0 3 0/20 0/4 0" "degraded disk 93%" >"$TMP/probes/$A_VPS1.once"
FAKE_PROBE_DIR="$TMP/probes" FAKE_GRANT="$A_LAN1:never $A_VPS2:never" run_client devbox-verify
assert_eq "0" "$rc" "D1: a run that skipped a degraded vps1 completes"
assert_ok "D1: the selection skipped vps1 for its health" contains "==> devbox: vps1 skipped: degraded (disk 93%)" "$out"
assert_eq "2" "$(probes "$A_VPS1")" "D1: vps1 was probed again"
assert_ok "D2: and joined once healthy" contains "==> devbox: vps1 answered again, so this run joins it too" "$out"
assert_ok "D2: the gate runs on vps1" contains "GATE RAN ON $A_VPS1" "$out"

# ═══ D3: a final skip is never probed again ══════════════════════════════════
#
# lan1 grants after 4 seconds, vps2 never answers, and vps1 is skipped for one
# final reason. vps2's opens prove that passes ran; vps1 got one probe only.
# Each case resets the logs first, then sets up its reason.
d3() {
  local why="$1"
  run_client devbox-verify
  assert_eq "0" "$rc" "D3 $why: the run completes on lan1"
  assert_ok "D3 $why: the gate ran on lan1" contains "GATE RAN ON $A_LAN1" "$out"
  assert_ok "D3 $why: vps2 was probed again while the run waited ($(opens "$A_VPS2") opens)" test "$(opens "$A_VPS2")" -ge 3
  assert_fail "D3 $why: vps1 was not joined" contains "vps1 answered again" "$out"
}
export FAKE_GRANT="$A_LAN1:4" FAKE_UNREACHABLE="$A_VPS2"
reset_logs
FAKE_REFUSE="$A_VPS1" d3 "password"
assert_ok "D3 password: the skip names it" contains "==> devbox: vps1 skipped: the gate password was refused" "$out"
assert_eq "1" "$(opens "$A_VPS1")" "D3 password: vps1 was asked once"

reset_logs
rm -f "$TMP/fakehome/.config/devbox/known_hosts"
FAKE_KEYSCAN_OTHER="$A_VPS1" d3 "host key"
assert_ok "D3 host key: the skip names it" contains "==> devbox: vps1 skipped: the host key of $A_VPS1 is $GATE_STUB_OTHER_PIN" "$out"
assert_eq "1" "$(grep -c "$A_VPS1\$" "$KEYSCAN_LOG")" "D3 host key: vps1 was scanned once"
assert_eq "0" "$(opens "$A_VPS1")" "D3 host key: and never sent the password"

d3_probe() { reset_logs; printf '%s\n' "$1" >"$TMP/probes/$A_VPS1.probe"; }
d3_probe "$(probe_line "99 $FP" "now 0 3 0/20 0/4 0")"
FAKE_PROBE_DIR="$TMP/probes" d3 "protocol"
assert_ok "D3 protocol: the skip names it" contains "==> devbox: vps1 skipped: the protocol integers differ" "$out"
assert_eq "1" "$(probes "$A_VPS1")" "D3 protocol: vps1 was probed once"

d3_probe "$(probe_line "" "never - 3 0/1 0/4 0")"
FAKE_PROBE_DIR="$TMP/probes" d3 "never"
assert_ok "D3 never: the skip names it" contains "==> devbox: vps1 skipped: its pool holds 1 token(s) in all" "$out"
assert_eq "1" "$(probes "$A_VPS1")" "D3 never: vps1 was probed once"

write_config 'DEVBOX_REQUIRES=psql'
reset_logs
FAKE_REQUIRES_FAIL="$A_VPS1" d3 "image"
assert_ok "D3 image: the skip names it" contains "==> devbox: vps1 skipped: its workspace image does not satisfy DEVBOX_REQUIRES" "$out"
assert_eq "1" "$(probes "$A_VPS1")" "D3 image: vps1 was probed once"
assert_eq "1" "$(grep -c "devbox-gate@$A_VPS1 check-requires " "$SSH_LOG")" "D3 image: and its image asked once"
write_config
unset FAKE_UNREACHABLE

# --target probes nothing else while its target fits now, and a run with the
# probe turned off probes once. tests/test-target-select.sh holds a forced
# target that queues, whose hint probes the others once.
verify --target lan1
assert_eq "0" "$rc" "D3: --target lan1 completes"
assert_eq "0" "$(($(opens "$A_VPS1") + $(opens "$A_VPS2")))" "D3: --target lan1 probes no other target, before or while it waits"
write_env 'DEVBOX_REJOIN_SECONDS=0'
FAKE_UNREACHABLE="$A_VPS2" verify
assert_eq "0" "$rc" "DEVBOX_REJOIN_SECONDS=0: the run completes"
assert_eq "1" "$(opens "$A_VPS2")" "DEVBOX_REJOIN_SECONDS=0: an unreachable target is asked once"
write_env
unset FAKE_GRANT

# ═══ D4: no probe during the grace, and the ceiling from the first join ══════
#
# lan1 ran this worktree last. With a 3-second grace the run waits on lan1
# alone, and vps2, which timed out once, is probed again only after the grace.
reset_logs
write_env 'DEVBOX_REJOIN_SECONDS=1' 'DEVBOX_AFFINITY_GRACE=3' 'DEVBOX_MAX_QUEUE_WAIT=20'
mkdir -p "$CO/.git/devbox"
printf 'lan1\n' >"$CO/.git/devbox/last-target"
: >"$TMP/once/$A_VPS2"
FAKE_UNREACHABLE_ONCE="$TMP/once" FAKE_GRANT="$A_LAN1:never $A_VPS1:never" run_client devbox-verify
assert_eq "0" "$rc" "D4: a run with a grace and a skipped target completes"
assert_ok "D4: it waited on lan1 alone" contains "waiting up to 3s on lan1 alone" "$out"
assert_ok "D4: vps2 was probed again only after the grace ($(event_time "$A_LAN1" lock), $(open_time "$A_VPS2" 2))" \
  gap_ok "$(event_time "$A_LAN1" lock)" "$(open_time "$A_VPS2" 2)" 2.9 8
assert_ok "D4: the grace line comes before the late join" \
  awk '/within the grace/ { g = NR } /vps2 answered again/ { j = NR } END { exit !(g && j && g < j) }' <<<"$out"
assert_ok "D4: and the gate ran on vps2" contains "GATE RAN ON $A_VPS2" "$out"

# A 4-second ceiling and a 2-second interval: vps2 joins about 2 seconds after
# the first join, and the wait still ends 4 seconds after the first join, not 4
# after vps2's.
reset_logs
write_env 'DEVBOX_REJOIN_SECONDS=2' 'DEVBOX_MAX_QUEUE_WAIT=4'
: >"$TMP/once/$A_VPS2"
FAKE_UNREACHABLE_ONCE="$TMP/once" FAKE_GRANT="$A_LAN1:never $A_VPS1:never $A_VPS2:never" run_client devbox-verify
assert_eq "8" "$rc" "D4: no grant within the ceiling exits 8"
assert_ok "D4: vps2 was joined late" contains "==> devbox: vps2 answered again, so this run joins it too" "$out"
assert_ok "D4: the ceiling names every queue, the late one too" \
  contains "gave up waiting for tokens on lan1 vps1 vps2 after 4s" "$out"
t_first="$(event_time "$A_LAN1" lock)"; t_late="$(event_time "$A_VPS2" lock)"; t_left="$(event_time "$A_LAN1" left)"
assert_ok "D4: vps2 joined after the first join ($t_first, $t_late)" gap_ok "$t_first" "$t_late" 1 4
assert_ok "D4: the queues were left 4 seconds after the first join ($t_first, $t_left)" gap_ok "$t_first" "$t_left" 3.5 5.5
assert_eq "0" "$(tickets_left)" "D4: no queue keeps a ticket of this run"
write_env

# ═══ a pass still running does not hold the grant ════════════════════════════
#
# vps2 accepts the probe and never answers it. Each pass then runs up to the
# 3-second answer limit in the background, while lan1 grants after 2 seconds.
reset_logs
t0="$SECONDS"
FAKE_STALL="$A_VPS2" DEVBOX_PROBE_ANSWER_SECONDS=3 FAKE_GRANT="$A_LAN1:2 $A_VPS1:never" run_client devbox-verify
assert_eq "0" "$rc" "a run with a pass in flight completes"
assert_ok "the selection skipped vps2 for its answer" contains "vps2 unreachable (no answer to probe in 3s)" "$out"
assert_ok "a pass was running at the grant" test "$(probes "$A_VPS2")" -ge 2
assert_ok "go followed the grant at once ($(event_time "$A_LAN1" held), $(event_time "$A_LAN1" go))" \
  gap_ok "$(event_time "$A_LAN1" held)" "$(event_time "$A_LAN1" go)" 0 2
assert_ok "and the run did not wait for the pass to end" test "$((SECONDS - t0))" -lt 12

# ═══ W: a run with no eligible target waits for an unhealthy one to clear ════
#
# MEASURED before it: two hosts of one list crossed their disk collector's
# trigger in the same minute, and each watchdog wrote `degraded disk` while the
# collector ran. Both were healthy again within 4 minutes, and every gate
# started in that window exited 8 at once.
degraded() { probe_line "" "now 0 3 0/20 0/4 0" "degraded disk 9${2:-3}%" >"$TMP/probes/$1"; }
WAIT_LINE="==> devbox: no target can take this gate now, so this run waits up to 20s for one to clear, and probes lan1 vps1 vps2 again every 1s: lan1 skipped: degraded (disk 93%); vps1 skipped: degraded (disk 94%); vps2 skipped: degraded (disk 95%)"

# Every target degraded at the selection; vps1 is healthy at its next probe.
reset_logs
degraded "$A_LAN1.probe" 3; degraded "$A_VPS1.once" 4; degraded "$A_VPS2.probe" 5
FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify
assert_eq "0" "$rc" "W1: a run whose every target was degraded completes once one clears"
assert_eq "1" "$(grep -cxF "$WAIT_LINE" <<<"$out")" "W1: one line names the wait, each target and its reason"
assert_ok "W1: vps1 is joined once healthy" contains "==> devbox: vps1 answered again, so this run joins it too" "$out"
assert_ok "W1: the gate ran on vps1" contains "GATE RAN ON $A_VPS1" "$out"
assert_fail "W1: no exit-8 refusal" contains "no target can take this gate:" "$out"
assert_eq "1" "$(grep -c 'answered again' <<<"$out")" "W1: one late join line, not one per pass"

# Every target degraded through the whole ceiling: exit 8, with each reason.
reset_logs
write_env 'DEVBOX_REJOIN_SECONDS=1' 'DEVBOX_MAX_QUEUE_WAIT=3'
degraded "$A_LAN1.probe" 3; degraded "$A_VPS1.probe" 4; degraded "$A_VPS2.probe" 5
t0="$SECONDS"
FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify
assert_eq "8" "$rc" "W2: no target clears within the ceiling: exit 8"
assert_ok "W2: it waited the ceiling first" contains "this run waits up to 3s for one to clear" "$out"
assert_ok "W2: and says the wait ran out" contains "devbox verify: no target cleared within the wait of 3s." "$out"
assert_ok "W2: the refusal names lan1 and its last reason" contains "  lan1 skipped: degraded (disk 93%)" "$out"
assert_ok "W2: and vps2" contains "  vps2 skipped: degraded (disk 95%)" "$out"
assert_ok "W2: each target was probed again while it waited ($(probes "$A_VPS1") probes)" test "$(probes "$A_VPS1")" -ge 2
assert_ok "W2: within a few seconds of the ceiling ($((SECONDS - t0))s)" test "$((SECONDS - t0))" -lt 12
assert_fail "W2: nothing ran" contains "GATE RAN" "$out"
write_env

# A mix: lan1 can never grant, which is final, vps2 does not answer, and vps1
# is degraded once. The run waits for vps1, and the line names all three.
reset_logs
probe_line "" "never - 3 0/1 0/4 0" >"$TMP/probes/$A_LAN1.probe"
degraded "$A_VPS1.once" 4
FAKE_UNREACHABLE="$A_VPS2" FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify
assert_eq "0" "$rc" "W3: a mix with one unhealthy target waits, and completes"
assert_ok "W3: the line probes vps1 and vps2, not lan1" contains "and probes vps1 vps2 again every 1s: lan1 skipped: its pool holds 1 token(s) in all" "$out"
assert_ok "W3: the gate ran on vps1" contains "GATE RAN ON $A_VPS1" "$out"
assert_eq "1" "$(probes "$A_LAN1")" "W3: the final target was probed once"

# No unhealthy target: lan1 and vps1 can never grant, vps2 does not answer.
# Nothing can clear the first two, and an unreachable target alone is no
# reason to wait, so the run exits 8 at once, as before.
reset_logs
probe_line "" "never - 3 0/1 0/4 0" >"$TMP/probes/$A_LAN1.probe"
probe_line "" "never - 3 0/1 0/4 0" >"$TMP/probes/$A_VPS1.probe"
t0="$SECONDS"
FAKE_UNREACHABLE="$A_VPS2" FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify
assert_eq "8" "$rc" "W4: final classes and an unreachable target exit 8"
assert_fail "W4: with no wait" contains "for one to clear" "$out"
assert_eq "1" "$(opens "$A_VPS2")" "W4: and no second probe"
assert_ok "W4: at once ($((SECONDS - t0))s)" test "$((SECONDS - t0))" -lt 5

# --target vps1, degraded once: the run waits for vps1 alone, and no other
# target is probed.
reset_logs
degraded "$A_VPS1.once" 4
FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify --target vps1
assert_eq "0" "$rc" "W3: --target vps1, degraded at the selection, completes"
assert_ok "W3: it waited for vps1 alone" contains "and probes vps1 again every 1s: vps1 skipped: degraded (disk 94%)" "$out"
assert_ok "W3: the gate ran on vps1" contains "GATE RAN ON $A_VPS1" "$out"
assert_eq "0" "$(($(opens "$A_LAN1") + $(opens "$A_VPS2")))" "W3: no other target was probed"

# --target lan1 with an image that lacks a requirement exits 6 at once.
write_config 'DEVBOX_REQUIRES=psql'
FAKE_REQUIRES_FAIL="$A_LAN1" verify --target lan1
assert_eq "6" "$rc" "W4: a target skipped for its image alone exits 6"
assert_fail "W4: with no wait" contains "for one to clear" "$out"
write_config

# DEVBOX_QUEUE_FULL_ACTION=local keeps rule 5: every target degraded, and the
# gate runs on this laptop at once.
reset_logs
write_env 'DEVBOX_REJOIN_SECONDS=1' 'DEVBOX_MAX_QUEUE_WAIT=20' 'DEVBOX_QUEUE_FULL_ACTION=local'
degraded "$A_LAN1.probe" 3; degraded "$A_VPS1.probe" 4; degraded "$A_VPS2.probe" 5
FAKE_PROBE_DIR="$TMP/probes" run_client devbox-verify
assert_eq "0" "$rc" "W5: the local action runs the gate here"
assert_ok "W5: on this laptop" contains "LOCAL GATE RAN" "$out"
assert_fail "W5: with no wait" contains "for one to clear" "$out"
assert_eq "1" "$(probes "$A_VPS1")" "W5: and no second probe"
write_env

# devbox status lists a waiting run, and a TERM or a cancel still ends it.
# $1 the output file. Sets BG_PID, the pid of devbox-verify itself.
bg_verify() {
  (cd "$CO" && exec env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_LOCK_WAIT=30 FAKE_PROBE_DIR="$TMP/probes" bash "$REPO/client/libexec/devbox-verify") >"$1" 2>&1 &
  BG_PID=$!
}
# The first line of BG_PID's run file once its phase is `wait`, within 10 s.
RUNFILE_LINE=""
wait_phase() {
  local i=0 f="$TMP/run/devbox/runs/$BG_PID" phase
  RUNFILE_LINE=""
  while [ "$i" -lt 100 ]; do
    if [ -f "$f" ]; then
      IFS= read -r RUNFILE_LINE <"$f" || true
      read -r _ _ phase _ <<<"$RUNFILE_LINE"
      [ "$phase" != wait ] || return 0
    fi
    sleep 0.1; i=$((i + 1))
  done
  return 1
}
reset_logs
degraded "$A_LAN1.probe" 3; degraded "$A_VPS1.probe" 4; degraded "$A_VPS2.probe" 5
bg_verify "$TMP/w6.out"
assert_ok "W6: the run file reads phase wait" wait_phase
read -r _ _ w_phase w_targets w_slug _ <<<"$RUNFILE_LINE"
assert_eq "wait lan1+vps1+vps2" "$w_phase $w_targets" "W6: on every target it probes"
assert_ok "W6: with the lane slug of this worktree ($w_slug)" test -n "$w_slug" -a "$w_slug" != -
kill -TERM "$BG_PID"
w_rc=0; wait "$BG_PID" || w_rc=$?
assert_eq "143" "$w_rc" "W6: a TERM during the wait exits 143"
assert_ok "W6: with stopped by SIGTERM" contains "devbox verify: stopped by SIGTERM" "$(cat "$TMP/w6.out")"
assert_fail "W6: and no exit-8 refusal" contains "no target can take this gate:" "$(cat "$TMP/w6.out")"
assert_fail "W6: the run file went with the run" test -e "$TMP/run/devbox/runs/$BG_PID"

bg_verify "$TMP/w7.out"
assert_ok "W7: a second run waits too" wait_phase
c_rc=0
c_out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  bash "$REPO/client/bin/devbox" cancel 2>&1)" || c_rc=$?
w_rc=0; wait "$BG_PID" || w_rc=$?
assert_eq "0" "$c_rc" "W7: devbox cancel stops the waiting gate ($c_out)"
assert_eq "14" "$w_rc" "W7: the cancelled wait exits 14"
assert_ok "W7: and says a newer gate cancelled it" contains "cancelled by a newer gate of this checkout" "$(cat "$TMP/w7.out")"

# ═══ R2: DEVBOX_REJOIN_SECONDS is a whole number ═════════════════════════════
for bad in -1 1.5 soon ""; do
  write_env "DEVBOX_REJOIN_SECONDS=$bad"
  verify
  assert_eq "2" "$rc" "R2: DEVBOX_REJOIN_SECONDS='$bad' is refused with exit 2"
  assert_ok "R2: by name, with the file" contains "$CO/.devbox.env: DEVBOX_REJOIN_SECONDS is '$bad'" "$out"
  assert_eq "0" "$(wc -l <"$OPEN_LOG" | tr -d ' ')" "R2: before any target is asked"
done
write_env

# ═══ D5: a client older than the checkout's pin says so ══════════════════════
read -r RUNNING <"$REPO/VERSION"
NEWER="$((${RUNNING%%.*} + 1)).0.0"
LINE="==> devbox: this worktree runs devbox-client $RUNNING, and the checkout pins $NEWER; install the dependencies again"
pin_json() { printf '{\n  "devDependencies": {\n    "@launchwrighthq/devbox-client": "%s"\n  }\n}\n' "$1" >"$CO/package.json"; }
d5() {
  local what="$1" want="$2"
  shift 2
  verify --target lan1
  assert_eq "0" "$rc" "D5 $what: the run completes"
  assert_eq "$want" "$(grep -c '^==> devbox: this worktree runs devbox-client ' <<<"$out")" "D5 $what: $want version line"
  rm -f "$CO/package.json" "$CO/pyproject.toml"
}
pin_json "github:launchwrighthq/devbox-client#v$NEWER"; d5 "a package.json tag" 1
assert_ok "D5: the line names both versions and the repair" contains "$LINE" "$out"
assert_ok "D5: before the selection" awk '/this worktree runs devbox-client/ { v = NR } /queuing on lan1/ { q = NR } END { exit !(v && q && v < q) }' <<<"$out"
pin_json "https://codeload.github.com/launchwrighthq/devbox-client/tar.gz/refs/tags/v$NEWER"; d5 "a refs/tags URL" 1
assert_ok "D5: the URL's version is read" contains "$LINE" "$out"
pin_json "$NEWER"; d5 "a plain version" 1
printf '[project.optional-dependencies]\ndev = ["pytest", "devbox-client @ git+https://github.com/launchwrighthq/devbox-client@v%s"]\n' "$NEWER" \
  >"$CO/pyproject.toml"
d5 "a pyproject requirement" 1
assert_ok "D5: the requirement's version is read" contains "$LINE" "$out"
d5 "no pin" 0
pin_json "github:launchwrighthq/devbox-client#v$RUNNING"; d5 "a pin equal to the client" 0
pin_json "github:launchwrighthq/devbox-client#v0.1.0"; d5 "an older pin" 0
pin_json "github:launchwrighthq/devbox-client#main"; d5 "a branch" 0
printf '{ "devDependencies": ' >"$CO/package.json"; d5 "a package.json cut short" 0
# devbox run goes through the same path.
pin_json "$NEWER"
reset_logs
run_client devbox-run --target lan1 -- true
rm -f "$CO/package.json"
assert_eq "0" "$rc" "D5: devbox run completes"
assert_eq "1" "$(grep -cF "$LINE" <<<"$out")" "D5: devbox run prints the line once"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
