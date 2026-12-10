#!/bin/bash
# server/install.sh: the host keys of the late-binding queue, and the swap step.
#
# MEASURED: no host had swap. When RAM ran out the kernel's only move was a kill,
# and it killed test workers in several workspaces and the shared broker. The
# pool now admits by a fixed headroom, and that is safe only because every host
# has swap and every workspace a soft limit
# (docs/specs/2026-11-13-late-binding-queue-design.md section 7). So this file
# proves three things:
#
#   the keys   each one install.sh records reaches /etc/devbox/config where its
#              reader looks, adopted from the host or refused like the others
#   the swap   the script install.sh sends, REPLAYED against a fake /proc/swaps,
#              df, swapon, mkswap and sysctl, leaves a 0600 file, an fstab line
#              and the sysctl file, keeps a host's own swap, refuses a file that
#              reaches the rescue trigger, and fails on a swapon that fails
#   the run    a failing swap step ends the install with provision: FAILED, and
#              DEVBOX_SWAP_SIZE=0 sends no swap step at all
#
# Hermetic. A fake ssh records every script install.sh pipes to `bash -s`, the
# replay runs those scripts against paths under one mktemp -d, and nothing here
# runs as root or touches this machine's swap.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# ── the fake host ────────────────────────────────────────────────────────────
mkdir -p "$TMP/bin" "$TMP/remote"
SSH_LOG="$TMP/ssh.log"; SSH_N="$TMP/ssh.n"; REMOTE_DIR="$TMP/remote"
export SSH_LOG SSH_N REMOTE_DIR
# The host-key read answers FAKE_HOST_KEYS, one KEY=value per line, as a host
# whose /etc/devbox/config records those. The swap script answers
# FAKE_SWAP_OUT and exits FAKE_SWAP_RC. Every script is kept with the command
# that ran it, so the replays below run it as the remote shell would.
#
# `bash -s` is matched FIRST. The config write carries its host keys as
# KEY=value words in its command, so a case on a key name placed above it took
# the write for the host-key read and never kept its script.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    printf '%s' "${*: -1}" >"$REMOTE_DIR/$n.cmd"
    cat >"$REMOTE_DIR/$n.in"
    if grep -q swapfile-devbox "$REMOTE_DIR/$n.in"; then
      [ -z "${FAKE_SWAP_OUT-}" ] || printf '%s\n' "$FAKE_SWAP_OUT"
      exit "${FAKE_SWAP_RC:-0}"
    fi ;;
  *DEVBOX_HOLD_PREP_SECONDS*) printf '%s' "${FAKE_HOST_KEYS-}" ;;
  *'printf %s "${DEVBOX_RESCUE_TRIGGER_PCT:-}"'*) printf '%s' "${FAKE_HOST_TRIGGER-}" ;;
  *'printf %s "${DEVBOX_RESCUE_TARGET_PCT:-}"'*) printf '%s' "${FAKE_HOST_TARGET-}" ;;
  *"cap %s"*) printf 'cap \njobs 3\ntotal 67108864\n' ;;
esac
exit 0
FAKE
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/scp"
chmod +x "$TMP/bin/ssh" "$TMP/bin/scp"

inst_out=""; inst_rc=0
run_install() {
  : >"$SSH_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  inst_rc=0
  inst_out="$(env PATH="$TMP/bin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)" || inst_rc=$?
}
# The number of the script that contains $1, or nothing.
script_no() {
  local f
  for f in "$REMOTE_DIR"/*.in; do
    [ -f "$f" ] && grep -qF -- "$1" "$f" && { f="${f##*/}"; printf '%s' "${f%.in}"; return 0; }
  done
  return 1
}

# The config write, replayed exactly as the remote shell runs it, against a
# copy of /etc/devbox under the mktemp -d: tests/test-workspace-memory.sh's
# reason holds here too, a grep over the script text passes on a write that a
# filters line strips straight back out. The write runs `chown root:root` on its
# temp file, which no user but root may do, so a stub answers for it.
mkdir -p "$TMP/replaybin"
printf '#!/bin/bash\nexit 0\n' >"$TMP/replaybin/chown"
chmod +x "$TMP/replaybin/chown"
replay_config_write() {
  local n
  rm -rf "${TMP:?}/etc"; mkdir -p "$TMP/etc"
  if [ -n "${1-}" ]; then printf '%s\n' "$1" >"$TMP/etc/config"; fi
  n="$(script_no 'Written by devbox server install')" || return 1
  sed "s#/etc/devbox#$TMP/etc#g" "$REMOTE_DIR/$n.in" >"$TMP/replay.sh"
  ( PATH="$TMP/replaybin:$PATH" bash -c "$(cat "$REMOTE_DIR/$n.cmd")" <"$TMP/replay.sh" ) || return 1
}
written() { cat "$TMP/etc/config" 2>/dev/null; }

# ── R19: every key reaches the file, where its reader looks ──────────────────
run_install --workspace-image fixture-workspace:latest \
  --hold-prep-seconds 600 --idle-cpus=2 --cpu-limit 0 --memory-headroom 10g \
  --workspace-memory 16g --workspace-memory-high 14g --health-swap-max-pct 60 --swap-size 8g box
assert_eq 0 "$inst_rc" "a full install with every host key completes against the fake host"
assert_ok "and reports itself green" contains "provision: green" "$inst_out"
assert_ok "the config write reached the host and replays" replay_config_write
cfg="$(written)"
for pair in DEVBOX_HOLD_PREP_SECONDS=600 DEVBOX_IDLE_CPUS=2 DEVBOX_CPU_LIMIT=0 DEVBOX_MEMORY_HEADROOM=10g \
            DEVBOX_WORKSPACE_MEMORY_HIGH=14g DEVBOX_HEALTH_SWAP_MAX_PCT=60 DEVBOX_SWAP_SIZE=8g; do
  assert_ok "/etc/devbox/config holds $pair" grep -qx "$pair" <<<"$cfg"
done
# The readers source the file, so the value they see is the one a shell reads.
assert_eq "600 2 0 10g 14g 60 8g" \
  "$(bash -c '. "$1"; echo "$DEVBOX_HOLD_PREP_SECONDS $DEVBOX_IDLE_CPUS $DEVBOX_CPU_LIMIT $DEVBOX_MEMORY_HEADROOM $DEVBOX_WORKSPACE_MEMORY_HIGH $DEVBOX_HEALTH_SWAP_MAX_PCT $DEVBOX_SWAP_SIZE"' _ "$TMP/etc/config")" \
  "and a shell that sources it reads every value"
assert_fail "the two ramp keys are never recorded" grep -q 'DEVBOX_MEMORY_RAMP' <<<"$cfg"
assert_fail "and install.sh names neither anywhere" grep -q 'DEVBOX_MEMORY_RAMP' "$REPO/server/install.sh"
assert_ok "the run reports each key with its source" contains "DEVBOX_CPU_LIMIT=0 (from --cpu-limit)" "$inst_out"

# A second provision that passes nothing keeps an operator's line for a key it
# records nothing for, and replaces only what it writes.
replay_config_write 'DEVBOX_IDLE_CPUS=3' >/dev/null
run_install --workspace-image fixture-workspace:latest box
replay_config_write 'DEVBOX_IDLE_CPUS=3'
cfg="$(written)"
assert_ok "a key this run records nothing for keeps the operator's line" grep -qx 'DEVBOX_IDLE_CPUS=3' <<<"$cfg"
assert_ok "DEVBOX_SWAP_SIZE is recorded at the 16g default, so devbox doctor reads it" grep -qx 'DEVBOX_SWAP_SIZE=16g' <<<"$cfg"
assert_eq 1 "$(grep -c '^DEVBOX_SWAP_SIZE=' <<<"$cfg")" "and recorded once"
assert_fail "and no key it was given no value for is written" grep -q 'DEVBOX_HOLD_PREP_SECONDS' <<<"$cfg"

# ── the dry run: options, adoption and refusals ──────────────────────────────
run_install --dry-run --workspace-image fixture-workspace:latest --hold-prep-seconds=300 box
assert_eq 0 "$inst_rc" "the dry run completes"
assert_ok "the =value spelling reaches the plan" contains "DEVBOX_HOLD_PREP_SECONDS: 300 (from --hold-prep-seconds)" "$inst_out"
assert_ok "and the plan says it would write it" contains "would write DEVBOX_HOLD_PREP_SECONDS=300 to /etc/devbox/config" "$inst_out"
assert_ok "an unset key says which reader's default holds" \
  contains "would record no DEVBOX_MEMORY_HEADROOM, so devbox-pool admits a job against the 12g headroom it carries" "$inst_out"
assert_ok "the swap step is in the plan" contains "would give box 16g of swap" "$inst_out"
assert_ok "with the trigger it is measured against" contains "the 92% rescue trigger" "$inst_out"
assert_fail "and no swap script is sent on a dry run" grep -q 'bash -s' "$SSH_LOG"

FAKE_HOST_KEYS=$'DEVBOX_CPU_LIMIT=0\nDEVBOX_SWAP_SIZE=32g\nNOT_A_KEY=1' run_install --dry-run --workspace-image fixture-workspace:latest box
assert_ok "a key the host records is kept" contains "DEVBOX_CPU_LIMIT: 0 (already set in /etc/devbox/config)" "$inst_out"
assert_ok "and reported unchanged" contains "would leave DEVBOX_SWAP_SIZE=32g in /etc/devbox/config unchanged" "$inst_out"
FAKE_HOST_KEYS='DEVBOX_CPU_LIMIT=0' run_install --dry-run --workspace-image fixture-workspace:latest --cpu-limit 1 box
assert_ok "the option beats the host's value" contains "DEVBOX_CPU_LIMIT: 1 (from --cpu-limit)" "$inst_out"

for bad in "--hold-prep-seconds 0900" "--idle-cpus 0" "--cpu-limit 2" "--memory-headroom 12gb" \
           "--workspace-memory-high 0" "--health-swap-max-pct 100" "--swap-size 16g;id" "--swap-size 2048g"; do
  # shellcheck disable=SC2086  # each case is an option and its value, split on purpose
  run_install --dry-run --workspace-image fixture-workspace:latest $bad box
  assert_eq 2 "$inst_rc" "install.sh refuses $bad"
done
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_SWAP_SIZE '2048g'" "$inst_out"
FAKE_HOST_KEYS='DEVBOX_IDLE_CPUS=01' run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq 2 "$inst_rc" "a bad value the host records is refused, not carried forward"
# devbox-pool refuses more than four digits of cores on every command.
run_install --dry-run --workspace-image fixture-workspace:latest --idle-cpus 10000 box
assert_eq 2 "$inst_rc" "an idle CPU count devbox-pool would refuse is refused"
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_IDLE_CPUS '10000'" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --idle-cpus 9999 box
assert_eq 0 "$inst_rc" "and four digits of cores pass"
run_install --dry-run --workspace-image fixture-workspace:latest --workspace-memory 16g --workspace-memory-high 17g box
assert_eq 2 "$inst_rc" "a soft limit above the workspace cap is refused"
assert_ok "and the refusal says why" contains "a soft limit above the kill limit never throttles anything" "$inst_out"

usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
for opt in --hold-prep-seconds --idle-cpus --cpu-limit --memory-headroom --workspace-memory-high --health-swap-max-pct --health-disk-max-pct --swap-size; do
  assert_ok "usage names $opt" contains "$opt" "$usage"
done

# ── the disk limit of the health line ────────────────────────────────────────
#
# MEASURED: the watchdog degraded the host AT the rescue trigger, so a disk that
# crossed it refused every gate while gc-rescue was already freeing it. The
# limit now sits above the trigger, and install.sh refuses a pair that does not.
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq 0 "$inst_rc" "with no disk limit and no trigger, the 95 and 92 the runner carries pass"
assert_ok "the plan says the watchdog's default holds" \
  contains "would record no DEVBOX_HEALTH_DISK_MAX_PCT, so the watchdog reads the health line as degraded at the 95 % of the root filesystem it carries" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --health-disk-max-pct 97 box
assert_eq 0 "$inst_rc" "a disk limit above the trigger passes"
assert_ok "the plan names its value and source" contains "DEVBOX_HEALTH_DISK_MAX_PCT: 97 (from --health-disk-max-pct)" "$inst_out"
assert_ok "and the plan says it would write it" \
  contains "would write DEVBOX_HEALTH_DISK_MAX_PCT=97 to /etc/devbox/config (from --health-disk-max-pct)" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --health-disk-max-pct=100 box
assert_eq 0 "$inst_rc" "100, a full disk only, passes"
run_install --dry-run --workspace-image fixture-workspace:latest --rescue-trigger-pct 85 --rescue-target-pct 70 --health-disk-max-pct 86 box
assert_eq 0 "$inst_rc" "one point above the trigger this run records passes"
run_install --dry-run --workspace-image fixture-workspace:latest --rescue-trigger-pct 85 --rescue-target-pct 70 --health-disk-max-pct 85 box
assert_eq 2 "$inst_rc" "a disk limit equal to the trigger is refused"
assert_ok "and the refusal names both values" \
  contains "refusing DEVBOX_HEALTH_DISK_MAX_PCT 85 against DEVBOX_RESCUE_TRIGGER_PCT 85" "$inst_out"
assert_ok "and the range that passes" contains "set DEVBOX_HEALTH_DISK_MAX_PCT from 86 to 100" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --health-disk-max-pct 90 box
assert_eq 2 "$inst_rc" "a disk limit below the 92 the runner carries, with no trigger recorded, is refused"
assert_ok "and names the runner's 92" contains "refusing DEVBOX_HEALTH_DISK_MAX_PCT 90 against DEVBOX_RESCUE_TRIGGER_PCT 92" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --rescue-trigger-pct 96 --rescue-target-pct 80 box
assert_eq 2 "$inst_rc" "a trigger at or past the 95 default, with no disk limit, is refused"
assert_ok "and names the default and the trigger" \
  contains "refusing DEVBOX_HEALTH_DISK_MAX_PCT 95 against DEVBOX_RESCUE_TRIGGER_PCT 96" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --rescue-trigger-pct 96 --rescue-target-pct 80 --health-disk-max-pct 98 box
assert_eq 0 "$inst_rc" "and passes with a disk limit above it"
FAKE_HOST_TRIGGER=88 FAKE_HOST_TARGET=70 run_install --dry-run --workspace-image fixture-workspace:latest --health-disk-max-pct 88 box
assert_eq 2 "$inst_rc" "the trigger the host records is the one the limit is held above"
assert_ok "and the refusal names it" contains "against DEVBOX_RESCUE_TRIGGER_PCT 88" "$inst_out"
FAKE_HOST_KEYS='DEVBOX_HEALTH_DISK_MAX_PCT=90' run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq 2 "$inst_rc" "a disk limit the host records at or below the trigger is refused, not carried forward"
for bad in 0 101 095 half; do
  run_install --dry-run --workspace-image fixture-workspace:latest --health-disk-max-pct "$bad" box
  assert_eq 2 "$inst_rc" "install.sh refuses --health-disk-max-pct $bad"
done
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_HEALTH_DISK_MAX_PCT 'half'" "$inst_out"
run_install --workspace-image fixture-workspace:latest --health-disk-max-pct 97 box
assert_eq 0 "$inst_rc" "a full install records the disk limit"
assert_ok "the config write replays" replay_config_write
assert_ok "and /etc/devbox/config holds it" grep -qx 'DEVBOX_HEALTH_DISK_MAX_PCT=97' <<<"$(written)"
run_install --workspace-image fixture-workspace:latest --health-disk-max-pct 92 box
assert_eq 2 "$inst_rc" "a full install refuses a disk limit at the trigger"
assert_fail "before the config write is sent" script_no 'Written by devbox server install'
# shellcheck disable=SC2016  # the runner's source line, matched as text, never expanded
assert_ok "the 95 is the runner's own default" \
  grep -qF 'HEALTH_DISK_MAX_PCT="${DEVBOX_HEALTH_DISK_MAX_PCT:-95}"' "$REPO/server/bin/devbox-runner"
assert_ok "and install.sh's copy of it" grep -qx 'RUNNER_HEALTH_DISK_MAX_PCT=95' "$REPO/server/install.sh"

# ── the run: the swap step, its order and its failures ───────────────────────
run_install --workspace-image fixture-workspace:latest --rescue-trigger-pct 85 --rescue-target-pct 70 box
assert_eq 0 "$inst_rc" "a full install sends the swap step"
swap_no="$(script_no swapfile-devbox)"
cfg_no="$(script_no 'Written by devbox server install')"
assert_ok "one script carries the swap step" test -n "$swap_no"
assert_ok "after the config write, so the size is recorded where doctor reads it" test "${swap_no:-0}" -gt "${cfg_no:-99}"
assert_eq "bash -s '16777216' '85'" "$(cat "$REMOTE_DIR/$swap_no.cmd")" \
  "it is sent 16g in kB and the trigger this run records, as two words of digits"
assert_ok "the run names the step" contains "==> swap, DEVBOX_SWAP_SIZE on the root filesystem" "$inst_out"
SWAP_SCRIPT="$(cat "$REMOTE_DIR/$swap_no.in")"
run_install --workspace-image fixture-workspace:latest box
assert_eq "bash -s '16777216' '92'" "$(cat "$REMOTE_DIR/$(script_no swapfile-devbox).cmd")" \
  "with no trigger recorded, the swap is measured against the 92 devbox-runner carries"
# shellcheck disable=SC2016  # the runner's source line, matched as text, never expanded
assert_ok "and that 92 is the runner's own default" \
  grep -qF 'local trigger="${DEVBOX_RESCUE_TRIGGER_PCT:-92}"' "$REPO/server/bin/devbox-runner"
assert_ok "and install.sh's copy of it" grep -qx 'RUNNER_RESCUE_TRIGGER_PCT=92' "$REPO/server/install.sh"

FAKE_SWAP_RC=1 FAKE_SWAP_OUT='failed swapon /swapfile-devbox failed, so this host has less swap than DEVBOX_SWAP_SIZE' \
  run_install --workspace-image fixture-workspace:latest box
assert_eq 1 "$inst_rc" "a swap step that fails fails the install"
assert_ok "with provision: FAILED and the reason" \
  contains "provision: FAILED: swapon /swapfile-devbox failed, so this host has less swap than DEVBOX_SWAP_SIZE" "$inst_out"
assert_fail "and never green" contains "provision: green" "$inst_out"
FAKE_SWAP_RC=255 run_install --workspace-image fixture-workspace:latest box
assert_ok "a host that does not answer the step is named" contains "provision: FAILED: box did not answer the swap step (ssh exit 255)" "$inst_out"

run_install --workspace-image fixture-workspace:latest --swap-size 0 box
assert_eq 0 "$inst_rc" "DEVBOX_SWAP_SIZE=0 installs"
assert_fail "and sends no swap step" script_no swapfile-devbox
assert_ok "and says the swap of the host is skipped" contains "no swap added: DEVBOX_SWAP_SIZE=0" "$inst_out"
replay_config_write
assert_ok "and records the 0 for devbox doctor to read" grep -qx 'DEVBOX_SWAP_SIZE=0' <<<"$(written)"

# ── the swap script on a host, replayed against stub programs ───────────────
#
# Every host path moves under the mktemp -d, and the replay refuses to run if
# one is left: a fixture that reached the real /etc/fstab is the one failure
# this file must never have.
H="$TMP/host"; HB="$TMP/hostbin"
mkdir -p "$H" "$HB"
REPLAY="$(sed -e "s#/proc/swaps#$H/swaps#g" -e "s#/swapfile-devbox#$H/swapfile-devbox#g" \
  -e "s#/etc/fstab#$H/fstab#g" -e "s#/etc/sysctl.d/90-devbox-swap.conf#$H/90-devbox-swap.conf#g" <<<"$SWAP_SCRIPT")"
assert_ok "the swap script was captured" contains "swapfile-devbox" "$SWAP_SCRIPT"
assert_fail "and the replay names no path outside the fixture" grep -qE '(^|[ "=])/(proc|etc)/' <<<"$REPLAY"
cat >"$HB/swapon" <<'STUB'
#!/bin/bash
printf 'swapon %s\n' "$*" >>"$HOST_LOG"
[ -z "${FAKE_SWAPON_RC-}" ] || exit "$FAKE_SWAPON_RC"
# The kernel reports a swap area less its one 4 KiB header page. This stub once
# reported the whole file, so the tests passed while every real host read its
# own right-sized file as too small.
printf '%s file %s 0 -2\n' "$1" "$(( $(stat -c %s "$1") / 1024 - 4 ))" >>"$H/swaps"
STUB
cat >"$HB/swapoff" <<'STUB'
#!/bin/bash
printf 'swapoff %s\n' "$*" >>"$HOST_LOG"
grep -vF "$1 " "$H/swaps" >"$H/swaps.new"; mv "$H/swaps.new" "$H/swaps"
STUB
cat >"$HB/mkswap" <<'STUB'
#!/bin/bash
printf 'mkswap %s %s\n' "$*" "$(stat -c %a "$1")" >>"$HOST_LOG"
exit "${FAKE_MKSWAP_RC:-0}"
STUB
cat >"$HB/sysctl" <<'STUB'
#!/bin/bash
printf 'sysctl %s\n' "$*" >>"$HOST_LOG"
STUB
# Fields: filesystem, 1024-blocks, used, available, capacity, mount point.
cat >"$HB/df" <<'STUB'
#!/bin/bash
printf 'df %s\n' "$*" >>"$HOST_LOG"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake %s %s %s 50%% /\n' "$(( FAKE_USED + FAKE_AVAIL ))" "$FAKE_USED" "$FAKE_AVAIL"
STUB
chmod +x "$HB"/*
export H HOST_LOG="$TMP/host.log"
host_out=""; host_rc=0
# $1 is the size in kB, $2 the trigger.
on_host() {
  : >"$HOST_LOG"
  host_rc=0
  host_out="$(PATH="$HB:$PATH" FAKE_USED="${FAKE_USED:-500000}" FAKE_AVAIL="${FAKE_AVAIL:-500000}" \
    bash -s "$1" "$2" <<<"$REPLAY" 2>&1)" || host_rc=$?
}
printf 'Filename Type Size Used Priority\n' >"$H/swaps"
: >"$H/fstab"

on_host 2048 92
assert_eq 0 "$host_rc" "a host with no swap gains it"
assert_ok "the file exists" test -f "$H/swapfile-devbox"
assert_eq 600 "$(stat -c %a "$H/swapfile-devbox")" "at mode 0600"
assert_ok "and was 0600 already when mkswap read it" grep -q "^mkswap $H/swapfile-devbox 600$" "$HOST_LOG"
assert_eq 2097152 "$(stat -c %s "$H/swapfile-devbox")" "and is the size asked for"
assert_ok "swapon ran on it" grep -qx "swapon $H/swapfile-devbox" "$HOST_LOG"
assert_eq "$H/swapfile-devbox none swap sw 0 0" "$(cat "$H/fstab")" "and /etc/fstab names it, so it survives a reboot"
assert_eq "vm.swappiness=10" "$(cat "$H/90-devbox-swap.conf")" "the sysctl file holds swappiness 10"
assert_ok "and it is applied" grep -qx "sysctl -q -p $H/90-devbox-swap.conf" "$HOST_LOG"
assert_ok "and the step says what it did" contains "created $H/swapfile-devbox at 0600" "$host_out"

on_host 2048 92
assert_eq 0 "$host_rc" "the second run succeeds"
assert_fail "and makes no file again: the active swap is already the size" grep -q '^swapon' "$HOST_LOG"
assert_eq 1 "$(grep -c . "$H/fstab")" "and adds no second fstab line"
assert_ok "and says it kept the file, measured by its own size" contains "kept: the active $H/swapfile-devbox is 2048 kB" "$host_out"
assert_eq 2044 "$(awk -v f="$H/swapfile-devbox" '$1 == f { print $3 }' "$H/swaps")" \
  "while the kernel's figure for it is one header page less"

# The same file with pages in it is still the size asked for. A deploy once
# failed here: it read the file as smaller and refused a resize it did not need.
sed -i "s#^$H/swapfile-devbox file \([0-9]*\) 0 #$H/swapfile-devbox file \1 512 #" "$H/swaps"
on_host 2048 92
assert_eq 0 "$host_rc" "a right-sized file with pages in use is kept"
assert_fail "and nothing is turned off" grep -q '^swapoff' "$HOST_LOG"
sed -i "s#^$H/swapfile-devbox file \([0-9]*\) 512 #$H/swapfile-devbox file \1 0 #" "$H/swaps"

# A swapoff forces every page of the file back into RAM, and on a host whose
# gates page, that is how the kernel comes to kill a process. The file grows
# only while nothing is in it.
sed -i "s#^$H/swapfile-devbox file \([0-9]*\) 0 #$H/swapfile-devbox file \1 512 #" "$H/swaps"
on_host 4096 92
assert_eq 1 "$host_rc" "a larger size is refused while the active file holds paged-out memory"
assert_ok "naming the file, the pages and the way out" \
  contains "failed the active $H/swapfile-devbox is smaller than DEVBOX_SWAP_SIZE and holds 512 kB of paged-out memory" "$host_out"
assert_fail "and turns nothing off" grep -q '^swapoff' "$HOST_LOG"
assert_eq 2097152 "$(stat -c %s "$H/swapfile-devbox")" "and keeps the old file"
sed -i "s#^$H/swapfile-devbox file \([0-9]*\) 512 #$H/swapfile-devbox file \1 0 #" "$H/swaps"
on_host 4096 92
assert_eq 0 "$host_rc" "a larger size replaces the smaller file once nothing is in it"
assert_ok "after a swapoff of the old one" grep -qx "swapoff $H/swapfile-devbox" "$HOST_LOG"
assert_eq 4194304 "$(stat -c %s "$H/swapfile-devbox")" "at the new size"
assert_eq 1 "$(grep -c . "$H/fstab")" "with still one fstab line"

rm -f "$H/swapfile-devbox"; : >"$H/fstab"
printf 'Filename Type Size Used Priority\n/dev/sda3 partition 8388608 0 -2\n' >"$H/swaps"
on_host 4096 92
assert_eq 0 "$host_rc" "a host whose own swap is larger"
assert_fail "keeps it and makes no file" test -e "$H/swapfile-devbox"
assert_eq "" "$(cat "$H/fstab")" "and leaves /etc/fstab alone"
assert_ok "and still sets swappiness" grep -qx "sysctl -q -p $H/90-devbox-swap.conf" "$HOST_LOG"

# R27: the rescue trigger. 1000000 kB of disk, half used: a 400000 kB file takes
# it to 90 %, under a trigger of 92 and at a trigger of 90.
printf 'Filename Type Size Used Priority\n' >"$H/swaps"
FAKE_USED=500000 FAKE_AVAIL=500000 on_host 420000 92
assert_eq 1 "$host_rc" "a file that takes the root filesystem to the trigger is refused"
assert_ok "naming DEVBOX_SWAP_SIZE and the trigger" \
  contains "failed a swap file of 420000 kB takes the root filesystem to 92%, at or past DEVBOX_RESCUE_TRIGGER_PCT 92%" "$host_out"
assert_ok "and the key to lower" contains "lower DEVBOX_SWAP_SIZE, or set it to 0" "$host_out"
assert_fail "and writes nothing" test -e "$H/swapfile-devbox"
FAKE_USED=500000 FAKE_AVAIL=500000 on_host 400000 91
assert_eq 0 "$host_rc" "the same disk takes a file that stays under the trigger"
rm -f "$H/swapfile-devbox"; : >"$H/fstab"
printf 'Filename Type Size Used Priority\n' >"$H/swaps"

FAKE_SWAPON_RC=1 on_host 2048 92
assert_eq 1 "$host_rc" "a swapon that fails fails the step"
assert_ok "with its reason" contains "failed swapon $H/swapfile-devbox failed" "$host_out"
assert_eq "" "$(cat "$H/fstab")" "and records no fstab line for swap that is not there"
rm -f "$H/swapfile-devbox"; : >"$H/fstab"
FAKE_MKSWAP_RC=1 on_host 2048 92
assert_eq 1 "$host_rc" "a mkswap that fails fails the step"
assert_fail "before any swapon" grep -q '^swapon' "$HOST_LOG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
