#!/bin/bash
# The fixture of the admission-on-pressure tests (docs/specs/2026-11-15-prep-throughput-design.md
# section 4, rows D5 to D8), sourced by tests/test-pool-pressure*.sh.
#
# MEASURED with DEVBOX_CPU_LIMIT=0: the share of tokens granted ran far above
# the share of cores in use, and hosts held every token with a run queued while
# they used a fraction of their cores. A token is a number each project guesses, and the host already reports
# what is short: its idle cores in /proc/stat, and its memory and I/O stalls in
# /proc/pressure. So the pool admits on those, one grant at a time, hands out a
# worker hint, and weighs running gates by age.
#
# Hermetic. A copy of the pool reads fixture pressure files, a fixture
# /proc/stat that a background writer keeps moving at a chosen idle share, a
# fixture meminfo and a fixture config; nproc is a stub that answers
# FAKE_CORES; docker is a stub that knows the containers a file makes; and
# the cgroup is a fixture tree under DEVBOX_CGROUP_ROOT, which the library
# reads at each call.
#
# MEASURED: these cases ran as one file of about 90 s, and tests/run-tests.sh
# stops a file at 120 s, so a loaded machine timed the file out. Each file of
# related cases now builds this fixture for itself.
#
# The sourcing file sets `set -uo pipefail`, enters tests/ and sources
# tests/lib.sh first.
# shellcheck disable=SC2034  # the sourcing test files read these
REPO="$(cd .. && pwd)"
POOL_SRC="$REPO/server/bin/devbox-pool"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
PRESS="$TMP/pressure"
# The operator's drain, absent unless a case writes it.
DRAIN="$TMP/drain"
STAT="$TMP/stat"
CONF="$TMP/config"
MEMFIX="$TMP/meminfo"
CG="$TMP/cgroup"
KNOWN="$TMP/containers"
OUT="$TMP/out"
POOL="$TMP/pool"
LIVE=()
WRITER=""
cleanup() {
  stop_fixture_jobs "$OUT" ${LIVE[@]+"${LIVE[@]}"} ${WRITER:+"$WRITER"}
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/fake/server/bin" "$TMP/fake/lib" "$TMP/bin" "$PRESS" "$CG" "$KNOWN" "$OUT" "$POOL"
cp "$REPO/lib/devbox-lib.sh" "$TMP/fake/lib/devbox-lib.sh"
sed -e "s#^PRESSURE_DIR=/proc/pressure\$#PRESSURE_DIR=$PRESS#" \
    -e "s#^PROC_STAT=/proc/stat\$#PROC_STAT=$STAT#" \
    -e "s#^MEMINFO=/proc/meminfo\$#MEMINFO=$MEMFIX#" \
    -e "s#/etc/devbox/config#$CONF#g" \
    -e "s#^DRAIN_FILE=/etc/devbox/drain\$#DRAIN_FILE=$DRAIN#" "$POOL_SRC" >"$TMP/fake/server/bin/devbox-pool"
FAKE_POOL="$TMP/fake/server/bin/devbox-pool"

# 64 GiB available and no swap, so the memory rule never refuses here.
printf 'MemTotal:       67108864 kB\nMemFree:        67108864 kB\nMemAvailable:   67108864 kB\nSwapTotal:      0 kB\nSwapFree:       0 kB\n' >"$MEMFIX"
: >"$CONF"

# shellcheck disable=SC2016  # expanded by the stub when it runs, never here
printf '#!/bin/bash\necho "${FAKE_CORES:-16}"\n' >"$TMP/bin/nproc"
# The docker stub of tests/test-pool-cpu-limit.sh: `inspect` answers the id of a
# container a file made, and `exec` drops its flags and runs the command.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "${1-}" in
  inspect)
    if [ "${3-}" = '{{.State.Running}}' ]; then echo true; exit 0; fi
    [ -r "$KNOWN/${4-}" ] || { echo "Error: No such object: ${4-}" >&2; exit 1; }
    cat "$KNOWN/$4"; exit 0 ;;
  exec)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -e|-u|-w|--env-file) shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    shift
    exec "$@" ;;
esac
exit 1
STUB
chmod +x "$TMP/bin/nproc" "$TMP/bin/docker"

# $1 cpu some, $2 memory some, $3 io full, $4 io some (default: $3), each as
# the kernel prints avg10. Every file carries both lines, as kernel 6 writes.
# The cpu file is written so a case can set it high and show the pool never
# reads it.
pressure() {
  local io_some="${4:-$3}"
  printf 'some avg10=%s avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' "$1" >"$PRESS/cpu"
  printf 'some avg10=%s avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' "$2" >"$PRESS/memory"
  printf 'some avg10=%s avg60=0.00 avg300=0.00 total=0\nfull avg10=%s avg60=0.00 avg300=0.00 total=0\n' "$io_some" "$3" >"$PRESS/io"
}

EXTRA=()
# DEVBOX_ADMIT_BUSY_DELAY=0, the rule before the busy wait, which the cases
# here assert. tests/test-pool-busy-wait.sh tests the wait.
penv() {
  PENV=(PATH="$TMP/bin:$PATH" DEVBOX_POOL_DIR="$POOL" DEVBOX_POOL_POLL=1 DEVBOX_MAX_JOBS=6
    DEVBOX_ADMIT_SETTLE=1 DEVBOX_ADMIT_BUSY_DELAY=0 DEVBOX_CGROUP_ROOT="$CG" DEVBOX_CPU_LIMIT=0
    KNOWN="$KNOWN" OUT="$OUT" FIXTURE_TEST_PID="$$" ${EXTRA[@]+"${EXTRA[@]}"})
}
pool() { penv; env "${PENV[@]}" bash "$FAKE_POOL" "$@"; }
# All cores $1 percent idle, from now on.
idle() {
  [ -z "$WRITER" ] || { kill "$WRITER" 2>/dev/null; wait "$WRITER" 2>/dev/null; }
  proc_stat_writer "$STAT" "$1"
  WRITER="$PROC_STAT_WRITER"
  sleep 0.3
}
reset_case() {
  stop_fixture_jobs "$OUT" ${LIVE[@]+"${LIVE[@]}"}
  LIVE=()
  rm -rf "${POOL:?}"/* "${OUT:?}"/* "${CG:?}"/* "${KNOWN:?}"/*
  rm -f "$DRAIN"
  EXTRA=()
  pressure 0.00 0.00 0.00
  idle 60
}
# A gate that runs until $OUT/stop-<name> or $OUT/stop-all exists, and first
# records the DEVBOX_TOKENS it got: tests/lib.sh FIXTURE_GATE.
GATE="$FIXTURE_GATE"
# A held job, in the background, named $1, asking $2 tokens.
hold_job() {
  penv
  env "${PENV[@]}" NAME="$1" bash "$FAKE_POOL" run --label lab "$2" 1 -- bash -c "$GATE" \
    >/dev/null 2>"$OUT/err-$1" &
  LIVE+=("$!")
}
# Wait until $OUT/tokens-$1 exists, for at most ten seconds.
granted() {
  local n=0
  until [ -e "$OUT/tokens-$1" ]; do
    [ "$n" -lt 100 ] || return 1
    sleep 0.1; n=$((n + 1))
  done
}
# A run that asks $1 tokens and gives up after $2 seconds of queuing. RC, ERR.
try_run() {
  RC=0
  ERR="$(pool run --max-wait "$2" "$1" 1 -- true 2>&1 >/dev/null)" || RC=$?
}
# Each limit refuses on its own, with a job running and the settle time past:
# pressure "${@:2}", then a run of 4 tokens refused within 3 s.
refuses() {
  local desc="$1"; shift
  pressure "$@"
  try_run 4 3
  assert_eq "75" "$RC" "$desc"
}
