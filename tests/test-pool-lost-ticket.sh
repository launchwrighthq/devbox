#!/bin/bash
# A queued gate whose ticket is gone from queue/ must never wait on in silence.
#
# MEASURED on a live host: `devbox status` showed a quarter of the tokens free,
# a job slot free and an empty queue, while two laptop runs showed "queued" on
# that host for over an hour, and a third gate whose min fit the free tokens
# waited 60 minutes and was never granted. A waiter is granted only when its own
# ticket heads queue/, so a waiter without a ticket polls until
# DEVBOX_POOL_DEADLINE, an hour by default, and nothing says why.
#
# Every case runs the real devbox-pool against a temp state dir. The waits are
# bounded polls, never a fixed sleep that a slow machine could lose.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# The token rule, DEVBOX_ADMISSION=tokens, which the cases here assert. Left
# at the default of pressure, the pool would read this machine's own
# /proc/pressure, so the load of the machine running the suite would decide
# them. tests/test-pool-pressure.sh tests the pressure rule on fixtures.
export DEVBOX_ADMISSION=tokens

POOL=../server/bin/devbox-pool
INSTALL=../server/install.sh
STATE="$(mktemp -d)"
PIDS=()
cleanup() {
  # A waiter or a sleeper this file started may already be gone, and kill
  # reports that on stderr. Nothing here depends on the answer.
  [ "${#PIDS[@]}" -eq 0 ] || kill "${PIDS[@]}" 2>/dev/null
  rm -rf "$STATE"
}
trap cleanup EXIT
export DEVBOX_POOL_DIR="$STATE/pool" DEVBOX_TOTAL_TOKENS=16 DEVBOX_MAX_JOBS=3 \
  DEVBOX_MIN_WAIT=3600 DEVBOX_POOL_POLL=1 DEVBOX_POOL_DEADLINE=60
P="$DEVBOX_POOL_DIR"
mkdir -p "$P/grants" "$P/queue"

# Polls the command in "$@" every 0.1s, at most $1 times.
wait_until() {
  local n="$1"; shift
  while [ "$n" -gt 0 ]; do
    "$@" && return 0
    sleep 0.1
    n=$((n - 1))
  done
  return 1
}
ticket_of() { local f; for f in "$P"/queue/*."$1"; do [ -e "$f" ] && printf '%s' "${f##*/}"; done; }
has_ticket() { [ -n "$(ticket_of "$1")" ]; }
# Field 22 of /proc/<pid>/stat, the start time the pool records.
starttime() { sed 's/.*) //' "/proc/$1/stat" | awk '{print $20}'; }
sleeper() { sleep 300 & PIDS+=("$!"); }

# A full pool: one live holder of all 16 tokens.
sleeper; HOLD="${PIDS[-1]}"
echo 16 >"$P/grants/$HOLD"

# ── a ticket removed while its waiter polls is restored, with its place ──────
bash "$POOL" run --label lost-probe 8 8 -- sh -c 'echo "ran with $DEVBOX_TOKENS"' \
  >"$STATE/out" 2>"$STATE/err" &
W=$!; PIDS+=("$W")
assert_ok "the waiter queues a ticket" wait_until 50 has_ticket "$W"
name="$(ticket_of "$W")"
seq="${name%.*}"
# A later arrival behind it, held by a live process, so the restored ticket must
# come back AHEAD of it to keep its place.
sleeper; LATER="${PIDS[-1]}"
printf '4 4 later-probe\nstarttime %s\n' "$(starttime "$LATER")" >"$P/queue/$((seq + 1000)).$LATER"
rm -f "$P/queue/$name"
assert_ok "the removed ticket comes back while the waiter still waits" wait_until 50 has_ticket "$W"
assert_eq "$name" "$(ticket_of "$W")" \
  "under its original name, so its sequence and its place in line are the ones it queued with"
assert_eq "1" "$(grep -c 'ticket .* was gone' "$STATE/err")" \
  "and the waiter prints one line that says the ticket was lost and restored"
snap="$(bash "$POOL" snapshot)"
assert_eq "ticket 1 $W $((seq / 1000000000))" "$(grep '^ticket 1 ' <<<"$snap" | cut -d' ' -f1-4)" \
  "the snapshot shows it first in line with its original queued second, the clock devbox status prints"
assert_ok "and the later arrival second" grep -q "^ticket 2 $LATER " <<<"$snap"

# The holder finishes. The waiter heads the queue and is granted.
rm -f "$P/grants/$HOLD"
rc=0
wait "$W" || rc=$?
assert_eq "0" "$rc" "the waiter whose ticket was restored is granted and its command runs"
assert_eq "ran with 8" "$(cat "$STATE/out")" "with the tokens it asked for"
assert_ok "and it announced the grant" grep -q '^==> granted 8 tokens' "$STATE/err"
rm -f "$P"/queue/*."$LATER"

# ── a queue/ directory removed whole is made again, and the ticket with it ───
echo 16 >"$P/grants/$HOLD"
bash "$POOL" run --label lost-probe 8 8 -- true >/dev/null 2>"$STATE/err" &
W=$!; PIDS+=("$W")
assert_ok "a second waiter queues" wait_until 50 has_ticket "$W"
name="$(ticket_of "$W")"
rm -rf "$P/queue"
assert_ok "after queue/ is removed whole, the ticket comes back" wait_until 50 has_ticket "$W"
assert_eq "$name" "$(ticket_of "$W")" "under its original name"

# ── a waiter that cannot restore its ticket stops, with its own status ───────
# queue/ as a plain file: no mkdir and no write can succeed there, as root too.
rm -rf "$P/queue"
: >"$P/queue"
rc=0
wait "$W" || rc=$?
assert_eq "78" "$rc" "a waiter that cannot restore its ticket exits 78, never a silent wait"
assert_ok "and says why on stderr" grep -q 'lost its queue ticket .* cannot restore it' "$STATE/err"
rm -f "$P/queue"
mkdir -p "$P/queue"

# ── a waiter whose own process is gone stops polling ─────────────────────────
# MEASURED in this file's first run, before the fix: a TERM to `devbox-pool
# run` while it queued killed that process and left the $(cmd_acquire)
# subshell polling as an orphan. The ticket is named for the dead pid, so the
# next reap removed it. The orphan still holds the ssh session's stdout and
# stderr, and sshd keeps a session open until the last holder exits.
bash "$POOL" run --label lost-probe 8 8 -- true >/dev/null 2>"$STATE/err" &
W=$!; PIDS+=("$W")
assert_ok "a third waiter queues" wait_until 50 has_ticket "$W"
child="$(ps -o pid= --ppid "$W" | head -1 | tr -d ' ')"
PIDS+=("$child")
assert_ok "and its acquire runs in a child process" test -n "$child"
kill -TERM "$W"
wait "$W"
assert_ok "the orphaned acquire stops within a few polls" wait_until 50 eval "! kill -0 $child 2>/dev/null"
bash "$POOL" status >/dev/null
assert_fail "its ticket is gone" has_ticket "$W"
assert_fail "and it never restored a ticket for a process that is gone" grep -q 'was gone' "$STATE/err"

# ── the reaper removes a ticket only when its process is dead ────────────────
rm -f "$P/grants/$HOLD"
sleeper; L1="${PIDS[-1]}"
sleeper; L2="${PIDS[-1]}"
sleeper; L3="${PIDS[-1]}"
printf '4 4 live-probe\nstarttime %s\n' "$(starttime "$L1")" >"$P/queue/1000.$L1"
# A pid now held by another process: the start time it queued with is not the
# one it carries now, so the waiter that wrote it is dead.
printf '4 4 recycled-probe\nstarttime 1\n' >"$P/queue/1001.$L2"
# A ticket a pool from before this file wrote: no start time line.
printf '4 4 old-probe\n' >"$P/queue/1002.$L3"
# 2147483647 is above every pid_max this repository has met.
printf '4 4 dead-probe\n' >"$P/queue/1003.2147483647"
bash "$POOL" status >/dev/null
assert_ok "the reaper keeps a live waiter's ticket" test -e "$P/queue/1000.$L1"
assert_fail "it removes a ticket whose pid carries another start time" test -e "$P/queue/1001.$L2"
assert_ok "it keeps a live pid's ticket that records no start time" test -e "$P/queue/1002.$L3"
assert_fail "it removes a dead pid's ticket" test -e "$P/queue/1003.2147483647"
rm -f "$P"/queue/*

# ── server/install.sh keeps the pool's live state ────────────────────────────
# The provisioning line is run here, against a copy of the host's directories.
# chown is stubbed, because this file does not run as root and the owner is not
# what this case tests.
prov="$(grep -m1 "^\"\${SSH\[@\]}\" 'mkdir -p /run/devbox-pool" "$INSTALL")"
prov="${prov#*\'}"
prov="${prov%\'*}"
R="$STATE/root"
prov="${prov//\/run\/devbox-pool/$R/run/devbox-pool}"
prov="${prov//\/usr\/local\/lib\/devbox/$R/usr/local/lib/devbox}"
mkdir -p "$STATE/stub" "$R/run/devbox-pool/queue" "$R/run/devbox-pool/grants" "$R/run/devbox-pool/meta"
printf '#!/bin/sh\nexit 0\n' >"$STATE/stub/chown"
chmod +x "$STATE/stub/chown"
printf '12 4 live-probe\nstarttime %s\n' "$(starttime "$L1")" >"$R/run/devbox-pool/queue/1000.$L1"
echo 4 >"$R/run/devbox-pool/grants/$L3"
printf '1 2 held-probe\n' >"$R/run/devbox-pool/meta/$L3"
: >"$R/run/devbox-pool/lock"
before="$(cd "$R" && find . -type f -exec cksum {} + | sort)"
assert_ok "the provisioning line runs" env PATH="$STATE/stub:$PATH" bash -c "$prov"
after="$(cd "$R" && find . -type f -exec cksum {} + | sort)"
assert_eq "$before" "$after" "server/install.sh keeps every live ticket, grant and meta file, byte for byte"
assert_eq "" "$(grep -nE '(rm|rmdir|mv|tmpfs)[^#]*/run/devbox-pool' "$INSTALL")" \
  "and no line of it removes, moves or remounts anything under /run/devbox-pool"
assert_eq "" "$(grep -nE '(chown|chmod) -R[^#]*/run/devbox-pool' "$INSTALL")" \
  "and none changes the files inside it"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
