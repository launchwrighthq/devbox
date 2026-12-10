#!/bin/bash
# The gate died, and this file is about the CAUSE being said out loud.
#
# Once, a gate kept dying at its fork-heavy tail with a wall of errors and no
# pytest summary. The kernel had killed a worker: the workspace runs under a
# memory cap, a project forked one pytest worker per token into that one cgroup,
# and nothing compared the two numbers. pytest died before it could write a
# summary, so the client reported a bare non-zero status with no cause and a
# developer chased wrong theories. The answer was in one readable file per
# container the whole time: memory.events, oom_kill.
#
# This repository exists to turn silent or misattributed failures into loud
# named ones, so the two halves of that repair are both tested here.
#
# The FIRST half is the client, client/libexec/devbox-verify: it reads the
# counter before the gate and again after a failure, and only a count that GREW
# is a memory kill. The cases below are mostly about what it must NOT say. A
# real test failure reported as an OOM sends the reader to the deployment
# config for a bug that is in their own tests, which is the same misattribution
# one level up.
#
# The SECOND half is the server verb it asks, `devbox-runner oom-count`. That
# verb has to keep three outcomes apart: a genuine zero, no such container, and
# a cgroup file it cannot read. A caller that cannot tell "nothing was killed"
# from "I could not look" reports the wrong cause, so each of the three is
# driven here against a fake docker and a fake cgroup tree.
#
# Hermetic. A fake `ssh`, a fake `rsync` and a fake `docker` sit first on PATH
# and RECORD every argv, because half of what this file asserts is that a round
# trip did NOT happen. No connection is opened, no container is started, and
# nothing is written outside one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
REPO="$(cd .. && pwd)"
VERIFY="$REPO/client/libexec/devbox-verify"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

contains()     { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# Case-insensitive extended regex, for the assertions that tie a NUMBER to a
# word rather than to one spelling of a sentence. `3` on its own is satisfied by
# a slug's path hash, and the whole sentence is a needle that a reworded message
# breaks for no reason.
# A here-string, never `printf | grep -q`: see has_line in test-devbox-requires.sh.
matches() { grep -qiE -- "$1" <<<"$2"; }
# Any claim of a memory kill at all, in any wording. Two cases below are
# entirely about this being ABSENT: a real test failure that is reported as an
# OOM is the misattribution this file exists to prevent, and asserting on one
# exact sentence would let a reworded one slip through.
claims_memory() { matches 'oom|memory' "$1"; }

# ═══ the client half ═════════════════════════════════════════════════════════

# Read as text and computed the way devbox-runner computes it on a real host, so
# the handshake passes on the shipped values rather than on ones chosen here.
# Every case below runs AFTER the handshake, and a fixture that failed it would
# assert nothing about the counter at all.
proto="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$REPO/lib/devbox-lib.sh")"
fp="$(sha256sum <"$REPO/lib/devbox-lib.sh" | cut -d' ' -f1)"

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/run" "$TMP/lanes"
export FAKE_LANES="$TMP/lanes"
SSH_LOG="$TMP/ssh.log"
OOM_N="$TMP/oom.n"
RSYNC_LOG="$TMP/rsync.log"

# ── the fake host ────────────────────────────────────────────────────────────
#
# It answers every step of a full run, because the OOM comparison is the LAST
# thing this script does: a fixture that stopped at ensure-workspace would never
# reach the code under test. The oom-count answers come from a call counter in a
# file, so one run can hand back a baseline and then a different second reading,
# which is the whole shape of the feature.
#
# FAKE_OOM_BEFORE and FAKE_OOM_AFTER take the sentinel `unreadable`, which makes
# that call fail the way a host with no cgroup file fails. It is a word and not
# an empty string on purpose: an empty answer and a refusal are different
# failures, and both must land as "I could not look" rather than as zero.
{ gate_stub_head; gate_stub_hold; cat <<'FAKE'
case "$GATE_CMD" in
  version) printf '%s\n' "${FAKE_SERVER_VERSION-}" ;;
  "oom-count "*)
    n=$(( $(cat "$OOM_N") + 1 ))
    printf '%s' "$n" >"$OOM_N"
    if [ "$n" -eq 1 ]; then v="${FAKE_OOM_BEFORE-0}"; else v="${FAKE_OOM_AFTER-0}"; fi
    if [ "$v" = "unreadable" ]; then
      echo "devbox-runner oom-count: ws-fixture exists, but neither cgroup file is readable" >&2
      exit 1
    fi
    printf '%s\n' "$v" ;;
  "ensure-workspace "*) printf '%s\n' "$FAKE_DSN" ;;
  # The cap read-back, the gate verb that reads DEVBOX_WORKSPACE_MEMORY out of
  # /etc/devbox/config. An empty answer is what a host that records no key gives.
  memory-cap) printf '%s' "${FAKE_CAP-}" ;;
  # The lane lock and the held run, as tests/gate-stub-hold.sh plays them:
  # LOCKED <slug> with stdin held open, then the grant, `go`, and the gate.
  "lock "*) _hold_lock ;;
  "run "*) _hold_run; cat >/dev/null; exit "${FAKE_GATE_RC-0}" ;;
esac
exit 0
FAKE
} >"$TMP/bin/ssh"
chmod +x "$TMP/bin/ssh"
gate_stub_keyscan "$TMP/bin"

# rsync is a real program on this laptop and the run reaches it. Faked so the
# sync neither opens a connection nor copies anything, and recorded so a case
# can tell a run that got as far as the sync from one that refused earlier.
cat >"$TMP/bin/rsync" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$RSYNC_LOG"
exit 0
FAKE
chmod +x "$TMP/bin/rsync"

# ── the fake checkout ────────────────────────────────────────────────────────
#
# devbox-verify starts with `git rev-parse --show-toplevel`, so the fixture has
# to be a real repository. It needs no commit: nothing here reads history, and
# `.git` stays a DIRECTORY, which is what keeps the run out of the linked-worktree
# branch that would rsync a git common dir.
CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
printf 'DEVBOX_TARGETS=undertest\nDEVBOX_TARGET_UNDERTEST=devbox-under-test\nDEVBOX_TARGET_UNDERTEST_HOSTKEY=%s\nDEVBOX_GATE_PASSWORD=fixture-gate-password\n' "$GATE_STUB_PIN" >"$CO/.devbox.env"
# One token, not a realistic count, and that is deliberate. The refusal
# prints DEVBOX_WANT_TOKENS's VALUE, and the kill count is asserted as a number
# in the same message: a fixture with 3 tokens and 3 kills would let the "3"
# assertion pass on a message that named neither.
#
# The project is called gatefix and not oom-fixture for the same class of
# reason. Its name reaches the slug, which is printed on stdout on every run, and
# three cases below assert that NOTHING in that output mentions a memory kill. A
# project with `oom` in its name satisfied that search on its own and reported
# three passing cases as failures. MEASURED. The name shares no substring with
# any needle this file greps for.
{
  printf 'DEVBOX_PROJECT=gatefix\n'
  printf 'DEVBOX_WANT_TOKENS=1\nDEVBOX_MIN_TOKENS=1\n'
  printf 'DEVBOX_SETUP=:\n'
} >"$CO/.devbox/config.env"
printf 'verify -- :\n' >"$CO/.devbox/steps"

# No digits anywhere in it. stdout carries the slug, whose last six characters
# are a hash of this machine id and this mktemp path, so a DSN holding 5432
# would put a stray digit in the same capture the kill count is read out of.
FAKE_DSN="postgresql://fixture:fixture@fixture/fixture"

out=""; err=""; all=""; rc=0
GATE_RC=0
OOM_BEFORE=0
OOM_AFTER=0
CAP=""
run_verify() {
  : >"$SSH_LOG"; : >"$RSYNC_LOG"; printf '0' >"$OOM_N"
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" \
    SSH_LOG="$SSH_LOG" OOM_N="$OOM_N" RSYNC_LOG="$RSYNC_LOG" \
    FAKE_SERVER_VERSION="$proto $fp" FAKE_DSN="$FAKE_DSN" \
    FAKE_MOUNT="$TMP/mount" FAKE_GATE_RC="$GATE_RC" \
    FAKE_OOM_BEFORE="$OOM_BEFORE" FAKE_OOM_AFTER="$OOM_AFTER" \
    FAKE_CAP="$CAP" DEVBOX_LOCK_WAIT=5 \
    bash "$VERIFY" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  # Kept apart as well as together. The diagnosis belongs on stderr, where every
  # other refusal in devbox-verify goes, and stdout carries the progress lines
  # whose slug holds digits of its own.
  all="$out
$err"
  return 0
}
oom_calls() { grep -c 'devbox-gate@devbox-under-test oom-count' "$SSH_LOG"; }
cap_reads() { grep -c 'devbox-gate@devbox-under-test memory-cap' "$SSH_LOG"; }

# ── a green gate pays nothing ────────────────────────────────────────────────
#
# One read, not two. The baseline is taken on every run because it has to be
# taken BEFORE the gate, but a gate that passed has nothing to explain, and a
# second round trip on the happy path is a cost every project would pay forever.
GATE_RC=0
OOM_BEFORE=4
OOM_AFTER=9
run_verify
assert_eq "0" "$rc" "a green gate still exits 0"
assert_eq "1" "$(oom_calls)" "a green gate reads the OOM counter once, not twice"
assert_eq "0" "$(cap_reads)" "and never asks the host for its memory cap"
assert_ok "the run really got as far as the gate" \
  contains "devbox-gate@devbox-under-test run " "$(cat "$SSH_LOG")"
assert_fail "a green gate says nothing about memory" claims_memory "$all"
# The run verb takes its own connection, and the run's own master is
# closed by its EXIT trap rather than left to ControlPersist.
assert_ok "the gate's run verb uses no master" \
  grep -q 'ControlMaster=no -o ControlPath=none .*devbox-gate@devbox-under-test run ' "$SSH_LOG"
assert_eq "-O exit" "$(tail -n1 "$SSH_LOG" | grep -o -- '-O exit')" \
  "and the last ssh of the run closes its master"

# ── a real test failure, with the counter unchanged ──────────────────────────
#
# The case that must never be misreported. A failing test is the ordinary reason
# a gate exits non-zero, and a client that blamed the memory cap for it would
# send the reader to the deployment config for a bug in their own tests. The
# counter IS read here, and that is the point: it was read, it had not moved,
# and the verdict is the gate's own.
GATE_RC=1
OOM_BEFORE=4
OOM_AFTER=4
run_verify
assert_eq "1" "$rc" "a failing gate whose OOM count did not move exits with the gate's own status"
assert_eq "2" "$(oom_calls)" "the counter is read a second time before that verdict is reached"
assert_fail "an unchanged counter says nothing about memory" claims_memory "$all"
assert_eq "0" "$(cap_reads)" "and no cap is fetched for a message nobody prints"

# A status that is neither 0 nor 1 passes through the same way. 7 is now the
# OOM code, so a gate that exits 7 by itself must not be confused for one.
GATE_RC=2
run_verify
assert_eq "2" "$rc" "any non-zero gate status passes through unchanged when the count did not move"

# ── the kill ─────────────────────────────────────────────────────────────────
#
# 0 before and 3 after. Three is a number that appears nowhere else in the
# message: DEVBOX_WANT_TOKENS is 1, the cap is 12g, and the exit code is 7. So
# an assertion that finds a 3 beside the word kill has found the real count and
# not a coincidence.
GATE_RC=1
OOM_BEFORE=0
OOM_AFTER=3
CAP="12g"
run_verify
assert_eq "7" "$rc" "a gate whose OOM count grew exits 7, not the gate's own status"
assert_ok "the diagnosis goes to stderr, where every other refusal here goes" \
  claims_memory "$err"
assert_ok "the message says the gate was killed rather than failed" \
  matches 'killed' "$err"
assert_ok "the message names how many kills happened" \
  matches '3 [a-z ]*kill' "$err"
assert_ok "the message names the workspace whose cgroup was read" \
  contains "gatefix" "$err"
assert_ok "the message names the cap the host actually records" \
  contains "12g" "$err"
assert_ok "the first lever is the project's own token count" \
  contains "DEVBOX_WANT_TOKENS" "$err"
# Named twice in this message, once as the cap the host records and once as the
# lever to raise, so the key alone does not prove the lever line survived. The
# command that APPLIES it appears only on that line.
assert_ok "the second lever is the deployment's memory cap" \
  contains "DEVBOX_WORKSPACE_MEMORY" "$err"
assert_ok "and the message names the command that applies it" \
  contains "deploy.sh" "$err"
assert_ok "and it says a missing test summary is the symptom, not the cause" \
  matches 'symptom' "$err"
assert_eq "2" "$(oom_calls)" "the verdict comes from two readings of one counter"
assert_eq "1" "$(cap_reads)" "the cap is read once, only on the path that prints it"

# A host that records no cap runs the workspace under devbox-runner's own
# default, and only that host knows what it is. The message must name the KEY
# so the reader can go and set it, and must not invent a number: a client that
# printed 16g here would be quoting its own source at a host that may not agree.
CAP=""
run_verify
assert_eq "7" "$rc" "a host that records no cap still reports the kill"
assert_ok "the message still names the key to raise" \
  contains "DEVBOX_WORKSPACE_MEMORY" "$err"
assert_fail "and invents no cap value for a host that records none" \
  contains "16g" "$err"
CAP="12g"

# ── the counter that cannot be read ──────────────────────────────────────────
#
# "I could not look" and "nothing was killed" are different answers, and a
# client that collapsed them would report every failing test on a host with no
# readable cgroup as a memory kill, or hide a real one. The gate's own status is
# what survives, either way.
GATE_RC=1
OOM_BEFORE=unreadable
OOM_AFTER=3
run_verify
assert_eq "1" "$rc" "an unreadable baseline leaves the gate's own status alone"
assert_ok "and says the counter could not be read" \
  matches 'could not read' "$err"
assert_fail "it never claims the gate was killed" matches 'killed' "$err"
assert_eq "1" "$(oom_calls)" "a baseline that failed is not compared against a second reading"

# The same failure on the second read instead of the first. The baseline was
# good, so this run DOES pay the second round trip, and still refuses to guess.
OOM_BEFORE=4
OOM_AFTER=unreadable
run_verify
assert_eq "1" "$rc" "an unreadable second reading leaves the gate's own status alone"
assert_ok "and says so rather than reporting zero kills" \
  matches 'could not read' "$err"
assert_fail "it never claims the gate was killed" matches 'killed' "$err"
assert_eq "2" "$(oom_calls)" "it did try the second reading"

# ── the counter that goes backwards ──────────────────────────────────────────
#
# The cumulative counter belongs to a CONTAINER, and gc or a redeploy can
# replace that container between two runs. The new one starts at zero, so the
# second reading is legitimately lower than the first. A subtraction that ran on
# that pair would produce a negative delta; `-gt` treats it as no kill, which is
# the truthful answer, because the container this run was killed in no longer
# exists to be asked.
GATE_RC=1
OOM_BEFORE=9
OOM_AFTER=2
run_verify
assert_eq "1" "$rc" "a counter that went backwards is not a kill, and the gate's status passes through"
assert_fail "a recreated container's counter says nothing about memory" claims_memory "$all"

# ═══ the server half ═════════════════════════════════════════════════════════
#
# The verb is reachable over ssh by anything that can log in to the devbox, so
# every client-side case above proves nothing about what the server answers.
# These drive the real script.
#
# devbox-runner reads two absolute paths this file cannot own: /sys/fs/cgroup,
# where the answer lives, and /etc/devbox/config, which on a laptop that has one
# would change what the copy under test resolves. Both are redirected into the
# mktemp dir in a COPY, and the redirection is asserted below rather than
# assumed: a source that renamed either path would otherwise leave this half
# testing a file with no fixture behind it, which is the silent skip this
# repository exists to prevent.
FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib" "$TMP/cgroup"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
sed -e "s#/sys/fs/cgroup#$TMP/cgroup#g" -e "s#/etc/devbox/config#$TMP/etc-config#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_ok "the copy under test reads the fixture cgroup tree, not the real one" \
  grep -q "$TMP/cgroup" "$RUNNER"
assert_fail "and no real /sys/fs/cgroup path survives in it" \
  grep -q "/sys/fs/cgroup" "$RUNNER"

# ── the fake docker ──────────────────────────────────────────────────────────
#
# It answers exactly one question, `inspect -f '{{.Id}}'`, and records every
# call. A container that does not exist is an inspect that FAILS, which is how
# the real docker says it, and the verb has to tell that apart from a cgroup
# file it cannot read.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_LOG"
case "$*" in
  *"{{.Id}}"*)
    [ -n "${FAKE_ID-}" ] || exit 1
    printf '%s\n' "$FAKE_ID" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"
DOCKER_LOG="$TMP/docker.log"

# A full 64-character id, because the verb builds a cgroup path out of it and
# checks its shape first: docker prints an id in full unless it is asked not to,
# and two spellings of one identity name two different files.
ID="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
SLUG="laptop-gatefix-main-a1b2c3"

srv_out=""; srv_err=""; srv_rc=0
FAKE_ID="$ID"
run_oom() {
  : >"$DOCKER_LOG"
  srv_out="$(env PATH="$TMP/bin:$PATH" DOCKER_LOG="$DOCKER_LOG" FAKE_ID="$FAKE_ID" \
    bash "$RUNNER" oom-count "$@" 2>"$TMP/srv.err")"
  srv_rc=$?
  srv_err="$(cat "$TMP/srv.err")"
  return 0
}
# Both layouts, written and removed per case. Which one a host uses is decided
# by docker's cgroup driver and by nothing this file controls, so the verb has
# to find either.
systemd_events() { printf '%s' "$TMP/cgroup/system.slice/docker-$ID.scope/memory.events"; }
cgroupfs_events() { printf '%s' "$TMP/cgroup/docker/$ID/memory.events"; }
write_events() {
  local path="$1"; shift
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$@" >"$path"
}
clear_events() { rm -rf "${TMP:?}/cgroup"; mkdir -p "$TMP/cgroup"; }

# ── the systemd layout, which is what most systemd hosts use ─────────────────
#
# Three lines in the shape a real host writes, in their real order. `oom 27`
# beside `oom_kill 1` is the whole reason the field is matched whole: a prefix
# match reads 27 kills off this file and sends a developer looking for a
# disaster that did not happen.
clear_events
write_events "$(systemd_events)" "oom 27" "oom_kill 1" "oom_group_kill 0"
run_oom "$SLUG"
assert_eq "0" "$srv_rc" "a readable cgroup file exits 0"
assert_eq "1" "$srv_out" "and stdout is the oom_kill count, alone, with nothing else on it"
assert_eq "" "$srv_err" "a successful reading says nothing on stderr"
assert_ok "the container id came from docker rather than from a guess" \
  contains "ws-$SLUG" "$(cat "$DOCKER_LOG")"

# ── the cgroupfs layout ──────────────────────────────────────────────────────
clear_events
write_events "$(cgroupfs_events)" "oom 0" "oom_kill 5" "oom_group_kill 0"
run_oom "$SLUG"
assert_eq "0" "$srv_rc" "the non-systemd cgroup layout is read too"
assert_eq "5" "$srv_out" "and gives the same one-integer answer"

# ── a genuine zero ───────────────────────────────────────────────────────────
#
# Zero kills is an ANSWER, and it has to exit 0. A verb that reported it as a
# failure would make every healthy workspace look unreadable, and the client
# would then decline to compare on every run.
clear_events
write_events "$(systemd_events)" "oom 0" "oom_kill 0" "oom_group_kill 0"
run_oom "$SLUG"
assert_eq "0" "$srv_rc" "a workspace where nothing was killed exits 0"
assert_eq "0" "$srv_out" "and says zero, which is not the same as saying nothing"

# ── neither file readable ────────────────────────────────────────────────────
#
# The container is there, the cgroup file is not. This is "I could not look",
# and it must be a non-zero exit with an empty stdout: a client that received a
# 0 here would read it as zero kills and hide a real one.
clear_events
run_oom "$SLUG"
assert_fail "a container with no readable cgroup file is refused, not answered 0" \
  test "$srv_rc" -eq 0
assert_eq "" "$srv_out" "and prints nothing at all on stdout"
assert_ok "the refusal names the systemd path it tried" \
  contains "system.slice/docker-$ID.scope/memory.events" "$srv_err"
assert_ok "and the cgroupfs path it tried" \
  contains "/docker/$ID/memory.events" "$srv_err"

# ── a file with no oom_kill line ─────────────────────────────────────────────
#
# A kernel that reports something else is not a kernel this verb may guess for.
clear_events
write_events "$(systemd_events)" "low 0" "high 0" "max 4"
run_oom "$SLUG"
assert_fail "a memory.events with no oom_kill line is refused" test "$srv_rc" -eq 0
assert_eq "" "$srv_out" "and prints no count"
assert_ok "the refusal names the field it could not find" \
  contains "oom_kill" "$srv_err"

# ── no such container ────────────────────────────────────────────────────────
#
# A different failure with a different fix, so it gets its own message. The
# cgroup file is present in this case, which is what proves the verb refused on
# the container and not on the file.
clear_events
write_events "$(systemd_events)" "oom 0" "oom_kill 2" "oom_group_kill 0"
FAKE_ID=""
run_oom "$SLUG"
assert_fail "a workspace with no container is refused" test "$srv_rc" -eq 0
assert_eq "" "$srv_out" "and prints no count"
assert_ok "the refusal names the container it looked for" \
  contains "ws-$SLUG" "$srv_err"

# ── docker answering something that is not an id ─────────────────────────────
#
# The answer is interpolated into a filesystem path, so it is checked rather
# than trusted, on the rule every other value in devbox-runner follows.
FAKE_ID='../../etc'
run_oom "$SLUG"
assert_fail "an answer that is not a container id is refused" test "$srv_rc" -eq 0
assert_eq "" "$srv_out" "and no path is built out of it"
FAKE_ID="$ID"

# ── the slug ─────────────────────────────────────────────────────────────────
#
# This verb is reachable over ssh by anything that can log in to the devbox, and
# its argument names a container. It gets assert_slug like every other verb, and
# the refusal comes before docker is reached.
run_oom 'ws"; drop database x --'
assert_eq "2" "$srv_rc" "a slug carrying SQL punctuation is refused on arrival"
assert_eq "" "$(cat "$DOCKER_LOG")" "and nothing reached docker"
run_oom
assert_eq "2" "$srv_rc" "oom-count with no slug refuses instead of dying on set -u"
assert_eq "" "$(cat "$DOCKER_LOG")" "and nothing reached docker"

# ── the verb is reachable at all ─────────────────────────────────────────────
#
# The usage line is the one place a reader learns the verb exists, and a verb
# missing from it is a verb nobody finds.
usage="$(bash "$RUNNER" 2>&1)"
assert_ok "the usage line names oom-count" contains "oom-count" "$usage"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
