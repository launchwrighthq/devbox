#!/bin/bash
# server/install.sh records the admission keys (prep-throughput spec, R3).
#
# devbox-pool reads DEVBOX_ADMISSION, DEVBOX_ADMIT_SETTLE and the three pressure
# limits from /etc/devbox/config. A key is real when a program reads it and a
# test proves the read: a capacity key once sat in a deployment config while
# nothing on the host read it. So this file proves each key reaches the file
# where the pool looks, the pool reads it there, and a value the pool would
# refuse on every command is refused before it is written.
#
# Hermetic, on the harness of tests/test-install-swap.sh: a fake ssh keeps every
# script install.sh pipes to `bash -s`, and the config write is replayed against
# a copy of /etc/devbox under one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

mkdir -p "$TMP/bin" "$TMP/remote" "$TMP/replaybin"
SSH_LOG="$TMP/ssh.log"; SSH_N="$TMP/ssh.n"; REMOTE_DIR="$TMP/remote"
export SSH_LOG SSH_N REMOTE_DIR
# `bash -s` first, for the reason tests/test-install-swap.sh gives: the config
# write carries its host keys as KEY=value words in its command.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *"bash -s"*)
    n=$(( $(cat "$SSH_N") + 1 ))
    printf '%s' "$n" >"$SSH_N"
    printf '%s' "${*: -1}" >"$REMOTE_DIR/$n.cmd"
    cat >"$REMOTE_DIR/$n.in" ;;
  *DEVBOX_ADMISSION*) printf '%s' "${FAKE_HOST_KEYS-}" ;;
  *"cap %s"*) printf 'cap \njobs 3\ntotal 67108864\n' ;;
esac
exit 0
FAKE
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/scp"
printf '#!/bin/bash\nexit 0\n' >"$TMP/replaybin/chown"
chmod +x "$TMP/bin/ssh" "$TMP/bin/scp" "$TMP/replaybin/chown"

inst_out=""; inst_rc=0
run_install() {
  : >"$SSH_LOG"; printf '0' >"$SSH_N"; rm -f "$REMOTE_DIR"/*
  inst_rc=0
  inst_out="$(env PATH="$TMP/bin:$PATH" bash "$REPO/server/install.sh" "$@" 2>&1)" || inst_rc=$?
}
replay_config_write() {
  local f n=""
  rm -rf "${TMP:?}/etc"; mkdir -p "$TMP/etc"
  for f in "$REMOTE_DIR"/*.in; do
    [ -f "$f" ] && grep -qF 'Written by devbox server install' "$f" && { n="${f##*/}"; n="${n%.in}"; break; }
  done
  [ -n "$n" ] || return 1
  sed "s#/etc/devbox#$TMP/etc#g" "$REMOTE_DIR/$n.in" >"$TMP/replay.sh"
  ( PATH="$TMP/replaybin:$PATH" bash -c "$(cat "$REMOTE_DIR/$n.cmd")" <"$TMP/replay.sh" ) || return 1
}

# ── every key reaches the file ───────────────────────────────────────────────
run_install --workspace-image fixture-workspace:latest --admission tokens --admit-settle=45 \
  --admit-cpu-idle 30 --admit-memory-pressure 4 --admit-io-pressure=100 box
assert_eq 0 "$inst_rc" "an install with every admission key completes against the fake host"
assert_ok "the config write reached the host and replays" replay_config_write
cfg="$(cat "$TMP/etc/config" 2>/dev/null)"
for pair in DEVBOX_ADMISSION=tokens DEVBOX_ADMIT_SETTLE=45 DEVBOX_ADMIT_CPU_IDLE=30 \
            DEVBOX_ADMIT_MEMORY_PRESSURE=4 DEVBOX_ADMIT_IO_PRESSURE=100; do
  assert_ok "/etc/devbox/config holds $pair" grep -qx "$pair" <<<"$cfg"
done
assert_ok "the run reports each key with its source" contains "DEVBOX_ADMIT_SETTLE=45 (from --admit-settle)" "$inst_out"

# The reader: a copy of the pool whose config path is the replayed file.
mkdir -p "$TMP/fake/server/bin" "$TMP/fake/lib" "$TMP/pool"
cp "$REPO/lib/devbox-lib.sh" "$TMP/fake/lib/"
sed "s#/etc/devbox/config#$TMP/etc/config#g" "$REPO/server/bin/devbox-pool" >"$TMP/fake/server/bin/devbox-pool"
assert_eq "skipped tokens, from DEVBOX_ADMISSION in $TMP/etc/config" \
  "$(env -u DEVBOX_ADMISSION DEVBOX_POOL_DIR="$TMP/pool" bash "$TMP/fake/server/bin/devbox-pool" admission)" \
  "devbox-pool reads the rule from the line install.sh wrote"

# ── a host that records none keeps the pool's own defaults ───────────────────
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq 0 "$inst_rc" "the dry run completes"
assert_ok "an unset rule says the pool's default holds" \
  contains "would record no DEVBOX_ADMISSION, so devbox-pool admits on the pressure rule it carries" "$inst_out"
assert_ok "and so does an unset limit" \
  contains "would record no DEVBOX_ADMIT_CPU_IDLE, so devbox-pool admits while at least the 25 % of all cores it carries are idle" "$inst_out"

# ── the CPU pressure limit is gone ───────────────────────────────────────────
#
# MEASURED: a single fork-heavy gate read high CPU pressure while most of the
# host's cores stood idle, so the pool judges CPU by idle cores and reads
# no CPU pressure. A key nothing reads must not be recorded as if it did.
run_install --dry-run --workspace-image fixture-workspace:latest --admit-cpu-pressure 20 box
assert_eq 2 "$inst_rc" "install.sh refuses --admit-cpu-pressure as an unknown option"
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_fail "and the plan never names DEVBOX_ADMIT_CPU_PRESSURE" contains "DEVBOX_ADMIT_CPU_PRESSURE" "$inst_out"
for f in server/install.sh deploy.sh infra/read.sh server/bin/devbox-pool; do
  assert_eq 0 "$(grep -c 'DEVBOX_ADMIT_CPU_PRESSURE' "$REPO/$f")" "$f names no DEVBOX_ADMIT_CPU_PRESSURE"
done
FAKE_HOST_KEYS=$'DEVBOX_ADMISSION=tokens\nDEVBOX_ADMIT_IO_PRESSURE=15' \
  run_install --dry-run --workspace-image fixture-workspace:latest box
assert_ok "a rule the host records is kept" contains "DEVBOX_ADMISSION: tokens (already set in /etc/devbox/config)" "$inst_out"
assert_ok "and a limit too" contains "would leave DEVBOX_ADMIT_IO_PRESSURE=15 in /etc/devbox/config unchanged" "$inst_out"
FAKE_HOST_KEYS='DEVBOX_ADMISSION=tokens' run_install --dry-run --workspace-image fixture-workspace:latest --admission pressure box
assert_ok "the option beats the host's value" contains "DEVBOX_ADMISSION: pressure (from --admission)" "$inst_out"

# ── a value the pool refuses on every command is never written ───────────────
for bad in "--admission token" "--admission PRESSURE" "--admit-settle 0" "--admit-settle 030" \
           "--admit-cpu-idle 0" "--admit-cpu-idle 101" "--admit-memory-pressure 05" "--admit-io-pressure x"; do
  # shellcheck disable=SC2086  # each case is an option and its value, split on purpose
  run_install --dry-run --workspace-image fixture-workspace:latest $bad box
  assert_eq 2 "$inst_rc" "install.sh refuses $bad"
done
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_ADMIT_IO_PRESSURE 'x'" "$inst_out"
FAKE_HOST_KEYS='DEVBOX_ADMIT_CPU_IDLE=200' run_install --dry-run --workspace-image fixture-workspace:latest box
assert_eq 2 "$inst_rc" "a bad limit the host records is refused, not carried forward"

# ── DEVBOX_SEED_MAX_SECONDS (gate fixes 4.0.1, R2) ───────────────────────────
#
# MEASURED: a seed of a few GiB took longer than 600 s on a host whose disk was busy.
# devbox-runner stops a seed's copy at DEVBOX_SEED_MAX_SECONDS, and reads it
# from /etc/devbox/config, where this file records it beside the admission
# keys. 0 is no limit, so the check takes 0 where --admit-settle does not.
run_install --workspace-image fixture-workspace:latest --seed-max-seconds 900 box
assert_eq 0 "$inst_rc" "an install with --seed-max-seconds completes against the fake host"
assert_ok "the config write replays" replay_config_write
assert_ok "/etc/devbox/config holds DEVBOX_SEED_MAX_SECONDS=900" grep -qx "DEVBOX_SEED_MAX_SECONDS=900" "$TMP/etc/config"
assert_ok "the run reports it with its source" contains "DEVBOX_SEED_MAX_SECONDS=900 (from --seed-max-seconds)" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest --seed-max-seconds=0 box
assert_eq 0 "$inst_rc" "--seed-max-seconds=0, no limit, is taken"
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_ok "an unset limit says the runner's default holds" \
  contains "would record no DEVBOX_SEED_MAX_SECONDS, so devbox-runner stops a seed's copy after the 600 seconds it carries" "$inst_out"
for bad in 0600 -1 soon; do
  run_install --dry-run --workspace-image fixture-workspace:latest --seed-max-seconds "$bad" box
  assert_eq 2 "$inst_rc" "install.sh refuses --seed-max-seconds $bad, which devbox-runner seed refuses"
done
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_SEED_MAX_SECONDS 'soon'" "$inst_out"
# The reader: a copy of the runner whose config path is the replayed file. The
# seed verb refuses a bad value before anything else, so a bad line proves the
# runner read that line.
mkdir -p "$TMP/fake/server/bin"
sed "s#/etc/devbox/config#$TMP/etc/config#g" "$REPO/server/bin/devbox-runner" >"$TMP/fake/server/bin/devbox-runner"
printf 'DEVBOX_SEED_MAX_SECONDS=soon\n' >>"$TMP/etc/config"
seed_err="$(env -u DEVBOX_SEED_MAX_SECONDS bash "$TMP/fake/server/bin/devbox-runner" seed laptop-app-main-a1b2c3 0123456789abcdef app 2>&1 >/dev/null)"
assert_ok "devbox-runner seed reads DEVBOX_SEED_MAX_SECONDS from the file install.sh writes" \
  contains "refusing DEVBOX_SEED_MAX_SECONDS 'soon'" "$seed_err"

# ── DEVBOX_ADMIT_BUSY_DELAY (gate-overload spec, D6) ─────────────────────────
#
# MEASURED: crowded hosts granted first at a short idle moment while another
# host had most of its cores free, and their gates ran two to three times
# slower. devbox-pool holds the head of a busy host's queue for a share of this
# delay, and reads it from /etc/devbox/config. 0 turns the wait off, so the
# check takes 0 where --admit-settle does not.
run_install --workspace-image fixture-workspace:latest --admit-busy-delay 0 box
assert_eq 0 "$inst_rc" "an install with --admit-busy-delay 0 completes against the fake host"
assert_ok "the config write replays" replay_config_write
assert_ok "/etc/devbox/config holds DEVBOX_ADMIT_BUSY_DELAY=0" grep -qx "DEVBOX_ADMIT_BUSY_DELAY=0" "$TMP/etc/config"
assert_ok "the run reports it with its source" contains "DEVBOX_ADMIT_BUSY_DELAY=0 (from --admit-busy-delay)" "$inst_out"
run_install --dry-run --workspace-image fixture-workspace:latest box
assert_ok "an unset delay says the pool's 60 s default holds" \
  contains "would record no DEVBOX_ADMIT_BUSY_DELAY, so devbox-pool holds the head of a busy host's queue for at most the 60 seconds it carries" "$inst_out"
for bad in 060 -1 1000000 soon; do
  run_install --dry-run --workspace-image fixture-workspace:latest --admit-busy-delay "$bad" box
  assert_eq 2 "$inst_rc" "install.sh refuses --admit-busy-delay $bad, which devbox-pool refuses"
done
assert_ok "and the refusal names the key and the value" contains "refusing DEVBOX_ADMIT_BUSY_DELAY 'soon'" "$inst_out"
# The reader: the pool copy above, whose config path is the replayed file. The
# pool refuses a bad value on every command, so a bad line proves it read that
# line.
printf 'DEVBOX_ADMIT_BUSY_DELAY=soon\n' >>"$TMP/etc/config"
pool_err="$(env -u DEVBOX_ADMIT_BUSY_DELAY DEVBOX_POOL_DIR="$TMP/pool" bash "$TMP/fake/server/bin/devbox-pool" admission 2>&1 >/dev/null)"
assert_ok "devbox-pool reads DEVBOX_ADMIT_BUSY_DELAY from the file install.sh writes" \
  contains "refusing 'soon' as DEVBOX_ADMIT_BUSY_DELAY, from DEVBOX_ADMIT_BUSY_DELAY in $TMP/etc/config" "$pool_err"

usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
for opt in --admission --admit-settle --admit-busy-delay --admit-cpu-idle --admit-memory-pressure --admit-io-pressure --seed-max-seconds; do
  assert_ok "usage names $opt" contains "$opt" "$usage"
done

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
