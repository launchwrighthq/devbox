#!/bin/bash
# A gate that a SIGTERM stops, end to end through the real devbox-verify and the
# real step runner against a fake host: the record of the stop names its failed
# and unfinished files, and the next `devbox verify` on the same files resumes
# with the units that did not pass.
#
# MEASURED: a landing wrapped `devbox verify` in its own time limit, which sent
# SIGTERM to the process group of the client. Each stop left a record with no
# file line, so `devbox result --failed-files` printed nothing, and the agent ran
# the whole gate again to read its output.
#
# A fake ssh plays one target, lan1, with the lane lock, the held run, the gate
# and the `ledger` verb of tests/gate-stub-hold.sh. vitest is a stub on PATH: it
# runs the files it is given, or every test file, writes each one's ledger
# lines, and hangs at FAKE_HANG_AT on the first run of a gate.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset CI DEVBOX_RERUN DEVBOX_STRICT
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/run" "$TMP/lanes" "$TMP/ws" "$TMP/tmp"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

PROTO="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$REPO/lib/devbox-lib.sh")"
FP="$(sha256sum <"$REPO/lib/devbox-lib.sh" | cut -d' ' -f1)"
HOLD_LOG="$TMP/hold.log"
VITEST_LOG="$TMP/vitest.log"
HANG_PID="$TMP/hang.pid"
export HOLD_LOG VITEST_LOG HANG_PID
export FAKE_VERSION="$PROTO $FP" FAKE_LANES="$TMP/lanes" FAKE_WS="$TMP/ws"

# The fake host, at an RFC 5737 address. The cancel verb finds no gate to stop:
# the group's SIGTERM already ended the fake one.
A_LAN1=192.0.2.10

{ gate_stub_head; gate_stub_hold; cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
  "ensure-workspace "*) printf 'postgresql://fixture:fixture@fixture/fixture\n' ;;
  "sync-finish "*) ;;
  "setup "*) while IFS= read -r _; do :; done ;;
  "oom-count "*) printf '0\n' ;;
  "lock "*) _hold_lock ;;
  "run "*) _hold_run; _hold_gate ;;
  "ledger "*) _hold_ledger ;;
  "cancel "*) _hold_log cancel; exit 1 ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
# The sync's rsync to a host sends nothing. The manifest is a local rsync dry
# run, which must be the real rsync.
{
  printf '#!/bin/bash\n'
  printf '_real=%q\n' "$(command -v rsync)"
  cat <<'STUB'
case "${*: -1}" in devbox-gate@*) exit 0 ;; esac
exec "$_real" "$@"
STUB
} >"$TMP/bin/rsync"
printf '#!/bin/bash\nexec "$@"\n' >"$TMP/bin/npx"
# FAKE_FAIL names the files that fail. On the first run of a gate
# (DEVBOX_RESUME=0), FAKE_HANG_AT names the file that hangs until the test
# stops the client.
cat >"$TMP/bin/vitest" <<'STUB'
#!/bin/bash
files=()
for a in "$@"; do case "$a" in run | -*) ;; *) files+=("$a") ;; esac; done
[ "${#files[@]}" -gt 0 ] || files=(a.test.ts b.test.ts c.test.ts d.test.ts)
printf 'resume=%s %s\n' "${DEVBOX_RESUME-}" "${files[*]}" >>"$VITEST_LOG"
rc=0
for f in "${files[@]}"; do
  printf 'file\tvitest\t%s\tstart\n' "$f" >>"$DEVBOX_LEDGER"
  if [ "${DEVBOX_RESUME:-0}" = 0 ] && [ "$f" = "${FAKE_HANG_AT-}" ]; then
    echo "$$" >"$HANG_PID"
    sleep 30
    exit 0
  fi
  case " ${FAKE_FAIL-} " in
    *" $f "*) printf 'file\tvitest\t%s\tfail\t1\n' "$f" >>"$DEVBOX_LEDGER"; rc=1 ;;
    *) printf 'file\tvitest\t%s\tpass\t1\n' "$f" >>"$DEVBOX_LEDGER" ;;
  esac
done
exit "$rc"
STUB
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync" "$TMP/bin/npx" "$TMP/bin/vitest"
gate_stub_keyscan "$TMP/bin"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q -b main
: >"$CO/.devbox/exclude"
for f in a b c d; do printf '%s v1\n' "$f" >"$CO/$f.test.ts"; done
printf 'DEVBOX_PROJECT=app\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
printf 'test runner=vitest narrow=failed -- npx vitest run\n' >"$CO/.devbox/steps"
{
  echo 'DEVBOX_TARGETS=lan1'
  echo "DEVBOX_TARGET_LAN1=$A_LAN1"; echo "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN"
  echo 'DEVBOX_GATE_PASSWORD=fixture-gate-password'
} >"$CO/.devbox.env"

# shellcheck source=/dev/null
source "$REPO/lib/devbox-lib.sh"
mapfile -t LANES < <(devbox_lane_slugs "$(devbox_machine_label)" "$(devbox_machine_id)" app "$CO" 2)
MARK="$TMP/run/devbox/ledgers/${LANES[0]}.open"
RESULT="$REPO/client/libexec/devbox-result"

out="" rc=0
verify() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" TMPDIR="$TMP/tmp" \
    DEVBOX_LOCK_WAIT=30 bash "$REPO/client/libexec/devbox-verify" "$@" 2>&1)" || rc=$?
}

# ═══ a SIGTERM to the process group of the client, as a time limit sends ════
echo "-- the stop"
# setsid makes the client the leader of a group of its own, and the TERM goes to
# that whole group: the client, its ssh and the gate the fake ssh runs.
(cd "$CO" && exec setsid env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" \
  TMPDIR="$TMP/tmp" DEVBOX_LOCK_WAIT=30 FAKE_FAIL=a.test.ts FAKE_HANG_AT=c.test.ts \
  bash "$REPO/client/libexec/devbox-verify" --target lan1 >"$TMP/stop.out" 2>&1) &
client=$!
for _ in $(seq 1 200); do [ -s "$HANG_PID" ] && break; sleep 0.1; done
assert_ok "the gate reached c.test.ts" test -s "$HANG_PID"
kill -TERM -- "-$client" 2>/dev/null
rc=0; wait "$client" || rc=$?
out="$(cat "$TMP/stop.out")"
assert_eq 143 "$rc" "a SIGTERM that is not a cancel exits 143"
assert_ok "and says so" contains "devbox verify: stopped by SIGTERM" "$out"
assert_ok "the marker of the unfinished gate stays" test -f "$MARK"
assert_ok "the ledger was fetched after the stop" grep -q " $A_LAN1 ledger " "$HOLD_LOG"
assert_eq "a.test.ts
c.test.ts (unfinished)" "$(cd "$CO" && bash "$RESULT" --failed-files)" \
  "devbox result --failed-files names the failed file, then the unfinished one"
assert_ok "devbox result --json names the unfinished file" \
  grep -qF '"unfinished_files":[{"step":"test","path":"c.test.ts"}]}' <<<"$(cd "$CO" && bash "$RESULT" --json)"

# ═══ the next devbox verify on the same files resumes ═══════════════════════
echo "-- the resume"
FAKE_FAIL=a.test.ts verify --target lan1
assert_ok "the next verify resumes the stopped gate" contains "devbox: resuming" "$out"
assert_eq "resume=1 a.test.ts c.test.ts d.test.ts" "$(sed -n 2p "$VITEST_LOG")" \
  "it runs the failed, the unfinished and the unstarted files, and not the passed one"
assert_eq 1 "$rc" "the resumed gate fails on its failed file"
assert_fail "a gate that returned its own code leaves no marker" test -e "$MARK"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
