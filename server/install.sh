#!/bin/bash
# Bring a devbox VM to the state the remote-verify runner needs. Idempotent:
# every step checks before it acts, so this is the normal way to update a box,
# not a one-shot installer.
#
# Takes the host as an argument rather than hardcoding one machine, because the
# interface has to survive moving to a different VM.
set -euo pipefail

# Options are accepted before or after the host, because the host was the only
# argument for a long time and every invocation in an operator's shell history
# ends with it. A second positional is refused rather than ignored: an
# `install.sh host1 host2` that provisions only host1 leaves a stale box that
# nobody is told about.
HOST=""
WORKSPACE_IMAGE=""
# The feature list is an option for the same reason the image name is one: it
# says what the image on THIS host carries, it differs between hosts, and it
# belongs in /etc/devbox/config rather than in the source. Accepted in both
# spellings --workspace-image is, so the two keys are passed the same way.
FEATURES=""
# The per-workspace memory cap, for the same reason again: it is an INSTANCE
# value. devbox-runner hardcoded --memory=16g, and the right cap depends on the
# box's RAM and its DEVBOX_MAX_JOBS, so one literal is wrong on every machine
# with different RAM. Such a value belongs in /etc/devbox/config, beside the
# image name and the feature list, supplied by the deployment.
WORKSPACE_MEMORY=""
# How long one pool grant may be held before `devbox-runner reconcile` names it,
# and an INSTANCE value for the fourth time: the cap has to sit far above the
# slowest gate this box actually runs, and the slowest gate differs per box.
# Such a value belongs in /etc/devbox/config beside the memory cap, supplied by
# the deployment, and the default stays in devbox-runner where the
# reconciler reads it.
MAX_GRANT_SECONDS=""
# The pool's capacity on this box: how many tokens exist at once, and how many
# jobs may hold them. INSTANCE values for the fifth and sixth time, and the pair
# that made this round necessary. DEVBOX_TOTAL_TOKENS is documented as a
# deployment setting, nothing ever wrote it to /etc/devbox/config, and
# devbox-pool therefore fell through to nproc on every box: a key that looks
# effective and is not, which is the defect this repository has now shipped
# twice. MEASURED: every token held by two gates, a third job blocked, and the
# box at a low load average with most of its RAM free.
# Accepted in both spellings the four keys above are.
TOTAL_TOKENS=""
MAX_JOBS=""
# The shared Postgres server's own connection ceiling: an INSTANCE value for
# the seventh time, and the one the pool never bounds at all. MEASURED on a
# shared host: devbox-postgres ran out of connections against a max_connections
# of 100, and every remote gate needing Postgres then failed with "FATAL:
# remaining connection slots are reserved for roles with the SUPERUSER
# attribute". One gate running a parallel pytest suite holds dozens of
# connections, and DEVBOX_MAX_JOBS=3 means three concurrent gates can ask for
# more than 100: the pool bounds CPU tokens and job count and knows nothing
# about a connection count, so it oversubscribed the database without ever
# noticing. Agent sessions read the failure as the devbox being broken and fell
# back to running the gate on the laptop, putting the load this project exists
# to keep off laptops right back onto one.
# It was repaired live with `ALTER SYSTEM SET max_connections = 300` and a
# restart; this key is what makes that survive a re-provision and reach hosts
# the live fix never touched.
PG_MAX_CONNECTIONS=""
# How old a workspace volume must be, with no container, before
# devbox-volume-gc.timer removes it. An INSTANCE value for the eighth time, and
# the first one a SCHEDULE reads rather than a gate. MEASURED: the root
# filesystem reached 100% with orphans held under the 48 hour floor that
# devbox-runner carries, Postgres stopped answering, and every gate on the box
# died. Lowering the floor is what a busy host needs and a quiet one does not, so
# it belongs beside the other seven rather than in an edit to a unit file. The
# floor stays a FLOOR: gc-volumes still refuses 0, because every volume is
# briefly orphaned while its container starts.
VOLUME_GC_MIN_AGE_HOURS=""
# The rescue collector's three numbers: where it starts, where it stops, and how
# many workspaces it may never touch. INSTANCE values for the ninth, tenth and
# eleventh time, and the first ones that decide whether LIVE data is evicted.
#
# MEASURED on a shared host: the root filesystem reached 100% with 0 bytes
# free, Postgres entered a restart loop and every gate on the box died. Nothing
# safe was left to reclaim. 'docker builder prune -af' freed 0B, 'docker image
# prune -f' freed 0B, journalctl --vacuum freed 0B because that journal is on
# tmpfs rather than the root disk, and there were 0 dangling workspace volumes:
# devbox-volume-gc had run that morning and correctly removed the one volume it
# could. The disk was full of LIVE workspaces, which every
# collector on the box is right to leave alone, because a slug is a one-way hash
# of a laptop path and no host can judge it.
#
# A workspace volume is a CACHE. devbox-runner's own comment says re-creating one
# costs one sync, so evicting a live workspace loses nothing that cannot be
# rebuilt. It is still not free: MEASURED, workspaces that had to re-sync after
# a gc took about twice as long for their next gate, so every eviction buys disk
# by spending one developer's next gate.
# The trigger is what keeps that spending a LAST RESORT, and the target is what
# stops it the moment the box is safe again.
RESCUE_TRIGGER_PCT=""
RESCUE_TARGET_PCT=""
RESCUE_KEEP_RECENT=""
# The host keys of the late-binding queue
# (docs/specs/2026-11-13-late-binding-queue-design.md sections 4, 6 and 7), and
# the admission keys of docs/specs/2026-11-15-prep-throughput-design.md section
# 4: INSTANCE values from the twelfth time on. Each is a row of one
# table rather than a block of its own. Eleven keys above carry eleven copies of
# one resolver, and seven more copies would be eighteen places for one rule to
# drift, which is this repository's trigger to refactor.
#
# Fields: the key, the check its value takes (require_host_key), what its reader
# does when /etc/devbox/config records none, and the default THIS file applies.
# Only DEVBOX_SWAP_SIZE has one: install.sh is the only program that gives a
# host swap, so its default lives here and is recorded, on the rule
# DEVBOX_PG_MAX_CONNECTIONS follows. Every other default stays with its reader.
#
# The option is the key's own name, --hold-prep-seconds for
# DEVBOX_HOLD_PREP_SECONDS (host_key_of), and deploy.sh derives it with the same
# rule, so no table of option names can disagree with this one.
HOST_KEYS=(
  "DEVBOX_HOLD_PREP_SECONDS|positive|devbox-pool releases a held grant with no go after the 900 seconds it carries|"
  "DEVBOX_IDLE_CPUS|cores|an idle workspace keeps the 1 core devbox-pool and devbox-runner carry|"
  "DEVBOX_CPU_LIMIT|switch|devbox-pool writes the CPU limit of a grant, the 1 it carries|"
  "DEVBOX_MEMORY_HEADROOM|memory|devbox-pool admits a job against the 12g headroom it carries|"
  "DEVBOX_WORKSPACE_MEMORY_HIGH|memory-high|devbox-runner sets memory.high at 90 % of the workspace memory cap|"
  "DEVBOX_HEALTH_SWAP_MAX_PCT|percent|the watchdog reads the health line as degraded past the 50 % of swap it carries|"
  # The disk limit of the health line. require_disk_health_limit holds it above
  # the rescue trigger, and devbox-runner's HEALTH_DISK_MAX_PCT records the
  # refusals a limit at the trigger caused.
  "DEVBOX_HEALTH_DISK_MAX_PCT|share|the watchdog reads the health line as degraded at the 95 % of the root filesystem it carries|"
  "DEVBOX_SWAP_SIZE|swap||16g"
  # The admission keys of the prep-throughput spec, section 4: the rule, the
  # settle time between two grants, the idle CPU share and the two pressure
  # limits. devbox-pool reads each one from this file and carries its own
  # default.
  "DEVBOX_ADMISSION|admission|devbox-pool admits on the pressure rule it carries|"
  "DEVBOX_ADMIT_SETTLE|positive|devbox-pool admits nothing else for the 30 seconds after a grant it carries|"
  # The busy wait of docs/specs/2026-11-16-gate-overload-design.md, D6.
  "DEVBOX_ADMIT_BUSY_DELAY|delay|devbox-pool holds the head of a busy host's queue for at most the 60 seconds it carries|"
  "DEVBOX_ADMIT_CPU_IDLE|share|devbox-pool admits while at least the 25 % of all cores it carries are idle|"
  "DEVBOX_ADMIT_MEMORY_PRESSURE|share|devbox-pool admits below the 5 % memory pressure it carries|"
  "DEVBOX_ADMIT_IO_PRESSURE|share|devbox-pool admits below the 10 % I/O pressure it carries|"
  # The seed's time limit, D5 of docs/specs/2026-11-15-gate-fixes-4-0-1-design.md.
  # MEASURED: a seed of a few GiB took longer than the 600 s limit on a host
  # whose disk was busy.
  # devbox-runner reads it from this file and carries its default.
  "DEVBOX_SEED_MAX_SECONDS|seconds|devbox-runner stops a seed's copy after the 600 seconds it carries|"
)
declare -A HOST_KEY_OPT=() HOST_KEY_VALUE=() HOST_KEY_CURRENT=() HOST_KEY_SOURCE=()
# --hold-prep-seconds -> DEVBOX_HOLD_PREP_SECONDS, and back.
host_key_of() { local k="${1#--}"; k="${k^^}"; printf 'DEVBOX_%s' "${k//-/_}"; }
host_key_option() { local o="${1#DEVBOX_}"; o="${o,,}"; printf -- '--%s' "${o//_/-}"; }
# One usage text. The two copies it replaces had to gain every option twice.
USAGE="usage: install.sh [--local] [--workspace-image <name>] [--features \"<list>\"] [--workspace-memory <size>] [--max-grant-seconds <n>] [--total-tokens <n>] [--max-jobs <n>] [--pg-max-connections <n>] [--volume-gc-min-age-hours <n>] [--rescue-trigger-pct <n>] [--rescue-target-pct <n>] [--rescue-keep-recent <n>] [--hold-prep-seconds <n>] [--idle-cpus <n>] [--cpu-limit 0|1] [--memory-headroom <size>] [--workspace-memory-high <size>] [--health-swap-max-pct <n>] [--health-disk-max-pct <n>] [--swap-size <size>|0] [--admission pressure|tokens] [--admit-settle <seconds>] [--admit-busy-delay <seconds>|0] [--admit-cpu-idle <pct>] [--admit-memory-pressure <pct>] [--admit-io-pressure <pct>] [--seed-max-seconds <seconds>|0] [--dry-run] <ssh-host>|--local"
DRY_RUN=0
LOCAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace-image)   WORKSPACE_IMAGE="${2:?--workspace-image needs an image name}"; shift 2 ;;
    --workspace-image=*) WORKSPACE_IMAGE="${1#*=}"; shift ;;
    --features)          FEATURES="${2:?--features needs a space-separated feature list}"; shift 2 ;;
    --features=*)        FEATURES="${1#*=}"; shift ;;
    --workspace-memory)   WORKSPACE_MEMORY="${2:?--workspace-memory needs a size like 16g}"; shift 2 ;;
    --workspace-memory=*) WORKSPACE_MEMORY="${1#*=}"; shift ;;
    --max-grant-seconds)   MAX_GRANT_SECONDS="${2:?--max-grant-seconds needs a whole number of seconds like 3600}"; shift 2 ;;
    --max-grant-seconds=*) MAX_GRANT_SECONDS="${1#*=}"; shift ;;
    --total-tokens)   TOTAL_TOKENS="${2:?--total-tokens needs a whole number of tokens like 40}"; shift 2 ;;
    --total-tokens=*) TOTAL_TOKENS="${1#*=}"; shift ;;
    --max-jobs)   MAX_JOBS="${2:?--max-jobs needs a whole number of jobs like 3}"; shift 2 ;;
    --max-jobs=*) MAX_JOBS="${1#*=}"; shift ;;
    --pg-max-connections)   PG_MAX_CONNECTIONS="${2:?--pg-max-connections needs a whole number like 300}"; shift 2 ;;
    --pg-max-connections=*) PG_MAX_CONNECTIONS="${1#*=}"; shift ;;
    --volume-gc-min-age-hours)   VOLUME_GC_MIN_AGE_HOURS="${2:?--volume-gc-min-age-hours needs a whole number of hours like 24}"; shift 2 ;;
    --volume-gc-min-age-hours=*) VOLUME_GC_MIN_AGE_HOURS="${1#*=}"; shift ;;
    --rescue-trigger-pct)   RESCUE_TRIGGER_PCT="${2:?--rescue-trigger-pct needs a whole percent like 92}"; shift 2 ;;
    --rescue-trigger-pct=*) RESCUE_TRIGGER_PCT="${1#*=}"; shift ;;
    --rescue-target-pct)   RESCUE_TARGET_PCT="${2:?--rescue-target-pct needs a whole percent like 80}"; shift 2 ;;
    --rescue-target-pct=*) RESCUE_TARGET_PCT="${1#*=}"; shift ;;
    --rescue-keep-recent)   RESCUE_KEEP_RECENT="${2:?--rescue-keep-recent needs a whole number of workspaces like 10}"; shift 2 ;;
    --rescue-keep-recent=*) RESCUE_KEEP_RECENT="${1#*=}"; shift ;;
    --hold-prep-seconds|--idle-cpus|--cpu-limit|--memory-headroom|--workspace-memory-high|--health-swap-max-pct|--health-disk-max-pct|--swap-size|--admission|--admit-settle|--admit-busy-delay|--admit-cpu-idle|--admit-memory-pressure|--admit-io-pressure|--seed-max-seconds)
      HOST_KEY_OPT["$(host_key_of "$1")"]="${2:?$1 needs a value}"; shift 2 ;;
    --hold-prep-seconds=*|--idle-cpus=*|--cpu-limit=*|--memory-headroom=*|--workspace-memory-high=*|--health-swap-max-pct=*|--health-disk-max-pct=*|--swap-size=*|--admission=*|--admit-settle=*|--admit-busy-delay=*|--admit-cpu-idle=*|--admit-memory-pressure=*|--admit-io-pressure=*|--seed-max-seconds=*)
      HOST_KEY_OPT["$(host_key_of "${1%%=*}")"]="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --local) LOCAL=1; shift ;;
    -h|--help) echo "$USAGE"; exit 0 ;;
    -*) echo "install.sh: unknown option $1" >&2; exit 2 ;;
    *)
      [ -z "$HOST" ] || { echo "install.sh: two hosts given ($HOST, $1); provision one at a time" >&2; exit 2; }
      HOST="$1"; shift ;;
  esac
done
# --local installs on the machine this runs on: a rented VM installs its own
# server half at boot, and no ssh from a laptop reaches it as root. A host
# argument beside it is refused, because one of the two would be ignored, and a
# run that provisions the wrong machine says nothing about it.
if [ "$LOCAL" = 1 ]; then
  [ -z "$HOST" ] || { echo "install.sh: --local installs on this machine, and a host ($HOST) was given too; give one or the other" >&2; exit 2; }
  # Every step writes under /etc, /usr/local and /run. As another user the
  # first write fails after apparmor and docker are already installed, and the
  # host is left half provisioned.
  [ "$(id -u)" = 0 ] || { echo "install.sh: --local runs every step on this machine and needs root; run it as root" >&2; exit 2; }
  HOST="$(uname -n)"
fi
[ -n "$HOST" ] || { echo "$USAGE" >&2; exit 2; }

# The name is interpolated into a shell command on the host, so it is checked
# against the character set a Docker reference can actually use. Anything else
# would be an argv this script builds out of its own arguments and hands to
# another machine's shell.
require_image_name() {
  case "$1" in
    ""|*[!A-Za-z0-9._:/@-]*) echo "install.sh: refusing image name '$1': allowed characters are A-Za-z0-9._:/@-" >&2; exit 2 ;;
  esac
}

# A rental starts with no workspace image, and the presence check below refuses
# a host without one. A reference by digest names exactly one image, so pulling
# it cannot put another build in its place, which a tag could. Checked here,
# before the first change, so a bad name stops the run while the host is untouched.
PULL_IMAGE=""
if [ "$LOCAL" = 1 ]; then
  case "$WORKSPACE_IMAGE" in
    *@sha256:*) require_image_name "$WORKSPACE_IMAGE"; PULL_IMAGE="$WORKSPACE_IMAGE" ;;
  esac
fi

# This file sits one level below the repo root, so the payloads are addressed
# from the root: lib/devbox-lib.sh and server/bin/. readlink -f resolves an
# install.sh reached through a symlink to the checkout that actually holds
# them, which dirname on its own does not.
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST")
# The local form of that ssh: one shell that runs the same command string, so
# every step below runs unchanged and no second copy of a step can drift from
# the remote one. ssh joins its arguments with spaces and hands the string to
# the login shell, and this does the same. env -i gives that shell the clean
# environment an ssh session starts with: the caller exports the image's
# DEVBOX_* build pins, and a step that sources /etc/devbox/config and reads a
# key the file does not set would read the caller's value as the host's record.
install_local_shell() {
  local IFS=' '
  env -i PATH="$PATH" HOME="${HOME:-/root}" LANG="${LANG:-C}" bash -c "$*"
}
if [ "$LOCAL" = 1 ]; then
  SSH=(install_local_shell)
fi

# The gate account. A client reaches this host as GATE_USER with the
# gate password, and that account can run gate-root and nothing else. This
# file owns the account, the sudoers line and the sshd drop-in, so every host it
# installs can take a gate. infra/deploy sets the password; until it does, the
# account's password is locked.
GATE_USER=devbox-gate
GATE_ROOT=/usr/local/libexec/devbox/gate-root
GATE_SUDOERS=/etc/sudoers.d/devbox-gate
GATE_SSHD_DROPIN=/etc/ssh/sshd_config.d/10-devbox.conf
# Root's keys, in a root-owned file outside every home. The drop-in names it
# before .ssh/authorized_keys, so a sync or a delete inside /root cannot lock
# root out (the root-keys step below holds the incident).
ROOT_KEYS=/etc/ssh/authorized_keys.d/root
# Seconds until the sshd rollback puts the previous drop-in back, unless a fresh
# root login disarms it first. That login runs a few seconds after the reload.
SSHD_ROLLBACK_SECONDS=120

# The scheduled units, named once. Each name appears in the plan, in the deploy,
# in the enable and in the verification below, and a systemd unit is addressed by
# its exact file name: a timer whose service is spelled differently in one of
# those four places fails at the one that runs it, not at the one that is wrong.
# The watchdog is a service and no timer, so it is deployed on its
# own and is not a row of TIMER_UNITS. The two reconcile units it replaces are
# named so a host that carries them has them disabled, stopped and removed.
WATCHDOG_SERVICE="devbox-watchdog.service"
# Seconds the install waits for a fresh health line after the restart. systemd
# returns from the restart of a Type=notify unit after READY=1, which the
# watchdog sends after its first pass, so the line is usually there at once.
WATCHDOG_HEALTH_WAIT_SECONDS=45
RETIRED_UNITS=("devbox-reconcile.timer" "devbox-reconcile.service")
VOLUME_GC_SERVICE="devbox-volume-gc.service"
VOLUME_GC_TIMER="devbox-volume-gc.timer"
DATABASE_GC_SERVICE="devbox-database-gc.service"
DATABASE_GC_TIMER="devbox-database-gc.timer"
RESCUE_GC_SERVICE="devbox-rescue-gc.service"
RESCUE_GC_TIMER="devbox-rescue-gc.timer"
VHOST_GC_SERVICE="devbox-vhost-gc.service"
VHOST_GC_TIMER="devbox-vhost-gc.timer"
BROKER_CHECK_SERVICE="devbox-broker-check.service"
BROKER_CHECK_TIMER="devbox-broker-check.timer"

# The scheduled pairs, and one line each saying what the plan and the deploy report
# about them. Held as data rather than as two copies of the same twenty lines:
# the second timer is what turned the reconcile block below into a function, on
# this repository's rule that the second copy is the trigger to refactor. The
# reconcile pair was the first row until the watchdog replaced it.
# Fields are service, timer, the sentence both the plan and the enable print,
# and what a NON-ZERO exit of that service means. The fourth field is not
# decoration: these units use their exit status for opposite purposes.
# reconcile reports BY failing, so red there is the report arriving. gc-volumes
# acts on what it finds and goes red only when a removal genuinely failed, so red
# there is a fault. One message for both would teach an operator to read past the
# one that matters.
#
# The third pair names no PERIOD, unlike the two above it. The volume-gc line
# said "once a day" and had to be corrected here when its timer moved to 12h, so
# a period written in this table is a second copy of a number that lives in the
# timer file. This line says what the pass DOES instead, which is the part an
# operator is being asked to accept: it reclaims nothing at all until the root
# filesystem is past the trigger, and then it evicts LIVE workspaces.
# What the watchdog does, said once for the plan and for the deploy.
WATCHDOG_WHAT="runs 'devbox-runner watchdog': every 30 seconds it writes /run/devbox/health, ends a transaction idle past DEVBOX_LOCK_WAIT_KILL_SECONDS that blocks a gate, stops a gate past DEVBOX_GATE_MAX_SECONDS or one that does no work for DEVBOX_GATE_STALL_SECONDS, and alerts through /etc/devbox/alert-url; every second pass it runs 'devbox-runner reconcile --reclaim-files --reclaim-idle --kill-orphans'"
TIMER_UNITS=(
  "$VOLUME_GC_SERVICE|$VOLUME_GC_TIMER|runs 'devbox-runner gc-volumes' twice a day, removing workspace volumes with no container that are past the age floor|which means a volume removal FAILED, because a clean pass exits 0 however much it removed"
  "$DATABASE_GC_SERVICE|$DATABASE_GC_TIMER|runs 'devbox-runner gc-databases', removing the per-run databases a project created beneath its workspace, skipping every workspace a live pool grant names and every database something is still connected to|which means Postgres or docker would not answer, because a pass that dropped nothing because nothing was collectable exits 0"
  "$RESCUE_GC_SERVICE|$RESCUE_GC_TIMER|runs 'devbox-runner gc-rescue', which reclaims NOTHING until the root filesystem is past DEVBOX_RESCUE_TRIGGER_PCT and then evicts least-recently-used workspaces, one re-sync each, until it is back under DEVBOX_RESCUE_TARGET_PCT|which means the rescue pass could not read the disk, could not reach docker, or was refused a value it read, because a pass that finds no pressure exits 0 having removed nothing"
  "$VHOST_GC_SERVICE|$VHOST_GC_TIMER|runs 'devbox-runner gc-vhosts', removing a broker vhost only after it has had no connection for DEVBOX_VHOST_IDLE_HOURS, and never / or a name in DEVBOX_VHOST_GC_KEEP|which means the broker would not answer or a removal FAILED, because a pass that removed nothing exits 0"
  "$BROKER_CHECK_SERVICE|$BROKER_CHECK_TIMER|runs 'devbox-runner broker-check' every 2 minutes, which declares and deletes a dead-lettered quorum queue on the shared broker, restarts a dead rabbit_fifo_dlx_sup at once, and RESTARTS devbox-rabbitmq after five failed passes in a row, at most once an hour|which means the broker could not make a quorum queue on the last pass, the failure it exists to catch"
)

# Settles which workspace image this host uses, and sets `image`,
# `current_image` and `image_source`. Resolution order:
#
#   1. --workspace-image was passed          -> use it, it always wins
#   2. /etc/devbox/config already sets one   -> keep it, reported "(unchanged)"
#   3. neither                               -> ASK THE HOST what it runs
#
# Step 3 exists because the previous fallback guessed. Every host the earlier
# provisioner built has no /etc/devbox/config, so `current_image` came back
# empty and the fallback wrote devbox-workspace-base:latest over a live box
# whose only image is named after itself. The next ensure-workspace then ran
# `docker run` against an image that does not exist on that host, and every new
# workspace failed. A routine re-provision must never rename the image out from
# under a running box, so this adopts what the host actually runs instead:
#   a. the image of any existing container named ws-*
#   b. failing that, a local image whose repository ends in workspace-base
# Candidates are collapsed by image ID, never by the name they are spelled
# with. Compared by name, one image carrying two tags counted as two workspace
# images, so the refusal below aborted a host whose docker holds exactly one. A
# container created from an untagged reference counted as one more again.
# Exactly one distinct ID is adopted, under one of the tags that ID carries,
# and the run says which tag it took. None means a genuinely fresh host, which
# gets the neutral default. Two distinct IDs are REFUSED rather than guessed:
# picking one of them would hand one project's image to every other project on
# the same box.
resolve_workspace_image() {
  # Single quotes are what stop THIS shell expanding DEVBOX_WORKSPACE_IMAGE.
  # The remote shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_image="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_WORKSPACE_IMAGE:-}"')"
  if [ -n "$WORKSPACE_IMAGE" ]; then
    image="$WORKSPACE_IMAGE"
    image_source="from --workspace-image"
  elif [ -n "$current_image" ]; then
    image="$current_image"
    image_source="already set in /etc/devbox/config"
  else
    # Sent as a quoted heredoc over `bash -s`, not as a single-quoted command
    # string: both docker queries need their own single quotes, and the nested
    # '"'"' form is exactly what produced the Critical recorded further down.
    local host_images
    host_images="$("${SSH[@]}" 'bash -s' <<'REMOTE'
set -uo pipefail
# Full IDs on both sides. docker images truncates the ID to 12 characters
# unless --no-trunc, a container's .Image is always the full sha256: form, and
# two spellings of one identity compare unequal.
docker images --no-trunc --format 'tag {{.ID}} {{.Repository}}:{{.Tag}}' 2>/dev/null || true
docker ps -a --filter 'name=^ws-' --format '{{.ID}}' 2>/dev/null \
  | while read -r c; do
      docker inspect -f 'candidate {{.Image}} ws-container' "$c" 2>/dev/null || true
    done
docker images --no-trunc --format 'candidate {{.ID}} local-image {{.Repository}}' 2>/dev/null \
  | grep -E ' [^ ]*workspace-base$' || true
REMOTE
)"
    # Keyed on the ID, so every tag of one image collapses to one candidate.
    local -a candidate_ids=()
    mapfile -t candidate_ids < <(printf '%s\n' "$host_images" | awk '$1 == "candidate" { print $2 }' | sort -u)
    case "${#candidate_ids[@]}" in
      0)
        image="devbox-workspace-base:latest"
        image_source="fresh host, nothing to adopt" ;;
      1)
        local id origin
        id="${candidate_ids[0]}"
        origin="$(printf '%s\n' "$host_images" | awk -v i="$id" '$1 == "candidate" && $2 == i { print $3 }' | sort -u | paste -sd, -)"
        local -a tags=()
        mapfile -t tags < <(printf '%s\n' "$host_images" \
          | awk -v i="$id" '$1 == "tag" && $2 == i && $3 !~ /<none>/ { print $3 }' | sort -u)
        if [ "${#tags[@]}" -eq 0 ]; then
          # The one image the host runs carries no tag at all. Docker takes the
          # ID as a reference, so recording it keeps the host on the image it is
          # already running, rather than aborting a box that has exactly one.
          image="$id"
          image_source="adopted by image ID from $origin on $HOST, which holds no tag"
        else
          image="${tags[0]}"
          image_source="adopted from $origin on $HOST"
          [ "${#tags[@]}" -eq 1 ] || image_source="$image_source, and is one of ${#tags[@]} tags on that one image"
        fi ;;
      *)
        echo "install.sh: $HOST already runs more than one workspace image:" >&2
        # The ID is printed with its tags, because the ID is what made these
        # distinct and the tags are what the operator recognises.
        local i
        for i in "${candidate_ids[@]}"; do
          printf '    %s  %s\n' "$i" \
            "$(printf '%s\n' "$host_images" | awk -v k="$i" '$1 == "tag" && $2 == k { print $3 }' | sort -u | paste -sd, -)" >&2
        done
        echo "install.sh: refusing to guess; pass --workspace-image <name> to say which one it uses" >&2
        exit 2 ;;
    esac
  fi
  # The name is interpolated into a remote shell command below. Adopted names are
  # checked too: they come off the host, which is no more trusted than this
  # script's own arguments.
  require_image_name "$image"
}

# Settles which feature list this host records, and sets `features`,
# `current_features` and `features_source`. These are DEVBOX_WORKSPACE_IMAGE's
# own rules, applied to the second key that says what the image is:
#
#   1. --features was passed                 -> use it, it always wins
#   2. /etc/devbox/config already sets one    -> keep it, reported "(unchanged)"
#   3. neither                                -> record nothing at all
#
# Nothing wrote this key before, so devbox-image-check's documented per-host
# precedence could never fire and no host recorded what its image was built
# from. Step 3 records nothing rather than guessing a list. The host cannot be
# asked the way it is asked for the image: a feature is a build layer, and a
# built image does not carry the list it was rendered from. A guessed list
# written here would read as a record of the build while naming layers the build
# never applied, which is the failure resolve_workspace_image's own comment
# records, aimed at the other key.
#
# Every message below says the key is absent, and none of them promises a
# fallback. devbox-image-check has NO default list: it takes one from its
# arguments, or from DEVBOX_FEATURES in its environment, or from this file, and
# refuses when no source supplies one. A line here that told an operator the
# check carries three defaults of its own would send them looking for a list
# that no longer exists, and the run they are debugging exited 2 rather than
# probing anything.
resolve_workspace_features() {
  # Single quotes are what stop THIS shell expanding DEVBOX_FEATURES. The remote
  # shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_features="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_FEATURES:-}"')"
  if [ -n "$FEATURES" ]; then
    features="$FEATURES"
    features_source="from --features"
  elif [ -n "$current_features" ]; then
    features="$current_features"
    features_source="already set in /etc/devbox/config"
  else
    features=""
    features_source="not recorded, so devbox-image-check needs a list in its arguments or its environment"
  fi
  # Each name is interpolated into a remote shell command below, and becomes a
  # path under the features directory when devbox-image-check reads it there.
  # This is lib/devbox-lib.sh's require_safe_name, applied for the
  # reason devbox-image-check applies the same rule to the same value: a name
  # this script refuses must not reach a remote root shell through the config
  # file instead. A list adopted from the host is checked too, because the host
  # is no more trusted than this script's own arguments.
  #
  # read -r -a rather than an unquoted expansion: word splitting is wanted,
  # pathname expansion is not, and a list holding a `*` would otherwise be
  # checked as whatever files sit in this laptop's working directory.
  #
  # -d '' reads the WHOLE value. A plain read stops at the first NEWLINE, so
  # --features $'alpha\n'\''; id #' had alpha checked and every later name
  # written straight into the `bash -s '$image' '$features'` command string
  # below, unchecked, where the newline ends the quoted word and the rest is a
  # command the devbox runs as root. deploy.sh's own list read carries the same
  # -d '' for the milder half of this: a list written one name per line kept its
  # first name and dropped the others. read returns non-zero at end of input,
  # which is not a failure here.
  local -a names=()
  local f
  read -r -a names -d '' <<<"$features" || true
  for f in ${names[@]+"${names[@]}"}; do
    case "$f" in
      -*|*[!A-Za-z0-9._-]*) ;;
      # Stripping the dots tests every all-dots value at once. Listing them
      # instead is what left `.` and `...` accepted while `..` was refused.
      *) [ -z "${f//./}" ] || continue ;;
    esac
    echo "install.sh: refusing feature name '$f': allowed characters are A-Za-z0-9._-, and it may not be all dots or start with a dash" >&2
    exit 2
  done
  # Rebuilt from the names that passed, so one line of single spaces is what is
  # interpolated, written and compared. The raw value keeps whatever separators
  # an operator typed, and a newline among them reaches /etc/devbox/config, the
  # read-back line and every screen that prints the list.
  features=""
  [ "${#names[@]}" -eq 0 ] || features="${names[*]}"
}

# Settles the per-workspace memory cap this host records, and sets `memory`,
# `current_memory` and `memory_source`. The image's rules, applied to the third
# key that says how a workspace is built:
#
#   1. --workspace-memory was passed         -> use it, it always wins
#   2. /etc/devbox/config already sets one    -> keep it, reported "(unchanged)"
#   3. neither                                -> record nothing at all
#
# Step 3 records nothing rather than writing a number. devbox-runner carries the
# default, in one place, and a copy of it written here would be a second default
# to keep true. A host that records none therefore behaves exactly as it does
# today.
#
# This cap is what the kernel enforces, and it is the half nothing checked. The
# pool bounds CPU through DEVBOX_WANT_TOKENS, the cgroup bounds memory through
# this value, and the two were set independently. A gate that forked one pytest
# worker per token inside a container too small for them was killed by the kernel with
# `constraint=CONSTRAINT_MEMCG`, and pytest died before it could write a
# summary, so the client saw a non-zero exit with no cause.
#
# This function also brings back the two numbers that turn the cap into a
# budget, because a per-workspace limit means nothing on its own: DEVBOX_MAX_JOBS
# of them run at once, and their sum has to fit in the host's RAM.
resolve_workspace_memory() {
  # ONE round trip for all three values. The remote shell must expand the names,
  # after it has sourced the remote file, which is what the single quotes are
  # for. `|| true` on the meminfo read keeps this a config read first: a host
  # that cannot answer it still resolves its cap.
  local host_state
  # shellcheck disable=SC2016
  host_state="$("${SSH[@]}" '
    [ -r /etc/devbox/config ] && . /etc/devbox/config
    printf "cap %s\n" "${DEVBOX_WORKSPACE_MEMORY:-}"
    printf "jobs %s\n" "${DEVBOX_MAX_JOBS:-}"
    awk "/^MemTotal:/ {print \"total\", \$2}" /proc/meminfo 2>/dev/null || true
  ')"
  # Each value is ONE field of one keyed line, which is what keeps a hostile
  # /etc/devbox/config out of the rest of this function. A cap holding a newline
  # is the shape that once let a feature list past a plain `read` and into a
  # remote root shell; here the second field is all that is ever taken, and the
  # character check below still has to pass before it is used or written back.
  current_memory="$(printf '%s\n' "$host_state" | awk '$1 == "cap"   { print $2; exit }')"
  host_max_jobs="$(printf '%s\n'  "$host_state" | awk '$1 == "jobs"  { print $2; exit }')"
  host_mem_kb="$(printf '%s\n'    "$host_state" | awk '$1 == "total" { print $2; exit }')"
  # Both budget numbers come off the host, and both are read by arithmetic below.
  # A value that is not a count is DROPPED rather than refused HERE: this
  # function writes neither, and both only decide what it prints. The refusal
  # belongs to resolve_max_jobs, which is the function that may write
  # DEVBOX_MAX_JOBS back to the host, so a job count that reaches the file is
  # checked at the one place that puts it there rather than at both.
  case "$host_max_jobs" in ""|*[!0-9]*) host_max_jobs="" ;; esac
  case "$host_mem_kb"   in ""|*[!0-9]*) host_mem_kb=""   ;; esac
  if [ -n "$WORKSPACE_MEMORY" ]; then
    memory="$WORKSPACE_MEMORY"
    memory_source="from --workspace-memory"
  elif [ -n "$current_memory" ]; then
    memory="$current_memory"
    memory_source="already set in /etc/devbox/config"
  else
    memory=""
    memory_source="not recorded, so devbox-runner uses the default it carries"
  fi
  # `docker run --memory` takes a byte count with an optional k, m or g suffix,
  # and devbox-runner interpolates this value straight into that command on the
  # host. This is lib/devbox-lib.sh's require_safe_name rule, applied
  # for the reason resolve_workspace_features applies it to a feature name: a
  # value this script refuses must not reach a remote root shell through
  # /etc/devbox/config instead. A cap adopted from the host is checked too,
  # because the host is no more trusted than this script's own arguments.
  #
  # One trailing unit letter is stripped and the rest must be digits, which is
  # ^[0-9]+[kKmMgG]?$ written as a case. So `g`, `16gg`, `16 g` and `16g; id` are
  # all refused, and 16g, 16384m and 17179869184 are all accepted.
  if [ -n "$memory" ]; then
    local digits="${memory%[kKmMgG]}"
    case "$digits" in
      ""|*[!0-9]*)
        echo "install.sh: refusing workspace memory '$memory': it is a byte count with an optional k, m or g suffix, like 16g" >&2
        exit 2 ;;
    esac
  fi
}

# A validated cap in kB, or nothing when the arithmetic cannot hold it. Bash
# integers WRAP silently at 2^63, so a cap of twenty digits would otherwise be
# reported as a negative budget rather than as the typo it is. Only the report
# is refused here: docker still receives whatever value passed the character
# check above, because this function decides nothing but what is printed.
# 10# on every expansion, because a cap written 016g is decimal 16 to docker and
# octal 14 to bash arithmetic.
memory_kb() {
  local v="$1" n u kb
  n="${v%[kKmMgG]}"
  u="${v#"$n"}"
  case "$u" in
    k|K) kb=$(( 10#$n )) ;;
    m|M) kb=$(( 10#$n * 1024 )) ;;
    g|G) kb=$(( 10#$n * 1024 * 1024 )) ;;
    # No suffix is a byte count, which is what docker does with a bare number.
    *)   kb=$(( 10#$n / 1024 )) ;;
  esac
  [ "$kb" -gt 0 ] && [ "$kb" -le 1073741824 ] || return 1
  printf '%s' "$kb"
}

# kB as GiB with one decimal, which is the unit an operator reads a machine's
# RAM in. `free -g` reports a machine's RAM in GiB, and a cap times
# DEVBOX_MAX_JOBS has to be comparable with that number without anybody dividing
# by 1024 twice.
as_gib() { local t=$(( $1 * 10 / 1048576 )); printf '%d.%dG' $(( t / 10 )) $(( t % 10 )); }

# The cap printed with the arithmetic that makes it a budget. One workspace's
# limit times DEVBOX_MAX_JOBS is what the machine has to hold at once, and an
# operator recording 16g with DEVBOX_MAX_JOBS=4 on a 32G box is asking for 64G.
# The only place that shows up otherwise is a kernel OOM kill weeks later, in a
# gate whose pytest died before it could say why.
#
# A WARNING and never a refusal. The operator may know something this arithmetic
# does not, such as a gate that never approaches its cap, and a provision that
# refused on a sum would be a provision nobody could run on a busy box.
#
# Nothing is printed when the cap is not recorded, because there is nothing to
# multiply. A host that records only the cap gets the RAM it reports and no
# product, rather than a job count this file invented.
#
# The job count is the one THIS RUN RECORDS, not the one the host happens to hold
# now. install.sh writes DEVBOX_MAX_JOBS since this round, so a provision that
# raises the count has to multiply the cap by the NEW number: this line is a
# claim about the machine after the run, and a budget computed from the old count
# would understate exactly the run that changes it. resolve_max_jobs keeps the
# host's own value when no option is passed, so the two agree on every other run.
#
# The length guard is memory_kb's silent-wrap problem, aimed at the other factor:
# bash integers wrap at 2^63, so a job count of twenty digits would print a
# NEGATIVE budget rather than the typo it is. deploy.sh guards its own copy of
# this arithmetic the same way.
memory_budget_note() {
  [ -n "$memory" ] || return 0
  local cap_kb budget_kb jobs
  cap_kb="$(memory_kb "$memory")" || return 0
  jobs="${max_jobs:-${host_max_jobs:-}}"
  [ "${#jobs}" -le 6 ] || jobs=""
  if [ -z "$jobs" ]; then
    [ -n "$host_mem_kb" ] || return 0
    echo "    budget: $HOST reports $(as_gib "$host_mem_kb") of RAM and no DEVBOX_MAX_JOBS is set or recorded, so how many $memory workspaces it must hold at once is unknown here"
    return 0
  fi
  budget_kb=$(( cap_kb * jobs ))
  if [ -z "$host_mem_kb" ]; then
    echo "    budget: DEVBOX_MAX_JOBS=$jobs times $memory is $(as_gib "$budget_kb"), and $HOST did not report its total memory"
    return 0
  fi
  echo "    budget: DEVBOX_MAX_JOBS=$jobs times $memory is $(as_gib "$budget_kb") of the $(as_gib "$host_mem_kb") $HOST reports"
  [ "$budget_kb" -gt "$host_mem_kb" ] || return 0
  # A CEILING, not a commitment, so this is no longer a
  # warning on a host that records a cap. A warning that fires on every correct
  # deployment is one an operator learns to scroll past, which costs the next
  # real one its reader.
  #
  # The pool admitted against the full cap until protocol 3. MEASURED: that rule
  # refused a job with three quarters of a cap free beyond the reserve while the
  # CPU ran at under a third, because most gates peak far below their cap. It admits by a
  # fixed DEVBOX_MEMORY_HEADROOM now, so the figure above CAN be reached, and
  # swap and each workspace's memory.high are what make reaching it a slow gate
  # rather than a killed worker (docs/specs/2026-11-13-late-binding-queue-design.md
  # section 7).
  echo "    that is more than $HOST reports, and it is a CEILING rather than a commitment: devbox-pool grants a job only while MemAvailable less DEVBOX_MEMORY_RESERVE is at least DEVBOX_MEMORY_HEADROOM, and the gates that then grow past the RAM page to swap and are throttled at memory.high before the kernel kills at $memory"
  echo "    it is a real over-subscription on a host with no swap: there the kernel's only move is a kill, so keep DEVBOX_SWAP_SIZE above 0 where this figure passes the RAM"
}

# Settles how long a pool grant may be held on this host, and sets `max_grant`,
# `current_max_grant` and `max_grant_source`. The image's rules again, applied to
# the fourth key:
#
#   1. --max-grant-seconds was passed         -> use it, it always wins
#   2. /etc/devbox/config already sets one     -> keep it, reported "(unchanged)"
#   3. neither                                 -> record nothing at all
#
# Step 3 records nothing rather than writing 3600 here. devbox-runner carries the
# one default, the way it carries the memory cap's, and a copy written here would
# be a second default to keep true.
#
# This is the key `devbox-runner reconcile` reads to decide that a grant is old
# rather than slow, and the reconcile the watchdog runs below never reclaims on age
# alone: past the cap it returns a grant only when that workspace burns no CPU,
# so a cap that is too low costs a line in a report and never a running gate. A cap that is too low still matters on the day an operator runs
# `reconcile --reclaim` by hand, which is why the value is checked here and
# recorded once rather than typed at each of those runs.
#
# Its own round trip, like the image and the feature list, rather than a fourth
# field on the memory read: that read is the memory resolver's, and a key that
# rode along in it would have its behaviour decided by a function about
# something else.
resolve_max_grant_seconds() {
  # Single quotes are what stop THIS shell expanding DEVBOX_MAX_GRANT_SECONDS.
  # The remote shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_max_grant="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_MAX_GRANT_SECONDS:-}"')"
  if [ -n "$MAX_GRANT_SECONDS" ]; then
    max_grant="$MAX_GRANT_SECONDS"
    max_grant_source="from --max-grant-seconds"
  elif [ -n "$current_max_grant" ]; then
    max_grant="$current_max_grant"
    max_grant_source="already set in /etc/devbox/config"
  else
    max_grant=""
    max_grant_source="not recorded, so devbox-runner reconcile uses the default it carries"
  fi
  # The value is interpolated into the remote write below and then read by a
  # program that compares it against a clock, so it is checked here on the rule
  # resolve_workspace_memory states for the cap: a value this script refuses must
  # not reach a remote root shell through /etc/devbox/config instead. A value
  # adopted from the host is checked too, because the host is no more trusted
  # than this script's own arguments.
  #
  # Digits only, and never all zeros. Zero is refused rather than accepted as a
  # number, because a cap of 0 makes EVERY live grant older than the cap: the
  # report would name every gate on the box, and `reconcile --reclaim` run
  # against that report would take the tokens of gates that are running normally.
  # That is the over-subscription the pool exists to prevent, written as one typo
  # in a config file. Stripping the zeros tests 0, 00 and 0000 at once, the way
  # the feature check strips the dots.
  if [ -n "$max_grant" ]; then
    local bad=0
    case "$max_grant" in
      *[!0-9]*) bad=1 ;;
      *) [ -z "${max_grant//0/}" ] && bad=1 ;;
    esac
    if [ "$bad" = 1 ]; then
      echo "install.sh: refusing max grant seconds '$max_grant': it is a whole number of seconds, at least 1, like 3600" >&2
      exit 2
    fi
  fi
}

# Refuses a capacity that is not a positive integer, and names the key it came
# from. ONE function for both, because they are one rule under two names, and
# the rule is what the pool spends: `[ x -ge y ]` on a word prints an error and
# answers FALSE, so a DEVBOX_TOTAL_TOKENS of "8 cores" would not fail, it would
# turn the limit OFF and grant every job that asks. A limit that switches itself
# off silently is the failure this whole round is about, so it is refused here,
# before the value can reach /etc/devbox/config and be read by arithmetic on the
# host. A value adopted from the host is checked too, because the host is no more
# trusted than this script's own arguments.
#
# Zero is refused with the rest, which is why this is "positive" and not the
# non-negative rule a count usually gets. DEVBOX_TOTAL_TOKENS=0 grants nothing to
# anybody and DEVBOX_MAX_JOBS=0 blocks every job on an idle box, so a zero is a
# typo and never an intent. Stripping the zeros tests 0, 00 and 0000 at once, the
# way resolve_max_grant_seconds strips them and the feature check strips its
# dots.
require_capacity() {
  local label="$1" value="$2" bad=0
  case "$value" in
    *[!0-9]*) bad=1 ;;
    *) [ -z "${value//0/}" ] && bad=1 ;;
  esac
  [ "$bad" = 0 ] && return 0
  echo "install.sh: refusing $label '$value': it is a whole number, at least 1" >&2
  exit 2
}

# Settles how many tokens the pool on this host has, and sets `total_tokens`,
# `current_total_tokens` and `total_tokens_source`. The image's rules, applied to
# the fifth key:
#
#   1. --total-tokens was passed              -> use it, it always wins
#   2. /etc/devbox/config already sets one     -> keep it, reported "(unchanged)"
#   3. neither                                 -> record nothing at all
#
# Step 3 records nothing rather than writing nproc here. devbox-pool carries that
# fallback, in one place, and a copy of it written here would be a second default
# to keep true. A host that records none therefore behaves exactly as it does
# today.
#
# This is the key the whole round is about. devbox-pool reads DEVBOX_TOTAL_TOKENS
# from /etc/devbox/config, and until this run nothing wrote that line, so the
# assignment at the top of that file always fell through to nproc no matter what
# a deployment set. MEASURED: every token held by two gates, a third job
# blocked, and the box nearly idle with most of its RAM free. The
# reservation was the limit, not the machine.
#
# Its own round trip, like the image, the feature list and the grant cap, rather
# than a fifth field on the memory read: that read is the memory resolver's, and
# a key that rode along in it would have its behaviour decided by a function
# about something else.
resolve_total_tokens() {
  # Single quotes are what stop THIS shell expanding DEVBOX_TOTAL_TOKENS. The
  # remote shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_total_tokens="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_TOTAL_TOKENS:-}"')"
  if [ -n "$TOTAL_TOKENS" ]; then
    total_tokens="$TOTAL_TOKENS"
    total_tokens_source="from --total-tokens"
  elif [ -n "$current_total_tokens" ]; then
    total_tokens="$current_total_tokens"
    total_tokens_source="already set in /etc/devbox/config"
  else
    total_tokens=""
    total_tokens_source="not recorded, so devbox-pool falls back to nproc on $HOST"
  fi
  [ -z "$total_tokens" ] || require_capacity "total tokens" "$total_tokens"
}

# Settles how many jobs may hold tokens at once, and sets `max_jobs`,
# `current_max_jobs` and `max_jobs_source`. The same three rules, applied to the
# sixth key, and read in its own round trip for the reason the fifth is.
#
# This number is the pool's memory bound as well as its job bound: a workspace
# gets DEVBOX_WORKSPACE_MEMORY and this many run at once, so the two keys
# multiply into the budget memory_budget_note prints below. Raising it is
# therefore never only a CPU decision, and the note is what says so on the run
# that raises it.
resolve_max_jobs() {
  # Single quotes are what stop THIS shell expanding DEVBOX_MAX_JOBS. The remote
  # shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_max_jobs="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_MAX_JOBS:-}"')"
  if [ -n "$MAX_JOBS" ]; then
    max_jobs="$MAX_JOBS"
    max_jobs_source="from --max-jobs"
  elif [ -n "$current_max_jobs" ]; then
    max_jobs="$current_max_jobs"
    max_jobs_source="already set in /etc/devbox/config"
  else
    max_jobs=""
    max_jobs_source="not recorded, so devbox-pool uses the 3 jobs it carries"
  fi
  [ -z "$max_jobs" ] || require_capacity "max jobs" "$max_jobs"
}

# Refuses a Postgres connection cap that is not a positive integer with no
# leading zero, on _require_positive_int's own rule in server/bin/devbox-pool:
# bash arithmetic reads 0300 as octal 192, so a typo here would not fail, it
# would silently record a smaller cap than the one an operator typed. This
# value is interpolated into a `docker run -c max_connections=` flag and into
# an `ALTER SYSTEM SET max_connections =` statement that runs as root on
# another machine, so it is checked here before either ever sees it, on the
# rule resolve_workspace_memory states for the memory cap. A value adopted
# from the host is checked too, because the host is no more trusted than this
# script's own arguments.
require_pg_max_connections() {
  local value="$1"
  [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] && return 0
  echo "install.sh: refusing pg max connections '$value': write a positive integer with no leading zero, as in 300" >&2
  exit 2
}

# Settles the shared Postgres server's max_connections, and sets
# `pg_max_connections`, `current_pg_max_connections` and
# `pg_max_connections_source`. Resolution order:
#
#   1. --pg-max-connections was passed        -> use it, it always wins
#   2. /etc/devbox/config already sets one     -> keep it, reported "(unchanged)"
#   3. neither                                 -> the 300 default, WRITTEN here
#
# Step 3 differs from every resolver above it: those five record nothing when
# unset, because devbox-runner or devbox-pool carries the one fallback that
# keeps a host unchanged. Nothing else on this host ever applies
# max_connections; install.sh is the only program that runs `docker run` or
# `ALTER SYSTEM SET` against it, and pgvector/pgvector:pg16's OWN factory default
# is 100, the exact number the incident above measured. Recording nothing here
# would leave a freshly provisioned host, or one whose config predates this
# key, on that same 100 and ready to repeat the incident the first day three
# gates land on it together.
#
# Its own round trip, for the reason resolve_max_grant_seconds states for its
# own: a key that rode along on another resolver's read would have its
# behaviour decided by a function about something else. It also runs BEFORE
# the other six resolvers, unlike them: the shared Postgres section below
# needs this value settled before it decides whether to create the container
# or to ALTER an existing one, and that section runs ahead of the
# /etc/devbox/config write the other six resolvers feed.
resolve_pg_max_connections() {
  # Single quotes are what stop THIS shell expanding DEVBOX_PG_MAX_CONNECTIONS.
  # The remote shell must expand it, after it has sourced the remote file.
  # shellcheck disable=SC2016
  current_pg_max_connections="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_PG_MAX_CONNECTIONS:-}"')"
  if [ -n "$PG_MAX_CONNECTIONS" ]; then
    pg_max_connections="$PG_MAX_CONNECTIONS"
    pg_max_connections_source="from --pg-max-connections"
  elif [ -n "$current_pg_max_connections" ]; then
    pg_max_connections="$current_pg_max_connections"
    pg_max_connections_source="already set in /etc/devbox/config"
  else
    pg_max_connections="300"
    pg_max_connections_source="not recorded, so this run records the 300 default"
  fi
  require_pg_max_connections "$pg_max_connections"
}

# Settles the volume collector's age floor, and sets `volume_gc_min_age`,
# `current_volume_gc_min_age` and `volume_gc_min_age_source`. The grant cap's
# rules, applied to the eighth key:
#
#   1. --volume-gc-min-age-hours was passed   -> use it, it always wins
#   2. /etc/devbox/config already sets one     -> keep it, reported "(unchanged)"
#   3. neither                                 -> record nothing at all
#
# Step 3 records nothing rather than writing 48 here, on resolve_max_grant_seconds
# own rule: devbox-runner carries the one default, and a copy written here would
# be a second default to keep true.
#
# Checked here even when it was adopted from the host, because the value reaches
# a root shell on another machine through this file, and the host is no more
# trusted than this script own arguments. Zero is refused rather than recorded:
# gc-volumes refuses it too, and a floor this script wrote that the collector
# then refused would disable the schedule with nothing said.
resolve_volume_gc_min_age_hours() {
  # Single quotes stop THIS shell expanding the name; the remote shell expands it
  # after sourcing the remote file.
  # shellcheck disable=SC2016
  current_volume_gc_min_age="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_VOLUME_GC_MIN_AGE_HOURS:-}"')"
  if [ -n "$VOLUME_GC_MIN_AGE_HOURS" ]; then
    volume_gc_min_age="$VOLUME_GC_MIN_AGE_HOURS"
    volume_gc_min_age_source="from --volume-gc-min-age-hours"
  elif [ -n "$current_volume_gc_min_age" ]; then
    volume_gc_min_age="$current_volume_gc_min_age"
    volume_gc_min_age_source="already set in /etc/devbox/config"
  else
    volume_gc_min_age=""
    volume_gc_min_age_source="not recorded, so devbox-runner gc-volumes uses the 48 hours it carries"
  fi
  if [ -n "$volume_gc_min_age" ]; then
    [[ "$volume_gc_min_age" =~ ^[1-9][0-9]{0,4}$ ]] || {
      echo "install.sh: refusing volume gc min age '$volume_gc_min_age': write whole hours, at least 1, with no leading zero, as in 24" >&2
      exit 2; }
  fi
}

# Refuses a rescue percentage that is not two whole digits. One function for the
# trigger and the target, on the rule require_value states in deploy.sh: they are
# one policy, and a policy written out once per value is the shape that let three
# of four values ship unchecked there.
#
# A LEADING ZERO is refused on require_pg_max_connections' rule: bash reads 092
# as an invalid octal number, and gc-rescue compares this value arithmetically
# against what df reports. ONE digit is refused as a typo guard rather than as
# arithmetic: a target of 8 asks the collector to evict until the root
# filesystem is 8% full, which is every live workspace on the box, and 8 is what
# 80 looks like with a dropped key.
require_rescue_pct() {
  local label="$1" value="$2"
  [[ "$value" =~ ^[1-9][0-9]$ ]] && return 0
  echo "install.sh: refusing $label '$value': write whole percent, 10 to 99, with no leading zero, as in 92" >&2
  exit 2
}

# Settles the disk percentage at which the rescue collector starts, and sets
# `rescue_trigger_pct`, `current_rescue_trigger_pct` and
# `rescue_trigger_pct_source`. resolve_max_grant_seconds' three rules for the
# ninth key, so recording nothing leaves devbox-runner's own 92 standing.
#
# 50 to 99, and neither end of that range is arbitrary. Above 99 there is no
# trigger at all: df reports 100% only once the box is already dead, which in
# the incident above was 0 bytes free and Postgres in a restart loop. Below 50
# the collector spends a developer's next gate to reclaim a disk that is half
# empty, and one eviction was MEASURED at about twice an ordinary gate.
#
# Checked here even when it was adopted from the host, for the reason
# resolve_volume_gc_min_age_hours states: the value reaches a root shell on
# another machine through /etc/devbox/config, and the host is no more trusted
# than this script's own arguments.
resolve_rescue_trigger_pct() {
  # Single quotes stop THIS shell expanding the name; the remote shell expands it
  # after sourcing the remote file.
  # shellcheck disable=SC2016
  current_rescue_trigger_pct="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_RESCUE_TRIGGER_PCT:-}"')"
  if [ -n "$RESCUE_TRIGGER_PCT" ]; then
    rescue_trigger_pct="$RESCUE_TRIGGER_PCT"
    rescue_trigger_pct_source="from --rescue-trigger-pct"
  elif [ -n "$current_rescue_trigger_pct" ]; then
    rescue_trigger_pct="$current_rescue_trigger_pct"
    rescue_trigger_pct_source="already set in /etc/devbox/config"
  else
    rescue_trigger_pct=""
    rescue_trigger_pct_source="not recorded, so devbox-runner gc-rescue uses the 92 it carries"
  fi
  if [ -n "$rescue_trigger_pct" ]; then
    require_rescue_pct "rescue trigger percent" "$rescue_trigger_pct"
    # Arithmetic only after the shape check above, which is what makes the two
    # digits safe to compare rather than a word that turns the test into an
    # error message and a false.
    if [ "$rescue_trigger_pct" -lt 50 ] || [ "$rescue_trigger_pct" -gt 99 ]; then
      echo "install.sh: refusing rescue trigger percent '$rescue_trigger_pct': write 50 to 99, as in 92; under 50 the collector evicts live workspaces off a half-empty disk, and over 99 it never starts at all" >&2
      exit 2
    fi
  fi
}

# Settles the disk percentage at which the rescue collector stops, and sets
# `rescue_target_pct`, `current_rescue_target_pct` and
# `rescue_target_pct_source`. The same three rules for the tenth key, so
# recording nothing leaves devbox-runner's own 80 standing.
#
# This value has no range of its own beyond the two digits require_rescue_pct
# demands. Its real bound is the trigger, and require_rescue_window below is
# where the pair is compared, because neither number alone can break that rule.
resolve_rescue_target_pct() {
  # Single quotes stop THIS shell expanding the name; the remote shell expands it
  # after sourcing the remote file.
  # shellcheck disable=SC2016
  current_rescue_target_pct="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_RESCUE_TARGET_PCT:-}"')"
  if [ -n "$RESCUE_TARGET_PCT" ]; then
    rescue_target_pct="$RESCUE_TARGET_PCT"
    rescue_target_pct_source="from --rescue-target-pct"
  elif [ -n "$current_rescue_target_pct" ]; then
    rescue_target_pct="$current_rescue_target_pct"
    rescue_target_pct_source="already set in /etc/devbox/config"
  else
    rescue_target_pct=""
    rescue_target_pct_source="not recorded, so devbox-runner gc-rescue uses the 80 it carries"
  fi
  [ -z "$rescue_target_pct" ] || require_rescue_pct "rescue target percent" "$rescue_target_pct"
}

# Settles how many most-recently-used workspaces the rescue collector may never
# evict, and sets `rescue_keep_recent`, `current_rescue_keep_recent` and
# `rescue_keep_recent_source`. The same three rules for the eleventh key, so
# recording nothing leaves devbox-runner's own 10 standing.
#
# At least 1, and 0 is refused rather than recorded, on the volume floor's rule:
# 0 turns this key from a floor into no floor, and a 0 written here would let one
# pass evict every workspace on the box whose lock is free, with nothing said on
# either side. This is the rail that holds whatever the pressure, so the one
# value that removes it is the one value this script may not write.
resolve_rescue_keep_recent() {
  # Single quotes stop THIS shell expanding the name; the remote shell expands it
  # after sourcing the remote file.
  # shellcheck disable=SC2016
  current_rescue_keep_recent="$("${SSH[@]}" '[ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_RESCUE_KEEP_RECENT:-}"')"
  if [ -n "$RESCUE_KEEP_RECENT" ]; then
    rescue_keep_recent="$RESCUE_KEEP_RECENT"
    rescue_keep_recent_source="from --rescue-keep-recent"
  elif [ -n "$current_rescue_keep_recent" ]; then
    rescue_keep_recent="$current_rescue_keep_recent"
    rescue_keep_recent_source="already set in /etc/devbox/config"
  else
    rescue_keep_recent=""
    rescue_keep_recent_source="not recorded, so devbox-runner gc-rescue uses the 10 it carries"
  fi
  if [ -n "$rescue_keep_recent" ]; then
    [[ "$rescue_keep_recent" =~ ^[1-9][0-9]{0,4}$ ]] || {
      echo "install.sh: refusing rescue keep recent '$rescue_keep_recent': write a whole number of workspaces, at least 1, with no leading zero, as in 10" >&2
      exit 2; }
  fi
}

# The window itself, which neither number alone can break. Called after the two
# resolvers rather than from inside either: the trigger may arrive from an option
# while the target is adopted from the host, so a check living in one resolver
# would run before the other value existed.
#
# HALF a window is refused rather than completed from a number written here. A
# trigger of 60 recorded beside devbox-runner's own target of 80 is a collector
# that starts at 60% and evicts until it reaches 80%, which it already is: it
# would take every live workspace whose lock is free, stopping only at the
# keep-recent floor, and each of those evictions costs a developer a gate of
# about twice the usual time. The pair is one decision, and the two
# defaults that make it safe live in devbox-runner, so this asks for both keys
# rather than keeping a second copy of one of them here.
require_rescue_window() {
  [ -n "$rescue_trigger_pct" ] || [ -n "$rescue_target_pct" ] || return 0
  if [ -z "$rescue_trigger_pct" ] || [ -z "$rescue_target_pct" ]; then
    echo "install.sh: refusing half a rescue window: DEVBOX_RESCUE_TRIGGER_PCT is ${rescue_trigger_pct:-unset} and DEVBOX_RESCUE_TARGET_PCT is ${rescue_target_pct:-unset}" >&2
    echo "install.sh: settle both, or neither, and let devbox-runner gc-rescue use the 92 and 80 it carries" >&2
    exit 2
  fi
  [ "$rescue_target_pct" -lt "$rescue_trigger_pct" ] || {
    echo "install.sh: refusing rescue target percent $rescue_target_pct against a trigger of $rescue_trigger_pct: the target must be BELOW the trigger, or the collector is already at its target the moment it starts and evicts until only the keep-recent workspaces are left" >&2
    exit 2; }
}

# The check of one host key's value, by the class its HOST_KEYS row names.
# deploy.sh's require_value carries the same classes for the same keys, and the
# two must agree, for the reason resolve_workspace_memory states: a value this
# script refuses must not reach a root shell on another machine through
# /etc/devbox/config instead. Every class is digits and at most one unit letter,
# or one of two fixed words, so a value that passes is safe to single-quote into
# a remote command.
#
#   positive     a whole number, at least 1, no leading zero: devbox-pool reads
#                these in $(( )), where bash reads 0900 as an invalid octal
#                number, and a cpu.max of 0 cores is a value the kernel refuses
#   cores        the same, of four digits at most: devbox-pool and devbox-runner
#                refuse more, and the pool refuses on EVERY command, so a value
#                this file recorded and they refuse would stop every gate
#   switch       0 or 1
#   memory       a byte count with an optional k, m or g suffix, the shape
#                devbox-pool's _bytes_of reads
#   memory-high  the same, above 0, and at most the workspace memory cap: a
#                memory.high above memory.max never throttles, because the kernel
#                kills at the cap first, so that soft limit would be no limit
#   percent      whole percent, 10 to 99, require_rescue_pct's rule
#   swap         0, or a size of at least 1k: 0 is the operator's "no swap",
#                and memory_kb bounds the rest at 1 TiB against a silent wrap
#   admission    pressure or tokens: devbox-pool refuses any other word on
#                every command, so a value recorded past it stops every gate
#   share        whole percent, 1 to 100, no leading zero: devbox-pool's own
#                rule for the idle CPU share and a pressure limit, refused on
#                every command the same way; and the watchdog's disk limit,
#                where 100 degrades a full disk only
#   delay        whole seconds from 0, six digits at most, no leading zero:
#                devbox-pool's rule for the busy wait, where 0 turns it off,
#                refused on every command the same way
require_host_key() {
  local key="$1" class="$2" value="$3" kb cap_kb rule=""
  case "$class" in
    positive) [[ "$value" =~ ^[1-9][0-9]{0,5}$ ]] || rule="write a whole number, at least 1, with no leading zero" ;;
    seconds)  [[ "$value" =~ ^(0|[1-9][0-9]{0,5})$ ]] || rule="write a whole number of seconds with no leading zero, or 0 for no limit" ;;
    cores)    [[ "$value" =~ ^[1-9][0-9]{0,3}$ ]] || rule="write a whole number of cores, 1 to 9999, with no leading zero" ;;
    switch)   [[ "$value" =~ ^[01]$ ]] || rule="write 0 or 1" ;;
    memory)   [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]] || rule="it is a byte count with an optional k, m or g suffix, like 12g" ;;
    memory-high)
      if ! [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]] || ! kb="$(memory_kb "$value")"; then
        rule="it is a byte count above 0 with an optional k, m or g suffix, like 14g"
      elif [ -n "$memory" ] && cap_kb="$(memory_kb "$memory")" && [ "$kb" -gt "$cap_kb" ]; then
        rule="it is above the workspace memory cap $memory, and a soft limit above the kill limit never throttles anything"
      fi ;;
    percent)  [[ "$value" =~ ^[1-9][0-9]$ ]] || rule="write whole percent, 10 to 99, with no leading zero, as in 50" ;;
    admission) [[ "$value" =~ ^(pressure|tokens)$ ]] || rule="write pressure or tokens" ;;
    share)    [[ "$value" =~ ^([1-9][0-9]?|100)$ ]] || rule="write whole percent, 1 to 100, with no leading zero, as in 25" ;;
    delay)    [[ "$value" =~ ^(0|[1-9][0-9]{0,5})$ ]] || rule="write a whole number of seconds with no leading zero, or 0 for no busy wait, as in 60" ;;
    swap)
      if ! [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]]; then
        rule="it is a byte count with an optional k, m or g suffix, like 16g, or 0 for no swap"
      elif [ -n "${value//[0kKmMgG]/}" ] && ! memory_kb "$value" >/dev/null; then
        rule="it is 0 for no swap, or a size from 1k to 1024g"
      fi ;;
    *)
      # A class this file does not define is a bug HERE. deploy.sh's require_value
      # once named a class it never defined, matched nothing, and accepted every
      # value for as long as it shipped.
      echo "install.sh: no value class '$class' for $key; that is a bug in install.sh" >&2
      exit 2 ;;
  esac
  [ -z "$rule" ] && return 0
  echo "install.sh: refusing $key '$value': $rule" >&2
  exit 2
}

# Settles every row of HOST_KEYS, and fills HOST_KEY_VALUE, HOST_KEY_CURRENT and
# HOST_KEY_SOURCE. resolve_max_grant_seconds' three rules, row by row:
#
#   1. the option was passed            -> use it, it always wins
#   2. /etc/devbox/config records one   -> keep it, reported "(unchanged)"
#   3. neither                          -> the row's default, or record nothing
#
# ONE round trip for every row, and each answer is one keyed line, so a value
# can only ever land on its own key. A line no row names is dropped, and the
# check below still has to pass before a value is used or written back: a value
# adopted from the host is checked too, because the host is no more trusted than
# this script's own arguments.
#
# Runs after resolve_workspace_memory, because memory-high compares against the
# cap that run settled.
resolve_host_keys() {
  local row key class reader default remote reply line
  remote='[ -r /etc/devbox/config ] && . /etc/devbox/config'
  for row in "${HOST_KEYS[@]}"; do
    key="${row%%|*}"
    # Built here, so this shell writes the key's NAME and the remote shell
    # expands its value after sourcing its own file. Every name is a constant
    # of HOST_KEYS.
    remote+="; printf '%s=%s\\n' $key \"\${$key:-}\""
  done
  reply="$("${SSH[@]}" "$remote")"
  for row in "${HOST_KEYS[@]}"; do
    key="${row%%|*}"
    HOST_KEY_CURRENT[$key]=""
  done
  while IFS= read -r line; do
    key="${line%%=*}"
    # An empty name is no array subscript bash accepts, so it is tested first.
    if [ -z "$key" ] || [ -z "${HOST_KEY_CURRENT[$key]+x}" ]; then continue; fi
    HOST_KEY_CURRENT[$key]="${line#*=}"
  done <<<"$reply"
  for row in "${HOST_KEYS[@]}"; do
    IFS='|' read -r key class reader default <<<"$row"
    if [ -n "${HOST_KEY_OPT[$key]-}" ]; then
      HOST_KEY_VALUE[$key]="${HOST_KEY_OPT[$key]}"
      HOST_KEY_SOURCE[$key]="from $(host_key_option "$key")"
    elif [ -n "${HOST_KEY_CURRENT[$key]}" ]; then
      HOST_KEY_VALUE[$key]="${HOST_KEY_CURRENT[$key]}"
      HOST_KEY_SOURCE[$key]="already set in /etc/devbox/config"
    elif [ -n "$default" ]; then
      HOST_KEY_VALUE[$key]="$default"
      HOST_KEY_SOURCE[$key]="the default install.sh carries"
    else
      HOST_KEY_VALUE[$key]=""
      HOST_KEY_SOURCE[$key]="not recorded, so $reader"
    fi
    [ -z "${HOST_KEY_VALUE[$key]}" ] || require_host_key "$key" "$class" "${HOST_KEY_VALUE[$key]}"
  done
}

# The row of `$key` written as the plan prints it: the value or "none", and its
# source. The label is the key itself. Its words in lower case would make
# "workspace memory high" begin with "workspace memory", another label of this
# plan, and a reader that parses one line would take the other for it.
host_key_line() {
  printf '    %s: %s (%s)\n' "$1" "${HOST_KEY_VALUE[$1]:-none}" "${HOST_KEY_SOURCE[$1]}"
}

# The swap of this host (docs/specs/2026-11-13-late-binding-queue-design.md
# section 7.2). MEASURED: no host had swap, so a host whose RAM ran out had one
# move left, a kill, and the kernel killed test workers in several workspaces and
# the shared broker. Admission by a fixed headroom (devbox-pool) is safe only
# because this swap and each workspace's memory.high turn the same burst into a
# slow gate rather than a dead one.
#
# devbox-runner gc-rescue's own trigger when /etc/devbox/config records none. The
# swap file is refused where it would take the root filesystem to the trigger,
# so this file has to know the number the collector acts on.
# tests/test-install-swap.sh holds it equal to the runner's.
RUNNER_RESCUE_TRIGGER_PCT=92
# devbox-runner's own DEVBOX_HEALTH_DISK_MAX_PCT, for require_disk_health_limit.
# tests/test-install-swap.sh holds it equal to the runner's.
RUNNER_HEALTH_DISK_MAX_PCT=95

# The disk limit of the health line against the rescue trigger, each the value
# this run records or, when it records none, the one devbox-runner carries.
# Called after resolve_host_keys and the rescue resolvers, on
# require_rescue_window's rule: the two values come from different resolvers.
#
# A limit at or below the trigger is refused. MEASURED: a host degraded at the
# trigger refused every gate for the minutes gc-rescue took to free its disk,
# and devbox-runner's HEALTH_DISK_MAX_PCT holds the incident. The watchdog
# ignores such a value when a hand edit records one, so writing it here would
# record a number the host does not use.
require_disk_health_limit() {
  local limit="${HOST_KEY_VALUE[DEVBOX_HEALTH_DISK_MAX_PCT]:-$RUNNER_HEALTH_DISK_MAX_PCT}"
  local trigger="${rescue_trigger_pct:-$RUNNER_RESCUE_TRIGGER_PCT}"
  [ "$limit" -le "$trigger" ] || return 0
  echo "install.sh: refusing DEVBOX_HEALTH_DISK_MAX_PCT $limit against DEVBOX_RESCUE_TRIGGER_PCT $trigger: the disk limit must be ABOVE the rescue trigger, or the host refuses every gate while gc-rescue frees its disk; set DEVBOX_HEALTH_DISK_MAX_PCT from $((trigger + 1)) to 100" >&2
  exit 2
}

# DEVBOX_SWAP_SIZE in kB, or 0 for no swap. The value passed require_host_key.
swap_size_kb() {
  local v="${HOST_KEY_VALUE[DEVBOX_SWAP_SIZE]}"
  if [ -z "${v//[0kKmMgG]/}" ]; then printf '0'; else memory_kb "$v"; fi
}

# One quoted script on the remote shell's stdin, with two words that are digits
# and nothing else, so no value is expanded twice. The host's facts decide
# everything, and each one is read where it is used. The steps of the spec's
# section 7.2:
#
#   1. active swap of at least the size, the host's own or ours: keep it
#   2. otherwise /swapfile-devbox at 0600, mkswap, swapon, one /etc/fstab line
#   3. vm.swappiness=10 in /etc/sysctl.d/90-devbox-swap.conf, applied, on both
#      branches, so the kernel pages only under pressure and a gate keeps its
#      working set in RAM until then
#   4. a file that takes the root filesystem to the rescue trigger is refused
#   5. DEVBOX_SWAP_SIZE=0 sends no script at all (provision_swap)
#   6. a swapoff, mkswap or swapon that fails ends the step
#
# Growing /swapfile-devbox turns the old file off first, and a swapoff forces
# every page in it back into RAM. On a host whose gates are paging, the kernel
# then kills processes when RAM cannot hold them, the failure this swap exists
# to prevent. So the step refuses to grow a file that has pages in use (the
# Used column of /proc/swaps), and grows only an idle one.
#
# A failure prints one `failed <reason>` line and exits 1, and the caller turns
# it into `provision: FAILED: <reason>`: a host without the swap it was told to
# have must not report a green install.
# shellcheck disable=SC2016  # the remote shell expands it, on the host it reads
SWAP_REMOTE='set -uo pipefail
want_kb="$1"
trigger="$2"
swaps=/proc/swaps
file=/swapfile-devbox
fstab=/etc/fstab
conf=/etc/sysctl.d/90-devbox-swap.conf
fail() { printf "failed %s\n" "$*"; exit 1; }
[ -r "$swaps" ] || fail "$swaps is not readable, so the swap of this host is unknown"
active_kb="$(awk "NR > 1 && \$3 ~ /^[0-9]+\$/ { s += \$3 } END { print s + 0 }" "$swaps")" \
  || fail "$swaps could not be read"
file_active=0
awk -v f="$file" "NR > 1 && \$1 == f { found = 1 } END { exit !found }" "$swaps" && file_active=1
# /proc/swaps reports a swap area less its one header page, so a file of
# exactly DEVBOX_SWAP_SIZE always read as smaller than it. A host whose file
# was the right size was then refused a deploy while gates had pages in it,
# and an idle one had its file turned off and written again on every deploy.
# The file is measured by its own size, which mkswap and swapon never change.
file_kb=0
[ -f "$file" ] && file_kb=$(( $(stat -c %s "$file") / 1024 ))
if [ "$active_kb" -ge "$want_kb" ]; then
  echo "    kept: ${active_kb} kB of swap is active, at least the ${want_kb} kB of DEVBOX_SWAP_SIZE"
elif [ "$file_active" = 1 ] && [ "$file_kb" -ge "$want_kb" ]; then
  echo "    kept: the active $file is ${file_kb} kB, at least the ${want_kb} kB of DEVBOX_SWAP_SIZE"
else
  # The old file is already counted in the used blocks, so only the growth is new.
  need_kb=$(( want_kb - file_kb ))
  [ "$need_kb" -gt 0 ] || need_kb=0
  read -r used avail <<<"$(df -P -k / | awk "NR == 2 { print \$3, \$4 }")"
  [[ "${used-}" =~ ^[0-9]+$ && "${avail-}" =~ ^[0-9]+$ ]] && [ $(( used + avail )) -gt 0 ] \
    || fail "df gave no readable usage for /, so a swap file of ${want_kb} kB cannot be measured against DEVBOX_RESCUE_TRIGGER_PCT"
  # df rounds its Use% UP, and gc-rescue starts at the trigger itself, not past
  # it, so the figure is rounded up and compared with -ge. A disk this file fills
  # to the trigger is a disk whose live workspaces gc-rescue then evicts, each a
  # full re-sync for its owner, to make room for the swap of this host.
  pct=$(( ( (used + need_kb) * 100 + used + avail - 1 ) / (used + avail) ))
  if [ "$need_kb" -ge "$avail" ] || [ "$pct" -ge "$trigger" ]; then
    fail "a swap file of ${want_kb} kB takes the root filesystem to ${pct}%, at or past DEVBOX_RESCUE_TRIGGER_PCT ${trigger}%, where gc-rescue evicts live workspaces; lower DEVBOX_SWAP_SIZE, or set it to 0 for no swap"
  fi
  if [ "$file_active" = 1 ]; then
    file_used="$(awk -v f="$file" "NR > 1 && \$1 == f { print \$4 }" "$swaps")"
    [[ "$file_used" =~ ^[0-9]+$ ]] || fail "$swaps gave no readable Used figure for $file"
    [ "$file_used" -eq 0 ] \
      || fail "the active $file is smaller than DEVBOX_SWAP_SIZE and holds ${file_used} kB of paged-out memory, and a swapoff would force that back into RAM; resize it with no gate running"
    swapoff "$file" || fail "swapoff $file failed, so the smaller swap file it replaces is still in use"
  fi
  rm -f "$file" || fail "could not remove the old $file"
  # umask 077 BEFORE the first byte: swap holds paged-out memory, a password in a
  # process included, so the file is never readable by another user, not even for
  # the time dd takes. dd rather than fallocate, because a preallocated file is
  # one some filesystems hold as unwritten extents, and swapon refuses those.
  ( umask 077 && dd if=/dev/zero of="$file" bs=1M count=$(( (want_kb + 1023) / 1024 )) status=none ) \
    || fail "writing $file failed"
  chmod 0600 "$file" || fail "chmod 0600 $file failed"
  mkswap "$file" >/dev/null || fail "mkswap $file failed"
  swapon "$file" || fail "swapon $file failed, so this host has less swap than DEVBOX_SWAP_SIZE"
  if ! grep -qs "^$file[[:space:]]" "$fstab"; then
    printf "%s none swap sw 0 0\n" "$file" >>"$fstab" || fail "could not add $file to $fstab, so the swap would not survive a reboot"
  fi
  echo "    created $file at 0600, ${want_kb} kB, active and in $fstab"
fi
printf "vm.swappiness=10\n" >"$conf" || fail "could not write $conf"
sysctl -q -p "$conf" >/dev/null || fail "sysctl could not apply $conf"
echo "    vm.swappiness=10 in $conf, applied"'

# Runs SWAP_REMOTE against the trigger this run settled, or the one
# devbox-runner carries. DEVBOX_SWAP_SIZE=0 sends nothing: no swap is the
# operator's choice, and devbox doctor reports that host's swap as skipped. A
# /swapfile-devbox an earlier run made stays active, because removing swap from
# a host under load is how it runs out of memory.
provision_swap() {
  local swap_kb trigger out rc=0 reason
  swap_kb="$(swap_size_kb)"
  if [ "$swap_kb" = 0 ]; then
    echo "    no swap added: DEVBOX_SWAP_SIZE=0 (${HOST_KEY_SOURCE[DEVBOX_SWAP_SIZE]}), and devbox doctor reports the swap of $HOST as skipped"
    return 0
  fi
  trigger="${rescue_trigger_pct:-$RUNNER_RESCUE_TRIGGER_PCT}"
  out="$("${SSH[@]}" "bash -s '$swap_kb' '$trigger'" <<<"$SWAP_REMOTE")" || rc=$?
  # grep exits 1 when every line is the failed line, which goes to stderr below.
  [ -z "$out" ] || printf '%s\n' "$out" | grep -v '^failed ' || true
  [ "$rc" -eq 0 ] && return 0
  reason="$(printf '%s\n' "$out" | sed -n 's/^failed //p' | tail -n 1)"
  echo "provision: FAILED: ${reason:-$HOST did not answer the swap step (ssh exit $rc)}" >&2
  exit 1
}

# pgvector/pgvector:pg16 is the official postgres:16 on Debian with the vector
# extension added. postgres:16-alpine ran here first, and a project's gate
# failed on `CREATE EXTENSION vector` because that image does not ship it.
pg_image="pgvector/pgvector:pg16"

# sysbox-ce, the container runtime the docker feature needs on the host
# (docs/workspace-image.md section 9). A workspace's own dockerd needs a user
# namespace to be root in: the host's docker socket would give every workspace
# root on the host, and --privileged every host device, so the design rejects
# both.
#
# Pinned by version AND by the sha256 nestybox publishes in the release notes of
# v0.7.1. MEASURED: the GitHub release asset and
# downloads.nestybox.com/sysbox/releases/v0.7.1/sysbox-ce_0.7.1-0.linux_amd64.deb
# are the same bytes, with this sha256, and dpkg reports the version 0.7.1.linux.
#
# The kernel floor is the one Sysbox needs without shiftfs, which Debian does
# not ship: ID-mapped mounts for bind mounts from 5.12, and ID-mapped overlayfs
# for the container's root from 5.19 (the v0.6.1 release notes). Under 5.19
# Sysbox has to change the ownership of each container's root filesystem when
# it starts the container. The package's own preinst
# knows no Debian release after 11 and lets any other release through at 5.5,
# so the floor is checked here instead.
SYSBOX_VERSION="0.7.1"
SYSBOX_DEB_SHA256="9d6d5484f980d0a17f86c492c1262015c2afb66280bdb97215b79fde6a0261c5"
SYSBOX_DEB_URL="https://github.com/nestybox/sysbox/releases/download/v0.7.1/sysbox-ce_0.7.1.linux_amd64.deb"
SYSBOX_MIN_KERNEL="5.19"

# Whether the resolved feature list names docker. The runner reads the same list
# from /etc/devbox/config to decide whether a workspace starts under
# sysbox-runc, so the two halves agree on which hosts need the runtime.
features_name_docker() {
  case " ${features:-} " in
    *" docker "*) return 0 ;;
  esac
  return 1
}

# One script, sent on stdin, in two modes. `check` changes nothing: it refuses a
# host Sysbox cannot run on and prints one state line. `install` checks again,
# then installs the pinned package when it is absent and proves the runtime is
# registered with docker. A quoted heredoc and positional arguments, so no value
# is expanded twice (AGENTS.md, "A command built as a string for a remote
# shell"). None of the four values is a secret.
#
# Exit 3 is a host Sysbox cannot run on, exit 4 another sysbox-ce version
# already installed, and exit 5 a /etc/docker/daemon.json that install.sh will
# not edit. All three are refusals the operator acts on, and the caller turns
# them into install.sh's exit 2. Anything else non-zero is a failure.
#
# The check line is "sysbox-ce <state> <version>". The state is absent, pinned,
# unconfigured (the pinned version, which dpkg does not report as "install ok
# installed") or other.
sysbox_remote() {
  "${SSH[@]}" bash -s -- "$1" "$SYSBOX_VERSION" "$SYSBOX_DEB_SHA256" "$SYSBOX_DEB_URL" "$SYSBOX_MIN_KERNEL" <<'REMOTE'
set -euo pipefail
mode="$1" ver="$2" sum="$3" url="$4" min_kernel="$5"
daemon_json=/etc/docker/daemon.json
time_ns_off=0
unsupported() {
  echo "install.sh: this host cannot run sysbox-ce $ver, which the docker feature needs: $*" >&2
  echo "install.sh: remove docker from DEVBOX_FEATURES for this deployment, or deploy it to a host that can run Sysbox" >&2
  exit 3
}
if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
  unsupported "systemd is not running, and sysbox-ce runs as three systemd services"
fi
if ! command -v dpkg >/dev/null 2>&1 || ! command -v apt-get >/dev/null 2>&1; then
  unsupported "there is no dpkg and apt-get, and sysbox-ce ships as a .deb for Debian and Ubuntu only"
fi
arch="$(dpkg --print-architecture)"
[ "$arch" = amd64 ] || unsupported "dpkg reports the architecture $arch, and the pinned package and its sha256 are for amd64"
kernel="$(uname -r)"
[[ "$kernel" =~ ^([0-9]+)\.([0-9]+) ]] || unsupported "uname -r answered '$kernel', which names no kernel version"
kmaj="${BASH_REMATCH[1]}" kmin="${BASH_REMATCH[2]}"
[[ "$min_kernel" =~ ^([0-9]+)\.([0-9]+)$ ]]
if [ "$kmaj" -lt "${BASH_REMATCH[1]}" ] || { [ "$kmaj" -eq "${BASH_REMATCH[1]}" ] && [ "$kmin" -lt "${BASH_REMATCH[2]}" ]; }; then
  unsupported "kernel $kernel is older than $min_kernel, the first with ID-mapped overlayfs, and Debian ships no shiftfs to stand in for it"
fi
if command -v docker >/dev/null 2>&1; then
  case "$(readlink -f "$(command -v docker)")" in
    /snap/*) unsupported "docker is the snap package, which Sysbox does not support" ;;
  esac
  # Docker 29.5 gives every container a private time namespace, and
  # sysbox-runc then refuses to create one: "OCI runtime create failed:
  # namespace {"time" ""} does not exist" (nestybox/sysbox issue 1011, reported
  # on Debian 13 with docker-ce 5:29.5.0, while 5:29.4.3 worked). The reporters'
  # workaround turns the feature off in daemon.json. Debian 13's own docker.io
  # is 26.1.5 and never reaches this branch.
  #
  # This used to refuse the host and leave the fix to the operator. A host with
  # a later docker 29 was refused, the operator wrote the key by hand and
  # restarted docker, and a rebuilt host would have lost it. The
  # install now writes it and restarts docker. A daemon.json that turns the
  # feature on is the operator's choice, and is still refused.
  dv="$(docker version -f '{{.Server.Version}}' 2>/dev/null)" || dv=""
  if [[ "$dv" =~ ^([0-9]+)\.([0-9]+) ]] \
    && { [ "${BASH_REMATCH[1]}" -gt 29 ] || { [ "${BASH_REMATCH[1]}" -eq 29 ] && [ "${BASH_REMATCH[2]}" -ge 5 ]; }; } \
    && ! { command -v jq >/dev/null 2>&1 && jq -e '.features["time-namespaces"] == false' "$daemon_json" >/dev/null 2>&1; }; then
    if command -v jq >/dev/null 2>&1 && jq -e '.features["time-namespaces"] == true' "$daemon_json" >/dev/null 2>&1; then
      unsupported "docker $dv gives every container a private time namespace, which sysbox-runc refuses (nestybox/sysbox issue 1011), and $daemon_json turns time-namespaces on. Set it to false and restart docker, or remove the key, then run this again"
    fi
    time_ns_off=1
    # On stderr: the check's one stdout line is its state.
    [ "$mode" != check ] || echo "    docker $dv gives every container a private time namespace, which sysbox-runc refuses (nestybox/sysbox issue 1011): the install turns time-namespaces off in $daemon_json and restarts docker, which restarts every container on this host" >&2
  fi
fi
# dpkg-query exits 1 for a package it has never seen, which is the absent state
# here, not a failure.
have="$(dpkg-query -W -f '${Version}' sysbox-ce 2>/dev/null)" || have=""
case "$have" in
  "") state=absent ;;
  "$ver".*|"$ver"-*|"$ver") state=pinned ;;
  *) state=other ;;
esac
# MEASURED on a test host: the install the package's config script refused
# (below) left sysbox-ce at its pinned version with the status "install ok
# half-configured". A version check alone called that host done, so every
# later run printed "(unchanged)" and then failed on the sysbox service.
if [ "$state" = pinned ]; then
  status="$(dpkg-query -W -f '${Status}' sysbox-ce 2>/dev/null)" || status=""
  [ "$status" = "install ok installed" ] || state=unconfigured
fi
if [ "$mode" = check ]; then
  echo "sysbox-ce $state ${have:--}"
  exit 0
fi
if [ "$state" = other ]; then
  # Nestybox's install guide says to remove every Sysbox container before a
  # prior version is uninstalled, and on this host that is every workspace. That
  # is an operator's decision, never a step of a routine re-provision.
  echo "install.sh: sysbox-ce $have is installed and this checkout pins $ver. Upgrading removes every workspace container first, so install.sh does not do it: remove the ws-* containers, run 'apt-get purge sysbox-ce', then run this again" >&2
  exit 4
fi
# The package's debconf config script runs BEFORE its postinst, and exits 1
# with "The Sysbox installer requires a docker service restart to configure
# network parameters, but it cannot proceed due to existing Docker containers."
# whenever dockerd runs, daemon.json lacks an indented "bip" or
# "default-address-pools" line, and `docker ps -a` lists any container.
# MEASURED on a test host: devbox-postgres and devbox-rabbitmq exist on every
# provisioned devbox, so the first `deploy.sh --yes` with the feature exited 1
# and left sysbox-ce half-configured. Writing those two keys, then
# `dpkg --configure sysbox-ce`, repaired it there without a docker restart.
#
# So this writes them first, with the values the postinst itself writes, and
# only where daemon.json has none: an operator's own bip or pool is kept. The
# new bip and pool take effect at docker's next restart, not now. MEASURED on
# the same host after a reboot: docker0 moved to the new bip, and the devbox
# network kept the subnet it was created with.
#
# The postinst checks that its bip and pool overlap no route of the host and
# skips a key that does. A key written here bypasses that check, so it is made
# here instead, and a key that would overlap is a refusal: a bip on a subnet
# another interface holds can stop dockerd at its next start.
#
# --indent 4 is the postinst's own format, and the config script greps for an
# INDENTED line, so a one-line daemon.json that already names both keys is
# rewritten too, with every key and value kept. The write is a temp file in the
# same directory, parsed back, then renamed over the old one, so dockerd never
# reads half a file.
network_keys() {
  local bip=172.20.0.1/16 pool=172.25.0.0/16 cur='{}' adds k net routes said="" jtmp # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
  local unset_def='def unset($k): (has($k) | not) or .[$k] == null or .[$k] == "" or .[$k] == [];'
  command -v jq >/dev/null 2>&1 || {
    echo "install.sh: jq is not installed, and it is both sysbox-ce's Pre-Depends and the tool this step edits $daemon_json with" >&2
    exit 1
  }
  if [ -f "$daemon_json" ] && grep -q '[^[:space:]]' "$daemon_json"; then
    cur="$(cat "$daemon_json")"
  fi
  if ! jq -s -e 'length == 1 and (.[0] | type) == "object"' <<<"$cur" >/dev/null 2>&1; then
    echo "install.sh: $daemon_json is not one JSON object, so install.sh does not rewrite it and installs nothing. dockerd cannot read it at its next start either: fix it by hand, then run this again" >&2
    exit 5
  fi
  adds="$(jq -r "$unset_def"' [("bip", "default-address-pools") as $k | select(unset($k)) | $k] | join(" ")' <<<"$cur")"
  for k in $adds; do
    if [ "$k" = bip ]; then net=172.20.0.0/16; else net="$pool"; fi # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
    routes="$({ ip -4 route show root "$net" && ip -4 route show match "$net"; } | sed -e '/^default/d' -e '/^$/d')" || {
      echo "install.sh: could not read this host's routes with 'ip -4 route', so it cannot tell whether the $k for $net overlaps one, and $daemon_json is unchanged" >&2
      exit 1
    }
    # docker0 is the bridge a bip moves, so its own route is no overlap.
    [ "$k" != bip ] || routes="$(sed -e '/ dev docker0\( \|$\)/d' <<<"$routes")"
    if [ -n "$routes" ]; then
      echo "install.sh: the $k sysbox-ce needs in $daemon_json covers $net, and this host already routes part of it: $(tr '\n' ';' <<<"$routes")" >&2
      echo "install.sh: write a $k of your own that overlaps no route into $daemon_json, then run this again" >&2
      exit 5
    fi
  done
  if [ -z "$adds" ] && grep -Eq '^[ ]+"bip": "[0-9.]+' "$daemon_json" \
    && grep -Eq '^[ ]+"default-address-pools"' "$daemon_json"; then
    echo "    $daemon_json already names bip and default-address-pools (unchanged)"
    return 0
  fi
  mkdir -p "${daemon_json%/*}"
  jtmp="$(mktemp "$daemon_json.devbox.XXXXXX")"
  if ! jq --indent 4 --arg bip "$bip" --arg pool "$pool" "$unset_def"'
      (if unset("bip") then .bip = $bip else . end)
      | (if unset("default-address-pools") then .["default-address-pools"] = [{"base": $pool, "size": 24}] else . end)' \
      <<<"$cur" >"$jtmp" \
    || ! jq -e 'type == "object"' "$jtmp" >/dev/null; then
    rm -f "$jtmp"
    echo "install.sh: could not write the merged $daemon_json, so it is unchanged and sysbox-ce is not installed" >&2
    exit 1
  fi
  chmod --reference="$daemon_json" "$jtmp" 2>/dev/null || chmod 0644 "$jtmp"
  mv -f "$jtmp" "$daemon_json"
  for k in $adds; do
    if [ "$k" = bip ]; then said+="${said:+ and }bip $bip"; else said+="${said:+ and }default-address-pools $pool size 24"; fi
  done
  if [ -n "$said" ]; then
    echo "    added $said to $daemon_json, keeping every other key; docker uses them from its next restart"
  else
    echo "    rewrote $daemon_json with indented keys, every value kept, because sysbox-ce's config script greps for an indented bip and default-address-pools line"
  fi
}
if [ "$state" = absent ]; then
  # jq is the package's Pre-Depends, and apt-get does not resolve a Pre-Depends
  # for a .deb named by path before it unpacks it.
  apt-get update -qq
  apt-get install -y -qq jq
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL -o "$tmp/sysbox-ce.deb" "$url"
  if ! printf '%s  %s\n' "$sum" "$tmp/sysbox-ce.deb" | sha256sum -c --quiet -; then
    echo "install.sh: the sysbox-ce download from $url does not have the pinned sha256 $sum, so it is not installed" >&2
    exit 1
  fi
  network_keys
  # With both keys in daemon.json, the config script passes, and the postinst
  # only adds sysbox-runc to daemon.json and sends dockerd a SIGHUP, which
  # reloads the runtimes without stopping a container. MEASURED on a test host:
  # docker was not restarted.
  apt-get install -y -qq "$tmp/sysbox-ce.deb"
  echo "    installed sysbox-ce $ver"
elif [ "$state" = unconfigured ]; then
  network_keys
  if ! dpkg --configure sysbox-ce; then
    echo "install.sh: 'dpkg --configure sysbox-ce' failed on the sysbox-ce $have a previous run left unconfigured; read its output above" >&2
    exit 1
  fi
  echo "    configured sysbox-ce $have, which a previous run left unconfigured"
else
  echo "    sysbox-ce $have (unchanged)"
fi
# time-namespaces off, the issue 1011 check above. The key only acts from
# docker's next start, so docker restarts here, and every container on the
# host with it; the devbox services come back by their restart policy. MEASURED
# by hand on the refused host: its containers were running
# again 15 s after the restart. The write is the network_keys one: one JSON
# object or a refusal, every other key kept, indented, by rename.
if [ "$time_ns_off" = 1 ]; then
  command -v jq >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y -qq jq; }
  cur='{}'
  if [ -f "$daemon_json" ] && grep -q '[^[:space:]]' "$daemon_json"; then
    cur="$(cat "$daemon_json")"
  fi
  if ! jq -s -e 'length == 1 and (.[0] | type) == "object"' <<<"$cur" >/dev/null 2>&1; then
    echo "install.sh: $daemon_json is not one JSON object, so install.sh does not turn time-namespaces off in it, and no workspace can start under sysbox-runc. Fix it by hand, then run this again" >&2
    exit 5
  fi
  mkdir -p "${daemon_json%/*}"
  jtmp="$(mktemp "$daemon_json.devbox.XXXXXX")"
  if ! jq --indent 4 '.features["time-namespaces"] = false' <<<"$cur" >"$jtmp" \
    || ! jq -e 'type == "object"' "$jtmp" >/dev/null; then
    rm -f "$jtmp"
    echo "install.sh: could not write the merged $daemon_json, so it is unchanged" >&2
    exit 1
  fi
  chmod --reference="$daemon_json" "$jtmp" 2>/dev/null || chmod 0644 "$jtmp"
  mv -f "$jtmp" "$daemon_json"
  if ! systemctl restart docker; then
    echo "install.sh: docker did not restart after time-namespaces was turned off in $daemon_json; read 'journalctl -u docker -n50'" >&2
    exit 1
  fi
  echo "    turned time-namespaces off in $daemon_json (nestybox/sysbox issue 1011) and restarted docker, which restarted every container on this host"
fi
systemctl is-active --quiet sysbox || {
  echo "install.sh: sysbox-ce is installed but the sysbox service is not active; read 'systemctl status sysbox -n20'" >&2
  exit 1
}
docker info -f '{{json .Runtimes}}' | grep -q '"sysbox-runc"' || {
  echo "install.sh: docker does not list sysbox-runc as a runtime, so a workspace that asks for it fails to start; read /etc/docker/daemon.json and 'journalctl -u docker'" >&2
  exit 1
}
echo "    docker lists the sysbox-runc runtime"
REMOTE
}

# The check mode, run before this script changes anything on the host, in the
# dry run and in the real run alike. A host that cannot run Sysbox, or that
# carries another sysbox-ce version, is refused here, with exit 2, while it is
# still untouched. Found at the install step instead, the refusal would leave a
# host half provisioned: docker installed and nothing else. Sets sysbox_state
# and sysbox_have.
sysbox_state=""
sysbox_have=""
sysbox_check() {
  local out rc=0
  out="$(sysbox_remote check)" || rc=$?
  case "$rc" in
    0) ;;
    3) exit 2 ;;
    *) echo "install.sh: could not ask $HOST whether it can run sysbox-ce (exit $rc), so nothing there was changed" >&2; exit 1 ;;
  esac
  read -r _ sysbox_state sysbox_have <<<"$out"
  case "$sysbox_state" in
    absent|pinned|unconfigured) ;;
    other)
      echo "install.sh: sysbox-ce $sysbox_have is installed on $HOST and this checkout pins $SYSBOX_VERSION. Upgrading removes every workspace container first, so install.sh does not do it: remove the ws-* containers, run 'apt-get purge sysbox-ce', then run this again" >&2
      exit 2 ;;
    *)
      echo "install.sh: $HOST answered the sysbox-ce check with '$out', which is no state this script knows, so nothing there was changed" >&2
      exit 1 ;;
  esac
}

# The plan's sysbox-ce line, or the reason there is none.
sysbox_plan() {
  if ! features_name_docker; then
    echo "    would not install sysbox-ce: the feature list names no docker, so every workspace on $HOST runs under docker's default runtime"
    return 0
  fi
  sysbox_check
  local keys_line="    would add \"bip\": \"172.20.0.1/16\" and \"default-address-pools\" 172.25.0.0/16 size 24 to /etc/docker/daemon.json where it names neither, keeping every other key and any bip or pool already there, and refusing a daemon.json that does not parse, because sysbox-ce's config script refuses a host with containers otherwise. docker uses them from its next restart" # publish-audit: allow (the bip and pool sysbox-ce writes itself, not a network of ours)
  case "$sysbox_state" in
    absent)
      echo "$keys_line"
      echo "    would install sysbox-ce $SYSBOX_VERSION from $SYSBOX_DEB_URL, only if its sha256 is $SYSBOX_DEB_SHA256, so each new workspace starts under sysbox-runc with a docker daemon of its own" ;;
    unconfigured)
      echo "$keys_line"
      echo "    would finish configuring sysbox-ce $sysbox_have, which a previous run left unconfigured, with 'dpkg --configure sysbox-ce'" ;;
    *)
      echo "    would leave sysbox-ce $sysbox_have unchanged" ;;
  esac
  echo "    would check that the sysbox service is active and that docker lists the sysbox-runc runtime"
}

# --dry-run prints the host, the resolved image and every step, then stops. It
# is NOT a confirmation prompt: this script is normally started
# non-interactively over ssh, where a prompt has no tty to read from and the run
# hangs until somebody kills it. Only the read-only image lookup above talks to
# the host on this path, and the read-only sysbox-ce check when the feature list
# names docker.
if [ "$DRY_RUN" = 1 ]; then
  resolve_workspace_image
  resolve_workspace_features
  resolve_workspace_memory
  resolve_max_grant_seconds
  resolve_total_tokens
  resolve_max_jobs
  resolve_pg_max_connections
  resolve_volume_gc_min_age_hours
  resolve_rescue_trigger_pct
  resolve_rescue_target_pct
  resolve_rescue_keep_recent
  require_rescue_window
  resolve_host_keys
  require_disk_health_limit
  echo "dry run: nothing is changed on $HOST"
  echo "    host:            $HOST"
  echo "    workspace image: $image ($image_source)"
  # A different label, not a longer one. deploy.sh reads the image back out of
  # this dry run with `sed -n 's/^    workspace image: //p'`, so a features line
  # that started with the same words would be parsed as a second image.
  echo "    workspace features: ${features:-none} ($features_source)"
  # "workspace memory", for the same reason, and never "workspace image memory".
  echo "    workspace memory: ${memory:-none} ($memory_source)"
  # "max grant seconds", on that same rule: a label that began with the words
  # another label begins with would be read as that label by whoever parses this
  # plan.
  echo "    max grant seconds: ${max_grant:-none} ($max_grant_source)"
  # "total tokens" and "max jobs", on that same rule: neither label is the start
  # of another, so a reader that parses one line cannot take a second for it.
  # deploy.sh parses this plan for the image line and reprints the whole of it.
  echo "    total tokens: ${total_tokens:-none} ($total_tokens_source)"
  echo "    max jobs: ${max_jobs:-none} ($max_jobs_source)"
  # "postgres max connections", on that same rule, and never empty: unlike the
  # five keys above it this one always resolves to a number, because
  # pgvector/pgvector:pg16's own factory default of 100 is the exact cap the
  # incident measured, and a plan that could say "none" here could describe a
  # host still left on it.
  echo "    postgres max connections: $pg_max_connections ($pg_max_connections_source)"
  # "volume gc min age hours", on that same no-label-is-a-prefix rule.
  echo "    volume gc min age hours: ${volume_gc_min_age:-none} ($volume_gc_min_age_source)"
  # The rescue collector's three, on that same no-label-is-a-prefix rule: no one
  # of these labels begins with another, so a reader that parses one line cannot
  # take a second for it.
  echo "    rescue trigger pct: ${rescue_trigger_pct:-none} ($rescue_trigger_pct_source)"
  echo "    rescue target pct: ${rescue_target_pct:-none} ($rescue_target_pct_source)"
  echo "    rescue keep recent: ${rescue_keep_recent:-none} ($rescue_keep_recent_source)"
  for _row in "${HOST_KEYS[@]}"; do host_key_line "${_row%%|*}"; done
  memory_budget_note
  echo "    would install apparmor first when the kernel has AppArmor on and apparmor_parser is missing"
  echo "    would install docker, and flock and rsync, when either is missing"
  if [ -n "$PULL_IMAGE" ]; then
    echo "    would pull $PULL_IMAGE with docker pull when it is not present, and fail the install when the pull fails"
  fi
  sysbox_plan
  echo "    would create the devbox docker network when it is missing"
  # Branches on whether devbox-postgres exists yet, because the two paths below
  # are not interchangeable: CREATING it applies max_connections immediately,
  # while a container that already exists only accepts the new value on its
  # next restart, and this plan has to say which one an operator is agreeing
  # to before they run it for real.
  if "${SSH[@]}" 'docker inspect devbox-postgres >/dev/null 2>&1'; then
    echo "    would apply ALTER SYSTEM SET max_connections = $pg_max_connections to the devbox-postgres container that already exists on $HOST, effective only after that container is next restarted, and would NOT restart it: a restart drops every connection a running gate holds"
    echo "    would check whether that container carries max_connections, fsync, synchronous_commit and full_page_writes on its command line, and warn if it does not, because settings held only in postgresql.auto.conf are lost by any repair that replaces the data directory"
    echo "    would check that container runs $pg_image, and warn with the repair if it does not, because an existing container keeps the image it was created from"
    echo "    would apply ALTER SYSTEM SET fsync, synchronous_commit and full_page_writes to off and reload, effective immediately and WITHOUT a restart, because all three are sighup or user settings rather than postmaster ones"
  else
    echo "    would create devbox-postgres on $HOST from $pg_image with max_connections=$pg_max_connections and fsync, synchronous_commit and full_page_writes off, keeping any existing /etc/devbox/pgpassword"
  fi
  echo "    would create the vector extension in template1 when it is missing, so every workspace database created afterwards carries it"
  if [ "${DEVBOX_ROTATE_PG_PASSWORD:-0}" = 1 ]; then
    echo "    would rotate the devbox role's password, because DEVBOX_ROTATE_PG_PASSWORD=1"
  fi
  if "${SSH[@]}" 'docker inspect devbox-rabbitmq >/dev/null 2>&1'; then
    echo "    would leave the devbox-rabbitmq container that already exists on $HOST alone: this script creates it and never reconfigures it, because a restart drops every connection a running gate holds"
  else
    echo "    would create devbox-rabbitmq on $HOST from rabbitmq:4.3-management, on the devbox network, with loopback_users cleared so a workspace reaching it over the network can still authenticate as guest"
  fi
  echo "    would check that workspace image $image is on $HOST, and stop before writing anything when it is not"
  if [ "$image" = "$current_image" ]; then
    echo "    would leave DEVBOX_WORKSPACE_IMAGE=$image in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_WORKSPACE_IMAGE=$image to /etc/devbox/config"
  fi
  if [ -z "$features" ]; then
    echo "    would record no DEVBOX_FEATURES, so devbox-image-check gets no list from that file and refuses unless one is passed to it"
  elif [ "$features" = "$current_features" ]; then
    echo "    would leave DEVBOX_FEATURES=\"$features\" in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_FEATURES=\"$features\" to /etc/devbox/config ($features_source)"
  fi
  if [ -z "$memory" ]; then
    echo "    would record no DEVBOX_WORKSPACE_MEMORY, so devbox-runner caps each workspace at the default it carries"
  elif [ "$memory" = "$current_memory" ]; then
    echo "    would leave DEVBOX_WORKSPACE_MEMORY=$memory in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_WORKSPACE_MEMORY=$memory to /etc/devbox/config ($memory_source)"
  fi
  if [ -z "$max_grant" ]; then
    echo "    would record no DEVBOX_MAX_GRANT_SECONDS, so devbox-runner reconcile uses the default it carries"
  elif [ "$max_grant" = "$current_max_grant" ]; then
    echo "    would leave DEVBOX_MAX_GRANT_SECONDS=$max_grant in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_MAX_GRANT_SECONDS=$max_grant to /etc/devbox/config ($max_grant_source)"
  fi
  if [ -z "$total_tokens" ]; then
    echo "    would record no DEVBOX_TOTAL_TOKENS, so devbox-pool on $HOST falls back to nproc"
  elif [ "$total_tokens" = "$current_total_tokens" ]; then
    echo "    would leave DEVBOX_TOTAL_TOKENS=$total_tokens in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_TOTAL_TOKENS=$total_tokens to /etc/devbox/config ($total_tokens_source)"
  fi
  if [ -z "$max_jobs" ]; then
    echo "    would record no DEVBOX_MAX_JOBS, so devbox-pool on $HOST uses the 3 jobs it carries"
  elif [ "$max_jobs" = "$current_max_jobs" ]; then
    echo "    would leave DEVBOX_MAX_JOBS=$max_jobs in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_MAX_JOBS=$max_jobs to /etc/devbox/config ($max_jobs_source)"
  fi
  # Never "would record no DEVBOX_PG_MAX_CONNECTIONS": resolve_pg_max_connections
  # always resolves to a number, so this key is always either unchanged or
  # written, the way DEVBOX_WORKSPACE_IMAGE is above.
  if [ "$pg_max_connections" = "$current_pg_max_connections" ]; then
    echo "    would leave DEVBOX_PG_MAX_CONNECTIONS=$pg_max_connections in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_PG_MAX_CONNECTIONS=$pg_max_connections to /etc/devbox/config ($pg_max_connections_source)"
  fi
  if [ -z "$volume_gc_min_age" ]; then
    echo "    would record no DEVBOX_VOLUME_GC_MIN_AGE_HOURS, so devbox-runner gc-volumes on $HOST uses the 48 hours it carries"
  elif [ "$volume_gc_min_age" = "$current_volume_gc_min_age" ]; then
    echo "    would leave DEVBOX_VOLUME_GC_MIN_AGE_HOURS=$volume_gc_min_age in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_VOLUME_GC_MIN_AGE_HOURS=$volume_gc_min_age to /etc/devbox/config ($volume_gc_min_age_source)"
  fi
  # The three rescue keys, each reported the way the floor above is. This is the
  # plan block an operator reads hardest of the eleven: the volume floor decides
  # when an ORPHAN is removed, and these decide when a LIVE workspace is evicted
  # and its owner pays one re-sync for it.
  if [ -z "$rescue_trigger_pct" ]; then
    echo "    would record no DEVBOX_RESCUE_TRIGGER_PCT, so devbox-runner gc-rescue on $HOST uses the 92 it carries"
  elif [ "$rescue_trigger_pct" = "$current_rescue_trigger_pct" ]; then
    echo "    would leave DEVBOX_RESCUE_TRIGGER_PCT=$rescue_trigger_pct in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_RESCUE_TRIGGER_PCT=$rescue_trigger_pct to /etc/devbox/config ($rescue_trigger_pct_source)"
  fi
  if [ -z "$rescue_target_pct" ]; then
    echo "    would record no DEVBOX_RESCUE_TARGET_PCT, so devbox-runner gc-rescue on $HOST uses the 80 it carries"
  elif [ "$rescue_target_pct" = "$current_rescue_target_pct" ]; then
    echo "    would leave DEVBOX_RESCUE_TARGET_PCT=$rescue_target_pct in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_RESCUE_TARGET_PCT=$rescue_target_pct to /etc/devbox/config ($rescue_target_pct_source)"
  fi
  if [ -z "$rescue_keep_recent" ]; then
    echo "    would record no DEVBOX_RESCUE_KEEP_RECENT, so devbox-runner gc-rescue on $HOST uses the 10 it carries"
  elif [ "$rescue_keep_recent" = "$current_rescue_keep_recent" ]; then
    echo "    would leave DEVBOX_RESCUE_KEEP_RECENT=$rescue_keep_recent in /etc/devbox/config unchanged"
  else
    echo "    would write DEVBOX_RESCUE_KEEP_RECENT=$rescue_keep_recent to /etc/devbox/config ($rescue_keep_recent_source)"
  fi
  for _row in "${HOST_KEYS[@]}"; do
    IFS='|' read -r _key _ _reader _ <<<"$_row"
    if [ -z "${HOST_KEY_VALUE[$_key]}" ]; then
      echo "    would record no $_key, so $_reader"
    elif [ "${HOST_KEY_VALUE[$_key]}" = "${HOST_KEY_CURRENT[$_key]}" ]; then
      echo "    would leave $_key=${HOST_KEY_VALUE[$_key]} in /etc/devbox/config unchanged"
    else
      echo "    would write $_key=${HOST_KEY_VALUE[$_key]} to /etc/devbox/config (${HOST_KEY_SOURCE[$_key]})"
    fi
  done
  if [ "$(swap_size_kb)" = 0 ]; then
    echo "    would add no swap: DEVBOX_SWAP_SIZE=0, and devbox doctor reports the swap of $HOST as skipped"
  else
    echo "    would give $HOST ${HOST_KEY_VALUE[DEVBOX_SWAP_SIZE]} of swap: keep active swap of at least that size, or create /swapfile-devbox at 0600 with mkswap, swapon and an /etc/fstab line, refusing a file that takes the root filesystem to the ${rescue_trigger_pct:-$RUNNER_RESCUE_TRIGGER_PCT}% rescue trigger"
    echo "    would write vm.swappiness=10 to /etc/sysctl.d/90-devbox-swap.conf and apply it"
  fi
  # This line and the provisioning command further down are ONE claim written
  # twice, and the header above states the contract it has to keep: the dry run
  # prints every step. The provisioning command gained meta/ and history/ while
  # this line kept naming two directories, so the plan under-reported what a
  # root command was about to do on the operator's box, which is the whole
  # thing an operator reads a plan for. tests/test-devbox-pool.sh now holds
  # both lines to devbox-pool's own list of state directories.
  echo "    would create /run/devbox-pool/grants, /run/devbox-pool/queue, /run/devbox-pool/meta, /run/devbox-pool/history, /run/devbox-pool/stopped, /usr/local/lib/devbox and /usr/local/lib/devbox/workspace/features at 0755"
  echo "    would deploy lib/devbox-lib.sh to /usr/local/lib/devbox/devbox-lib.sh"
  if [ -f "$ROOT/server/workspace/base.probe" ]; then
    echo "    would deploy server/workspace/base.probe and every features/*.probe to /usr/local/lib/devbox/workspace/"
  else
    echo "    would skip the probe manifest, which this checkout does not carry yet"
  fi
  for f in devbox-pool devbox-runner devbox-image-check devbox-gate; do
    if [ -f "$ROOT/server/bin/$f" ]; then
      echo "    would deploy server/bin/$f to /usr/local/bin/$f"
    else
      echo "    would skip $f, which this checkout does not carry yet"
    fi
  done
  echo "    would deploy server/libexec/gate-root to $GATE_ROOT"
  echo "    would create the system user $GATE_USER, shell /usr/local/bin/devbox-gate, password locked until infra/deploy sets one"
  echo "    would write $GATE_SUDOERS allowing $GATE_USER exactly $GATE_ROOT, checked with visudo -cf first"
  sshd_dropin_plan="would write $GATE_SSHD_DROPIN (PasswordAuthentication no, PermitRootLogin prohibit-password, AuthorizedKeysFile ${ROOT_KEYS%/*}/%u .ssh/authorized_keys, ExposeAuthInfo for root, and password login for $GATE_USER through devbox-gate alone, with no key file, MaxAuthTries 3 and every forwarding off), check it with sshd -t"
  if [ "$LOCAL" = 1 ]; then
    echo "    would not write $ROOT_KEYS: --local installs on a machine that has no root key and that no root login over ssh reaches"
    echo "    $sshd_dropin_plan, and reload ssh with no rollback armed, because no root login over ssh can prove the drop-in here"
  else
    echo "    would write $ROOT_KEYS (root:root 0644, its directory root:root 0755): every key of /root/.ssh/authorized_keys merged into the keys the file already holds, never fewer, and refuse with nothing changed when neither file holds a key for root"
    echo "    $sshd_dropin_plan, arm a rollback in ${SSHD_ROLLBACK_SECONDS}s, reload ssh, then disarm it with a fresh root login whose key $ROOT_KEYS holds"
  fi
  # Every timer is named in the plan, and named by WHAT IT DOES, because that is
  # the whole decision an operator reading this plan is being asked to accept.
  # One of these two changes nothing on a schedule and the other DELETES on a
  # schedule, so the difference has to be legible here rather than in a unit file
  # nobody opens until afterwards.
  echo "    would deploy server/systemd/$WATCHDOG_SERVICE to /etc/systemd/system"
  echo "    would enable and restart $WATCHDOG_SERVICE, which $WATCHDOG_WHAT"
  echo "    would wait up to ${WATCHDOG_HEALTH_WAIT_SECONDS}s for a fresh /run/devbox/health, and fail the install when the watchdog does not run"
  echo "    would disable, stop and remove ${RETIRED_UNITS[*]} where the host still carries them, because the watchdog runs that reconcile now"
  for _u in "${TIMER_UNITS[@]}"; do
    IFS='|' read -r _svc _tmr _what _redmeans <<<"$_u"
    if [ -f "$ROOT/server/systemd/$_svc" ] && [ -f "$ROOT/server/systemd/$_tmr" ]; then
      echo "    would deploy server/systemd/$_svc and server/systemd/$_tmr to /etc/systemd/system"
      echo "    would enable and start $_tmr, which $_what"
    else
      echo "    would skip $_tmr, which this checkout does not carry yet"
    fi
  done
  echo "    would report devbox-pool, devbox-runner, the recorded workspace image, the recorded feature list, the recorded memory cap, the recorded pool capacity, the recorded swap size and the active swap, the watchdog and its health line, the volume-gc, database-gc, rescue-gc, vhost-gc and broker-check timers, and Postgres"
  exit 0
fi

# Resolved here, ahead of every other key: the shared Postgres section right
# below needs this value settled before it decides whether to create the
# container or to ALTER an existing one, and that decision has to happen
# before /etc/devbox/config is written further down.
resolve_pg_max_connections
# The feature list is settled here too, ahead of its place beside the image
# below, because it decides whether this host needs sysbox-ce, and sysbox_check
# has to refuse a host that cannot run it before the first change. Resolving it
# reads the host and writes nothing.
resolve_workspace_features
if features_name_docker; then
  sysbox_check
fi

# On a kernel with AppArmor on, dockerd loads its docker-default profile with
# apparmor_parser before it starts a container. A Debian 12 server without that
# program failed `docker build` at its first RUN: "AppArmor enabled on system but
# the docker-default profile could not be loaded: running `apparmor_parser
# apparmor_parser --version` failed ... executable file not found in $PATH".
# MEASURED. The file is absent when the kernel has no AppArmor at all, which is
# AppArmor off, so its read error is dropped. One constant text, sent as it
# stands, and deploy.sh carries the same line, because it builds the image before
# this script runs: tests/test-install-apparmor.sh holds the two equal.
# shellcheck disable=SC2016  # the remote shell expands it, on the host it reads
APPARMOR_REMOTE='if [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" != Y ]; then echo "    not needed: the kernel has AppArmor off"; elif command -v apparmor_parser >/dev/null; then echo "    apparmor_parser is already installed"; else apt-get update -qq && apt-get install -y -qq apparmor && echo "    installed apparmor: the kernel has AppArmor on, and docker needs apparmor_parser to start a container"; fi'
echo "==> apparmor_parser, which docker needs on a kernel with AppArmor on"
"${SSH[@]}" "$APPARMOR_REMOTE" \
  || { echo "install.sh: could not install apparmor on $HOST, so docker cannot start a container there" >&2; exit 1; }

echo "==> docker and the tools the runner shells out to"
# docker-cli by name when docker.io left no docker command: Debian 13's docker.io
# only recommends it, and an image with recommends off got a daemon and no
# client. deploy.sh carries the same line and records the measurement;
# tests/test-docker-cli.sh holds the two equal.
DOCKER_REMOTE='command -v docker >/dev/null || (apt-get update -qq && apt-get install -y -qq docker.io && { command -v docker >/dev/null || apt-get install -y -qq docker-cli; })'
"${SSH[@]}" "$DOCKER_REMOTE"
# Right after docker, and before the presence check further down, which refuses
# a host without the image. A failed pull is a failed install: a rental that
# went on without its image would take no gate.
if [ -n "$PULL_IMAGE" ]; then
  echo "==> the workspace image, pulled by digest"
  if "${SSH[@]}" "docker image inspect '$PULL_IMAGE' >/dev/null 2>&1"; then
    echo "    $PULL_IMAGE is already present"
  elif "${SSH[@]}" "docker pull '$PULL_IMAGE'"; then
    echo "    pulled $PULL_IMAGE"
  else
    echo "install.sh: docker pull $PULL_IMAGE failed on $HOST, so no workspace there can start" >&2
    exit 1
  fi
fi
# sudo is how the gate account reaches gate-root, and a minimal Debian image
# carries none. The gate's sync needs no host tool: gate-root runs the rsync
# receiver inside the workspace container, whose image installs rsync.
#
# nft and nsenter are how devbox-runner's ensure-workspace forwards a service
# port through the workspace's own kernel, on every host and not only on a
# firewalled one. A host without them keeps the socat forwarders and prints a
# warning at every ensure-workspace. The nftables package is installed and its
# nftables.service is never enabled: /etc/nftables.conf opens with
# `flush ruleset`, which would delete Docker's rules at every boot, for the
# reason infra/bootstrap.sh gives at its firewall table. Debian's package
# leaves the unit disabled (a Debian 13 host with nftables 1.1.3 installed
# reads `disabled`), and nothing here enables it. The update first, because
# the docker line above updates the package lists only on a host with no
# docker, and every host provisioned before this line has docker and no nft.
"${SSH[@]}" 'command -v flock >/dev/null && command -v rsync >/dev/null && command -v sudo >/dev/null && command -v nft >/dev/null && command -v nsenter >/dev/null || { apt-get update -qq && apt-get install -y -qq util-linux rsync sudo nftables; }'

# After docker, because the package's postinst registers the runtime with a
# running dockerd. Before the devbox network, because on a host with no
# container yet the postinst restarts docker with the bip and address pools it
# writes, and a network created after that restart takes its subnet from them.
echo "==> sysbox-ce, the runtime the docker feature needs"
if features_name_docker; then
  sysbox_rc=0
  sysbox_remote install || sysbox_rc=$?
  case "$sysbox_rc" in
    0) ;;
    3|4|5) exit 2 ;;
    *) echo "install.sh: installing sysbox-ce on $HOST failed (exit $sysbox_rc), so no workspace there can start under sysbox-runc" >&2; exit 1 ;;
  esac
else
  echo "    not needed: the feature list names no docker, so every workspace runs under docker's default runtime"
fi

echo "==> the devbox network, which every workspace and Postgres share"
"${SSH[@]}" 'docker network inspect devbox >/dev/null 2>&1 || docker network create devbox'

echo "==> shared Postgres"
# ONE server for the whole box, not one per workspace. Isolation comes from a
# role and database per worktree, which is cheaper than a container each and is
# what a parallel test suite can already handle: one that takes a shared
# advisory lock so two checkouts cannot race while creating databases.
#
# /etc/devbox/pgpassword must always equal the devbox role's REAL password.
# postgres's own initdb sets that role's password from this file, but initdb
# only ever runs once, against an empty PGDATA: a later recreate against the
# SAME devbox-pgdata volume skips it entirely, so the role keeps whatever
# password it was first initialized with. Regenerating this file on every
# recreate (the previous version of this script) desynchronized the two the
# moment a volume outlived its container: POSTGRES_PASSWORD_FILE is silently
# ignored by the postgres image on that path, the file ends up holding a
# value nothing in the database has ever heard of, and every NETWORK
# connection using it starts failing with "password authentication failed"
# (a docker-exec admin connection keeps working regardless and hides this,
# since it goes over the trusted local socket, which never checks a password
# at all). So: never regenerate an existing file just because the container
# is being (re)created; only generate one when none exists yet.
if ! "${SSH[@]}" 'docker inspect devbox-postgres >/dev/null 2>&1'; then
  # Generated by the remote shell and written straight to a file by
  # redirection, never captured into a local variable or interpolated into
  # another command string. -e POSTGRES_PASSWORD=<value> would put the
  # plaintext in this ssh process's own argv AND in the remote shell's argv
  # for as long as docker run takes to return, readable by any user on either
  # host via `ps aux` or /proc/<pid>/cmdline. POSTGRES_PASSWORD_FILE below
  # reads the value from disk instead, so no argv anywhere ever carries it.
  "${SSH[@]}" '[ -s /etc/devbox/pgpassword ] || (mkdir -p /etc/devbox && umask 077 && head -c 24 /dev/urandom | base64 | tr -d /+= >/etc/devbox/pgpassword && chmod 600 /etc/devbox/pgpassword)'
  # -c max_connections=<n> is what closes the incident above for a HOST THIS
  # CREATES FROM SCRATCH: pgvector/pgvector:pg16's own factory default is 100, and
  # a fresh container started without this flag would begin its life at the
  # exact ceiling that failed in the incident above. Unquoted, because
  # require_pg_max_connections passed it above, so it is digits and nothing
  # else.
  # The three durability settings are NOT an instance value and take no config
  # key, because they follow from what this server IS rather than from which
  # machine it runs on: devbox-postgres holds only the throwaway databases the
  # gates create and gc drops, and it never holds a row anybody would miss.
  #
  # They are here because the WAL is the ONE thing every worker of every gate
  # shares. Each commit waits on an fsync, so workers queue behind each other's
  # disk flush rather than behind each other's CPU, and adding cores buys
  # nothing. MEASURED on a laptop, a database-heavy suite ran about four times
  # faster with these off, at the same distribution mode and worker count.
  # MEASURED on a shared host, a batch of DDL transactions from one session ran
  # about twice as fast with them off. It is why a host with more cores measured no faster than one
  # with fewer.
  #
  # THE TRADE: a host that loses power can leave this cluster corrupt, and
  # Postgres may then refuse to start, which fails every workspace's gate until
  # an operator runs `docker rm -f devbox-postgres && docker volume rm
  # devbox-pgdata` and this script again. The contents are worth nothing, so
  # that repair costs a re-provision and no data.
  #
  # --shm-size: Docker's default /dev/shm is 64 MB, and every parallel query and
  # hash join of every gate draws on it. MEASURED: it read nearly full, and a
  # large parallel query failed gates with "DiskFull: could not resize shared
  # memory segment".
  "${SSH[@]}" "docker run -d --name devbox-postgres --network devbox \
    --restart unless-stopped --shm-size 2g \
    -e POSTGRES_USER=devbox -e POSTGRES_PASSWORD_FILE=/run/secrets/pgpassword -e POSTGRES_DB=devbox \
    -v devbox-pgdata:/var/lib/postgresql/data \
    -v /etc/devbox/pgpassword:/run/secrets/pgpassword:ro \
    $pg_image -c max_connections=$pg_max_connections \
      -c fsync=off -c synchronous_commit=off -c full_page_writes=off"
  echo "    devbox-postgres created with max_connections=$pg_max_connections and fsync, synchronous_commit and full_page_writes off: live now"
else
  # THE HARD PART this key exists for. `docker run` above sits behind this
  # very `if`, so on a host where devbox-postgres already exists it never
  # runs, and a value passed only there would be a key that looks effective
  # and is not, exactly like the DEVBOX_TOTAL_TOKENS key never read until this
  # repository's previous round. ALTER SYSTEM SET writes postgresql.auto.conf
  # instead, which Postgres itself only re-reads on the next restart of this
  # backend for a setting of max_connections' class (it is not a SIGHUP
  # setting), so the value here is recorded but NOT live until an operator
  # restarts the container. This script never issues that restart itself: a
  # deployment run must not drop the connections of a gate that is using the
  # database RIGHT NOW just because a re-provision happened to run, and that
  # is exactly what `docker restart devbox-postgres` would do to every
  # connection the pool's currently granted jobs hold.
  "${SSH[@]}" "docker exec -i devbox-postgres psql -U devbox -d devbox -v ON_ERROR_STOP=1 -c 'ALTER SYSTEM SET max_connections = $pg_max_connections;'"
  # A tmpfs grows in place, so the 2g of the docker run above reaches an existing
  # container with no restart. `mount -N` uses the host's util-linux mount: the
  # alpine busybox one cannot find /dev/shm from outside the pid namespace.
  # shellcheck disable=SC2016 # the HOST shell expands the docker inspect, not this one
  "${SSH[@]}" 'mount -N "$(docker inspect devbox-postgres --format "{{.State.Pid}}")" -o remount,size=2g /dev/shm'
  echo "    devbox-postgres already exists: recorded max_connections=$pg_max_connections with ALTER SYSTEM, PENDING until $HOST restarts that container. Restarting it now would drop every connection a running gate holds, so this run does not restart it."
  # The paragraph above does NOT apply to these three, and that is the whole
  # reason they are reloaded here rather than left for a restart nobody dares
  # issue. max_connections is a postmaster setting, so it waits. fsync and
  # full_page_writes are sighup and synchronous_commit is user, so
  # pg_reload_conf() makes all three live against the running container without
  # dropping one connection a gate holds. VERIFIED against pg_settings.context
  # before this was first applied by hand to a shared host.
  "${SSH[@]}" "docker exec -i devbox-postgres psql -U devbox -d devbox -v ON_ERROR_STOP=1 \
    -c \"ALTER SYSTEM SET fsync = 'off';\" \
    -c \"ALTER SYSTEM SET synchronous_commit = 'off';\" \
    -c \"ALTER SYSTEM SET full_page_writes = 'off';\" \
    -c 'SELECT pg_reload_conf();'" >/dev/null
  echo "    devbox-postgres: fsync, synchronous_commit and full_page_writes set to off and reloaded, live now without a restart"

  # THE FOUR SETTINGS ABOVE ARE NOT DURABLE ON THIS PATH, and the container's own
  # command line is what would make them so.
  #
  # ALTER SYSTEM writes postgresql.auto.conf, and that file lives INSIDE the data
  # directory. The repair this file already recommends for a corrupt cluster
  # replaces that directory, so it takes all four settings with it. A container
  # created by the `docker run` above carries them on its command line instead,
  # and a command line survives a data-directory replacement.
  #
  # MEASURED on a shared host: devbox-postgres was created before any of these
  # settings existed, so its Cmd was ["postgres"] and all four lived only in
  # auto.conf. Replacing the data directory to repair a damaged cluster reset
  # max_connections to postgres:16-alpine's factory 100, which is the exact
  # number behind the connection-slot incident above, and turned fsync,
  # synchronous_commit and full_page_writes back ON. The connection cap was
  # caught within the hour because gates failed on it. The other three were not:
  # durability returning does not fail a gate, it makes it about four times slower
  # (measured above), and nothing reports that.
  #
  # This REPORTS and never acts, on the rule stated above: a provision must not
  # drop the connections of a gate that is using the database right now.
  # Re-creating the container is the repair and its timing is the operator's.
  pg_cmd="$("${SSH[@]}" "docker inspect -f '{{.Config.Cmd}}' devbox-postgres" 2>/dev/null || true)"
  pg_missing=""
  for want in "max_connections=$pg_max_connections" fsync=off synchronous_commit=off full_page_writes=off; do
    case "$pg_cmd" in
      *"$want"*) ;;
      *) pg_missing="$pg_missing $want" ;;
    esac
  done
  if [ -n "$pg_missing" ]; then
    echo "    WARNING: devbox-postgres does not carry these on its command line:$pg_missing"
    echo "    WARNING: they are recorded in postgresql.auto.conf inside the data directory, so any repair that replaces that directory loses them. max_connections returns to 100 and durability returns to on, and only the first of those fails a gate loudly."
    echo "    to make them durable, at a moment when no gate is using the database: ssh $HOST 'docker rm -f devbox-postgres', then run this script again. It re-creates the container with all four on its command line. The devbox-pgdata volume is not touched."
  fi

  # The image changes only on a re-create, on the same rule, so a host still on
  # the old image would otherwise keep it silently and every gate that needs
  # `CREATE EXTENSION vector` fails there. REINDEX because postgres:16-alpine
  # sorts text with musl and this image with glibc: an index built under one
  # collation returns wrong rows under the other, and Postgres raises no error.
  pg_running_image="$("${SSH[@]}" "docker inspect -f '{{.Config.Image}}' devbox-postgres" 2>/dev/null || true)"
  if [ "$pg_running_image" != "$pg_image" ]; then
    echo "    WARNING: devbox-postgres runs ${pg_running_image:-an image this run could not read}, not $pg_image"
    echo "    to move it, at a moment when no gate is using the database: ssh $HOST 'docker rm -f devbox-postgres', then run this script again. The devbox-pgdata volume is not touched. Then run REINDEX DATABASE in every non-template database, because the C library that sorts text changed."
  fi
fi
# Single quotes keep $(seq 30) for the remote shell. Expanded locally this
# laptop would count, and the devbox would be sent one fixed number. The loop
# variable i is never read, so only $(seq 30) needs the quotes.
# shellcheck disable=SC2016
"${SSH[@]}" 'for i in $(seq 30); do docker exec devbox-postgres pg_isready -U devbox >/dev/null 2>&1 && break; sleep 2; done'

# vector in template1, so every workspace database created afterwards carries it.
# pgvector is not a trusted extension, and a workspace role is not a superuser:
# MEASURED: a project's gate failed on every worker with `permission
# denied to create extension "vector"` once the image shipped it. A database a
# workspace already holds was made from the old template1 and needs the same
# statement run in it by hand, as the devbox role.
if "${SSH[@]}" "docker exec -i devbox-postgres psql -U devbox -d template1 -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS vector;'" >/dev/null; then
  echo "    devbox-postgres: vector is in template1, so every new workspace database carries it"
else
  echo "    WARNING: devbox-postgres could not create vector in template1, so a workspace database cannot use it. The image line above says whether the container still runs an image that lacks it."
fi

# ── the shared broker ────────────────────────────────────────────────────────
#
# SHARED, where Redis is per workspace, and the two answers differ because the
# servers differ. A redis-server with no persistence is a process and a few MB,
# so each workspace runs its own and no boundary has to be handed out. RabbitMQ
# is an Erlang VM, and three of them inside three concurrent workspaces buys
# nothing over one on the network the workspaces already share with Postgres.
#
# The image tag is a constant here, exactly as devbox-postgres's is above, and
# for the same reason: it follows from what this server IS rather than from
# which machine it runs on, so it takes no config key. 4.3 is the floor for
# strict priorities on quorum queues, which arrived there; Debian trixie ships
# an older release, which is why no feature fragment can satisfy this and a
# container must.
#
# loopback_users cleared, and this is the one setting that had to be reasoned
# about rather than copied. RabbitMQ refuses `guest` from anything but the
# loopback by default. A workspace reaches this broker through a socat forwarder
# on its own 127.0.0.1, so the connection ARRIVES from the workspace container's
# address on the devbox network and is not loopback to the broker: guest would
# be refused on every gate. Clearing it is the same trust boundary the Postgres
# above already takes, where `docker exec devbox-postgres psql` is passwordless
# to anything that can reach the daemon, and this broker likewise holds only
# what a gate created and gc throws away.
#
# Created and never reconfigured. Like devbox-postgres, a restart drops every
# connection a running gate holds, so a second run of this script leaves an
# existing container alone rather than converging it.
#
# ONE NAMESPACE, and that is the cost of sharing this server. Postgres is shared
# as well, but ensure-workspace hands each workspace its own role and database.
# Nothing equivalent is handed out here: every workspace reaches the same default
# vhost. MEASURED on a shared broker: two runs of a suite whose fixture purges
# fixed queue names failed each other's tests, and each passed alone, and
# DEVBOX_MAX_JOBS allows three gates at once.
#
# Not provisioned here on purpose. A vhost per WORKSPACE would still be one
# namespace for every run and every xdist worker inside it, so it would not close
# the hole, and a project has to choose which vhost it connects to in any case. A
# vhost per RUN, which a suite creates for itself as guest, is the shape that
# works, and it belongs to the project.
if ! "${SSH[@]}" 'docker inspect devbox-rabbitmq >/dev/null 2>&1'; then
  "${SSH[@]}" "docker run -d --name devbox-rabbitmq --network devbox \
    --restart unless-stopped \
    -e RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS='-rabbit loopback_users []' \
    -v devbox-rabbitmq-data:/var/lib/rabbitmq \
    rabbitmq:4.3-management"
  echo "    devbox-rabbitmq created from rabbitmq:4.3-management, with loopback_users cleared"
else
  echo "    devbox-rabbitmq already exists: left alone, because a restart drops every connection a running gate holds"
fi
# An Erlang VM takes appreciably longer to answer than Postgres does, so this
# waits on the broker's own readiness verb rather than a fixed sleep. It is not
# fatal: a broker still starting is a gate that retries, and a devbox whose
# every other service is ready must not be held back by this one.
# shellcheck disable=SC2016
"${SSH[@]}" 'for i in $(seq 60); do docker exec devbox-rabbitmq rabbitmq-diagnostics -q check_running >/dev/null 2>&1 && break; sleep 2; done' || true

# DEVBOX_ROTATE_PG_PASSWORD=1 is the deliberate, explicit way to actually
# change the devbox role's password (a suspected leak, or exactly the bug
# described above). It mints a fresh value, applies it to the LIVE role over
# the trusted local socket first (so no old password ever needs to be known),
# and only then overwrites the file, so the file and what Postgres actually
# checks never disagree on this path either. This runs after the container is
# guaranteed to exist and be ready, specifically so "remove the container,
# then re-provision to rotate" (this repo's own documented recovery
# procedure for a leaked password) has a live role to ALTER, rather than
# silently writing a file that the database, having skipped initdb, will
# never apply. A stale file surviving an intentional rotation would be
# exactly the bug this whole comment block exists to prevent, just aimed the
# other direction, so this path is deliberate and explicit rather than simply
# unreachable.
if [ "${DEVBOX_ROTATE_PG_PASSWORD:-0}" = 1 ]; then
  echo "==> DEVBOX_ROTATE_PG_PASSWORD=1: rotating the devbox role's password"
  # A failure anywhere below (a dropped SSH, a Postgres error) would
  # otherwise leave /etc/devbox/pgpassword.new on the devbox forever: a
  # second secret at rest that nothing will ever read or apply again. Mode
  # 600 and root-owned keep the exposure low, but removing it costs one
  # line, and this is the one place in this file that generates a secret
  # nothing yet needs. Cleared right after the rotation succeeds, so a later,
  # unrelated failure in this script does not also fire this cleanup.
  trap '"${SSH[@]}" "rm -f /etc/devbox/pgpassword.new" 2>/dev/null || true' ERR
  # Argv-safe: only paths appear as arguments here. The value itself only
  # ever flows through a redirection (>) or a pipe, never as a command-line
  # argument to anything.
  "${SSH[@]}" 'mkdir -p /etc/devbox && (umask 077; head -c 24 /dev/urandom | base64 | tr -d /+= >/etc/devbox/pgpassword.new) && chmod 600 /etc/devbox/pgpassword.new'
  # Sent as a script over `bash -s`'s stdin inside a QUOTED heredoc, not as a
  # single-quoted command string built with '"'"'...'"'"' nesting the way the
  # rest of this file does. That nesting trick is exactly what produced a
  # Critical here originally: the outer quotes were single, so
  # $(cat pgpassword.new) was never expanded locally, and was instead
  # expanded by the REMOTE shell while it built argv for `docker exec` and
  # `psql`, so the plaintext password sat in both processes' command lines
  # for any user on the devbox to read via `ps aux` or /proc/<pid>/cmdline,
  # for as long as those commands took to return: the same class of bug
  # the POSTGRES_PASSWORD_FILE change closed for POSTGRES_PASSWORD, reintroduced
  # here one round later.
  # A quoted heredoc has no nested quoting to get wrong, and piping the SQL
  # into `psql -f -` never places the password on a command line either:
  # `printf` is a shell builtin with no process of its own, so the value it
  # prints never appears in any process's argv, on either host.
  "${SSH[@]}" 'bash -s' <<'REMOTE'
set -euo pipefail
pw=$(cat /etc/devbox/pgpassword.new)
printf "ALTER ROLE devbox WITH PASSWORD '%s';\n" "${pw//\'/\'\'}" \
  | docker exec -i devbox-postgres psql -U devbox -d devbox -v ON_ERROR_STOP=1 -f -
REMOTE
  trap - ERR
  "${SSH[@]}" 'mv -f /etc/devbox/pgpassword.new /etc/devbox/pgpassword'
fi

echo "==> /etc/devbox/config"
# The workspace image name lives here rather than in the source, so a host
# whose image is named after itself keeps working after the source stopped
# naming any machine. devbox-runner sources this file before it reads its own
# default. The current value is read back first: only --workspace-image
# replaces an operator's choice, so a routine re-provision never renames the
# image out from under a running box. resolve_workspace_image, defined at the
# top of this file, does the reading, the adoption and the character-set check.
#
# This section runs BEFORE any server executable is deployed. The previous order
# deployed the new devbox-runner first, so an interruption here, or the
# multi-image refusal above, left a live host running a new runner pointed at an
# image that host does not have. The image is settled and recorded first, and
# only then may a new executable read it.
resolve_workspace_image
# The second key the image needs, settled the same way and by the same rules.
# devbox-image-check reads DEVBOX_FEATURES from this file to know which probes to
# run on this host, so a host that records only the image name records half of
# what its image is. This reads the host and writes nothing, so it sits with the
# other resolution, before the check below decides whether anything is written.
resolve_workspace_features
# The third key, settled the same way and by the same rules. devbox-runner reads
# it from this file before it falls back to the default it carries, exactly as it
# reads the image name, so a box whose RAM or DEVBOX_MAX_JOBS differs records its
# own cap rather than inheriting one machine's number from the source.
resolve_workspace_memory
# The fourth key, settled the same way and by the same rules. `devbox-runner
# reconcile` reads it from this file before it falls back to the default it
# carries, so a box whose slowest gate is slower than another's records its own
# cap. It is read here, with the other three, because one write carries all four.
resolve_max_grant_seconds
# The fifth and sixth keys, settled the same way and by the same rules, and read
# here with the other four because one write carries all six. devbox-pool sources
# this file for its capacity, so these two lines are what decide how many jobs
# run at once on this box. Nothing wrote them before: the deployment set
# DEVBOX_TOTAL_TOKENS, no reader ever saw it, and the pool used nproc on a box
# whose work waits on I/O. Writing them here is what turns that key from
# documentation into a limit.
resolve_total_tokens
resolve_max_jobs
# The eighth key, settled the same way and read here with the rest, because one
# write carries all of them. devbox-runner sources this file before gc-volumes
# falls back to the 48 hours it carries, so a host that fills faster than another
# records its own floor rather than inheriting one machine's number.
resolve_volume_gc_min_age_hours
# The ninth, tenth and eleventh, settled the same way and read here with the
# rest, because one write carries all of them. devbox-runner sources this file
# before gc-rescue falls back to the 92, 80 and 10 it carries, so a box that
# fills with live workspaces records its own window rather than
# inheriting one machine's numbers. require_rescue_window runs last, because it
# compares two values that no single resolver holds.
resolve_rescue_trigger_pct
resolve_rescue_target_pct
resolve_rescue_keep_recent
require_rescue_window
# The rows of HOST_KEYS, read here with the rest, because one write carries all
# of them. After resolve_workspace_memory, whose cap the soft limit is checked
# against.
resolve_host_keys
require_disk_health_limit
# The seventh key is NOT resolved here. resolve_pg_max_connections already ran,
# above the shared Postgres section, because that section has to know the value
# before it decides whether to create devbox-postgres or ALTER an existing one,
# and that decision happens before this file is ever reached.

# The check runs BEFORE the write, and on the unchanged branch too. It only
# reads the host and needs nothing but the resolved name, so nothing is
# persisted until the host confirms the image. The previous order wrote first: a
# host that then failed this check had already recorded the bad name, the next
# run took the "already set in /etc/devbox/config" branch, adoption never ran
# again, and one failed provision made the wrong value permanent.
#
# Everything above only proves the name is a name. It was the WRONG name for a
# whole release and confirmed itself every run: the write reported
# "(unchanged)", the read-back in the verifying section printed it as a green
# line, and `provision: green` printed without anybody ever asking the host
# whether the image exists. The first ensure-workspace after the re-provision
# was what discovered it, one `docker run` at a time. So this asks, and it
# decides the exit code rather than just printing. Docker being down, the image
# being absent, and the host not answering at all stay three separate messages,
# like devbox-pool below.
if "${SSH[@]}" "bash -s '$image'" <<'REMOTE'
set -uo pipefail
docker info >/dev/null 2>&1 || exit 3
docker image inspect "$1" >/dev/null 2>&1 || exit 4
REMOTE
then
  echo "    workspace image $image present on $HOST"
else
  rc=$?
  case "$rc" in
    3) echo "    FAIL: docker does not answer on $HOST, so workspace image $image is unverified" >&2 ;;
    4) echo "    FAIL: workspace image $image is not on $HOST, so every ensure-workspace there fails" >&2 ;;
    # ssh exits 255 itself when it cannot reach or authenticate to the host. The
    # old catch-all reported that as a missing image, and sent the operator to
    # build an image on a box that was never asked anything.
    *) echo "    FAIL: $HOST is unreachable or did not answer (ssh exit $rc), so workspace image $image is unverified" >&2 ;;
  esac
  echo "    nothing was written to /etc/devbox/config: $HOST keeps the image it already had, and the next run resolves the image again" >&2
  echo "provision: FAILED" >&2
  exit 1
fi
# Either key changing is a reason to write, and one write carries both. The
# image alone decided this before DEVBOX_FEATURES existed, so an unchanged image
# with a new feature list would have taken the unchanged branch and recorded
# nothing.
write_config=0
[ "$image" = "$current_image" ] || write_config=1
if [ -n "$features" ] && [ "$features" != "$current_features" ]; then write_config=1; fi
# The memory cap joins that rule rather than getting one of its own: three keys,
# one write, and any one of them changing is a reason to write.
if [ -n "$memory" ] && [ "$memory" != "$current_memory" ]; then write_config=1; fi
# And the grant cap, on that same rule. Four keys now, still one write.
if [ -n "$max_grant" ] && [ "$max_grant" != "$current_max_grant" ]; then write_config=1; fi
# And the pool's two capacity keys, on that same rule. Six keys, one write.
if [ -n "$total_tokens" ] && [ "$total_tokens" != "$current_total_tokens" ]; then write_config=1; fi
if [ -n "$max_jobs" ] && [ "$max_jobs" != "$current_max_jobs" ]; then write_config=1; fi
# The seventh key, on the image's rule rather than the memory cap's: it is
# never empty, so it is compared unconditionally, the way DEVBOX_WORKSPACE_IMAGE
# is above. A host provisioned before this key existed has to gain it on its
# very next provision, not only on a provision that also changes something else.
[ "$pg_max_connections" = "$current_pg_max_connections" ] || write_config=1
# And the eighth, on the grant cap's rule rather than the seventh's: it may be
# empty, so it is compared only when this run has one to record.
if [ -n "$volume_gc_min_age" ] && [ "$volume_gc_min_age" != "$current_volume_gc_min_age" ]; then write_config=1; fi
# And the last three, on that same rule: each may be empty, so each is compared
# only when this run has one to record. Eleven keys, still one write.
if [ -n "$rescue_trigger_pct" ] && [ "$rescue_trigger_pct" != "$current_rescue_trigger_pct" ]; then write_config=1; fi
if [ -n "$rescue_target_pct" ] && [ "$rescue_target_pct" != "$current_rescue_target_pct" ]; then write_config=1; fi
if [ -n "$rescue_keep_recent" ] && [ "$rescue_keep_recent" != "$current_rescue_keep_recent" ]; then write_config=1; fi
# And every row of HOST_KEYS, on the grant cap's rule: a row with no value is
# not compared. DEVBOX_SWAP_SIZE always has one, so a host provisioned before it
# existed gains the line on its next provision, on the seventh key's rule. The
# rows travel to the remote shell as KEY=value words, only those with a value,
# so a row this run records nothing for keeps the operator's own line.
host_key_pairs=()
for _row in "${HOST_KEYS[@]}"; do
  _key="${_row%%|*}"
  [ -n "${HOST_KEY_VALUE[$_key]}" ] || continue
  host_key_pairs+=("$_key=${HOST_KEY_VALUE[$_key]}")
  [ "${HOST_KEY_VALUE[$_key]}" = "${HOST_KEY_CURRENT[$_key]}" ] || write_config=1
done
if [ "$write_config" = 0 ]; then
  echo "    DEVBOX_WORKSPACE_IMAGE=$image (unchanged)"
  [ -z "$features" ] || echo "    DEVBOX_FEATURES=\"$features\" (unchanged)"
  [ -z "$memory" ] || echo "    DEVBOX_WORKSPACE_MEMORY=$memory (unchanged)"
  [ -z "$max_grant" ] || echo "    DEVBOX_MAX_GRANT_SECONDS=$max_grant (unchanged)"
  [ -z "$total_tokens" ] || echo "    DEVBOX_TOTAL_TOKENS=$total_tokens (unchanged)"
  [ -z "$max_jobs" ] || echo "    DEVBOX_MAX_JOBS=$max_jobs (unchanged)"
  echo "    DEVBOX_PG_MAX_CONNECTIONS=$pg_max_connections (unchanged)"
  [ -z "$volume_gc_min_age" ] || echo "    DEVBOX_VOLUME_GC_MIN_AGE_HOURS=$volume_gc_min_age (unchanged)"
  [ -z "$rescue_trigger_pct" ] || echo "    DEVBOX_RESCUE_TRIGGER_PCT=$rescue_trigger_pct (unchanged)"
  [ -z "$rescue_target_pct" ] || echo "    DEVBOX_RESCUE_TARGET_PCT=$rescue_target_pct (unchanged)"
  [ -z "$rescue_keep_recent" ] || echo "    DEVBOX_RESCUE_KEEP_RECENT=$rescue_keep_recent (unchanged)"
  for _pair in ${host_key_pairs[@]+"${host_key_pairs[@]}"}; do echo "    $_pair (unchanged)"; done
else
  # Temp-then-rename, for the reason deploy_file gives below: devbox-runner
  # sources this file on every ensure-workspace, and a plain redirection
  # truncates it first, so a runner that starts mid-write reads an empty
  # DEVBOX_WORKSPACE_IMAGE and builds the workspace on the wrong image. Any
  # other key an operator added is carried over, since this file is theirs too.
  # Plain KEY=value shell at 0644: it holds settings, never a secret. The real
  # secret on this box stays in /etc/devbox/pgpassword at 0600.
  #
  # The HOST_KEYS pairs are single-quoted like the eleven words before them, and
  # for the same reason that is safe: require_host_key passed each value, so it
  # is digits and at most one unit letter, and each key is a constant.
  host_key_words=""
  for _pair in ${host_key_pairs[@]+"${host_key_pairs[@]}"}; do host_key_words+=" '$_pair'"; done
  "${SSH[@]}" "bash -s '$image' '$features' '$memory' '$max_grant' '$total_tokens' '$max_jobs' '$pg_max_connections' '$volume_gc_min_age' '$rescue_trigger_pct' '$rescue_target_pct' '$rescue_keep_recent'$host_key_words" <<'REMOTE'
set -euo pipefail
image="$1"
features="$2"
memory="$3"
max_grant="$4"
total_tokens="$5"
max_jobs="$6"
pg_max_connections="$7"
volume_gc_min_age="$8"
rescue_trigger_pct="$9"
# BRACES on the two after it. $10 is $1 followed by a literal 0, so the target
# percentage would silently become the workspace image name with a 0 stuck on
# the end, and this file is sourced by every ensure-workspace on the box.
rescue_target_pct="${10}"
rescue_keep_recent="${11}"
# Every word after the eleventh is one KEY=value of HOST_KEYS.
shift 11
mkdir -p /etc/devbox
tmp="$(mktemp /etc/devbox/config.tmp.XXXXXX)"
# A key is filtered out only when this run writes it back. Filtering
# DEVBOX_FEATURES on a run that records none would delete an operator's line
# instead of carrying it over, which is the one thing this rewrite may never do.
filters=(-e '^DEVBOX_WORKSPACE_IMAGE=' -e '^# Written by devbox server install')
[ -z "$features" ] || filters+=(-e '^DEVBOX_FEATURES=')
[ -z "$memory" ] || filters+=(-e '^DEVBOX_WORKSPACE_MEMORY=')
[ -z "$max_grant" ] || filters+=(-e '^DEVBOX_MAX_GRANT_SECONDS=')
[ -z "$total_tokens" ] || filters+=(-e '^DEVBOX_TOTAL_TOKENS=')
[ -z "$max_jobs" ] || filters+=(-e '^DEVBOX_MAX_JOBS=')
# Filtered unconditionally, unlike the five keys above: pg_max_connections is
# never empty here, this branch runs only when it changed or the file never
# held it, and a filter that skipped it on the ground of an emptiness check
# that can never be true would leave two DEVBOX_PG_MAX_CONNECTIONS lines in the
# file, with the LAST one winning by shell-sourcing order, which is fragile in
# a way none of the other six keys are.
filters+=(-e '^DEVBOX_PG_MAX_CONNECTIONS=')
# Back on the five keys' rule rather than the seventh's: this one may be empty,
# and filtering it on a run that records none would delete an operator's own line.
[ -z "$volume_gc_min_age" ] || filters+=(-e '^DEVBOX_VOLUME_GC_MIN_AGE_HOURS=')
# The three rescue keys on that same rule, for that same reason: one of them
# filtered on a run that records none would delete an operator's own line.
[ -z "$rescue_trigger_pct" ] || filters+=(-e '^DEVBOX_RESCUE_TRIGGER_PCT=')
[ -z "$rescue_target_pct" ] || filters+=(-e '^DEVBOX_RESCUE_TARGET_PCT=')
[ -z "$rescue_keep_recent" ] || filters+=(-e '^DEVBOX_RESCUE_KEEP_RECENT=')
# Only the keys this run writes back, on the rule above.
for pair in "$@"; do filters+=(-e "^${pair%%=*}="); done
{
  echo "# Written by devbox server install. Plain KEY=value shell, no secrets."
  if [ -r /etc/devbox/config ]; then
    grep -v "${filters[@]}" /etc/devbox/config || true
  fi
  echo "DEVBOX_WORKSPACE_IMAGE=$image"
  # Quoted, because a feature list is space separated and this file is SOURCED.
  # An unquoted DEVBOX_FEATURES=postgres-client node python assigns the first
  # name and runs the second as a command, on every ensure-workspace. The names
  # passed the character check on the laptop, so none can hold a quote of its
  # own to close this one with.
  [ -z "$features" ] || echo "DEVBOX_FEATURES=\"$features\""
  # Unquoted, because the cap passed the laptop's check and is therefore digits
  # and at most one unit letter: nothing a shell would split or expand.
  [ -z "$memory" ] || echo "DEVBOX_WORKSPACE_MEMORY=$memory"
  # Unquoted for the same reason: this one is digits and nothing else.
  [ -z "$max_grant" ] || echo "DEVBOX_MAX_GRANT_SECONDS=$max_grant"
  # Unquoted for that reason again: require_capacity passed both on the laptop,
  # so each is digits and at least 1. devbox-pool SOURCES this file, and these
  # are the two lines it reads its capacity from.
  [ -z "$total_tokens" ] || echo "DEVBOX_TOTAL_TOKENS=$total_tokens"
  [ -z "$max_jobs" ] || echo "DEVBOX_MAX_JOBS=$max_jobs"
  # Unquoted for the reason the memory cap is: require_pg_max_connections
  # passed it on the laptop, so it is digits and nothing else. Written
  # unconditionally: this key is never empty, so a guard here would be dead
  # code that hid the one case (a first provision on this key) where a host
  # would otherwise never gain a line for it at all.
  echo "DEVBOX_PG_MAX_CONNECTIONS=$pg_max_connections"
  # Unquoted for that reason again: resolve_volume_gc_min_age_hours passed it on
  # the laptop, so it is digits and at least 1.
  [ -z "$volume_gc_min_age" ] || echo "DEVBOX_VOLUME_GC_MIN_AGE_HOURS=$volume_gc_min_age"
  # Unquoted for that reason again: all three passed their checks on the laptop,
  # so each is digits and nothing else. The first two are written together or not
  # at all, which is what require_rescue_window guarantees before this runs: a
  # file holding one of them and not the other is the half window that evicts
  # every unlocked workspace on the box.
  [ -z "$rescue_trigger_pct" ] || echo "DEVBOX_RESCUE_TRIGGER_PCT=$rescue_trigger_pct"
  [ -z "$rescue_target_pct" ] || echo "DEVBOX_RESCUE_TARGET_PCT=$rescue_target_pct"
  [ -z "$rescue_keep_recent" ] || echo "DEVBOX_RESCUE_KEEP_RECENT=$rescue_keep_recent"
  # Unquoted for that reason again: require_host_key passed each value on the
  # laptop, so it is digits and at most one unit letter.
  for pair in "$@"; do echo "$pair"; done
} >"$tmp"
chown root:root "$tmp"
chmod 0644 "$tmp"
mv -f "$tmp" /etc/devbox/config
REMOTE
  echo "    DEVBOX_WORKSPACE_IMAGE=$image ($image_source)"
  if [ -z "$features" ]; then
    echo "    DEVBOX_FEATURES not recorded, so devbox-image-check on $HOST refuses unless a list is passed to it"
  else
    echo "    DEVBOX_FEATURES=\"$features\" ($features_source)"
  fi
  if [ -z "$memory" ]; then
    echo "    DEVBOX_WORKSPACE_MEMORY not recorded, so devbox-runner on $HOST caps each workspace at the default it carries"
  else
    echo "    DEVBOX_WORKSPACE_MEMORY=$memory ($memory_source)"
  fi
  if [ -z "$max_grant" ]; then
    echo "    DEVBOX_MAX_GRANT_SECONDS not recorded, so devbox-runner reconcile on $HOST uses the default it carries"
  else
    echo "    DEVBOX_MAX_GRANT_SECONDS=$max_grant ($max_grant_source)"
  fi
  if [ -z "$total_tokens" ]; then
    echo "    DEVBOX_TOTAL_TOKENS not recorded, so devbox-pool on $HOST falls back to nproc"
  else
    echo "    DEVBOX_TOTAL_TOKENS=$total_tokens ($total_tokens_source)"
  fi
  if [ -z "$max_jobs" ]; then
    echo "    DEVBOX_MAX_JOBS not recorded, so devbox-pool on $HOST uses the 3 jobs it carries"
  else
    echo "    DEVBOX_MAX_JOBS=$max_jobs ($max_jobs_source)"
  fi
  # Never "not recorded": resolve_pg_max_connections always resolves to a
  # number, so this key is always printed with the value it now holds.
  echo "    DEVBOX_PG_MAX_CONNECTIONS=$pg_max_connections ($pg_max_connections_source)"
  if [ -z "$volume_gc_min_age" ]; then
    echo "    DEVBOX_VOLUME_GC_MIN_AGE_HOURS not recorded, so devbox-runner gc-volumes on $HOST uses the 48 hours it carries"
  else
    echo "    DEVBOX_VOLUME_GC_MIN_AGE_HOURS=$volume_gc_min_age ($volume_gc_min_age_source)"
  fi
  if [ -z "$rescue_trigger_pct" ]; then
    echo "    DEVBOX_RESCUE_TRIGGER_PCT not recorded, so devbox-runner gc-rescue on $HOST uses the 92 it carries"
  else
    echo "    DEVBOX_RESCUE_TRIGGER_PCT=$rescue_trigger_pct ($rescue_trigger_pct_source)"
  fi
  if [ -z "$rescue_target_pct" ]; then
    echo "    DEVBOX_RESCUE_TARGET_PCT not recorded, so devbox-runner gc-rescue on $HOST uses the 80 it carries"
  else
    echo "    DEVBOX_RESCUE_TARGET_PCT=$rescue_target_pct ($rescue_target_pct_source)"
  fi
  if [ -z "$rescue_keep_recent" ]; then
    echo "    DEVBOX_RESCUE_KEEP_RECENT not recorded, so devbox-runner gc-rescue on $HOST uses the 10 it carries"
  else
    echo "    DEVBOX_RESCUE_KEEP_RECENT=$rescue_keep_recent ($rescue_keep_recent_source)"
  fi
  for _row in "${HOST_KEYS[@]}"; do
    IFS='|' read -r _key _ _reader _ <<<"$_row"
    if [ -z "${HOST_KEY_VALUE[$_key]}" ]; then
      echo "    $_key not recorded, so $_reader"
    else
      echo "    $_key=${HOST_KEY_VALUE[$_key]} (${HOST_KEY_SOURCE[$_key]})"
    fi
  done
fi
# After both branches, because the arithmetic is about the cap this host ends up
# with and not about whether this run wrote it.
memory_budget_note

# After the write, so DEVBOX_SWAP_SIZE is recorded where devbox doctor reads it
# whether or not the swap step below succeeds: a host that failed to gain its
# swap then reports the gap rather than a size nobody asked for.
echo "==> swap, DEVBOX_SWAP_SIZE on the root filesystem"
provision_swap

echo "==> the token pool and the runner"
# 0755 root-owned, NOT 1777, and set on the pool's state directories
# themselves, never recursively. Every caller of the pool is root:
# devbox-verify reaches this box as root over ssh, and the pool runs on the
# HOST rather than inside a workspace container. A world-writable directory
# would invite a second uid, and then _reap's `kill -0` gets EPERM on that
# user's live process, reads the permission error as death, deletes a live
# grant and over-allocates.
# Recursing over the CONTENTS would cause a different flavor of the same class
# of damage on a live box: from the point jobs are holding grants, a `chmod -R`
# on every re-provision adds an execute bit to their plain data files for no
# reason, since re-provisioning is the ordinary way to update a box, not a
# one-shot event before any job has run.
# /usr/local/lib/devbox/workspace/features is created here, in the one mkdir
# that already runs, because scp cannot create the directory it lands a file in:
# the probe deploy below would fail on a host that never had one.
#
# meta/ and history/ are named here beside grants/ and queue/ because the pool
# keeps state in all four and the rule above protects whichever ones this line
# reaches. stopped/ joined them with the watchdog: it holds the reason a run
# prints when the watchdog stops it, and a second uid that could write there
# could put any line on a developer's terminal. They were left out, so devbox-pool's own `mkdir -p` created them at
# first run under whatever umask that caller had, and the owner and the mode
# this comment exists to set were applied to half the pool's state. meta/ is
# the identity and the age reconcile decides a reclaim on, and history/ is the
# duration ring every queue estimate is computed from: neither is a directory
# a second uid may write. tests/test-devbox-pool.sh reads the list out of
# devbox-pool's own mkdir, so a fifth directory fails the gate the day it lands.
"${SSH[@]}" 'mkdir -p /run/devbox-pool/grants /run/devbox-pool/queue /run/devbox-pool/meta /run/devbox-pool/history /run/devbox-pool/stopped /usr/local/lib/devbox /usr/local/lib/devbox/workspace/features && chown root:root /run/devbox-pool /run/devbox-pool/grants /run/devbox-pool/queue /run/devbox-pool/meta /run/devbox-pool/history /run/devbox-pool/stopped && chmod 0755 /run/devbox-pool /run/devbox-pool/grants /run/devbox-pool/queue /run/devbox-pool/meta /run/devbox-pool/history /run/devbox-pool/stopped'

# Copies $1 (local path) to $2 (remote absolute path) with mode $3, but only
# when the content actually differs, and lands it on a temp path first so the
# final move into place is one atomic rename rather than the truncate-then-
# write scp does when it targets the destination directly. Without this, a
# devbox-pool invocation that starts mid-copy execs a half-written script:
# this provisioner is the ordinary way to update a box that already has jobs
# holding the pool, per the header comment above, not a one-shot installer
# run before anything else is using it.
deploy_file() {
  local local_path="$1" remote_path="$2" mode="$3"
  local local_sum remote_sum tmp
  local_sum="$(sha256sum "$local_path" | cut -d' ' -f1)"
  remote_sum="$("${SSH[@]}" "sha256sum '$remote_path' 2>/dev/null | cut -d' ' -f1" || true)"
  [ "$local_sum" = "$remote_sum" ] && return 0
  tmp="$remote_path.tmp.$$"
  if [ "$LOCAL" = 1 ]; then
    # Through the local shell, as every other step on this host runs, so the
    # copy lands on the same temp path and the same rename puts it in place.
    "${SSH[@]}" "cp -- $(printf '%q' "$local_path") '$tmp'"
  else
    scp -q "$local_path" "$HOST:$tmp"
  fi
  "${SSH[@]}" "chmod '$mode' '$tmp' && mv -f '$tmp' '$remote_path'"
}

deploy_file "$ROOT/lib/devbox-lib.sh" /usr/local/lib/devbox/devbox-lib.sh 0644
# The probe manifest, deployed beside the library and resolved the same way:
# devbox-image-check looks beside its own checkout first and here second, exactly
# as every executable resolves the library. It DERIVES its checks from these
# files, and nothing deployed them, so on a provisioned host it read no manifest
# at all and refused the base probe it calls not optional. A file whose own
# header says it is manifest-driven, running where no manifest exists, is worse
# than the gap it describes.
#
# It lands BEFORE the executables, beside the library, because it is data an
# executable reads. An interruption between the two then leaves the host an
# older devbox-image-check with a current manifest, which still runs, rather
# than a current one with nothing to read.
#
# The PROBES only, never the Dockerfile fragments beside them. The asymmetry is
# deliberate: a host does not build the image, deploy.sh builds it from a
# checkout. A host needs to know how to PROVE what was built.
#
# deploy_file's discipline applies here for the reason it applies to an
# executable: devbox-image-check may be reading a probe while this runs, and a
# scp straight onto the destination truncates it first.
if [ -f "$ROOT/server/workspace/base.probe" ]; then
  deploy_file "$ROOT/server/workspace/base.probe" /usr/local/lib/devbox/workspace/base.probe 0644
  # A probe whose feature left the checkout is deliberately left on the host. It
  # is read only when a resolved feature list names that feature, and an
  # `rm` with a glob in it, run as root over ssh, is a worse risk than an inert
  # file.
  for p in "$ROOT"/server/workspace/features/*.probe; do
    # The literal pattern when the directory holds no probe: bash leaves an
    # unmatched glob as itself, and deploy_file would then scp a path that does
    # not exist.
    [ -f "$p" ] || continue
    deploy_file "$p" "/usr/local/lib/devbox/workspace/features/${p##*/}" 0644
  done
else
  echo "    the probe manifest is not present yet, skipping"
fi
# Each payload is installed only if it exists here. devbox-runner arrives in
# a later task than this script, and a provisioner that dies on a file it will
# be given tomorrow is a provisioner nobody can run today. The verification
# below reports what actually landed rather than assuming.
for f in devbox-pool devbox-runner devbox-image-check devbox-gate; do
  [ -f "$ROOT/server/bin/$f" ] || { echo "    $f not present yet, skipping"; continue; }
  deploy_file "$ROOT/server/bin/$f" "/usr/local/bin/$f" 0755
done
# gate-root sits outside every directory on PATH, so only its full path names
# it, and that full path is the one sudoers allows.
"${SSH[@]}" 'mkdir -p /usr/local/libexec/devbox && chmod 0755 /usr/local/libexec/devbox'
deploy_file "$ROOT/server/libexec/gate-root" "$GATE_ROOT" 0755

echo "==> the gate account"
# Each block below is a quoted heredoc piped to `bash -s`: no value of this
# laptop crosses inside the text, so there is no nested quoting to get wrong,
# which is the hazard the pgpassword comments further up record.
#
# The login shell is devbox-gate itself, never /usr/sbin/nologin. sshd runs a
# ForceCommand as `<shell> -c <command>`, and nologin refuses every command
# before devbox-gate could start. /bin/bash would hand the gate password an
# interactive shell on the provider's web console. devbox-gate refuses there,
# because no ssh command reaches it.
#
# The home directory is empty and owned by root, so no authorized_keys file can
# appear in it. An existing account keeps its password: a reinstall must not
# lock out every client of a host whose password infra/deploy already set.
"${SSH[@]}" 'bash -s' <<'REMOTE'
set -eu
if ! id devbox-gate >/dev/null 2>&1; then
  useradd --system --shell /usr/local/bin/devbox-gate --home-dir /var/lib/devbox-gate --no-create-home devbox-gate
  passwd -l devbox-gate >/dev/null
  echo "    created devbox-gate, password locked until infra/deploy sets one"
else
  usermod --shell /usr/local/bin/devbox-gate --home /var/lib/devbox-gate devbox-gate
  echo "    devbox-gate exists, its password unchanged"
fi
mkdir -p /var/lib/devbox-gate
chown root:root /var/lib/devbox-gate
chmod 0755 /var/lib/devbox-gate
REMOTE

# visudo checks the file BEFORE it is moved into place. A sudoers drop-in with a
# syntax error stops every sudo on the host, the operator's included. The
# temporary name holds a dot, and sudo skips any file in sudoers.d whose name
# holds one, so a run that dies between the two steps leaves nothing sudo reads.
"${SSH[@]}" 'bash -s' <<'REMOTE'
set -eu
tmp="$(mktemp /etc/sudoers.d/.devbox-gate.XXXXXX)"
printf '%s\n' 'devbox-gate ALL=(root) NOPASSWD: /usr/local/libexec/devbox/gate-root' >"$tmp"
chmod 0440 "$tmp"
if ! visudo -cf "$tmp" >/dev/null; then
  rm -f "$tmp"
  echo "    visudo refused the devbox-gate sudoers line, so nothing was installed" >&2
  exit 1
fi
mv -f "$tmp" /etc/sudoers.d/devbox-gate
echo "    /etc/sudoers.d/devbox-gate allows exactly /usr/local/libexec/devbox/gate-root"
REMOTE

# Root's keys, outside root's home. MEASURED: a test runner on a laptop
# computed its rsync target from the basename of a path that ended in `/..`,
# and ran `rsync -a --delete <checkout>/ <host>:/root/<dir>/../`. It mirrored
# the checkout over /root: /root/.ssh went with every other file there, and
# /root became uid 1000 mode 775. sshd then refused root's key on every new
# connection, from the deleted file and from StrictModes, which refuses a key
# file under a home another user owns. The gate account kept working, and only
# a console outside ssh got root back.
#
# So root's keys live in /etc/ssh/authorized_keys.d/root as well, root:root 0644
# in a root:root 0755 directory: StrictModes walks every directory from the file
# up to /, and nothing under /root is on that path. The drop-in below names this
# file first. The file only ever grows: the keys of /root/.ssh/authorized_keys are
# merged into the keys it already holds, so a reinstall after /root was wiped
# keeps every key, and revoking a key means removing it from this file too.
#
# A host with no key for root in either file is refused before anything is
# written. Writing an empty file is harmless, but the drop-in after it would then
# rest root's login on the home file alone, and this install would claim a
# defence it did not build.
#
# Only the file `root` is written. devbox-gate logs in with its password and no
# key: its home is root-owned and empty, and the drop-in gives it no key file at
# all (AuthorizedKeysFile none), so no file in this directory can give it one.
#
# --local skips the step. A rented VM has no key for root in either file, so the
# refusal above would stop every rental's install, and no root login over ssh
# ever reaches one: its only login is the gate account's password.
if [ "$LOCAL" = 1 ]; then
  echo "    $ROOT_KEYS not written: --local installs on a machine that no root login over ssh reaches"
else
"${SSH[@]}" 'bash -s' <<'REMOTE'
set -eu
dir=/etc/ssh/authorized_keys.d
keys="$dir/root"
home=/root/.ssh/authorized_keys
for p in "$dir" "$keys"; do
  if [ -L "$p" ]; then
    echo "    $p is a symlink, so sshd would read a file this install does not own; nothing was written" >&2
    exit 1
  fi
done
if [ -e "$dir" ] && [ ! -d "$dir" ]; then
  echo "    $dir exists and is not a directory; nothing was written" >&2
  exit 1
fi
if [ -e "$keys" ] && [ ! -f "$keys" ]; then
  echo "    $keys exists and is not a regular file; nothing was written" >&2
  exit 1
fi
src=()
if [ -f "$keys" ]; then src+=("$keys"); fi
if [ -f "$home" ]; then src+=("$home"); fi
merged=""
# The key lines of both files, the copy's first: no blank line, no comment, no
# carriage return or trailing blank, each line once.
if [ "${#src[@]}" -gt 0 ]; then
  merged="$(awk '{ sub(/\r$/, ""); sub(/[ \t]+$/, "") } /^[ \t]*(#|$)/ { next } !seen[$0]++' "${src[@]}")"
fi
if [ -z "$merged" ]; then
  echo "    root has no key in $home or $keys, so nothing was changed. Put root's public key in $home, then run this install again." >&2
  exit 1
fi
mkdir -p "$dir"
chown root:root "$dir"
chmod 0755 "$dir"
# Not `root`, so sshd never reads a half-written file. The rename is atomic.
tmp="$(mktemp "$dir/.root.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
printf '%s\n' "$merged" >"$tmp"
chown root:root "$tmp"
chmod 0644 "$tmp"
mv -f "$tmp" "$keys"
echo "    $keys holds $(grep -c '' "$keys") key(s) for root, root:root 0644: the keys it held, merged with $home"
REMOTE
fi

# The sshd drop-in. sshd keeps the FIRST value it reads for each
# keyword, and Debian and Ubuntu read sshd_config.d/*.conf in name order from an
# Include at the TOP of sshd_config. So 10-devbox.conf is read before
# cloud-init's 50-cloud-init.conf, which writes its own PasswordAuthentication,
# and before every line of sshd_config itself. A name that sorted after 50-
# would lose to cloud-init's value on every cloud host.
#
# DisableForwarding turns off every forwarding sshd has: TCP, stream-local (unix
# sockets), agent and X11. The first drop-in named the TCP, agent and X11
# switches one by one and left AllowStreamLocalForwarding at its default of
# yes; `sshd -T -C user=devbox-gate` printed
# `allowstreamlocalforwarding yes`. A forwarding request opens no session
# channel, so ForceCommand never runs: `ssh -N -L /tmp/s:/run/dbus/system_bus_socket`
# with the gate password reached every unix socket the account could open, and
# devbox-gate never saw it. PermitTunnel no closes the tun device the same way.
#
# `Match all` closes the block. A Match block runs to the next Match or to the
# end of the whole configuration, and this file is read first: without it, every
# keyword of 50-cloud-init.conf and of sshd_config would apply to devbox-gate
# alone instead of to the host.
#
# A host whose sshd_config has no Include of sshd_config.d is refused: the file
# would be written and never read, and the account would take no login.
#
# AuthorizedKeysFile names the root-owned copy the step above writes first, then
# the home file, so a wiped /root still lets root in. It binds every account:
# this file is read first, so it replaces the compiled default, which also read
# .ssh/authorized_keys2. devbox-gate gets `AuthorizedKeysFile none` in its own
# block: it logs in with its password alone, and a file that appeared in
# /etc/ssh/authorized_keys.d/devbox-gate must not give it a key.
#
# `ExposeAuthInfo yes` for root alone makes sshd write the key of each login to
# the file $SSH_USER_AUTH names. The fresh login after the reload reads it to
# prove that the key it logged in with is in the root-owned copy.
#
# ClientAliveInterval 15 and ClientAliveCountMax 4 end a gate connection whose
# client stopped answering in 60 s, the values the client sends as
# ServerAliveInterval and ServerAliveCountMax. MEASURED: most tickets in
# one host's queue belonged to clients that had exited tens of minutes
# earlier. A connection whose laptop slept, lost its network or lost power,
# with no reset, stays open on the host for as long as the host's own
# sshd_config lets it: a global 120 s times 3 is six minutes, and no check at
# all leaves it to the kernel's TCP keepalive, which first fires after two
# hours. Its queued run and its sshd session process stay with it. A value in
# this Match block wins over a global one for devbox-gate alone, whatever
# sshd_config holds, as `sshd -T -C user=devbox-gate` prints. The close ends the
# channel, and a queued held run leaves at the end of its stdin (devbox-pool,
# _queue_stdin_check).
#
# MaxAuthTries sits INSIDE the Match block. This file is read first, so a
# global value would bind root too, and OpenSSH counts each public key that the
# server refuses as one failure. An operator whose ssh-agent offered three other
# keys before the root key got "Too many authentication failures" after the
# reload, and so did every later ssh of this install, which opens a new
# connection for each step. The gate client sends one password with
# PubkeyAuthentication=no, so the limit of 3 still holds for devbox-gate, and
# root keeps the default of 6.
#
# sshd -t runs before the reload. A config that fails it is put back as it was
# (removed, on a first install), and the install exits 1. A broken sshd on a
# remote VPS locks the operator out, and the provider's web console is the only
# way back in.
#
# sshd -t checks syntax only. A config that passes it can still refuse the
# operator's login. So a rollback is armed before the reload: a transient
# systemd timer puts the previous drop-in back (or removes the new one, on a
# first install) and reloads ssh after SSHD_ROLLBACK_SECONDS. The laptop then
# opens a FRESH login, with no ControlMaster, and only that login disarms the
# timer. A login that fails leaves the timer armed, and the host repairs itself.
#
# --local arms no rollback and opens no proof login: no root login over ssh
# reaches a rented VM, so the timer would put the drop-in back on every rental
# 120 s after the reload, and the gate account's password login would go with
# it. sshd -t still runs, and the client's first accepted gate password is the
# proof there.
sshd_arm=1
[ "$LOCAL" != 1 ] || sshd_arm=0
"${SSH[@]}" bash -s -- "$SSHD_ROLLBACK_SECONDS" "$sshd_arm" <<'REMOTE'
set -eu
conf=/etc/ssh/sshd_config.d/10-devbox.conf
# Not *.conf, so sshd never reads the copy. The rollback timer moves it back.
prev=/etc/ssh/sshd_config.d/.10-devbox.conf.prev
unit=devbox-sshd-rollback
secs="$1"
arm="${2:-1}"
if ! grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
  echo "    /etc/ssh/sshd_config has no 'Include /etc/ssh/sshd_config.d/*.conf', so $conf would never be read. Add that line at the top of sshd_config, then run this install again." >&2
  exit 1
fi
if [ "$arm" = 1 ] && ! command -v systemd-run >/dev/null 2>&1; then
  echo "    this host has no systemd-run, so no rollback can be armed for $conf, and nothing was written" >&2
  exit 1
fi
# A timer that an earlier run left armed would put back ITS copy in the middle
# of this run. This run arms its own below.
systemctl stop "$unit.timer" "$unit.service" >/dev/null 2>&1 || true
systemctl reset-failed "$unit.timer" "$unit.service" >/dev/null 2>&1 || true
mkdir -p /etc/ssh/sshd_config.d
rm -f "$prev"
had=0
if [ -f "$conf" ]; then cp -p "$conf" "$prev"; had=1; fi
cat >"$conf" <<'CONF'
# Written by devbox server/install.sh. Edit the source, not this file.
PasswordAuthentication no
PermitRootLogin prohibit-password
AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u .ssh/authorized_keys

Match User root
    ExposeAuthInfo yes
Match User devbox-gate
    AuthorizedKeysFile none
    MaxAuthTries 3
    PasswordAuthentication yes
    ForceCommand /usr/local/bin/devbox-gate
    PermitTTY no
    DisableForwarding yes
    PermitTunnel no
    ClientAliveInterval 15
    ClientAliveCountMax 4
Match all
CONF
chmod 0644 "$conf"
sshd_bin="$(command -v sshd || echo /usr/sbin/sshd)"
if ! "$sshd_bin" -t; then
  if [ "$had" = 1 ]; then mv -f "$prev" "$conf"; else rm -f "$conf"; fi
  echo "    sshd -t refused the configuration with $conf, so it was put back and ssh was not reloaded" >&2
  exit 1
fi
if [ "$arm" != 1 ]; then
  rm -f "$prev"
  systemctl reload ssh 2>/dev/null || systemctl reload sshd
  echo "    $conf in place, sshd -t passed, ssh reloaded; no rollback armed, because no root login over ssh reaches this host"
  exit 0
fi
if [ "$had" = 1 ]; then restore="mv -f $prev $conf"; else restore="rm -f $conf"; fi
systemd-run --quiet --unit="$unit" --on-active="$secs" /bin/sh -c "$restore; systemctl reload ssh || systemctl reload sshd"
systemctl reload ssh 2>/dev/null || systemctl reload sshd
echo "    $conf in place, sshd -t passed, ssh reloaded; it is put back in ${secs}s unless a fresh login proves it"
REMOTE
if [ "$LOCAL" != 1 ]; then
# The proof. ControlMaster=no and ControlPath=none, so an operator's own
# multiplexed connection, which authenticated before the reload, cannot stand in
# for a new login. The same login disarms the timer. A timer that is no longer
# active has already put the old drop-in back, so that is a failure too.
#
# The login also proves that root gets in through /etc/ssh/authorized_keys.d/root.
# sshd wrote the key it accepted to $SSH_USER_AUTH (ExposeAuthInfo), and the
# timer is disarmed only when that key is a word of a line of the root-owned
# copy. A login that names no key there, or a key only the home file holds,
# leaves the timer armed: a root login that still rests on /root is the lockout
# the copy exists to prevent.
#
# A refused connection is tried again, every 2 seconds for up to 30. sshd
# re-executes itself on SIGHUP and closes its port while it does, and on a busy
# host the login came inside that second: MEASURED, a deploy failed twice in a
# row with "Connection refused" while the journal showed sshd listening again a
# second after the reload. Only a refusal is tried again: a refused key also
# exits 255, and a second try of one would count against the fail2ban jail
# infra/bootstrap.sh installs.
proof_script="$(cat <<'REMOTE'
set -eu
u=devbox-sshd-rollback
p=/etc/ssh/sshd_config.d/.10-devbox.conf.prev
k=/etc/ssh/authorized_keys.d/root
b=""
if [ -n "${SSH_USER_AUTH:-}" ] && [ -r "$SSH_USER_AUTH" ]; then
  b="$(awk '$1 == "publickey" { key = $3 } END { print key }' "$SSH_USER_AUTH")"
fi
if [ -z "$b" ]; then
  echo "    this login names no public key in \$SSH_USER_AUTH, so it does not prove that $k admits root" >&2
  exit 1
fi
if ! awk -v b="$b" '{ for (i = 1; i <= NF; i++) if ($i == b) f = 1 } END { exit !f }' "$k"; then
  echo "    the key of this login is not in $k, so root's login still rests on /root/.ssh" >&2
  exit 1
fi
systemctl is-active --quiet "$u.timer"
systemctl stop "$u.timer"
rm -f "$p"
REMOTE
)"
proof_rc=255
proof_err="$(mktemp)" || { echo "install.sh: mktemp failed, so the login after the sshd reload could not be checked" >&2; exit 1; }
for proof_try in $(seq 1 15); do
  [ "$proof_try" = 1 ] || sleep 2
  proof_rc=0
  ssh -o ControlMaster=no -o ControlPath=none "${SSH[@]:1}" 'bash -s' <<<"$proof_script" \
    2>"$proof_err" || proof_rc=$?
  if [ "$proof_rc" != 255 ] || ! grep -q 'Connection refused' "$proof_err"; then break; fi
done
cat "$proof_err" >&2
rm -f "$proof_err"
if [ "$proof_rc" != 0 ]; then
  echo "install.sh: a fresh root login to $HOST failed after the sshd reload, its key is not in $ROOT_KEYS, or the rollback had already run. The timer puts the previous $GATE_SSHD_DROPIN back within ${SSHD_ROLLBACK_SECONDS}s of the reload. Check the login, then run this install again." >&2
  exit 1
fi
echo "    a fresh root login works with the new drop-in and a key $ROOT_KEYS holds, so the rollback is disarmed"
fi

# No /usr/local/bin/lib symlink is created here any more. Each executable now
# resolves the library itself, at /usr/local/lib/devbox on a provisioned host,
# which is where the copy above lands. One left over from an older provision is
# deliberately not removed: it points at that same file, so it cannot drift,
# and an executable this run skipped may still be reading through it.

# One function, called once per pair in TIMER_UNITS. This was written straight
# out for the reconcile timer; the volume-gc timer arriving beside it is what
# turned it into a function rather than a second copy that could drift in the one
# place a unit is addressed by its exact file name.
#
# A timer nobody runs is a document. `devbox-runner reconcile` turns a wedged
# devbox from "the devbox is slow" into a named workspace, a named role and a
# named query. `devbox-runner gc-volumes` is what keeps a workspace volume from
# outliving its container forever, which took a host's root disk to 100%.
# Until something schedules them, both only work for the operator who thought to
# type them.
#
# Neither scheduled form takes --reclaim. reconcile's would take a grant from a
# gate that is merely slow, which causes the over-subscription the pool exists
# to prevent. reconcile runs with --reclaim-files, --reclaim-idle and
# --kill-orphans instead, which remove stale run files, return the grant of a
# gate that burns no CPU, and stop work no grant covers once it is twelve hours
# old, or an orphaned gate's processes once that gate is thirty minutes old;
# devbox-watchdog.service runs it that way on every second pass now, and that
# unit file carries why. gc-volumes needs no flag, because its subject is a
# volume no container references and its own age floor is what holds the window
# open. Each unit file carries that reasoning.
#
# This runs AFTER the executables above, because the units it starts exec one of
# them. The units themselves are data an executable reads, like the probe
# manifest, so deploy_file's discipline applies for the reason it applies there:
# systemd may be reading a unit file while this runs, and an scp straight onto
# the destination truncates it first.
deploy_timer_unit() {
  local svc="$1" tmr="$2" what="$3"
  if [ ! -f "$ROOT/server/systemd/$svc" ] || [ ! -f "$ROOT/server/systemd/$tmr" ]; then
    # The rule the executables above follow: a payload this checkout does not
    # carry is skipped, not fatal.
    echo "    $tmr is not present in this checkout yet, skipping"
    return 0
  fi
  if ! "${SSH[@]}" 'command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]'; then
    # Asked BEFORE the copy, not after. deploy_file scps into /etc/systemd/system,
    # and scp cannot create the directory it lands a file in, so a host with no
    # systemd would fail the copy and take the whole provision down with it under
    # set -e. Everything else on such a host is provisioned correctly; what it
    # does not get is a schedule.
    echo "    $HOST runs no systemd, so nothing schedules $tmr there; run it from cron or by hand"
    return 0
  fi
  deploy_file "$ROOT/server/systemd/$svc" "/etc/systemd/system/$svc" 0644
  deploy_file "$ROOT/server/systemd/$tmr" "/etc/systemd/system/$tmr" 0644
  if ! "${SSH[@]}" 'command -v devbox-runner >/dev/null 2>&1'; then
    # The units are in place and the timer is left alone. A timer enabled over a
    # missing ExecStart fails every pass forever, and a failure that means "this
    # box was provisioned from a checkout without the runner" reads exactly like
    # the failure that means "a gate is leaking", which is the one signal these
    # units exist to give.
    echo "    devbox-runner is not on $HOST, so $tmr is left alone rather than failing every pass"
  # daemon-reload first, because systemd serves the units it has already read: on
  # a host getting these files for the first time, `enable` without it fails with
  # "Unit not found". restart rather than start, because start on a running timer
  # is a no-op that leaves the PREVIOUS unit armed, so a provision that changed
  # the interval would go on running the old one. Both are idempotent, which is
  # this file's rule for every step.
  elif "${SSH[@]}" "systemctl daemon-reload && systemctl enable '$tmr' && systemctl restart '$tmr'"; then
    echo "    $tmr enabled and started: $what"
  else
    # A WARNING and never a refusal, on memory_budget_note's rule. The pool, the
    # runner, the image and the config are all provisioned correctly on this path;
    # what this box lacks is a schedule, and failing the provision over it would
    # block the image and config updates that the same run carries.
    echo "    WARNING: systemd on $HOST would not enable $tmr, so nothing there runs $svc" >&2
    echo "    WARNING: the units are in place; run: systemctl daemon-reload && systemctl enable --now $tmr" >&2
  fi
}

# The watchdog, deployed before the timers and after the
# executables, because its unit execs devbox-runner.
#
# The reconcile timer goes FIRST. Left beside the watchdog, it would run a
# second reconcile every 15 minutes, and the two could reach the same orphan in
# the same minute. A quoted heredoc names the units through "$@", so the only
# words that cross are the fixed names in RETIRED_UNITS.
echo "==> the watchdog"
"${SSH[@]}" bash -s -- "${RETIRED_UNITS[@]}" <<'REMOTE'
set -u
command -v systemctl >/dev/null 2>&1 || exit 0
gone=0
for u in "$@"; do
  [ -e "/etc/systemd/system/$u" ] || continue
  systemctl disable --now "$u" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$u"
  systemctl reset-failed "$u" >/dev/null 2>&1 || true
  echo "    $u disabled, stopped and removed: devbox-watchdog.service runs reconcile now"
  gone=1
done
[ "$gone" -eq 0 ] || systemctl daemon-reload
REMOTE

# A service, not a timer, so it is not a row of TIMER_UNITS, and it is
# RESTARTED rather than started: a running watchdog keeps the devbox-runner it
# started with, and a provision that replaced that file must not leave the old
# code watching the host.
#
# A watchdog that does not run FAILS the install. The timers warn and go on,
# because a host without a schedule still takes gates. A host without a
# watchdog takes none: every client skips a target whose health line is
# missing or older than 90 seconds. With a warning and exit 0, deploy.sh
# succeeded, infra/deploy set the gate password and printed the .devbox.env
# line as for a working target, and `infra/deploy hetzner-snapshot` took a
# snapshot on which every rental then waited DEVBOX_HETZNER_READY_SECONDS and
# exited 3. WATCHDOG_FAILED holds the reason, the timers and the report below
# still run, and the last line exits 1 with it.
WATCHDOG_FAILED=""
deploy_watchdog_unit() {
  if [ ! -f "$ROOT/server/systemd/$WATCHDOG_SERVICE" ]; then
    echo "    $WATCHDOG_SERVICE is not present in this checkout yet, skipping"
    return 0
  fi
  if ! "${SSH[@]}" 'command -v systemctl >/dev/null 2>&1 && [ -d /etc/systemd/system ]'; then
    WATCHDOG_FAILED="$HOST runs no systemd, so nothing runs 'devbox-runner watchdog' there, and every client skips a host with no health line"
    echo "    ERROR: $WATCHDOG_FAILED" >&2
    return 0
  fi
  deploy_file "$ROOT/server/systemd/$WATCHDOG_SERVICE" "/etc/systemd/system/$WATCHDOG_SERVICE" 0644
  if ! "${SSH[@]}" 'command -v devbox-runner >/dev/null 2>&1'; then
    echo "    devbox-runner is not on $HOST, so $WATCHDOG_SERVICE is left alone rather than restarting forever"
  elif ! "${SSH[@]}" "systemctl daemon-reload && systemctl enable '$WATCHDOG_SERVICE' && systemctl restart '$WATCHDOG_SERVICE'"; then
    WATCHDOG_FAILED="systemd on $HOST would not start $WATCHDOG_SERVICE, so clients read this host as having no watchdog and send it no gate; read: journalctl -u $WATCHDOG_SERVICE"
    echo "    ERROR: $WATCHDOG_FAILED" >&2
  # The epoch is the first word of the health line. A line from before this
  # restart proves nothing about the watchdog that runs now, so the line must
  # be younger than the 90 seconds a client accepts.
  elif ! "${SSH[@]}" bash -s -- "$WATCHDOG_HEALTH_WAIT_SECONDS" <<'REMOTE'
end=$(( $(date +%s) + $1 ))
while :; do
  t=""
  read -r t _ </run/devbox/health 2>/dev/null || true
  now="$(date +%s)"
  case "$t" in ''|*[!0-9]*) ;; *) [ "$((now - t))" -gt 90 ] || exit 0 ;; esac
  [ "$now" -lt "$end" ] || exit 1
  sleep 3
done
REMOTE
  then
    WATCHDOG_FAILED="$WATCHDOG_SERVICE runs on $HOST, but /run/devbox/health holds no line from the last 90 seconds after ${WATCHDOG_HEALTH_WAIT_SECONDS}s, so clients skip this host; read: journalctl -u $WATCHDOG_SERVICE"
    echo "    ERROR: $WATCHDOG_FAILED" >&2
  else
    echo "    $WATCHDOG_SERVICE enabled and restarted, and its health line is fresh: $WATCHDOG_WHAT"
  fi
}
deploy_watchdog_unit

echo "==> the scheduled timers"
for _u in "${TIMER_UNITS[@]}"; do
  IFS='|' read -r _svc _tmr _what _redmeans <<<"$_u"
  deploy_timer_unit "$_svc" "$_tmr" "$_what"
done

echo "==> verifying"
# Distinguishes "not installed" from "installed but failing": the earlier
# `command -v ... && devbox-pool status || echo not installed yet` collapsed
# both into the same message, so a real failure (devbox-pool exits 2 on a
# corrupt grant file, which its own comments call the case most worth
# surfacing loudly) read on this screen as though the pool were simply absent.
# Single quotes hold $? for the remote shell. Expanded here it would carry this
# laptop's last exit status, and every failure would report the same number.
"${SSH[@]}" '
  if command -v devbox-pool >/dev/null; then
    devbox-pool status || echo "    devbox-pool status failed (exit $?)"
  else
    echo "    devbox-pool not installed yet"
  fi
'
# The runner reports its PROTOCOL version, not the release version. A library
# that drifted between laptop and server has to show up as a version mismatch
# here, rather than as two checkouts silently sharing one Postgres role, so a
# runner that is installed and cannot answer `version` is a failure worth
# printing rather than an absence.
# Single quotes hold $(devbox-runner version) and $? for the remote shell. The
# runner exists on the devbox, so expanding this locally runs nothing at all.
# shellcheck disable=SC2016
"${SSH[@]}" '
  if command -v devbox-runner >/dev/null; then
    if v="$(devbox-runner version)"; then
      echo "    devbox-runner protocol $v"
    else
      echo "    devbox-runner version failed (exit $?)"
    fi
  else
    echo "    devbox-runner not installed yet"
  fi
'
# Single quotes stop this laptop expanding DEVBOX_WORKSPACE_IMAGE. It has to be
# the value the remote file holds, which is the whole point of reading it back.
# shellcheck disable=SC2016
"${SSH[@]}" '
  if [ -r /etc/devbox/config ]; then
    . /etc/devbox/config
    echo "    workspace image ${DEVBOX_WORKSPACE_IMAGE:-unset in /etc/devbox/config}"
    # Read back beside the image, because the two together are what the image
    # IS. A host that reports a name and no feature list cannot be told apart
    # from one whose image carries nothing.
    echo "    workspace features ${DEVBOX_FEATURES:-unset in /etc/devbox/config, so devbox-image-check refuses unless a list is passed to it}"
    # Read back beside the other two, because this is the key the kernel
    # enforces. A run that recorded a cap and a host that never received it is
    # the difference between a bounded gate and one the OOM killer stops with no
    # summary, and this line is where that difference shows.
    echo "    workspace memory ${DEVBOX_WORKSPACE_MEMORY:-unset in /etc/devbox/config, so devbox-runner uses the default it carries}"
    # Read back beside the other three, because this is the number the reconcile
    # timer above spends. A cap this run recorded and a host that never received
    # it is the difference between a leak that gets named within the hour and one
    # that is named at whatever default the runner carries.
    echo "    max grant seconds ${DEVBOX_MAX_GRANT_SECONDS:-unset in /etc/devbox/config, so devbox-runner reconcile uses the default it carries}"
    # Read back beside the other four, because these two are the keys that were
    # WRITTEN NOWHERE for a whole release while a deployment set them and a
    # report printed them. The line that proves the file holds them is the line
    # that tells the two states apart, and `devbox-pool status` above prints what
    # the pool then does with them.
    echo "    total tokens ${DEVBOX_TOTAL_TOKENS:-unset in /etc/devbox/config, so devbox-pool falls back to nproc}"
    echo "    max jobs ${DEVBOX_MAX_JOBS:-unset in /etc/devbox/config, so devbox-pool uses the 3 jobs it carries}"
    # Read back beside the other six, because this is the key the
    # connection-slot incident measured: devbox-postgres out of connections
    # against a max_connections of 100. The line below shows what the FILE now says;
    # the live readback further down shows whether Postgres has actually
    # picked it up yet or is still waiting on a restart.
    echo "    postgres max connections ${DEVBOX_PG_MAX_CONNECTIONS:-unset in /etc/devbox/config, so a fresh devbox-postgres would start at the factory default of pgvector/pgvector:pg16, which is 100}"
    # The size the file asks for beside the swap the kernel has, because the two
    # differ on exactly the host whose swap step failed.
    echo "    swap size ${DEVBOX_SWAP_SIZE:-unset in /etc/devbox/config}"
    awk "NR > 1 { s += \$3 } END { print \"    active swap \" s + 0 \" kB\" }" /proc/swaps 2>/dev/null || echo "    active swap unknown: /proc/swaps is not readable"
  else
    echo "    /etc/devbox/config not written yet"
  fi
'
# The timer, in the shape the pool and the runner are reported in: "not
# installed" and "installed but failing" are two different repairs, and a line
# that collapsed them would send an operator to install what is already there.
#
# A FAILED devbox-reconcile.service was not a broken install. It was the
# reconciler's own signal that the last pass found something, and it was reported
# here as a finding with the command that reads it, because a provision that
# printed "failed" over a working reporter teaches an operator to ignore the one
# state this timer exists to produce. The watchdog runs reconcile now, and each
# remaining unit's fourth TIMER_UNITS field says what its red means.
#
# Double quotes here, unlike the three blocks above, because the unit names come
# from this file and have to expand LOCALLY. Nothing in this block has to survive
# to the remote shell unexpanded, so no part of it is escaped.
#
# `systemctl list-timers` rather than `systemctl show -p NextElapseUSecRealtime`.
# This is a MONOTONIC timer, OnBootSec and OnUnitActiveSec, and systemd leaves
# that property empty for one: the line would report a blank where its whole
# purpose is a time. list-timers is what renders a monotonic timer for a human,
# and it prints the last pass beside the next one.
# Once per timer. Both are reported, because a box carrying one of the two is a
# box where the other silently is not running.
for _u in "${TIMER_UNITS[@]}"; do
  IFS='|' read -r _svc _tmr _what _redmeans <<<"$_u"
  "${SSH[@]}" "
  if ! command -v systemctl >/dev/null 2>&1; then
    echo '    no systemd here, so nothing runs $_svc'
  elif [ ! -f '/etc/systemd/system/$_tmr' ]; then
    echo '    $_tmr not installed yet'
  elif ! systemctl is-active --quiet '$_tmr'; then
    echo '    $_tmr installed and NOT active (systemctl status $_tmr)'
  else
    echo '    $_tmr active'
    systemctl list-timers --no-pager --no-legend '$_tmr' | sed 's/^/    /'
    if systemctl is-failed --quiet '$_svc'; then
      echo '    $_svc last exited non-zero, $_redmeans: journalctl -u $_svc'
    fi
  fi
"
done
# The watchdog, in the same shape, and the health line it wrote. A unit that
# runs and a line that says ok are two different facts: the probe reads the
# line, so a running watchdog whose line says down still takes no gate.
"${SSH[@]}" "
  if ! command -v systemctl >/dev/null 2>&1; then
    echo '    no systemd here, so nothing runs $WATCHDOG_SERVICE'
  elif [ ! -f '/etc/systemd/system/$WATCHDOG_SERVICE' ]; then
    echo '    $WATCHDOG_SERVICE not installed yet'
  elif ! systemctl is-active --quiet '$WATCHDOG_SERVICE'; then
    echo '    $WATCHDOG_SERVICE installed and NOT active: journalctl -u $WATCHDOG_SERVICE'
  else
    echo '    $WATCHDOG_SERVICE active'
  fi
"
# Single quotes hold the $(cat) for the remote shell, which owns the file.
# shellcheck disable=SC2016
"${SSH[@]}" 'if [ -r /run/devbox/health ]; then echo "    health line: $(cat /run/devbox/health)"; else echo "    no /run/devbox/health yet, so a client skips this host until the watchdog writes one"; fi'
"${SSH[@]}" 'docker exec devbox-postgres psql -U devbox -tAc "select version()"' | head -1
# The LIVE value, not the recorded one, so an operator never has to take the
# create-vs-ALTER message above on faith. A container that was just created
# reports the new cap here immediately; one that already existed still reports
# its OLD cap here until it is restarted, which is exactly the "pending" state
# the message above named.
"${SSH[@]}" 'docker exec devbox-postgres psql -U devbox -tAc "show max_connections"' | sed 's/^/    live max_connections /'

# The workspace-image line printed above only proves the config file says a
# name. The check that asks the host whether that image exists runs earlier now,
# before the write in the /etc/devbox/config section, so a name that names
# nothing stops the run before it is recorded and before a new runner is
# deployed to read it.
if [ -n "$WATCHDOG_FAILED" ]; then
  echo "provision: FAILED: $WATCHDOG_FAILED" >&2
  exit 1
fi
echo "provision: green"
