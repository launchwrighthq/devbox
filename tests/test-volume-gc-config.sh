#!/bin/bash
# DEVBOX_VOLUME_GC_MIN_AGE_HOURS, followed through the two files that carry it
# and the two units that consume it.
#
# MEASURED once: the root filesystem reached 100%, Postgres stopped answering,
# and every gate on the box died. The orphaned workspace volumes on disk at the
# time were all CORRECTLY kept: at that morning's pass they were younger than
# the 48 hour floor devbox-runner carries. The floor was right and unreachable.
# Nothing but an edit to a unit file on one host could change it, so nothing
# did, and the next pass that could have taken them was the following morning.
#
# The key is what makes a tighter floor a DEPLOYMENT decision that survives a
# re-provision, rather than a hand edit the next provision silently keeps or a
# fresh box silently lacks.
#
# Three properties, one per file:
#   install.sh  takes both spellings, adopts a value the host already records,
#               records nothing when neither supplies one (so devbox-runner's
#               own 48 stands), and refuses a bad value from EITHER source,
#               because a floor this script would not accept must not reach a
#               root shell on another machine through /etc/devbox/config.
#   deploy.sh   passes the key through, or passes nothing when unset, on the
#               rule every other instance value in that file follows.
#   the units   the collector's period is what decides how long an ELIGIBLE
#               volume waits, and the service keeps exactly one home for the
#               floor.
#
# Hermetic. A fake ssh sits first on PATH and answers the config read-backs, so
# nothing here opens a connection or writes outside one mktemp -d.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# Answers every read-back empty except the one key under test, whose answer this
# fixture sets per case. An empty answer is what a host that records nothing
# gives, which is the case most of these assertions need.
export SSH_LOG="$TMP/ssh.log"
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >>"$SSH_LOG"
case "$*" in
  *DEVBOX_VOLUME_GC_MIN_AGE_HOURS*) printf '%s' "${FAKE_GC_AGE:-}" ;;
  *) printf '' ;;
esac
exit 0
FAKE
chmod +x "$TMP/bin/ssh"
cp "$TMP/bin/ssh" "$TMP/bin/scp"
PATH="$TMP/bin:$PATH"

plan() { FAKE_GC_AGE="${FAKE_GC_AGE:-}" bash "$REPO/server/install.sh" --dry-run "$@" fakehost 2>&1; }

# ── install.sh: the option, both spellings ───────────────────────────────────
out="$(plan --volume-gc-min-age-hours 24)"
assert_ok "install.sh --dry-run takes --volume-gc-min-age-hours as two words" \
  contains "volume gc min age hours: 24 (from --volume-gc-min-age-hours)" "$out"
assert_ok "and the plan says it would write the key, so the plan is not narrower than the run" \
  contains "would write DEVBOX_VOLUME_GC_MIN_AGE_HOURS=24 to /etc/devbox/config" "$out"

out="$(plan --volume-gc-min-age-hours=24)"
assert_ok "the =value spelling reaches the same value, the way every other option here is accepted twice" \
  contains "volume gc min age hours: 24 (from --volume-gc-min-age-hours)" "$out"

# ── install.sh: no option, and the two hosts it can meet ─────────────────────
out="$(plan)"
assert_ok "a host that records nothing leaves the floor unrecorded" \
  contains "not recorded, so devbox-runner gc-volumes uses the 48 hours it carries" "$out"
assert_ok "and the plan says so in the runner's own terms, rather than inventing a 48 of its own to write" \
  contains "would record no DEVBOX_VOLUME_GC_MIN_AGE_HOURS" "$out"

out="$(FAKE_GC_AGE=24 plan)"
assert_ok "a host that already records one keeps it, so a provision never resets another operator's floor" \
  contains "volume gc min age hours: 24 (already set in /etc/devbox/config)" "$out"
assert_ok "and it is reported unchanged rather than rewritten" \
  contains "would leave DEVBOX_VOLUME_GC_MIN_AGE_HOURS=24 in /etc/devbox/config unchanged" "$out"

out="$(FAKE_GC_AGE=24 plan --volume-gc-min-age-hours 12)"
assert_ok "the option beats the host's recorded value, on the resolution order every other key follows" \
  contains "volume gc min age hours: 12 (from --volume-gc-min-age-hours)" "$out"

# ── install.sh: refusals, from the argument and from the host alike ──────────
#
# Zero is the one that matters most. gc-volumes refuses it too, so a floor this
# file wrote and the collector then refused would disable the schedule with
# nothing said on either side.
for bad in 0 024 12h abc -1; do
  assert_fail "install.sh refuses --volume-gc-min-age-hours '$bad'" \
    bash "$REPO/server/install.sh" --dry-run --volume-gc-min-age-hours "$bad" fakehost
done
out="$(plan --volume-gc-min-age-hours 0 2>&1)" || true
assert_ok "and the refusal names the value, so a typo is read back rather than guessed at" \
  contains "refusing volume gc min age '0'" "$out"

# A value ADOPTED from the host is checked too: the host is no more trusted than
# this script's own arguments, which is the rule every other key here states.
out="$(FAKE_GC_AGE=0 plan 2>&1)" || true
assert_ok "a bad floor already recorded on the host is refused rather than carried forward" \
  contains "refusing volume gc min age '0'" "$out"

# ── install.sh: the usage line ───────────────────────────────────────────────
usage="$(bash "$REPO/server/install.sh" --help 2>&1)"
assert_ok "usage names --volume-gc-min-age-hours, so an operator who mistypes it learns the option exists" \
  contains "--volume-gc-min-age-hours <n>" "$usage"

# ── deploy.sh: the key travels, or nothing does ──────────────────────────────
cat >"$TMP/deploy.conf" <<'CONF'
DEVBOX_DEPLOY_HOST=fakehost
DEVBOX_FEATURES="shellcheck"
DEVBOX_VOLUME_GC_MIN_AGE_HOURS=24
CONF
out="$(bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run 2>&1)"
assert_ok "deploy.sh passes the floor through to install.sh" \
  contains "--volume-gc-min-age-hours 24" "$out"
assert_ok "and reports what the schedule will do with it, in hours rather than as a bare number" \
  contains "once it is 24h old" "$out"

sed -i '/^DEVBOX_VOLUME_GC_MIN_AGE_HOURS=/d' "$TMP/deploy.conf"
out="$(bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run 2>&1)"
assert_fail "a config that sets no floor passes no option at all, rather than a second copy of the 48" \
  contains "--volume-gc-min-age-hours" "$out"
assert_ok "and says the host keeps what it records, or the runner's own 48" \
  contains "the 48 hours devbox-runner carries" "$out"

# A floor deploy.sh would refuse must never reach the host by this road either.
printf 'DEVBOX_VOLUME_GC_MIN_AGE_HOURS=0\n' >>"$TMP/deploy.conf"
: >"$SSH_LOG"
assert_fail "deploy.sh refuses a bad floor" \
  bash "$REPO/deploy.sh" --config "$TMP/deploy.conf" --dry-run
# "before the first ssh" was claimed in this test's own description and proved
# by nothing. MEASURED once: deploy.sh's require_value was called with the class
# `hours`, which matched no branch and therefore accepted every value, 0 and abc
# included. The refusal above came many ssh calls later from server/install.sh,
# so this assertion passed with deploy.sh's own guard doing nothing at all. The
# connections are COUNTED here rather than described.
assert_eq "0" "$(wc -l <"$SSH_LOG" | tr -d ' ')" \
  "and it refuses before the first ssh, so nothing was contacted"

# ── the units: the period is the other half of the retention time ────────────
timer="$(cat "$REPO/server/systemd/devbox-volume-gc.timer")"
assert_ok "the collector runs twice a day, so an eligible volume waits at most 12h for a pass" \
  contains "OnUnitActiveSec=12h" "$timer"
assert_ok "and its description says so, rather than describing the daily pass it replaced" \
  contains "twice a day" "$timer"

service="$(cat "$REPO/server/systemd/devbox-volume-gc.service")"
# Anchored at the start of a line, because that file's own comment says the
# words "Environment=" while explaining why there is no such setting.
assert_fail "the service still sets no Environment= for the floor, so the key keeps exactly one home" \
  grep -q "^Environment=" "$REPO/server/systemd/devbox-volume-gc.service"
assert_ok "and it points at the deployment option that now writes that key" \
  contains "--volume-gc-min-age-hours" "$service"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
