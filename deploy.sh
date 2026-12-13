#!/bin/bash
# Deploy one devbox, end to end, from a config file that names one machine.
#
# `devbox server install`
# provisions Docker, the network, Postgres, the token pool and the three server
# executables, and it never provisions the WORKSPACE IMAGE the gate runs inside.
# A freshly installed host therefore failed its first `docker run`, one gate at a
# time, after `provision: green` had already printed. So this builds the image
# FIRST, installs the server SECOND, and only then asks the host whether the
# image it just built carries what the manifest promised.
#
# Idempotent at every step, because this is the ordinary way to UPDATE a devbox
# rather than a one-shot installer: adding a feature is an edit to the config and
# another run of this command.
#
# Every instance value arrives from the config file, which the deployment owns.
# Nothing in this file names a machine, an organisation or a project,
# so a second devbox is a second config file rather than a second copy of any
# logic.
#
# The config holds no secret, and that is why a build argument read out
# of it may travel in a remote argv. Anything secret would have to reach the host
# the way install.sh sends the Postgres password, through a file or through
# stdin, since `ps aux` is readable by every user on that host for as long as a
# command runs.
#
# Exit codes, because a deployer scripts this: 0 done, 1 a step failed on the
# host, 2 a refusal, 3 the host is unreachable, 4 the run needs --yes.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: deploy.sh --config <file> [--dry-run] [--yes]

  --config <file>  the deployment's KEY=value file: which machine, what the
                   image is called there, which features, their pins, how much
                   memory one workspace may use, how many tokens the pool has
                   and how many jobs may hold them, how long a pool grant may
                   be held before the reconciler names it, and how many
                   connections the shared Postgres server accepts at once. It
                   holds no secret.
  --dry-run        print every step and the resolved image, and change nothing
  --yes            carry out a run that CHANGES the image the host uses: it
                   records a different name than /etc/devbox/config holds, or a
                   workspace there was created from the image it replaces.
                   Without it such a run prints the plan and changes nothing.

exit: 0 done, 1 a step failed on the host, 2 a refusal, 3 the host is
      unreachable, 4 the run needs --yes
EOF
}

CONFIG=""
DRY_RUN=0
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --config)   CONFIG="${2:?--config needs a file}"; shift 2 ;;
    --config=*) CONFIG="${1#*=}"; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --yes)      ASSUME_YES=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    -*) echo "deploy.sh: unknown option $1" >&2; usage >&2; exit 2 ;;
    # A positional is refused rather than ignored. server/install.sh takes its
    # host as one, so `deploy.sh <host>` is the natural typo, and a run that
    # ignored it would deploy the machine the config names while the operator
    # reads back the host they typed.
    *) echo "deploy.sh: unexpected argument '$1'; the machine is named by --config <file>" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$CONFIG" ] || { usage >&2; exit 2; }

# This file sits at the repository root, so every payload is addressed from
# beside it. readlink -f resolves a deploy.sh reached through a symlink to the
# checkout that actually holds them, which dirname on its own does not. Same
# resolution server/install.sh does, for the same reason.
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
INSTALL="$ROOT/server/install.sh"
IMAGE_CHECK="$ROOT/server/bin/devbox-image-check"
FEATURES_DIR="$ROOT/server/workspace/features"
BASE_DOCKERFILE="$ROOT/server/workspace/Dockerfile.base"
RENDER="$ROOT/server/workspace/render.sh"
IMAGE_KEY_TOOL="$ROOT/server/workspace/image-key.sh"

# Named one at a time. A checkout missing one of these is a partial clone or a
# half-applied update, and "no such file or directory" three steps into a
# provision is a worse message than this one.
for p in "$INSTALL" "$IMAGE_CHECK" "$RENDER" "$IMAGE_KEY_TOOL" "$BASE_DOCKERFILE" "$FEATURES_DIR"; do
  [ -e "$p" ] || { echo "deploy.sh: this checkout has no $p, so it cannot deploy a devbox" >&2; exit 2; }
done

# One private directory, removed however this file exits. Nothing else is
# written on this laptop, and nothing at all is written under ~.
TMP="$(mktemp -d)" || { echo "deploy.sh: mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

step() { printf '==> %s\n' "$*"; }
say()  { printf '    %s\n' "$*"; }

# ── one rule per value that reaches the remote root shell ────────────────────
#
# Every value below is interpolated into a command another machine runs as ROOT:
# the host into ssh's own argv, the image into `docker build -t`, a feature name
# into the argv of devbox-image-check, a pin into `docker build --build-arg`.
# client/libexec/devbox-verify states the rule this follows: a value out of which
# this script builds a remote argv is checked against the characters it may
# contain, before it leaves this laptop, at one place per value.
#
# One function taking a class rather than five separate case statements, for the
# reason devbox-verify gives for its own guards: they are one policy, and a
# policy that is written out once per value is the shape that let three of four
# values ship unchecked.
require_value() {
  local label="$1" value="$2" origin="$3" class="$4" rule="" bad=0 digits=""
  case "$class" in
    name)
      rule="allowed characters are A-Za-z0-9._-, and it may not be all dots or start with a dash"
      case "$value" in
        ""|-*|*[!A-Za-z0-9._-]*) bad=1 ;;
        # Stripping the dots tests every all-dots value at once. A feature name
        # becomes a path under server/workspace/features, and `..` there reads a
        # fragment from outside the manifest this repository owns.
        *) [ -z "${value//./}" ] && bad=1 ;;
      esac ;;
    image)
      # A Docker reference legitimately carries : / @ and ., so this is
      # server/install.sh's character set rather than the name one above. The two
      # must agree: a name install.sh refuses must not reach a remote shell
      # through this file instead. devbox-image-check carries the same check on
      # the same value for the same reason.
      rule="allowed characters are A-Za-z0-9._:/@-, and it may not start with a dash"
      case "$value" in ""|-*|*[!A-Za-z0-9._:/@-]*) bad=1 ;; esac ;;
    host)
      # An ssh destination is user@host, so @ belongs here and the name class
      # would refuse a perfectly ordinary one. A leading dash is refused for a
      # sharper reason than character hygiene: ssh reads it as an option, and an
      # -oProxyCommand= in a config file would run a command on THIS laptop
      # before any connection is attempted.
      rule="allowed characters are A-Za-z0-9._@-, and it may not start with a dash, which ssh reads as an option"
      case "$value" in ""|-*|*[!A-Za-z0-9._@-]*) bad=1 ;; esac ;;
    build-arg)
      # A Debian version pin is 1:2.3.4-1+deb13u1, so the epoch colon, the plus
      # and the tilde are all part of a correct value. No space, quote, dollar,
      # backquote, semicolon or bracket survives this class, which is the whole
      # job: the value is single-quoted into a remote `docker build` string.
      rule="allowed characters are A-Za-z0-9._:+~/=-, and it may not start with a dash"
      case "$value" in ""|-*|*[!A-Za-z0-9._:+~/=-]*) bad=1 ;; esac ;;
    capacity)
      # The pool's capacity: DEVBOX_TOTAL_TOKENS or DEVBOX_MAX_JOBS. This was the
      # uint class, non-negative and nothing more, which was enough while these
      # two keys were checked and printed and reached no machine. They reach one
      # now: server/install.sh records both in /etc/devbox/config and devbox-pool
      # sources that file, so the same rule has to hold on both sides, which is
      # what the memory class above states for the cap.
      #
      # Zero is refused with the rest. `[ x -ge y ]` on a word prints an error
      # and answers false, so a capacity that is not a number turns the limit OFF
      # rather than failing; a capacity of 0 turns it all the way down instead,
      # granting nothing to any job on a box that is idle. Neither is a value an
      # operator means. Stripping the zeros tests 0, 00 and 0000 at once, the way
      # the name class strips dots.
      rule="it must be a whole number, at least 1"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        *) [ -z "${value//0/}" ] && bad=1 ;;
      esac ;;
    memory)
      # `docker run --memory` takes a byte count with an optional k, m or g
      # suffix, and devbox-runner interpolates this value into that command on
      # the host. server/install.sh checks the same value with the same rule, and
      # the two must agree: a cap install.sh refuses must not reach a remote root
      # shell through this file instead, which is the rule the image class above
      # already states for the image name.
      #
      # One trailing unit letter is stripped and the rest must be digits, which
      # is ^[0-9]+[kKmMgG]?$ written as a case.
      rule="allowed is a byte count with an optional k, m or g suffix, like 16g"
      digits="${value%[kKmMgG]}"
      case "$digits" in ""|*[!0-9]*) bad=1 ;; esac ;;
    seconds)
      # The grant lifetime cap `devbox-runner reconcile` measures a grant
      # against. server/install.sh checks the same value with the same rule, and
      # the two must agree, which is the reason the memory class above states.
      #
      # Not a plain count, because non-negative is not enough here. A cap of 0
      # makes EVERY live grant older than the cap, so the report names every gate
      # on the box, and `reconcile --reclaim` run against that report takes the
      # tokens of gates that are running normally: the over-subscription the pool
      # exists to prevent, written as one typo in a config file. Stripping the
      # zeros tests 0, 00 and 0000 at once, the way the name class strips dots.
      rule="it must be a whole number of seconds, at least 1, like 3600"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        *) [ -z "${value//0/}" ] && bad=1 ;;
      esac ;;
    hours)
      # The age floor `devbox-runner gc-volumes` measures an orphan against.
      # server/install.sh checks the same value with the same rule, and the two
      # must agree, which is the reason the memory class above states.
      #
      # This class was NAMED at its call site and defined nowhere. MEASURED:
      # with no branch to match, `bad` stayed 0 and this check
      # accepted every DEVBOX_VOLUME_GC_MIN_AGE_HOURS there is, 0 and abc
      # included. Both were refused 15 ssh calls later by server/install.sh, so
      # the deploy still failed and nothing bad reached the host. What was lost
      # is the property this function exists for: a value is refused BEFORE this
      # laptop opens a connection, at one place per value.
      #
      # A LEADING ZERO is refused on the connections class's rule, because bash
      # reads 048 as an invalid octal number and gc-volumes compares this value
      # arithmetically. Zero is refused with it: a floor of 0 hours removes an
      # orphan the instant it is created, racing the `docker run` that is still
      # creating its container.
      rule="write whole hours, at least 1, with no leading zero, as in 24"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        0*) bad=1 ;;
      esac ;;
    connections)
      # The shared Postgres server's max_connections. server/install.sh checks
      # the same value with the same rule, and the two must agree, which is the
      # reason the memory class above states. This value is interpolated into a
      # `docker run -c max_connections=` flag and an `ALTER SYSTEM SET
      # max_connections =` statement that runs as root on another machine.
      #
      # A LEADING ZERO is refused here, unlike the capacity and seconds classes
      # above: this is _require_positive_int's own rule in server/bin/devbox-pool,
      # because bash arithmetic reads 0300 as octal 192. install.sh interpolates
      # this value straight into a remote shell command rather than comparing it
      # with `[ -ge ]`, so the silent-turns-off failure the capacity class guards
      # against is not the one this class exists for; a silently SMALLER cap that
      # still passes every check is, and only a regex anchored on a nonzero
      # leading digit catches that.
      rule="write a positive integer with no leading zero, as in 300"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        0*) bad=1 ;;
      esac ;;
    percent)
      # A percentage of the devbox root filesystem: DEVBOX_RESCUE_TRIGGER_PCT or
      # DEVBOX_RESCUE_TARGET_PCT. server/install.sh checks both with the same
      # rule in require_rescue_pct, and the two must agree, which is the reason
      # the image class above states.
      #
      # A leading zero is refused on the connections class's rule, because
      # gc-rescue compares this value arithmetically against what df reports.
      # ONE digit is refused as a typo guard rather than as arithmetic: a target
      # of 8 asks the collector to evict until the root filesystem is 8% full,
      # which is every live workspace on the box, and 8 is what 80 looks like
      # with a dropped key. The trigger's own 50-to-99 range and the rule that
      # the target sits below it are checked where the pair is read, because
      # neither number alone can break either rule.
      rule="write whole percent, 10 to 99, with no leading zero, as in 92"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        0*) bad=1 ;;
        *) [ "${#value}" -eq 2 ] || bad=1 ;;
      esac ;;
    workspaces)
      # How many most-recently-used workspaces `devbox-runner gc-rescue` may
      # never evict. server/install.sh checks the same value with the same rule
      # in resolve_rescue_keep_recent, and the two must agree, which is the
      # reason the image class above states.
      #
      # This key took the capacity class first, and capacity accepts a leading
      # zero: it strips every 0 and refuses only what is left empty, so 010
      # passes it. MEASURED: a config holding
      # DEVBOX_RESCUE_KEEP_RECENT=010 was accepted here, printed as "the 010
      # most recently used workspaces are never evicted", and refused by
      # server/install.sh 18 ssh calls later. That is the hours class's own
      # incident, four lines further down the same file.
      #
      # The leading zero is not only a spelling. devbox-runner subtracts this
      # value inside $(( )), where bash reads 010 as octal 8, so an operator who
      # wrote ten and reached a host that accepted it would keep eight and pay
      # two more evictions, each a full re-sync for its owner.
      rule="write a whole number of workspaces, at least 1, with no leading zero, as in 10"
      case "$value" in
        ""|*[!0-9]*) bad=1 ;;
        0*) bad=1 ;;
      esac ;;
    # The classes of the host keys of the late-binding queue. server/install.sh
    # checks the same keys with the same rules in require_host_key, and the two
    # must agree, which is the reason the workspaces class above records. The
    # last two call memory_kb, so their keys are checked below its definition,
    # still before the first ssh.
    positive)
      # devbox-pool reads these in $(( )), where bash reads 0900 as an invalid
      # octal number, and a cpu.max of 0 cores is a value the kernel refuses.
      rule="write a whole number, at least 1, with no leading zero, of six digits at most"
      [[ "$value" =~ ^[1-9][0-9]{0,5}$ ]] || bad=1 ;;
    cores)
      # devbox-pool and devbox-runner refuse more than four digits, and the pool
      # refuses on every command, so a value recorded past them stops every gate.
      rule="write a whole number of cores, 1 to 9999, with no leading zero"
      [[ "$value" =~ ^[1-9][0-9]{0,3}$ ]] || bad=1 ;;
    switch)
      rule="write 0 or 1"
      [[ "$value" =~ ^[01]$ ]] || bad=1 ;;
    # The admission rule, its idle CPU share and its pressure limits
    # (prep-throughput spec, section 4). devbox-pool refuses any other value on
    # every command, so a value recorded past it would stop every gate on the
    # host.
    admission)
      rule="write pressure or tokens"
      [[ "$value" =~ ^(pressure|tokens)$ ]] || bad=1 ;;
    share)
      rule="write whole percent, 1 to 100, with no leading zero, as in 25"
      [[ "$value" =~ ^([1-9][0-9]?|100)$ ]] || bad=1 ;;
    # The busy wait of the gate-overload spec, D6, where 0 turns it off. The
    # seconds class above refuses 0, so it is a class of its own.
    delay)
      rule="write a whole number of seconds with no leading zero, of six digits at most, or 0 for no busy wait, as in 60"
      [[ "$value" =~ ^(0|[1-9][0-9]{0,5})$ ]] || bad=1 ;;
    size)
      rule="write a byte count above 0 with an optional k, m or g suffix, up to 1024g, like 14g"
      { [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]] && memory_kb "$value" >/dev/null; } || bad=1 ;;
    swap)
      # 0 is the operator's "no swap", and every other value is a size.
      rule="write 0 for no swap, or a byte count with an optional k, m or g suffix, up to 1024g, like 16g"
      if ! [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]]; then
        bad=1
      elif [ -n "${value//[0kKmMgG]/}" ] && ! memory_kb "$value" >/dev/null; then
        bad=1
      fi ;;
    *)
      # An unknown class is a bug in THIS file, not a bad value in the config,
      # and it ends the run rather than being passed over. MEASURED:
      # the class `hours` was named at the
      # DEVBOX_VOLUME_GC_MIN_AGE_HOURS call site and defined nowhere. Nothing
      # matched, `bad` stayed 0, and that guard accepted every value for as long
      # as it shipped. A guard a typo turns off with nothing said is the silent
      # green this repository exists to prevent, and this branch is what makes
      # the next misspelled class name loud instead.
      echo "deploy.sh: no value class '$class' for $label; that is a bug in deploy.sh, not a bad value in $origin" >&2
      exit 2 ;;
  esac
  [ "$bad" -eq 0 ] && return 0
  echo "deploy.sh: refusing $label '$value' from $origin: $rule" >&2
  exit 2
}

# ── 1. the config ────────────────────────────────────────────────────────────
[ -r "$CONFIG" ] || { echo "deploy.sh: cannot read config file '$CONFIG'" >&2; exit 2; }
CONFIG="$(readlink -f "$CONFIG")"

# Sourced in a SUBSHELL, with only DEVBOX_ keys coming back. The file is
# plain KEY=value shell that an operator wrote, and sourcing it into THIS shell
# would let a stray line set ROOT, INSTALL, TMP, DRY_RUN or ASSUME_YES: a config
# that switched off the --yes guard by accident is not a config anybody would
# suspect. devbox-image-check reads /etc/devbox/config in a subshell for the same
# reason, after that file was found to clobber the arguments its caller typed.
#
# This is a guard against a stray line, not a sandbox. The file is shell and it
# gets to be shell; whoever runs deploy.sh already owns this laptop's shell.
#
# The pairs land in a file rather than a variable because a command substitution
# deletes NUL bytes, and NUL is the one separator a value cannot contain.
#
# Sourced ONCE, and every value this run uses comes out of that one read. A
# second pass over the file used to read the build arguments back, so a config
# holding a side effect, a log line or a lock, performed it twice per deploy.
#
# Every DEVBOX_ name is UNSET FIRST, so a value can only come from the config
# file. An exported DEVBOX_DOCKER_VERSION in the deploying operator's own shell
# otherwise filled a pin the config never set, and one config then produced two
# different images on two laptops. The unset is inside the subshell, so
# server/install.sh still reads DEVBOX_ROTATE_PG_PASSWORD from this environment.
(
  set -euo pipefail
  while IFS= read -r _n; do unset -v "$_n" || true; done < <(compgen -v DEVBOX_ || true)
  # shellcheck source=/dev/null
  . "$CONFIG" >/dev/null
  printf 'DEVBOX_DEPLOY_HOST=%s\0'      "${DEVBOX_DEPLOY_HOST:-}"
  printf 'DEVBOX_WORKSPACE_IMAGE=%s\0'  "${DEVBOX_WORKSPACE_IMAGE:-}"
  printf 'DEVBOX_FEATURES=%s\0'         "${DEVBOX_FEATURES:-}"
  printf 'DEVBOX_EXTRA_DOCKERFILE=%s\0' "${DEVBOX_EXTRA_DOCKERFILE:-}"
  printf 'DEVBOX_TOTAL_TOKENS=%s\0'     "${DEVBOX_TOTAL_TOKENS:-}"
  printf 'DEVBOX_MAX_JOBS=%s\0'         "${DEVBOX_MAX_JOBS:-}"
  printf 'DEVBOX_WORKSPACE_MEMORY=%s\0' "${DEVBOX_WORKSPACE_MEMORY:-}"
  printf 'DEVBOX_MAX_GRANT_SECONDS=%s\0' "${DEVBOX_MAX_GRANT_SECONDS:-}"
  printf 'DEVBOX_PG_MAX_CONNECTIONS=%s\0' "${DEVBOX_PG_MAX_CONNECTIONS:-}"
  printf 'DEVBOX_VOLUME_GC_MIN_AGE_HOURS=%s\0' "${DEVBOX_VOLUME_GC_MIN_AGE_HOURS:-}"
  printf 'DEVBOX_RESCUE_TRIGGER_PCT=%s\0' "${DEVBOX_RESCUE_TRIGGER_PCT:-}"
  printf 'DEVBOX_RESCUE_TARGET_PCT=%s\0' "${DEVBOX_RESCUE_TARGET_PCT:-}"
  printf 'DEVBOX_RESCUE_KEEP_RECENT=%s\0' "${DEVBOX_RESCUE_KEEP_RECENT:-}"
  printf 'DEVBOX_FIREWALL=%s\0' "${DEVBOX_FIREWALL:-}"
  printf 'DEVBOX_HOLD_PREP_SECONDS=%s\0' "${DEVBOX_HOLD_PREP_SECONDS:-}"
  printf 'DEVBOX_IDLE_CPUS=%s\0' "${DEVBOX_IDLE_CPUS:-}"
  printf 'DEVBOX_CPU_LIMIT=%s\0' "${DEVBOX_CPU_LIMIT:-}"
  printf 'DEVBOX_MEMORY_HEADROOM=%s\0' "${DEVBOX_MEMORY_HEADROOM:-}"
  printf 'DEVBOX_WORKSPACE_MEMORY_HIGH=%s\0' "${DEVBOX_WORKSPACE_MEMORY_HIGH:-}"
  printf 'DEVBOX_HEALTH_SWAP_MAX_PCT=%s\0' "${DEVBOX_HEALTH_SWAP_MAX_PCT:-}"
  printf 'DEVBOX_HEALTH_DISK_MAX_PCT=%s\0' "${DEVBOX_HEALTH_DISK_MAX_PCT:-}"
  printf 'DEVBOX_SWAP_SIZE=%s\0' "${DEVBOX_SWAP_SIZE:-}"
  printf 'DEVBOX_ADMISSION=%s\0' "${DEVBOX_ADMISSION:-}"
  printf 'DEVBOX_ADMIT_SETTLE=%s\0' "${DEVBOX_ADMIT_SETTLE:-}"
  printf 'DEVBOX_ADMIT_BUSY_DELAY=%s\0' "${DEVBOX_ADMIT_BUSY_DELAY:-}"
  printf 'DEVBOX_ADMIT_CPU_IDLE=%s\0' "${DEVBOX_ADMIT_CPU_IDLE:-}"
  printf 'DEVBOX_ADMIT_MEMORY_PRESSURE=%s\0' "${DEVBOX_ADMIT_MEMORY_PRESSURE:-}"
  printf 'DEVBOX_ADMIT_IO_PRESSURE=%s\0' "${DEVBOX_ADMIT_IO_PRESSURE:-}"
  # Every other DEVBOX_ key the config sets, because a build argument's value is
  # the key that carries the argument's own name, and which names those are is
  # known only after the chosen fragments have been read.
  while IFS= read -r _n; do
    case "$_n" in
      DEVBOX_DEPLOY_HOST|DEVBOX_WORKSPACE_IMAGE|DEVBOX_FEATURES|DEVBOX_EXTRA_DOCKERFILE|DEVBOX_TOTAL_TOKENS|DEVBOX_MAX_JOBS|DEVBOX_WORKSPACE_MEMORY|DEVBOX_MAX_GRANT_SECONDS|DEVBOX_PG_MAX_CONNECTIONS|DEVBOX_VOLUME_GC_MIN_AGE_HOURS|DEVBOX_RESCUE_TRIGGER_PCT|DEVBOX_RESCUE_TARGET_PCT|DEVBOX_RESCUE_KEEP_RECENT|DEVBOX_FIREWALL|DEVBOX_HOLD_PREP_SECONDS|DEVBOX_IDLE_CPUS|DEVBOX_CPU_LIMIT|DEVBOX_MEMORY_HEADROOM|DEVBOX_WORKSPACE_MEMORY_HIGH|DEVBOX_HEALTH_SWAP_MAX_PCT|DEVBOX_HEALTH_DISK_MAX_PCT|DEVBOX_SWAP_SIZE|DEVBOX_ADMISSION|DEVBOX_ADMIT_SETTLE|DEVBOX_ADMIT_BUSY_DELAY|DEVBOX_ADMIT_CPU_IDLE|DEVBOX_ADMIT_MEMORY_PRESSURE|DEVBOX_ADMIT_IO_PRESSURE) continue ;;
    esac
    printf '%s=%s\0' "$_n" "${!_n}"
  done < <(compgen -v DEVBOX_ || true)
) >"$TMP/config.kv" \
  || { echo "deploy.sh: reading $CONFIG failed; it is plain KEY=value shell and must not exit non-zero" >&2; exit 2; }

# A variable name cannot hold =, so the first one separates the pair.
declare -A CONFIG_VALUE=()
while IFS= read -r -d '' entry; do
  CONFIG_VALUE["${entry%%=*}"]="${entry#*=}"
done <"$TMP/config.kv"
HOST="${CONFIG_VALUE[DEVBOX_DEPLOY_HOST]-}"
CONFIG_IMAGE="${CONFIG_VALUE[DEVBOX_WORKSPACE_IMAGE]-}"
FEATURES_RAW="${CONFIG_VALUE[DEVBOX_FEATURES]-}"
EXTRA_DOCKERFILE="${CONFIG_VALUE[DEVBOX_EXTRA_DOCKERFILE]-}"
TOTAL_TOKENS="${CONFIG_VALUE[DEVBOX_TOTAL_TOKENS]-}"
MAX_JOBS="${CONFIG_VALUE[DEVBOX_MAX_JOBS]-}"
WORKSPACE_MEMORY="${CONFIG_VALUE[DEVBOX_WORKSPACE_MEMORY]-}"
MAX_GRANT_SECONDS="${CONFIG_VALUE[DEVBOX_MAX_GRANT_SECONDS]-}"
PG_MAX_CONNECTIONS="${CONFIG_VALUE[DEVBOX_PG_MAX_CONNECTIONS]-}"
VOLUME_GC_MIN_AGE_HOURS="${CONFIG_VALUE[DEVBOX_VOLUME_GC_MIN_AGE_HOURS]-}"
RESCUE_TRIGGER_PCT="${CONFIG_VALUE[DEVBOX_RESCUE_TRIGGER_PCT]-}"
RESCUE_TARGET_PCT="${CONFIG_VALUE[DEVBOX_RESCUE_TARGET_PCT]-}"
RESCUE_KEEP_RECENT="${CONFIG_VALUE[DEVBOX_RESCUE_KEEP_RECENT]-}"
FIREWALL="${CONFIG_VALUE[DEVBOX_FIREWALL]-}"

# ── 2. every value that will reach the remote shell ──────────────────────────
[ -n "$HOST" ] || {
  echo "deploy.sh: $CONFIG sets no DEVBOX_DEPLOY_HOST; it is an ssh destination and nothing more" >&2
  exit 2
}
require_value "DEVBOX_DEPLOY_HOST" "$HOST" "$CONFIG" host
[ -z "$CONFIG_IMAGE" ] || require_value "DEVBOX_WORKSPACE_IMAGE" "$CONFIG_IMAGE" "$CONFIG" image
# The pool's capacity, on the rule every other instance value follows: an unset
# key means the deployment does not say, so nothing is passed and the host keeps
# what it records. No default is invented here, because devbox-pool carries the
# one fallback, nproc tokens and 3 jobs, and a second copy of it in this file is
# an instance value that belongs in the deployment config, not in the source.
[ -z "$TOTAL_TOKENS" ] || require_value "DEVBOX_TOTAL_TOKENS" "$TOTAL_TOKENS" "$CONFIG" capacity
[ -z "$MAX_JOBS" ]     || require_value "DEVBOX_MAX_JOBS" "$MAX_JOBS" "$CONFIG" capacity
# An unset cap means the deployment does not say, so nothing is passed and the
# host keeps whatever it records. No default is invented here: devbox-runner
# carries the one default, and a second copy of it in this file is exactly the
# instance value that belongs in the deployment config, not in the source.
[ -z "$WORKSPACE_MEMORY" ] || require_value "DEVBOX_WORKSPACE_MEMORY" "$WORKSPACE_MEMORY" "$CONFIG" memory
# The same rule for the grant cap: an unset key means the deployment does not
# say, so nothing is passed and the host keeps whatever it records. devbox-runner
# carries the one default for this key too.
[ -z "$MAX_GRANT_SECONDS" ] || require_value "DEVBOX_MAX_GRANT_SECONDS" "$MAX_GRANT_SECONDS" "$CONFIG" seconds
# The seventh key does NOT follow "an unset key means nothing is passed": unlike
# the six above it, install.sh is the only program that ever applies this value,
# and pgvector/pgvector:pg16's own factory default is 100, the exact ceiling that
# failed parallel suites on a shared host. So an unset key here still passes nothing to install.sh,
# but install.sh's own resolver records the 300 default rather than leaving the
# host on Postgres's factory number, and this check still runs first: the value
# crosses two machines to become an argument of a `docker run` and an
# `ALTER SYSTEM SET` that both run as root, so it is refused here before the
# first ssh, the way the memory class above states for the memory cap.
[ -z "$PG_MAX_CONNECTIONS" ] || require_value "DEVBOX_PG_MAX_CONNECTIONS" "$PG_MAX_CONNECTIONS" "$CONFIG" connections
# The eighth key on that same rule. It reaches a root shell on the host through
# /etc/devbox/config and is then read by a SCHEDULE that removes data, so a value
# this file would not accept must not arrive there by another road.
[ -z "$VOLUME_GC_MIN_AGE_HOURS" ] || require_value "DEVBOX_VOLUME_GC_MIN_AGE_HOURS" "$VOLUME_GC_MIN_AGE_HOURS" "$CONFIG" hours
# The ninth, tenth and eleventh keys, on that same rule and for a sharper reason
# than the eighth: the schedule these three settle removes LIVE workspaces rather
# than orphans. Each reaches a root shell on the host through /etc/devbox/config,
# so a value this file would not accept must not arrive there by another road.
[ -z "$RESCUE_TRIGGER_PCT" ] || require_value "DEVBOX_RESCUE_TRIGGER_PCT" "$RESCUE_TRIGGER_PCT" "$CONFIG" percent
[ -z "$RESCUE_TARGET_PCT" ]  || require_value "DEVBOX_RESCUE_TARGET_PCT" "$RESCUE_TARGET_PCT" "$CONFIG" percent
# The keep-recent floor takes a class of its own rather than the capacity class
# it reads like. A 0 recorded here would turn the one rail that holds whatever
# the pressure into no rail at all, and capacity does refuse 0. It accepts 010,
# because it strips every 0 and asks only whether anything is left, and
# server/install.sh refuses that value: the workspaces class is where those two
# are made to agree, and its own comment records what the disagreement cost.
[ -z "$RESCUE_KEEP_RECENT" ] || require_value "DEVBOX_RESCUE_KEEP_RECENT" "$RESCUE_KEEP_RECENT" "$CONFIG" workspaces
# The firewall key belongs to infra/deploy, which runs infra/bootstrap.sh with it
# before it runs this file. It is named here, checked and printed in the plan,
# because this file passes every OTHER DEVBOX_ key it does not know to the image
# build as a possible pin, and drops it when no fragment asks for it. A key that
# a deployer reads as "this host is firewalled" must not vanish that way when
# the config reaches deploy.sh on its own.
case "$FIREWALL" in
  ""|0|1) ;;
  *) echo "deploy.sh: refusing DEVBOX_FIREWALL '$FIREWALL' from $CONFIG: it is 0 or 1" >&2; exit 2 ;;
esac
# The window itself, which neither number alone can break. server/install.sh
# refuses the same pair with the same rule in require_rescue_window, once it has
# settled both halves, and the two must agree, which is the reason the image
# class above states.
#
# A config that names ONE of the pair is refused here even though install.sh
# would complete it from what the host already records. This file is the
# deployment's own statement, and half a window in it leaves the other half to
# whatever a previous provision left on that machine: a trigger of 60 beside an
# inherited target of 80 is a collector that is already past its target the
# moment it starts, and it then evicts every live workspace whose lock is free
# down to DEVBOX_RESCUE_KEEP_RECENT. Each of those costs its owner one re-sync,
# MEASURED at up to about twice an ordinary gate.
if [ -n "$RESCUE_TRIGGER_PCT" ] || [ -n "$RESCUE_TARGET_PCT" ]; then
  if [ -z "$RESCUE_TRIGGER_PCT" ] || [ -z "$RESCUE_TARGET_PCT" ]; then
    echo "deploy.sh: $CONFIG sets half a rescue window: DEVBOX_RESCUE_TRIGGER_PCT is ${RESCUE_TRIGGER_PCT:-unset} and DEVBOX_RESCUE_TARGET_PCT is ${RESCUE_TARGET_PCT:-unset}" >&2
    echo "deploy.sh: set both, or neither, and devbox-runner gc-rescue uses the 92 and 80 it carries" >&2
    exit 2
  fi
  # Arithmetic only after the percent class above, which is what makes these two
  # digits rather than a word that turns the test into an error and a false. The
  # range is server/install.sh's own: under 50 the collector evicts live
  # workspaces off a half-empty disk, and over 99 it never starts at all, because
  # df reports 100% only once the box is already dead.
  if [ "$RESCUE_TRIGGER_PCT" -lt 50 ] || [ "$RESCUE_TRIGGER_PCT" -gt 99 ]; then
    echo "deploy.sh: refusing DEVBOX_RESCUE_TRIGGER_PCT '$RESCUE_TRIGGER_PCT' from $CONFIG: it must be 50 to 99, as in 92" >&2
    exit 2
  fi
  if [ "$RESCUE_TARGET_PCT" -ge "$RESCUE_TRIGGER_PCT" ]; then
    echo "deploy.sh: refusing DEVBOX_RESCUE_TARGET_PCT '$RESCUE_TARGET_PCT' from $CONFIG: it must be BELOW DEVBOX_RESCUE_TRIGGER_PCT '$RESCUE_TRIGGER_PCT', or the collector is at its target the moment it starts and evicts until only the keep-recent workspaces are left" >&2
    exit 2
  fi
fi

# The names this checkout ships, so a refusal can say what the operator meant. A
# glob rather than `ls`, so a name holding a space stays one name.
available_features() {
  local p n out=""
  for p in "$FEATURES_DIR"/*.Dockerfile; do
    [ -e "$p" ] || continue
    n="$(basename "$p" .Dockerfile)"
    out="${out:+$out }$n"
  done
  printf '%s' "$out"
}

FEATURES=()
# read stops at the first NEWLINE. A DEVBOX_FEATURES written one name per line,
# which is how a list with a comment per entry is written, therefore kept its
# first name and dropped every other one: the image was built without those
# features and the deploy reported success over it. -d '' reads the whole value
# instead, and the default IFS splits it on every space, tab and newline in it.
# The read returns non-zero at end of input, which is not a failure here.
[ -z "$FEATURES_RAW" ] || read -ra FEATURES -d '' <<<"$FEATURES_RAW" || true
# The same list on ONE line, for every place that prints it or hands it to
# another program. The raw value keeps the newlines an operator wrote, and those
# reached devbox-image-check's DEVBOX_FEATURES and the operator's screen.
FEATURES_LIST=""
[ "${#FEATURES[@]}" -eq 0 ] || FEATURES_LIST="${FEATURES[*]}"
seen=""
for f in ${FEATURES[@]+"${FEATURES[@]}"}; do
  require_value "a DEVBOX_FEATURES name" "$f" "$CONFIG" name
  # A name given twice renders its fragment twice. A fragment is not required to
  # be idempotent, so this is refused rather than quietly deduplicated: a
  # duplicate is a typo in a list an operator maintains by hand.
  case " $seen " in
    *" $f "*)
      echo "deploy.sh: DEVBOX_FEATURES in $CONFIG names $f twice; each feature is applied once, in the order given" >&2
      exit 2 ;;
  esac
  seen="${seen:+$seen }$f"
  [ -f "$FEATURES_DIR/$f.Dockerfile" ] || {
    echo "deploy.sh: unknown feature '$f' in $CONFIG: $FEATURES_DIR holds no $f.Dockerfile" >&2
    echo "deploy.sh: this checkout carries: $(available_features)" >&2
    exit 2
  }
done

# The escape hatch: a deployment that needs something no feature covers
# points at a fragment in its OWN repository, and that fragment is appended last.
# Read here rather than at render time, because a path an operator mistyped must
# not be discovered after the build has started.
if [ -n "$EXTRA_DOCKERFILE" ]; then
  [ -r "$EXTRA_DOCKERFILE" ] || {
    echo "deploy.sh: cannot read DEVBOX_EXTRA_DOCKERFILE '$EXTRA_DOCKERFILE' from $CONFIG" >&2
    exit 2
  }
fi

# ── the build arguments, derived from the fragments themselves ───────────────
#
# `ARG DEVBOX_DOCKER_VERSION` with no default is a pin the fragment REQUIRES, and
# the config key that fills it is that same name. server/workspace/README.md
# states the rule the manifest follows: one name in three places, the fragment's
# ARG, the deployment's config key and the probe that reads it back, so no table
# maps a feature to its argument. Reading the fragment is what keeps this file
# out of that table too, and a feature added tomorrow needs no line here.
# `ARG NAME=default` carries its own default and stays optional, though the
# config may still override it.
#
# The refusal below is the one the image's own guard cannot give in time. An
# unset build argument expands to an empty string, which turns an install into
# `docker.io=*`: a pin that can silently stop pinning is worse than no pin. The
# fragment refuses that too, minutes into a build on the host; this refuses it
# before the first ssh.
ARG_NAME=()
ARG_ORIGIN=()
ARG_REQUIRED=()
ARG_VALUE=()
collect_args() {
  local file="$1" origin="$2" decl name required
  while read -r decl; do
    name="${decl%%=*}"
    case " ${ARG_NAME[*]-} " in *" $name "*) continue ;; esac
    case "$decl" in
      *=*) required=0 ;;
      *)   required=1 ;;
    esac
    # ${!key} below needs a name a shell can hold. A fragment whose ARG is not
    # one would otherwise die on an obscure bad substitution instead.
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      echo "deploy.sh: $file declares ARG '$name', which is not a shell name, so no config key can carry its value" >&2
      exit 2
    }
    # A defaultless ARG that is not DEVBOX_-named cannot be filled from a
    # deployment config at all, because the config key IS the argument's name.
    # Refused here, by name, rather than left to fail as an empty string inside
    # the build: that is the same silent empty pin this whole section is about.
    if [ "$required" = 1 ] && [ "${name#DEVBOX_}" = "$name" ]; then
      echo "deploy.sh: $file declares ARG $name with no default, and only a DEVBOX_-prefixed name can be filled from $CONFIG" >&2
      echo "deploy.sh: server/workspace/README.md names such an argument DEVBOX_<FEATURE>_VERSION, or the fragment gives it a default" >&2
      exit 2
    fi
    case "$name" in
      DEVBOX_DEPLOY_HOST|DEVBOX_WORKSPACE_IMAGE|DEVBOX_FEATURES|DEVBOX_EXTRA_DOCKERFILE|DEVBOX_TOTAL_TOKENS|DEVBOX_MAX_JOBS|DEVBOX_WORKSPACE_MEMORY|DEVBOX_MAX_GRANT_SECONDS|DEVBOX_PG_MAX_CONNECTIONS|DEVBOX_VOLUME_GC_MIN_AGE_HOURS|DEVBOX_RESCUE_TRIGGER_PCT|DEVBOX_RESCUE_TARGET_PCT|DEVBOX_RESCUE_KEEP_RECENT|DEVBOX_FIREWALL|DEVBOX_HOLD_PREP_SECONDS|DEVBOX_IDLE_CPUS|DEVBOX_CPU_LIMIT|DEVBOX_MEMORY_HEADROOM|DEVBOX_WORKSPACE_MEMORY_HIGH|DEVBOX_HEALTH_SWAP_MAX_PCT|DEVBOX_HEALTH_DISK_MAX_PCT|DEVBOX_SWAP_SIZE|DEVBOX_ADMISSION|DEVBOX_ADMIT_SETTLE|DEVBOX_ADMIT_BUSY_DELAY|DEVBOX_ADMIT_CPU_IDLE|DEVBOX_ADMIT_MEMORY_PRESSURE|DEVBOX_ADMIT_IO_PRESSURE)
        # Left alone, this argument would silently take the value of a key that
        # means something else entirely, and the build would be handed the
        # feature list as a version string.
        echo "deploy.sh: $file declares ARG $name, which is already a deployment key in $CONFIG" >&2
        exit 2 ;;
    esac
    ARG_NAME+=("$name")
    ARG_ORIGIN+=("$origin")
    ARG_REQUIRED+=("$required")
    # toupper, because Docker accepts `arg` as readily as `ARG`, and a fragment
    # spelled that way would otherwise have its pin dropped rather than refused.
  done < <(awk 'toupper($1) == "ARG" { print $2 }' "$file")
}
collect_args "$BASE_DOCKERFILE" "the base"
for f in ${FEATURES[@]+"${FEATURES[@]}"}; do
  collect_args "$FEATURES_DIR/$f.Dockerfile" "$f"
done
[ -z "$EXTRA_DOCKERFILE" ] || collect_args "$EXTRA_DOCKERFILE" "DEVBOX_EXTRA_DOCKERFILE"

# Each argument takes the value of the key of the same name, out of the ONE read
# of the config above, and nothing else fills it. A pin an operator keeps for a
# feature this deployment does not select is therefore ignored, rather than sent
# to a build that has no ARG to receive it. Only DEVBOX_ keys come back from that
# read, so an ARG named anything else keeps the default its fragment gives it,
# which is the rule the refusal in collect_args already states for a defaultless
# one.
if [ "${#ARG_NAME[@]}" -gt 0 ]; then
  for i in "${!ARG_NAME[@]}"; do
    ARG_VALUE+=("${CONFIG_VALUE[${ARG_NAME[$i]}]-}")
  done
  for i in "${!ARG_NAME[@]}"; do
    if [ -z "${ARG_VALUE[$i]}" ]; then
      [ "${ARG_REQUIRED[$i]}" = 1 ] || continue
      echo "deploy.sh: feature ${ARG_ORIGIN[$i]} requires the build argument ${ARG_NAME[$i]}, and $CONFIG sets no ${ARG_NAME[$i]}" >&2
      echo "deploy.sh: an empty build argument installs whatever the distribution ships that day, silently, so it is refused rather than passed" >&2
      echo "deploy.sh: a build argument is filled from $CONFIG and from nothing else; an exported ${ARG_NAME[$i]} in this shell is not read, so one config builds one image on every laptop" >&2
      exit 2
    fi
    require_value "build argument ${ARG_NAME[$i]}" "${ARG_VALUE[$i]}" "$CONFIG" build-arg
  done
fi

# One string, built once, used by the build line and by the dry run's report of
# it. Single quotes are what make it safe, and they are safe because every value
# in it passed require_value above: no space, quote or shell metacharacter can be
# in either half of a NAME=VALUE here. server/install.sh quotes the image name
# into a remote command the same way, for the same reason.
#
# server/workspace/image-key.sh builds the string, because the image key below
# hashes it, and the release export computes that key for the release image: a
# second copy of the format here would give a key no host's label matches.
build_arg_pairs() {
  local i
  [ "${#ARG_NAME[@]}" -gt 0 ] || return 0
  for i in "${!ARG_NAME[@]}"; do
    printf '%s=%s\n' "${ARG_NAME[$i]}" "${ARG_VALUE[$i]}"
  done
}
BUILD_ARG_STR="$(build_arg_pairs | bash "$IMAGE_KEY_TOOL" build-args)" \
  || { echo "deploy.sh: server/workspace/image-key.sh refused the build arguments (its message is above)" >&2; exit 2; }

# The pool's two capacity settings, read, checked, PASSED to server/install.sh
# and recorded on the host. They were read, checked, printed and applied NOWHERE
# for a whole release: devbox-pool took its capacity from its own environment,
# nothing on the host exported either name, and the pool ran at nproc tokens and
# 3 jobs whatever a deployment said. MEASURED, that cost a job: every token
# held by two gates, a third blocked, while the box ran at a fraction of its
# cores and most of its RAM was free. The limit was the
# reservation and not the machine, and the key that would have raised it had no
# reader.
#
# So the report says what the keys now DO, in the run's own output. A key that is
# checked and printed back reads as a key that took effect, which is what made
# the old note necessary; the sentence is worth keeping now that it is true.
#
# An unset key is a third state and never a default: nothing is passed, the host
# keeps the value it records, and devbox-pool falls back to nproc and 3 only when
# /etc/devbox/config names neither.
pool_note() {
  [ -n "$TOTAL_TOKENS$MAX_JOBS" ] || return 0
  say "pool capacity in this config: DEVBOX_TOTAL_TOKENS=${TOTAL_TOKENS:-unset} DEVBOX_MAX_JOBS=${MAX_JOBS:-unset}"
  say "server/install.sh records both in /etc/devbox/config on $HOST, and devbox-pool sources that file, so this pair is what the pool grants"
  if [ -z "$TOTAL_TOKENS" ] || [ -z "$MAX_JOBS" ]; then
    say "the unset one is passed to nothing: $HOST keeps what it records, and devbox-pool falls back to nproc tokens or 3 jobs when it records none"
  fi
}

# The reconciler this deploy leaves running on the machine, named in the run's
# own output. server/install.sh deploys the units and enables the timer; this
# command says so because an operator standing a box up has no other way to learn
# that something now runs there every quarter hour, and because the command that
# reads its report is the first thing they will want on the day a gate hangs.
#
# Nothing here is a key that looks effective and is not. The schedule lives in
# the unit this repository ships and no config key sets it. A key the deployment
# could write and install.sh did not consume is the defect DEVBOX_TOTAL_TOKENS
# WAS: this round gave that key a reader, and pool_note above now says what it
# does rather than warning that it does nothing.
#
# The timer became devbox-watchdog.service: a pass every 30 seconds,
# with reconcile on every second pass, so the note names the service.
reconcile_note() {
  say "watchdog: devbox-watchdog.service runs 'devbox-runner watchdog' on $HOST, a pass every 30 seconds"
  say "it writes /run/devbox/health, ends a transaction that blocks a gate, stops a gate past DEVBOX_GATE_MAX_SECONDS or one that does no work, alerts through /etc/devbox/alert-url, and on every second pass runs 'devbox-runner reconcile --reclaim-files --reclaim-idle --kill-orphans'"
  say "to read it: ssh $HOST journalctl -u devbox-watchdog.service"
}

# A validated cap in kB, or nothing when the arithmetic cannot hold it. Bash
# integers WRAP silently at 2^63, so a cap of twenty digits would be reported as
# a negative budget rather than as the typo it is. Only the REPORT is refused
# here: server/install.sh still records whatever passed require_value above.
# 10# on every expansion, because a cap written 016g is decimal 16 to docker and
# octal 14 to bash arithmetic.
#
# The same two lines sit in server/install.sh, which prints the same arithmetic
# from the values one HOST holds. They are not shared through lib/devbox-lib.sh:
# that file is the client-server compatibility surface, every change to it bumps
# DEVBOX_PROTOCOL_VERSION, and a report's number formatting is no part of what a
# laptop and a host must agree on.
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
# RAM in (free -h prints gigabytes), and a cap times a job count has to be
# comparable with that number without anybody dividing by 1024 twice.
as_gib() { local t=$(( $1 * 10 / 1048576 )); printf '%d.%dG' $(( t / 10 )) $(( t % 10 )); }

# $1 per $2, to one decimal, which is how many tokens this config reserves on
# each of the host's cores. as_gib's arithmetic, aimed at the other resource: one
# decimal is what tells 1.5 tokens per core from 1.0, and integer division alone
# reports both as 1.
per_core() { local t=$(( $1 * 10 / $2 )); printf '%d.%d' $(( t / 10 )) $(( t % 10 )); }

# What this config asks the machine to hold at once, in kB, or empty. The cap is
# PER WORKSPACE and DEVBOX_MAX_JOBS is how many run at once, so their product is
# the number that has to fit in the host's RAM. Empty when the config sets one of
# the two and not the other, because there is nothing to multiply, and never a
# default for the missing half: devbox-runner carries the one default cap and
# devbox-pool the one default job count.
#
# The length guard is the same silent-wrap problem as memory_kb's: a job count of
# twenty digits would turn a budget into a negative number rather than a refusal.
BUDGET_KB=""
if [ -n "$WORKSPACE_MEMORY" ] && [ -n "$MAX_JOBS" ] && [ "${#MAX_JOBS}" -le 6 ]; then
  cap_kb="$(memory_kb "$WORKSPACE_MEMORY")" || cap_kb=""
  [ -z "$cap_kb" ] || [ "$MAX_JOBS" -lt 1 ] || BUDGET_KB=$(( cap_kb * MAX_JOBS ))
fi

# What one job gets of the pool when the box is full, in tokens, or empty. The
# CPU half of the same arithmetic: the memory cap is PER WORKSPACE and this is
# per JOB, and both are divided by the same DEVBOX_MAX_JOBS. It is a share and
# not a limit, because one job alone may hold every token, which is why the line
# below prints both numbers rather than this one.
#
# The length guard is BUDGET_KB's, for the same silent wrap. DEVBOX_MAX_JOBS is
# at least 1 here, because require_value refused 0 above, so this division has no
# other guard to give.
POOL_SHARE=""
if [ -n "$TOTAL_TOKENS" ] && [ -n "$MAX_JOBS" ] \
   && [ "${#TOTAL_TOKENS}" -le 6 ] && [ "${#MAX_JOBS}" -le 6 ]; then
  POOL_SHARE=$(( TOTAL_TOKENS / MAX_JOBS ))
fi

# The host keys of the late-binding queue
# (docs/specs/2026-11-13-late-binding-queue-design.md sections 4, 6 and 7), on
# the rule of the keys above: an unset key passes nothing, and the host keeps
# what it records. Each is checked here, below memory_kb and before the first
# ssh, by the class server/install.sh's HOST_KEYS row gives it, and travels as
# the option of its own name: DEVBOX_HOLD_PREP_SECONDS as --hold-prep-seconds.
HOST_KEYS="DEVBOX_HOLD_PREP_SECONDS:positive DEVBOX_IDLE_CPUS:cores DEVBOX_CPU_LIMIT:switch DEVBOX_MEMORY_HEADROOM:memory DEVBOX_WORKSPACE_MEMORY_HIGH:size DEVBOX_HEALTH_SWAP_MAX_PCT:percent DEVBOX_HEALTH_DISK_MAX_PCT:share DEVBOX_SWAP_SIZE:swap DEVBOX_ADMISSION:admission DEVBOX_ADMIT_SETTLE:positive DEVBOX_ADMIT_BUSY_DELAY:delay DEVBOX_ADMIT_CPU_IDLE:share DEVBOX_ADMIT_MEMORY_PRESSURE:share DEVBOX_ADMIT_IO_PRESSURE:share"
host_key_args=()
for _entry in $HOST_KEYS; do
  _key="${_entry%%:*}"
  _value="${CONFIG_VALUE[$_key]-}"
  [ -n "$_value" ] || continue
  require_value "$_key" "$_value" "$CONFIG" "${_entry#*:}"
  _option="${_key#DEVBOX_}"; _option="${_option,,}"
  host_key_args+=("--${_option//_/-}" "$_value")
done
# A soft limit above the kill limit never throttles: the kernel kills at
# memory.max first. server/install.sh refuses the pair too, against the cap the
# host records when this config sets none.
_high="${CONFIG_VALUE[DEVBOX_WORKSPACE_MEMORY_HIGH]-}"
if [ -n "$_high" ] && [ -n "$WORKSPACE_MEMORY" ] && _cap_kb="$(memory_kb "$WORKSPACE_MEMORY")" \
   && [ "$(memory_kb "$_high")" -gt "$_cap_kb" ]; then
  echo "deploy.sh: refusing DEVBOX_WORKSPACE_MEMORY_HIGH '$_high' from $CONFIG: it is above DEVBOX_WORKSPACE_MEMORY '$WORKSPACE_MEMORY', and a soft limit above the kill limit never throttles anything" >&2
  exit 2
fi

step "config $CONFIG"
say "host:     $HOST"
say "features: ${FEATURES_LIST:-none, the base only}"
say "image:    ${CONFIG_IMAGE:-not set, so the host decides by adoption}"
# The cap the deployment sets, beside the image and the feature list, because it
# is the third thing this config says about a workspace. It was hardcoded in
# devbox-runner, as one machine's RAM divided by its job count, and that is an
# instance value.
say "memory:   ${WORKSPACE_MEMORY:-not set, so $HOST keeps the cap it already records}"
# The fourth thing this config says about the machine, printed beside the third
# for the same reason. It is the number `devbox-runner reconcile` uses to tell a
# grant that is OLD from one that is merely slow, and unlike the pool keys above
# it is effective: server/install.sh records it in /etc/devbox/config and
# devbox-runner sources that file.
if [ -n "$MAX_GRANT_SECONDS" ]; then
  say "grant:    ${MAX_GRANT_SECONDS}s a pool grant may be held before reconcile calls it old rather than slow"
else
  say "grant:    not set, so $HOST keeps the grant cap it already records"
fi
# The seventh key, printed beside the other three for the same reason, but
# never "not set" the way the grant cap is above: install.sh's own resolver
# always applies a number, defaulting to 300 rather than leaving a host on
# pgvector/pgvector:pg16's factory default of 100, which is the exact ceiling
# devbox-postgres hit when parallel suites shared it.
if [ -n "$PG_MAX_CONNECTIONS" ]; then
  say "postgres: max_connections=$PG_MAX_CONNECTIONS, applied live if devbox-postgres is created fresh on $HOST, or recorded pending a restart of it if that container already runs there"
else
  say "postgres: max_connections not set in $CONFIG, so $HOST keeps the value it already records, or gets the 300 default server/install.sh carries on a first provision"
fi
# The volume collector's floor, reported the way the grant cap is: it may be
# unset, and an unset key leaves the host on the 48 hours devbox-runner carries.
if [ -n "$VOLUME_GC_MIN_AGE_HOURS" ]; then
  say "volume gc: devbox-volume-gc.timer removes a workspace volume with no container once it is ${VOLUME_GC_MIN_AGE_HOURS}h old"
else
  say "volume gc: no floor set in $CONFIG, so $HOST keeps the value it already records, or the 48 hours devbox-runner carries"
fi
# The rescue collector's window, printed beside that floor because the two
# schedules are one story with two subjects: the floor decides when an ORPHAN is
# removed, this pair decides when a LIVE workspace is evicted. Unset is the
# normal case and is printed as such, the way the grant cap above is.
if [ -n "$RESCUE_TRIGGER_PCT" ]; then
  say "rescue:   devbox-rescue-gc.timer starts once the root filesystem on $HOST is past ${RESCUE_TRIGGER_PCT}% and stops at ${RESCUE_TARGET_PCT}%, evicting least-recently-used workspaces, which costs each owner one re-sync"
else
  say "rescue:   no window set in $CONFIG, so $HOST keeps the one it already records, or the 92 and 80 devbox-runner carries"
fi
if [ -n "$RESCUE_KEEP_RECENT" ]; then
  say "rescue keep: the $RESCUE_KEEP_RECENT most recently used workspaces are never evicted, whatever the pressure"
else
  say "rescue keep: no floor set in $CONFIG, so $HOST keeps the value it already records, or the 10 workspaces devbox-runner carries"
fi
[ -z "$EXTRA_DOCKERFILE" ] || say "extra:    $EXTRA_DOCKERFILE, appended last"
case "$FIREWALL" in
  1) say "firewall: DEVBOX_FIREWALL=1. deploy.sh does not install it: infra/deploy runs infra/bootstrap.sh, which installs the nftables input policy" ;;
  0) say "firewall: DEVBOX_FIREWALL=0. infra/deploy runs infra/bootstrap.sh, which installs fail2ban and no firewall" ;;
  *) say "firewall: not set in $CONFIG. deploy.sh installs no firewall, and infra/deploy refuses a target file without this key" ;;
esac
# The host keys, printed on the volume floor's rule: a set key says what it
# does, and an unset one says the host keeps what it records. Swap has its own
# line, because install.sh applies its default rather than leaving it to a reader.
_unset=""
for _entry in $HOST_KEYS; do
  _key="${_entry%%:*}"
  [ "$_key" != DEVBOX_SWAP_SIZE ] || continue
  if [ -n "${CONFIG_VALUE[$_key]-}" ]; then
    say "host key: $_key=${CONFIG_VALUE[$_key]}, recorded in /etc/devbox/config on $HOST"
  else
    _unset="${_unset:+$_unset }$_key"
  fi
done
[ -z "$_unset" ] || say "host keys not set in $CONFIG, so $HOST keeps what it records, or the default its reader carries: $_unset"
case "${CONFIG_VALUE[DEVBOX_SWAP_SIZE]-}" in
  "") say "swap:     not set in $CONFIG, so $HOST keeps the size it records, or gets the 16g server/install.sh carries" ;;
  *[!0kKmMgG]*) say "swap:     ${CONFIG_VALUE[DEVBOX_SWAP_SIZE]} on $HOST, its own swap kept when it is at least that, else /swapfile-devbox" ;;
  *) say "swap:     DEVBOX_SWAP_SIZE=${CONFIG_VALUE[DEVBOX_SWAP_SIZE]}, so server/install.sh adds no swap on $HOST" ;;
esac
pool_note
reconcile_note
# The arithmetic that makes the cap a budget, printed from the two values this
# config holds. The host's own RAM joins it at the ssh step below, which is the
# first moment this run knows that number.
[ -z "$BUDGET_KB" ] || say "budget:   DEVBOX_MAX_JOBS=$MAX_JOBS times $WORKSPACE_MEMORY is $(as_gib "$BUDGET_KB"), the CEILING $HOST would hold if every gate grew to its cap; devbox-pool admits against MemAvailable, so the count bounds the machine rather than describing it"
# The CPU side of that budget, printed beside it because the two are one
# decision. The memory line divides the box's RAM among the jobs; this one
# divides the pool's tokens among the same jobs, and an operator reading them
# together can see which of the two stops a third job. In the recorded incident
# it was this one: memory had most of the box free and the token count had none.
[ -z "$POOL_SHARE" ] || say "cpu:      DEVBOX_TOTAL_TOKENS=$TOTAL_TOKENS across those $MAX_JOBS jobs is $POOL_SHARE tokens each when the box is full, and one job alone may hold all $TOTAL_TOKENS"

# ── 3. the host answers ──────────────────────────────────────────────────────
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST")
step "ssh $HOST"
# The probe reads /proc/meminfo rather than running `true`, because this round
# trip is also where the host's total memory comes from, and the budget printed
# above is a claim about exactly that number. `nproc` rides along in the SAME
# trip, because the token line below is a claim about the core count in exactly
# the way the budget line is a claim about the RAM, and a second ssh for one
# integer is a second round trip on every deploy of every machine. `|| true`
# keeps it a reachability check first: a machine that cannot answer either read
# is still a machine this deploy can reach, and the lines below simply say the
# number is unknown.
#
# Two KEYED lines rather than two bare numbers, which is how server/install.sh
# reads three values out of one round trip. A reader that took the first line as
# the memory and the second as the cores would report an ssh banner as a core
# count on the day a host prints one.
#
# ONE LINE of shell, with a semicolon rather than a newline between the two
# reads. It stays one command in one argv, which is what every recorder of this
# command counts, and a probe written across three lines is three lines of log
# for one connection.
# Single quotes are what keep $2 for the remote awk and $(nproc) for the remote
# shell. Expanded here, $2 would be this script's own second argument, which is
# empty, and every host would report this laptop's core count.
# shellcheck disable=SC2016
if ssh_out="$("${SSH[@]}" 'awk "/^MemTotal:/ {print \"mem\", \$2}" /proc/meminfo 2>/dev/null || true; printf "cores %s\n" "$(nproc 2>/dev/null || true)"' 2>&1)"; then
  say "reachable"
  # Each answer is ONE field of one keyed line. Both come off the host, so both
  # are checked before any arithmetic reads them. Dropped rather than refused:
  # they are reported and never written, and a host that prints an ssh banner
  # ahead of them is no reason to abort a deploy.
  HOST_MEM_KB="$(printf '%s\n' "$ssh_out" | awk '$1 == "mem"   { print $2; exit }')"
  HOST_CORES="$(printf  '%s\n' "$ssh_out" | awk '$1 == "cores" { print $2; exit }')"
  case "$HOST_MEM_KB" in ""|*[!0-9]*) HOST_MEM_KB="" ;; esac
  case "$HOST_CORES"  in ""|*[!0-9]*) HOST_CORES=""  ;; esac
  if [ -n "$BUDGET_KB" ] && [ -n "$HOST_MEM_KB" ]; then
    say "$HOST reports $(as_gib "$HOST_MEM_KB") of RAM, and this config's workspaces need $(as_gib "$BUDGET_KB") of it"
    # NOT a warning when the pool can measure the machine.
    # devbox-pool grants a job only while MemAvailable less
    # DEVBOX_MEMORY_RESERVE still covers one more workspace at its cap, so the
    # product above is a ceiling the box cannot reach and an operator who raised
    # the count on purpose is not doing anything wrong.
    #
    # The failure this key exists to make loud is still real, and it is stated
    # where it still applies: a pool that does not measure MemAvailable, or a
    # config recording no DEVBOX_WORKSPACE_MEMORY, has only the count, and then
    # the kernel kills whichever gate reaches the cgroup limit, pytest dies
    # before it writes a summary, and the client sees a non-zero exit with no
    # cause.
    #
    # A warning that fires on every correct deployment is one an operator learns
    # to scroll past, which is what costs the next real warning its reader.
    if [ "$BUDGET_KB" -gt "$HOST_MEM_KB" ]; then
      say "that is more than $HOST reports, and unreachable while devbox-pool admits against MemAvailable: the count bounds the machine rather than describing it"
      say "it would over-subscribe $HOST against a pool that does not admit against MemAvailable, or one whose /etc/devbox/config records no DEVBOX_WORKSPACE_MEMORY for that rule to read"
    fi
  fi
  # The token count against the machine it is reserved on, printed beside the RAM
  # comparison because it is the same question about the other resource. This one
  # is a COMPARISON and never a warning: more tokens than cores is a deliberate
  # setting here, and a line that read like an error would teach an operator to
  # undo the one change that lets a third job start.
  #
  # The length guard is BUDGET_KB's again: `$1 * 10` in per_core wraps at 2^63,
  # and a token count of twenty digits would print a negative ratio rather than
  # the typo it is.
  if [ -n "$TOTAL_TOKENS" ] && [ -n "$HOST_CORES" ] \
     && [ "${#TOTAL_TOKENS}" -le 6 ] && [ "${#HOST_CORES}" -le 6 ] && [ "$HOST_CORES" -ge 1 ]; then
    say "$HOST reports $HOST_CORES cores, and this config reserves $TOTAL_TOKENS tokens on them: $(per_core "$TOTAL_TOKENS" "$HOST_CORES") tokens per core"
    # The measurement that makes the ratio readable. A token is what a job
    # RESERVES, and the box only spends what the work actually needs: a gate
    # that waits on a database, a subprocess or the disk can reserve several
    # times what it uses. MEASURED once, every token on a host was reserved
    # while its load average was a fraction of its cores.
    say "a token is a reservation and not a core: a gate that waits on I/O uses a fraction of the CPU it reserves"
    if [ "$TOTAL_TOKENS" -gt "$HOST_CORES" ]; then
      say "so this config oversubscribes deliberately, which is the correct setting for work that waits on I/O, and is not an error"
    else
      say "so this config reserves at most one token per core, which is what blocks a third job on a box that is mostly idle: raising DEVBOX_TOTAL_TOKENS is the lever"
    fi
  fi
else
  # ssh's own first line is printed rather than classified. devbox doctor owns
  # that classification, because DNS, the network and a rejected key are three
  # different repairs, and a second copy of that ladder here is a second thing to
  # keep true.
  echo "deploy.sh: $HOST is unreachable, so nothing on it was changed" >&2
  # ssh_out holds ssh's own message on this branch, and the host's MemTotal on
  # the other: one capture, because the probe above is the same command either
  # way.
  echo "deploy.sh: ssh said: ${ssh_out%%$'\n'*}" >&2
  cat >&2 <<EOF

    Host $HOST
        HostName <the machine's address or DNS name>
        User <your account on that machine>
        IdentityFile ~/.ssh/id_ed25519

EOF
  echo "deploy.sh: add that block to ~/.ssh/config and run again, or run devbox doctor for the full diagnosis." >&2
  echo "deploy.sh: this command will not write ~/.ssh/config for you: that file is global, shared with every other tool, and hard to reverse safely." >&2
  exit 3
fi

# ── 4. the image name, adopted rather than defaulted ─────────────────────────
#
# The name is READ OUT OF server/install.sh's own dry run rather than resolved
# again here. resolve_workspace_image is the highest-risk logic in this
# repository: it is what stops a routine re-provision renaming the image out from
# under a live box, and its own comments record the release where that went
# wrong, one failed `docker run` at a time. Two copies that can drift is the
# failure this project exists to stop repeating, so this asks the one
# implementation and reads its answer. That dry run changes nothing on the host;
# it only asks docker what it already runs.
#
# `bash "$INSTALL"` rather than executing it, so this does not rest on that
# file's execute bit, the way the test suite is run as `bash tests/run-tests.sh`.
step "resolving the workspace image on $HOST"
install_args=(--dry-run)
[ -z "$CONFIG_IMAGE" ] || install_args+=(--workspace-image "$CONFIG_IMAGE")
# --features here as well as on the real call below, even though this dry run is
# made to resolve the IMAGE. Its output is reprinted verbatim as this command's
# own plan for step 6, so a dry run made with different arguments than the real
# run uses prints a plan that contradicts it: a dry run made this way said
# "would record no DEVBOX_FEATURES" while the real call passed a full feature list.
# That is the stale second copy of a plan this reuse exists to avoid, arriving
# through the arguments rather than through the text.
install_args+=(--features="$FEATURES_LIST")
# The cap travels with them, for that same reason: this dry run's output is the
# plan step 6 prints, and a plan made without the cap would say "would record no
# DEVBOX_WORKSPACE_MEMORY" while the real call below records one. An unset key
# passes nothing at all, so install.sh keeps whatever the host already has.
[ -z "$WORKSPACE_MEMORY" ] || install_args+=(--workspace-memory "$WORKSPACE_MEMORY")
# The grant cap travels on the dry run for that same reason: this output is the
# plan step 6 prints, and a plan that said "would record no
# DEVBOX_MAX_GRANT_SECONDS" while the real call records one is the stale second
# copy of a plan this reuse exists to avoid.
[ -z "$MAX_GRANT_SECONDS" ] || install_args+=(--max-grant-seconds "$MAX_GRANT_SECONDS")
# The Postgres connection cap travels on the dry run for that same reason: a
# plan that omitted it while the real call passes it would say "would create
# devbox-postgres with max_connections=300" or nothing at all, in a run that
# actually applies whatever this config sets.
[ -z "$PG_MAX_CONNECTIONS" ] || install_args+=(--pg-max-connections "$PG_MAX_CONNECTIONS")
# And the volume collector's floor, for that same reason: the real call records
# it in the file the schedule reads, so a plan that omitted it would deny in
# writing a change that decides when data is removed.
[ -z "$VOLUME_GC_MIN_AGE_HOURS" ] || install_args+=(--volume-gc-min-age-hours "$VOLUME_GC_MIN_AGE_HOURS")
# And the rescue window, for that same reason: the real call records all three in
# the file the schedule reads, so a plan that omitted them would deny in writing
# the change that decides when a LIVE workspace is evicted.
[ -z "$RESCUE_TRIGGER_PCT" ] || install_args+=(--rescue-trigger-pct "$RESCUE_TRIGGER_PCT")
[ -z "$RESCUE_TARGET_PCT" ] || install_args+=(--rescue-target-pct "$RESCUE_TARGET_PCT")
[ -z "$RESCUE_KEEP_RECENT" ] || install_args+=(--rescue-keep-recent "$RESCUE_KEEP_RECENT")
# The pool's capacity travels on the dry run for that same reason, and this pair
# is the one the plan may least afford to omit: the real call below records
# DEVBOX_TOTAL_TOKENS in the file devbox-pool sources, so a plan that said "would
# record no DEVBOX_TOTAL_TOKENS" would deny in writing the one change the
# operator is reading it to approve.
[ -z "$TOTAL_TOKENS" ] || install_args+=(--total-tokens "$TOTAL_TOKENS")
[ -z "$MAX_JOBS" ] || install_args+=(--max-jobs "$MAX_JOBS")
# And the host keys, for that same reason: the real call records them, so a plan
# that omitted them would deny in writing the change that sets the CPU limit,
# the admission headroom and the swap of a host.
install_args+=(${host_key_args[@]+"${host_key_args[@]}"})
install_args+=("$HOST")
if ! resolve_out="$(bash "$INSTALL" "${install_args[@]}" 2>&1)"; then
  printf '%s\n' "$resolve_out" >&2
  echo "deploy.sh: server/install.sh could not settle the workspace image on $HOST, and nothing there was changed" >&2
  exit 2
fi
image_line="$(printf '%s\n' "$resolve_out" | sed -n 's/^    workspace image: //p' | head -1)"
[ -n "$image_line" ] || {
  printf '%s\n' "$resolve_out" >&2
  echo "deploy.sh: server/install.sh --dry-run reported no workspace image line, so this run cannot say which image it would build; refusing to guess a name" >&2
  exit 1
}
IMAGE="${image_line%% (*}"
IMAGE_SOURCE=""
case "$image_line" in
  *' ('*) IMAGE_SOURCE="${image_line#* (}"; IMAGE_SOURCE="${IMAGE_SOURCE%)}" ;;
esac
# Checked again on this side, because the name arrives here through a parsed
# line. install.sh refused every other character set before printing it, and a
# parse that slips is not a name install.sh approved.
require_value "the resolved workspace image" "$IMAGE" "server/install.sh on $HOST" image
say "$IMAGE (${IMAGE_SOURCE:-no source reported})"

# ── the one destructive step ─────────────────────────────────────────────────
#
# A running workspace keeps the image it was created FROM, so a rebuild breaks
# nothing at the moment it happens. What it does instead is silent: the tag
# moves, and every workspace that already exists goes on running an older image
# while `devbox verify` reports green out of it. Nothing tells an operator
# this. So --yes is required for that one step, and the
# workspaces are named rather than counted.
#
# The query below reads the name the host is RECORDED to use as well, because
# that is the other half of the same damage and the larger half: renaming
# DEVBOX_WORKSPACE_IMAGE in the config points every project on that machine at a
# different image, and it is the single most damaging thing this command can do.
#
# Never a prompt. This command is normally started non-interactively over ssh,
# where a prompt has no tty to read from and the run hangs until somebody kills
# it, exactly as server/install.sh's --dry-run comment records.
# ── docker, before anything asks this host about images ──────────────────────
#
# server/install.sh is the only step that installs docker, and it runs AFTER the
# build. So a genuinely fresh machine failed the workspace query below with exit
# 3, this command refused, and the remedy it printed (`devbox server install`)
# installed docker and then failed its own image-presence check, because no image
# had been built yet. Neither command could finish, and a clean machine is the
# case this whole command exists for.
#
# The install line is server/install.sh's own, so one rule installs docker on
# every path into a host. Running it here as well is free on a host that has it:
# `command -v docker` short-circuits before apt-get is reached.
#
# apparmor_parser first, with server/install.sh's own line, which says why: the
# build below is the first thing on a new host that starts a container, and it
# runs before server/install.sh does.
# shellcheck disable=SC2016  # the remote shell expands it, on the host it reads
APPARMOR_REMOTE='if [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" != Y ]; then echo "    not needed: the kernel has AppArmor off"; elif command -v apparmor_parser >/dev/null; then echo "    apparmor_parser is already installed"; else apt-get update -qq && apt-get install -y -qq apparmor && echo "    installed apparmor: the kernel has AppArmor on, and docker needs apparmor_parser to start a container"; fi'
step "apparmor_parser on $HOST"
if [ "$DRY_RUN" = 1 ]; then
  say "would install apparmor when the kernel has AppArmor on and apparmor_parser is missing"
else
  "${SSH[@]}" "$APPARMOR_REMOTE" \
    || { echo "deploy.sh: could not install apparmor on $HOST, so docker cannot build the image there" >&2; exit 1; }
fi

step "docker on $HOST"
# docker.io alone is not the docker command on Debian 13: the package there runs
# dockerd and only RECOMMENDS docker-cli, which holds /usr/bin/docker. An image
# that sets APT::Install-Recommends "false", as Hetzner's debian-13 does, got a
# running daemon and no client, and the workspace query below then failed with
# "docker is installed but does not answer", because `docker info` was command
# not found. MEASURED on a rented server, the Hetzner snapshot build's first
# run. docker-cli is installed by name only when docker.io left no docker
# command, because Debian 12 has no docker-cli package and its docker.io carries
# the client. One constant text, and server/install.sh carries the same line:
# tests/test-docker-cli.sh holds the two equal.
DOCKER_REMOTE='command -v docker >/dev/null || (apt-get update -qq && apt-get install -y -qq docker.io && { command -v docker >/dev/null || apt-get install -y -qq docker-cli; })'
DOCKER_ABSENT=0
if "${SSH[@]}" 'command -v docker >/dev/null 2>&1'; then
  say "already installed"
elif [ "$DRY_RUN" = 1 ]; then
  # A dry run changes nothing, so it reports the install rather than doing it,
  # and the query below is skipped: a host with no docker has no image and no
  # workspace, which is what a fresh host means.
  say "not installed; this deploy would install docker.io first"
  DOCKER_ABSENT=1
else
  say "not installed, installing docker.io"
  "${SSH[@]}" "$DOCKER_REMOTE" \
    || { echo "deploy.sh: could not install docker on $HOST, so no image can be built there" >&2; exit 1; }
fi

step "workspaces on $HOST"
ws_rc=0
if [ "$DOCKER_ABSENT" = 1 ]; then
  # Nothing to ask. Kept as an empty answer rather than a special case, so every
  # reader below parses one shape.
  ws_state=""
else
ws_state="$("${SSH[@]}" "bash -s '$IMAGE'" <<'REMOTE'
set -uo pipefail
docker info >/dev/null 2>&1 || exit 3
# Full ids on both sides. docker images truncates the id to 12 characters unless
# --no-trunc, a container's .Image is always the full sha256: form, and two
# spellings of one identity compare unequal: the measurement
# resolve_workspace_image in install.sh records.
printf 'tag %s\n' "$(docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || printf none)"
# The tags that image carries. install.sh adopts an image by ID when the host's
# one image holds no tag, and `docker build -t sha256:<64 hex>` fails: a digest
# is not a tag. A tag added since that ID was recorded is one this run can use.
printf 'tags %s\n' "$(docker image inspect -f '{{range .RepoTags}}{{.}} {{end}}' "$1" 2>/dev/null || true)"
# What the host is RECORDED to use, which is what every project on it gets at its
# next ensure-workspace. Read here, in this same round trip, because the --yes
# gate is about changing that value and not about a tag existing.
printf 'recorded %s\n' "$([ -r /etc/devbox/config ] && . /etc/devbox/config; printf %s "${DEVBOX_WORKSPACE_IMAGE:-}")"
docker ps -a --filter 'name=^ws-' --format '{{.ID}}' 2>/dev/null \
  | while read -r c; do
      docker inspect -f 'ws {{.Name}} {{.Image}}' "$c" 2>/dev/null || true
    done
REMOTE
)" || ws_rc=$?
fi
# Exit 3 now means docker is INSTALLED and not answering, because the step above
# installed it if it was missing. That is a daemon that is not running or a
# socket this account cannot reach, and neither is something this command should
# repair on somebody's machine.
if [ "$ws_rc" -eq 3 ]; then
  echo "deploy.sh: docker is installed on $HOST but does not answer, so no image can be built there" >&2
  echo "deploy.sh: fix: start the docker daemon on that machine, and check that $HOST reaches its socket" >&2
  exit 1
elif [ "$ws_rc" -ne 0 ]; then
  echo "deploy.sh: $HOST did not answer the workspace query (ssh exit $ws_rc), so this run cannot tell whether a live workspace uses $IMAGE" >&2
  exit 1
fi
tag_id="$(printf '%s\n' "$ws_state" | awk '$1 == "tag" { print $2; exit }')"
[ -n "$tag_id" ] || tag_id=none
image_tags="$(printf '%s\n' "$ws_state" | sed -n 's/^tags //p' | head -1)"
recorded_image="$(printf '%s\n' "$ws_state" | awk '$1 == "recorded" { print $2; exit }')"
ws_count=0
# The workspaces this build's tag move would strand, counted apart from the rest.
# A workspace already running an older image is stranded whatever this run does,
# so counting it would make --yes the answer to every ordinary deploy, and a
# guard an operator passes every time guards nothing.
ws_replaced=0
while read -r kw wname wimg; do
  [ "$kw" = "ws" ] || continue
  wname="${wname#/}"
  wimg="${wimg#sha256:}"
  ws_count=$((ws_count + 1))
  if [ "sha256:$wimg" = "$tag_id" ] || [ "$wimg" = "$tag_id" ]; then
    ws_replaced=$((ws_replaced + 1))
    say "$wname  ${wimg:0:12}  created from the image this build replaces"
  else
    say "$wname  ${wimg:0:12}  already running an older image"
  fi
done < <(printf '%s\n' "$ws_state")
[ "$ws_count" -gt 0 ] || say "none, so no workspace was created from the image this build replaces"

# ── an adopted image ID becomes a tag, or this run stops ─────────────────────
#
# install.sh adopts an image by its ID when the one image the host runs carries
# no tag, which is what keeps that host on the image it already runs. A digest is
# NOT a tag: `docker build -t sha256:<64 hex>` fails on "invalid reference
# format", so the very host that branch protects was a host this file could not
# deploy to at all. A tag on that same ID is a name the build can use, and the
# query above brought the tags back with everything else.
if [[ "$IMAGE" =~ ^(sha256:)?[0-9a-f]{64}$ ]]; then
  step "$IMAGE is an image ID, and docker build cannot tag a digest"
  id_tags=()
  [ -z "$image_tags" ] || read -ra id_tags -d '' <<<"$image_tags" || true
  id_tag=""
  for t in ${id_tags[@]+"${id_tags[@]}"}; do
    # docker prints an untagged repository as <none>:<none>, which is a name
    # docker build refuses in its turn.
    case "$t" in *'<none>'*) continue ;; esac
    id_tag="$t"; break
  done
  [ -n "$id_tag" ] || {
    echo "deploy.sh: $HOST runs its workspace image as the untagged ID $IMAGE, and a digest cannot be built to, so this run has no name to tag" >&2
    echo "deploy.sh: set DEVBOX_WORKSPACE_IMAGE in $CONFIG to the name this deployment should use, and server/install.sh records it for every project on that host" >&2
    echo "deploy.sh: nothing on $HOST was changed" >&2
    exit 2
  }
  # The tag comes off the host, and a value off the host is no more trusted than
  # one this script was given: it becomes `docker build -t` on a remote root
  # shell.
  require_value "the tag $HOST carries for image $IMAGE" "$id_tag" "docker on $HOST" image
  say "that ID carries the tag $id_tag, so the build uses that name"
  IMAGE="$id_tag"
  IMAGE_SOURCE="a tag on the image ID server/install.sh adopted from $HOST"
fi

# The gate keys on what CHANGES for the host, not on what already exists there.
# It used to fire whenever the tag existed and any workspace did, which asked for
# --yes on an ordinary rebuild and asked for nothing at all when
# DEVBOX_WORKSPACE_IMAGE was renamed to a name the host had never seen: that
# rename repoints every project on the machine, and it was the one run that went
# through unconfirmed.
NEEDS_YES=0
YES_WHY=()
# An empty recorded value is a host that has never been provisioned, so this run
# repoints nothing and the first deploy of a machine needs no --yes.
if [ -n "$recorded_image" ] && [ "$recorded_image" != "$IMAGE" ]; then
  NEEDS_YES=1
  YES_WHY+=("$HOST is recorded to use $recorded_image, and this run records $IMAGE instead, so every project on that machine moves to another image at its next workspace")
fi
if [ "$ws_replaced" -gt 0 ]; then
  NEEDS_YES=1
  YES_WHY+=("$ws_replaced workspace(s) on $HOST were created from the image $IMAGE names now, and each keeps that image while the tag moves, so their gate reports green out of an image one deploy old and nothing tells those developers")
fi
# Non-zero only at the very end, after the plan has been printed. A refusal that
# exits here would name the fix (--yes) without ever showing what --yes would do.
PLAN_ONLY_RC=0
if [ "$NEEDS_YES" = 1 ] && [ "$ASSUME_YES" = 0 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    # A dry run reports the requirement and still exits 0. The safe procedure
    # on a live host is "run deploy.sh --dry-run first and confirm it adopts the
    # name", and a live host is exactly a host that has workspaces. A non-zero
    # exit there would fail the one procedure this flag was written for.
    for w in "${YES_WHY[@]}"; do say "this run would need --yes: $w"; done
  else
    # The rest of this run continues down the dry run's own path. That is what
    # prints the plan, and it also guarantees the refusal touches nothing on the
    # host: one flag decides both, so there is no second no-op path to keep true.
    for w in "${YES_WHY[@]}"; do say "this run needs --yes: $w"; done
    say "the plan follows, and nothing on $HOST is changed without --yes"
    DRY_RUN=1
    PLAN_ONLY_RC=4
  fi
fi

# ── 5. the image ─────────────────────────────────────────────────────────────
step "rendering the workspace Dockerfile"
bash "$RENDER" "$FEATURES_DIR" "$BASE_DOCKERFILE" ${FEATURES[@]+"${FEATURES[@]}"} >"$TMP/Dockerfile" \
  || { echo "deploy.sh: server/workspace/render.sh refused this feature list (its message is above)" >&2; exit 2; }
# Appended last, so a deployment's own fragment can build on every feature above
# it.
[ -z "$EXTRA_DOCKERFILE" ] || cat "$EXTRA_DOCKERFILE" >>"$TMP/Dockerfile"
say "$(wc -l <"$TMP/Dockerfile" | tr -d ' ') lines: the base, then ${FEATURES_LIST:-no features}${EXTRA_DOCKERFILE:+, then $EXTRA_DOCKERFILE}"
say "to read it: bash server/workspace/render.sh server/workspace/features server/workspace/Dockerfile.base ${FEATURES_LIST}"

step "building $IMAGE on $HOST"
# The image carries the sha256 of what built it, the rendered Dockerfile and
# its build arguments, as the label devbox.dockerfile, and a deploy whose two
# are the same reuses it. A deploy that changed only the server half rebuilt
# the image every time: single steps of a build took minutes each, because the
# host's disk rescue had pruned the build cache, and the build was most of the
# deploy's wall clock. The image proof below still runs.
# server/workspace/image-key.sh computes it, the one copy the release image's
# key is computed with too.
IMAGE_KEY="$(build_arg_pairs | bash "$IMAGE_KEY_TOOL" key "$TMP/Dockerfile")" \
  || { echo "deploy.sh: server/workspace/image-key.sh could not compute the image key (its message is above)" >&2; exit 1; }
# An image that does not exist yet, or a host that cannot answer, reads as no
# label, and the build below runs, as it did before this check.
image_key_now="$("${SSH[@]}" "docker image inspect -f '{{index .Config.Labels \"devbox.dockerfile\"}}' '$IMAGE'" 2>/dev/null)" \
  || image_key_now=""
if [ "$image_key_now" = "$IMAGE_KEY" ]; then
  say "$IMAGE on $HOST was built from this Dockerfile and these build arguments (devbox.dockerfile ${IMAGE_KEY:0:12}), so it is reused"
elif [ "$DRY_RUN" = 1 ]; then
  say "would ship that Dockerfile to a fresh mktemp -d on $HOST"
  say "would run: docker build -t '$IMAGE'$BUILD_ARG_STR <that directory>"
  say "would remove that directory, whether the build succeeds or fails"
else
  # A fresh directory per run, not a fixed path. Two deploys of two machines from
  # one laptop, or two operators on one host, would otherwise write one path and
  # hand one deploy's Dockerfile to the other's build.
  remote_dir="$("${SSH[@]}" 'mktemp -d /tmp/devbox-build.XXXXXX')" \
    || { echo "deploy.sh: could not make a build directory on $HOST; nothing there was changed" >&2; exit 1; }
  # A value that comes back off the host is no more trusted than an argument this
  # script was given: it is interpolated into the two remote commands below.
  case "$remote_dir" in
    /tmp/devbox-build.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;;
    *) echo "deploy.sh: $HOST answered mktemp -d with '$remote_dir', which is not the path that was asked for" >&2; exit 1 ;;
  esac
  # The Dockerfile crosses as piped stdin, so its content is never an argument on
  # either machine. It carries no secret, and the shape still matters: a rendered
  # file is long, and an argv is not where a long value belongs.
  "${SSH[@]}" "cat >'$remote_dir/Dockerfile'" <"$TMP/Dockerfile" \
    || { "${SSH[@]}" "rm -rf '$remote_dir'" || true; echo "deploy.sh: could not ship the Dockerfile to $HOST; nothing there was changed" >&2; exit 1; }
  build_rc=0
  "${SSH[@]}" "docker build -t '$IMAGE' --label 'devbox.dockerfile=$IMAGE_KEY'$BUILD_ARG_STR -f '$remote_dir/Dockerfile' '$remote_dir'" || build_rc=$?
  # Removed on both paths. A failed build otherwise leaves one directory per
  # attempt in /tmp on a machine several projects share.
  "${SSH[@]}" "rm -rf '$remote_dir'" || true
  if [ "$build_rc" -ne 0 ]; then
    echo "deploy.sh: docker build failed on $HOST (exit $build_rc), so $IMAGE there is unchanged and no server files were touched" >&2
    exit 1
  fi
  say "built and tagged $IMAGE"
fi

# ── 6. the server half, unchanged ────────────────────────────────────────────
#
# --workspace-image carries the name THIS run resolved, and that is not
# decoration. install.sh resolves again on its own, and the build above has just
# tagged a new image: on a host with no /etc/devbox/config yet, adoption would
# now see the freshly tagged id AND the id a live ws-* container still holds, two
# distinct ids, and refuse the whole provision rather than guess between them.
# Passing the name takes install.sh's first branch, which never asks the host
# again.
step "server/install.sh $HOST"
if [ "$DRY_RUN" = 1 ]; then
  say "would run: bash server/install.sh --workspace-image $IMAGE --features=\"$FEATURES_LIST\"${WORKSPACE_MEMORY:+ --workspace-memory $WORKSPACE_MEMORY}${MAX_GRANT_SECONDS:+ --max-grant-seconds $MAX_GRANT_SECONDS}${TOTAL_TOKENS:+ --total-tokens $TOTAL_TOKENS}${MAX_JOBS:+ --max-jobs $MAX_JOBS}${PG_MAX_CONNECTIONS:+ --pg-max-connections $PG_MAX_CONNECTIONS}${VOLUME_GC_MIN_AGE_HOURS:+ --volume-gc-min-age-hours $VOLUME_GC_MIN_AGE_HOURS}${RESCUE_TRIGGER_PCT:+ --rescue-trigger-pct $RESCUE_TRIGGER_PCT}${RESCUE_TARGET_PCT:+ --rescue-target-pct $RESCUE_TARGET_PCT}${RESCUE_KEEP_RECENT:+ --rescue-keep-recent $RESCUE_KEEP_RECENT}${host_key_args[*]:+ ${host_key_args[*]}} $HOST"
  # Its own plan, printed from the dry run this command already made of it while
  # resolving the image. install.sh enumerates what it would change; repeating
  # that list here would be a second copy of it that goes stale.
  printf '%s\n' "$resolve_out" | sed 's/^/        /'
else
  # --features as well as --workspace-image. install.sh gained the option and
  # nothing passed it, so /etc/devbox/config recorded what the image is CALLED and
  # never what it CARRIES, and devbox-image-check run on the host exited 2 with
  # "no feature list from any source" over an image this command had just built.
  # The `=` spelling, because a base-only deployment's list is legitimately empty
  # and the two-word form refuses an empty argument.
  #
  # The memory cap is built into the argument list rather than spelled inline,
  # because an unset key must pass NOTHING. The two-word form refuses an empty
  # argument, and a default written here would be the second copy of
  # devbox-runner's own. A deployment that does not set the key leaves the host
  # on the cap it already records.
  #
  # The grant cap is built the same way and for the same reasons: an unset key
  # passes nothing, and the default stays in devbox-runner. install.sh then
  # records it beside the memory cap, in the file devbox-runner sources, which is
  # what makes this key effective rather than merely checked and printed.
  #
  # The pool's two capacity keys are built the same way, and they are the reason
  # this step is what makes them effective: install.sh records them in
  # /etc/devbox/config, devbox-pool sources that file, and until this round
  # nothing on either side wrote or read them. An unset key still passes nothing,
  # so a deployment that says nothing leaves the host on the capacity it records.
  memory_args=()
  [ -z "$WORKSPACE_MEMORY" ] || memory_args=(--workspace-memory "$WORKSPACE_MEMORY")
  grant_args=()
  [ -z "$MAX_GRANT_SECONDS" ] || grant_args=(--max-grant-seconds "$MAX_GRANT_SECONDS")
  pool_args=()
  [ -z "$TOTAL_TOKENS" ] || pool_args+=(--total-tokens "$TOTAL_TOKENS")
  [ -z "$MAX_JOBS" ] || pool_args+=(--max-jobs "$MAX_JOBS")
  # The seventh key is built the same way, and an unset key still passes
  # nothing here either: install.sh's own resolver is what supplies the 300
  # default, not a second copy of it written into this file.
  pg_args=()
  [ -z "$PG_MAX_CONNECTIONS" ] || pg_args=(--pg-max-connections "$PG_MAX_CONNECTIONS")
  # The eighth key, built the same way, and an unset key still passes nothing:
  # install.sh's resolver is what leaves the host on devbox-runner's own 48.
  gc_args=()
  [ -z "$VOLUME_GC_MIN_AGE_HOURS" ] || gc_args=(--volume-gc-min-age-hours "$VOLUME_GC_MIN_AGE_HOURS")
  # The last three, built the same way, and an unset key still passes nothing:
  # install.sh's resolvers are what leave the host on devbox-runner's own 92, 80
  # and 10. The window is passed whole or not at all, because the checks above
  # refuse a config that holds one half of it.
  rescue_args=()
  [ -z "$RESCUE_TRIGGER_PCT" ] || rescue_args+=(--rescue-trigger-pct "$RESCUE_TRIGGER_PCT")
  [ -z "$RESCUE_TARGET_PCT" ] || rescue_args+=(--rescue-target-pct "$RESCUE_TARGET_PCT")
  [ -z "$RESCUE_KEEP_RECENT" ] || rescue_args+=(--rescue-keep-recent "$RESCUE_KEEP_RECENT")
  bash "$INSTALL" --workspace-image "$IMAGE" --features="$FEATURES_LIST" \
    ${memory_args[@]+"${memory_args[@]}"} ${grant_args[@]+"${grant_args[@]}"} \
    ${pool_args[@]+"${pool_args[@]}"} ${pg_args[@]+"${pg_args[@]}"} \
    ${gc_args[@]+"${gc_args[@]}"} ${rescue_args[@]+"${rescue_args[@]}"} \
    ${host_key_args[@]+"${host_key_args[@]}"} "$HOST" \
    || { echo "deploy.sh: server/install.sh failed on $HOST (its output is above); the image is built and tagged, the server half is not updated" >&2; exit 1; }
fi

# ── 7. the image is proven, not assumed ──────────────────────────────────────
#
# An image that BUILDS is not an image that WORKS. A host once printed
# `provision: green` while its very first `docker run` could not start, and a
# remote gate once reported green after erroring every test that needed a binary
# the image lacked. So this check decides the exit code of the
# whole command.
#
# The pins are exported under the names the config spells rather than passed as
# arguments, because that is how devbox-image-check takes them: a probe holds
# `docker=${DEVBOX_DOCKER_VERSION}` and that file expands the name out of its own
# environment, refusing an empty one. The resolved feature list is passed as
# well, because the manifest makes that list what the probes are derived from.
step "proving $IMAGE carries what the manifest says"
check_env=("DEVBOX_FEATURES=$FEATURES_LIST")
if [ "${#ARG_NAME[@]}" -gt 0 ]; then
  for i in "${!ARG_NAME[@]}"; do
    [ -n "${ARG_VALUE[$i]}" ] || continue
    check_env+=("${ARG_NAME[$i]}=${ARG_VALUE[$i]}")
  done
fi
if [ "$DRY_RUN" = 1 ]; then
  # Each assignment is shown quoted. DEVBOX_FEATURES holds a space-separated
  # list, and printed bare it reads as though the second feature were a command.
  check_env_shown=""
  for e in "${check_env[@]}"; do check_env_shown="${check_env_shown:+$check_env_shown }${e%%=*}='${e#*=}'"; done
  say "would run: env $check_env_shown bash server/bin/devbox-image-check $HOST $IMAGE ${FEATURES_LIST}"
else
  env "${check_env[@]}" bash "$IMAGE_CHECK" "$HOST" "$IMAGE" ${FEATURES[@]+"${FEATURES[@]}"} || {
    echo "deploy.sh: $IMAGE on $HOST does not carry what the manifest says; the failing checks are above." >&2
    echo "deploy.sh: the server half is installed and the image is tagged, so a gate WOULD run on this image and report a pass over less code than the same gate covers on a laptop. That is the failure this step exists to stop, so this command exits non-zero rather than printing a ready line." >&2
    exit 1
  }
fi

# ── 8. what a project needs, ready to paste ──────────────────────────────────
#
# A feature that carries a pin is printed with it. Two devboxes running two
# docker pins is exactly what a project's DEVBOX_REQUIRES compares against, so
# the version belongs in the line a developer reads, not only in the
# config that produced it.
carries=""
for f in ${FEATURES[@]+"${FEATURES[@]}"}; do
  label="$f"
  if [ "${#ARG_NAME[@]}" -gt 0 ]; then
    for i in "${!ARG_NAME[@]}"; do
      [ "${ARG_ORIGIN[$i]}" = "$f" ] || continue
      [ -n "${ARG_VALUE[$i]}" ] || continue
      label="$f=${ARG_VALUE[$i]}"
      break
    done
  fi
  carries="${carries:+$carries }$label"
done

printf '\n'
if [ "$DRY_RUN" = 1 ]; then
  echo "nothing on $HOST was changed."
  echo "    workspace image: $IMAGE (${IMAGE_SOURCE:-no source reported})"
  echo "    the image would carry: ${carries:-the base only}"
  # Named in the plan as well as in the ready line, because a plan is what an
  # operator reads BEFORE they agree to it, and one of the things they are
  # agreeing to is a program that runs on their machine every quarter hour. It
  # names what the timer takes back in both places for the same reason: an
  # operator who did not know it returns an idle stuck grant would go looking for
  # the thing that took a gate's tokens.
  echo "    the watchdog would run all the time: devbox-watchdog.service, 'devbox-runner watchdog', a pass every 30 seconds that writes the health line, stops a gate past its limit or one that does no work, and on every second pass runs 'devbox-runner reconcile --reclaim-files --reclaim-idle --kill-orphans', which removes stale run files, returns the grant of a stuck gate that burns no CPU or whose client is gone, and stops orphaned work older than 12 hours"
  if [ "$PLAN_ONLY_RC" -ne 0 ]; then
    echo "deploy.sh: refusing to change what $HOST runs without --yes." >&2
    # One line per reason, because the two are different damage: one moves every
    # project on the machine to another image, the other strands the workspaces
    # that already exist. A single sentence covering both named neither.
    for w in "${YES_WHY[@]}"; do echo "deploy.sh: $w." >&2; done
    echo "deploy.sh: the plan is above; re-run with --yes to carry it out." >&2
  fi
  exit "$PLAN_ONLY_RC"
fi
cat <<EOF
$HOST is ready.

Add it as a target to .devbox.env in each project that should use it (the
file is gitignored, because it names one developer's machines). Choose a name of
lowercase letters and digits, add it to DEVBOX_TARGETS, and give it its address:

    DEVBOX_TARGETS=<name>
    DEVBOX_TARGET_<NAME>=${HOST#*@}
    DEVBOX_GATE_PASSWORD=<the gate password of this host>

The image carries: ${carries:-the base only}

devbox-watchdog.service now runs 'devbox-runner watchdog' there, a pass every
30 seconds. It writes /run/devbox/health, which every client reads before it
sends a gate. It ends a transaction that blocks a gate, stops a gate past
DEVBOX_GATE_MAX_SECONDS or one that does no work, and alerts through
/etc/devbox/alert-url. On every second pass it runs 'devbox-runner reconcile
--reclaim-files --reclaim-idle --kill-orphans', which REPORTS a leaked pool
grant, an orphaned workspace process and a workspace backend left idle in
transaction, removes stale run files, returns the grant of a stuck gate that
burns no CPU, and stops orphaned work older than 12 hours.

    ssh $HOST journalctl -u devbox-watchdog.service   # what the last passes found
    ssh $HOST cat /run/devbox/health

When a gate on this box hangs, that report is what names the workspace holding
the lock. Reclaiming is a decision an operator makes after reading it:
'devbox-runner reconcile --reclaim' for a dead holder's grant and its stale run
files, and 'devbox-runner reconcile --reclaim-db' to end a backend, and the gate
it belongs to.
EOF
