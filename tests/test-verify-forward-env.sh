#!/bin/bash
# The switches a project asks the client to carry to its own gate.
#
# The gate ran with `-e DEVBOX_TOKENS -e PYTEST_WORKERS` and nothing else, so a
# project switch could not reach it: `APP_SLOW_TESTS=1 make verify` set a
# variable on the laptop that never arrived, the run looked ordinary, and the
# tier it asked for stayed off. The only way to use such a switch was a local
# gate, which is the fallback this tool exists to remove.
#
# Two halves are held here. The NAME policy is extracted and RUN, because a name
# reaches a remote shell. The plumbing is read from the shipped file, because a
# value must never become an argument on either host.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens
VERIFY="$(cd .. && pwd)/client/libexec/devbox-verify"
LIB="$(cd .. && pwd)/lib/devbox-lib.sh"
GATE_ROOT="$(cd .. && pwd)/server/libexec/gate-root"
POOL="$(cd .. && pwd)/server/bin/devbox-pool"

contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# ── the name policy, extracted and run ───────────────────────────────────────
# devbox_guard_exit is extracted beside it, because every guard leaves through
# it, and a function extracted alone would exit 127, read as a refusal.
FN="$(awk '/^devbox_guard_exit\(\) \{/,/^\}/' "$LIB")"$'\n'"$(awk '/^require_env_name\(\) \{/,/^\}/' "$LIB")"
assert_ok "require_env_name was found in the shipped library" contains "require_env_name()" "$FN"
accepts() { bash -c "$FN"$'\n''require_env_name "$1" O >/dev/null 2>&1' _ "$1"; }

for good in APP_SLOW_TESTS APP_SLOW_TESTS_SEED _X A1 x_9_Z; do
  assert_ok "accepts the environment variable name '$good'" accepts "$good"
done
# Each of these either is not a variable name, or is one a remote shell would
# read as something else once it sits in a path or an assignment.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
for bad in '' '1APP' 'APP-X' 'APP X' 'APP;id' 'APP$X' 'APP/X' 'APP.X' '../x' 'APP='; do
  assert_fail "refuses '$bad'" accepts "$bad"
done

src="$(cat "$VERIFY")"

# ── a value never becomes an argument ────────────────────────────────────────
#
# The DSN's own rule, applied to these for the same reason: on stdin into a
# file, never an argv on either host. A switch is not secret today, and the file
# costs nothing to reuse when one of them is. Since protocol 6 the values ride
# the env header of the `run` verb's stdin. Since protocol 3 the header follows
# `go` on the held run's stdin, and devbox-pool, which holds the grant, writes
# the file into the directory gate-root names. tests/test-gate-dispatch.sh and
# the pool's tests drive that half and read the file it writes.
groot="$(cat "$GATE_ROOT")"
pool="$(cat "$POOL")"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "values join the env header, as the DSN does" \
  contains 'GATE_ENV+=("$fwd_name=${!fwd_name}")' "$src"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "and the header crosses on the held run's stdin, after go" \
  contains "printf 'go\\n%s\\n%s\\n' \"\$GATE_HEADER\" \"\$GATE_STDIN\"" "$src"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "gate-root names the directory the pool writes the file into" \
  contains '--env-header-dir "$RUN_DIR"' "$groot"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "and the pool puts --env-file into the docker exec that runs the gate" \
  contains 'argv=("${argv[0]}" exec --env-file "$ENV_FILE" "${argv[@]:2}")' "$pool"
# 0600. The file is not secret today, and the next switch somebody forwards may be.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the file is written under umask 077" contains 'ENV_FILE="$(umask 077 && mktemp' "$pool"

# ── a newline is refused, not escaped ────────────────────────────────────────
#
# An env file is one NAME=value per line, so a newline in a value forges a
# second assignment inside the gate.
assert_ok "a value holding a newline is refused" \
  contains 'its value holds a newline, and an env file is one NAME=value per line' "$src"

# ── what is printed ──────────────────────────────────────────────────────────
#
# Names, never values: this line is read from a terminal a screen share can see.
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the announcement lists the names that crossed" \
  contains 'echo "==> forwarding to the gate:$fwd_crossed"' "$src"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_fail "and never their values" contains 'forwarding to the gate:$fwd_pairs' "$src"

# ── it costs nothing when unused ─────────────────────────────────────────────
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "a project that forwards nothing pays no ssh" \
  contains 'if [ -n "${DEVBOX_FORWARD_ENV:-}" ]; then' "$src"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "and a name devbox_forward_name passes over is skipped rather than sent empty" \
  contains 'devbox_forward_name "$fwd_name" || continue' "$src"

# ── only an exported name crosses, and never a .devbox.env key ───────────────
#
# devbox_env_load keeps the gate password, the rental keys and every target
# address as shell variables it never exports. The first test of a forwarded
# name was `${!name+x}`, true for any shell variable, so a committed
# DEVBOX_FORWARD_ENV=DEVBOX_GATE_PASSWORD sent the password to every gate.
CONFIG="$(cd .. && pwd)/client/libexec/devbox-config"
fwd() {
  bash -c 'source "$1"; source "$2"; DEVBOX_CONFIG=/fixture/config.env; shift 2; eval "$1"; devbox_forward_name "$2"' \
    _ "$LIB" "$CONFIG" "$@"
}
assert_ok "an exported switch crosses" fwd 'export APP_SLOW_TESTS=1' APP_SLOW_TESTS
assert_eq "1" "$(fwd 'APP_SLOW_TESTS=1' APP_SLOW_TESTS >/dev/null 2>&1; echo $?)" \
  "a shell variable that is not exported is skipped"
assert_eq "1" "$(fwd ':' APP_SLOW_TESTS >/dev/null 2>&1; echo $?)" "an unset name is skipped"
for key in DEVBOX_GATE_PASSWORD RUNPOD_KEY HCLOUD_TOKEN DEVBOX_TARGETS DEVBOX_TARGET_LAN1 DEVBOX_TARGET_LAN1_HOSTKEY; do
  assert_eq "2" "$(fwd "export $key=x" "$key" >/dev/null 2>&1; echo $?)" \
    "the .devbox.env key $key is refused, even when exported"
done
assert_ok "and the refusal names the key and the file" \
  contains "refusing RUNPOD_KEY in DEVBOX_FORWARD_ENV from /fixture/config.env: it is a .devbox.env key" \
  "$(fwd 'export RUNPOD_KEY=x' RUNPOD_KEY 2>&1)"
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the pod's run script applies the same rule" \
  contains 'devbox_forward_name "$name" || continue' "$(cat "$(cd .. && pwd)/client/libexec/devbox-runpod")"

# ── the file is cleaned up like the DSN ──────────────────────────────────────
# The dollar expressions are literal shell source under test.
# shellcheck disable=SC2016
assert_ok "the pool removes it when the run ends" contains '[ -z "$ENV_FILE" ] || rm -f "$ENV_FILE"' "$pool"
assert_ok "and the reconciler on the host tracks it" \
  contains '/run/devbox-dsn-* /run/devbox-env-*' "$(cat "$(cd .. && pwd)/server/bin/devbox-runner")"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
