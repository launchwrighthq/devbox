# shellcheck shell=bash
# The readers of a deployment directory: the target names, one
# targets/<name>.env, and .env.production.
#
# Sourced by infra/deploy, infra/ci-ssh, infra/github-secrets.sh and
# infra/devbox-env, after client/libexec/devbox-config. The caller sets ROOT to
# the devbox checkout, defines `die <exit code> <message>`, and calls
# infra_deploy_dir before any other function here. Four programs read these
# files. A parse per program is the failure AGENTS.md records for the version
# answer: three clients carried three parses, and one went stale. A sourced file
# sets no shell mode, because it inherits its caller's.

# The tool's own keys of .env.production, in the blocks of the template's
# .env.example: Gate, Alerts, Hetzner and CI. No infra command reads the
# HCLOUD_TOKEN of .env.production since the Hetzner snapshot build left
# infra/deploy: `secrets` pushes it as any other key, and the HCLOUD_TOKEN that
# infra/devbox-env checks is the developer's own, in a consumer's .devbox.env.
# It stays a key .env.production may hold: an
# operator's file still sets it from that build, and infra_env_read refuses a
# key it does not know, so removing it would refuse every command on that file.
INFRA_ENV_TOOL_KEYS=" DEVBOX_GATE_PASSWORD DEVBOX_ALERT_URL HCLOUD_TOKEN DEVBOX_DEPLOY_SSH_KEY TAILSCALE_AUTHKEY "

# ── the deployment directory ─────────────────────────────────────────────────
#
# devbox holds code and no state. Every file below is read from the directory
# DEVBOX_DEPLOY_DIR names, which ./deploy in a deployment directory sets to its
# own path. A run with none set is refused rather than given a default: a
# default would be a path into one operator's machine.
INFRA_DEPLOY_DIR=""
INFRA_TARGETS_DIR=""
INFRA_ENV_FILE=""
INFRA_ENV_MASTER=""
infra_deploy_dir() {
  local dir="${DEVBOX_DEPLOY_DIR-}"
  local hint="run ./deploy in a deployment directory, or create one: infra/deploy init <dir>"
  [ -n "$dir" ] || die 2 "DEVBOX_DEPLOY_DIR is not set. $hint"
  [ -d "$dir" ] || die 2 "DEVBOX_DEPLOY_DIR names $dir, which is not a directory. $hint"
  INFRA_DEPLOY_DIR="$(cd "$dir" && pwd -P)" || die 2 "cannot enter DEVBOX_DEPLOY_DIR $dir. $hint"
  INFRA_TARGETS_DIR="$INFRA_DEPLOY_DIR/targets"
  INFRA_ENV_FILE="$INFRA_DEPLOY_DIR/.env.production"
  INFRA_ENV_MASTER="$INFRA_DEPLOY_DIR/.env.example"
}

# The words infra/deploy takes as a command. A target of one of these names
# could never be deployed by name, so it is refused as a target.
INFRA_COMMANDS=" init secrets client-env drain undrain drain-status restart "

# ── target names ─────────────────────────────────────────────────────────────

# Every name in targets/, one per line, in name order. The glob skips the
# template's example.env.example.
infra_target_names() {
  local f
  for f in "$INFRA_TARGETS_DIR"/*.env; do
    [ -e "$f" ] || continue
    f="${f##*/}"
    printf '%s\n' "${f%.env}"
  done
}

# Refuse a name that is not a target, before anything reaches a host.
infra_targets_check() {
  local name seen=" " available
  available="$(infra_target_names | tr '\n' ' ')"
  available="${available% }"
  for name in "$@"; do
    # The rule DEVBOX_TARGETS applies in .devbox.env, so every file here is a
    # name a client can list.
    [[ "$name" =~ ^[a-z0-9]+$ ]] || die 2 "refusing the target '$name': a target name is [a-z0-9]+"
    case "$INFRA_COMMANDS" in *" $name "*)
      die 2 "refusing the target '$name': it is a command of infra/deploy. Rename targets/$name.env." ;;
    esac
    [ -f "$INFRA_TARGETS_DIR/$name.env" ] || die 2 "no $INFRA_TARGETS_DIR/$name.env. Targets: ${available:-none}"
    case "$seen" in *" $name "*) die 2 "the target $name is named twice" ;; esac
    seen="$seen$name "
  done
}

# Sets INFRA_SELECTED from `all` or a comma-separated list, as the deploy
# workflow's input and `infra/deploy client-env --targets` give it.
INFRA_SELECTED=()
infra_targets_select() {
  local list="$1"
  INFRA_SELECTED=()
  if [ "$list" = all ]; then
    mapfile -t INFRA_SELECTED < <(infra_target_names)
    [ "${#INFRA_SELECTED[@]}" -gt 0 ] || die 2 "$INFRA_TARGETS_DIR holds no <name>.env file"
    return 0
  fi
  [[ "$list" =~ ^[a-z0-9]+(,[a-z0-9]+)*$ ]] \
    || die 2 "refusing the target list '$list': write all, or names of [a-z0-9]+ separated by commas, with no spaces"
  IFS=, read -r -a INFRA_SELECTED <<<"$list"
  infra_targets_check "${INFRA_SELECTED[@]}"
}

# ── one target file ──────────────────────────────────────────────────────────

# The keys infra/ reads from a target file, beside what deploy.sh reads.
#
#   DEVBOX_GATE_ADDRESS  the address a client dials for the gate, which the
#                        .devbox.env line names. Empty: infra/deploy prints the
#                        address ssh -G resolves DEVBOX_DEPLOY_HOST to.
#   DEVBOX_CI_ADDRESS    the IPv4 address the deploy workflow reaches the host at
#   DEVBOX_HOST_KEY      the host's ed25519 public key line, `ssh-ed25519 <base64>`
#   DEVBOX_HOST_KEY_PIN  its SHA256 fingerprint, as ssh-keygen -lf prints it
#
# The deploy workflow joins a VPN for a CI address in a private or a
# CGNAT range, and builds its known_hosts from the key line. A client pins the
# fingerprint. So the two are recorded together and checked against each other:
# a pasted pair from two keys would let CI trust one key while every developer
# refuses the host for showing it.
INFRA_TARGET_KEYS=" DEVBOX_DEPLOY_HOST DEVBOX_FIREWALL DEVBOX_GATE_ADDRESS DEVBOX_CI_ADDRESS DEVBOX_HOST_KEY DEVBOX_HOST_KEY_PIN "

# What deploy.sh reads by name, beside DEVBOX_DEPLOY_HOST and DEVBOX_FIREWALL.
# tests/test-infra-deploy.sh compares this list with deploy.sh's own, so a key
# deploy.sh learns cannot be refused here without that test failing.
INFRA_DEPLOY_SH_KEYS=" DEVBOX_WORKSPACE_IMAGE DEVBOX_FEATURES DEVBOX_EXTRA_DOCKERFILE DEVBOX_TOTAL_TOKENS DEVBOX_MAX_JOBS DEVBOX_WORKSPACE_MEMORY DEVBOX_MAX_GRANT_SECONDS DEVBOX_PG_MAX_CONNECTIONS DEVBOX_VOLUME_GC_MIN_AGE_HOURS DEVBOX_RESCUE_TRIGGER_PCT DEVBOX_RESCUE_TARGET_PCT DEVBOX_RESCUE_KEEP_RECENT DEVBOX_HOLD_PREP_SECONDS DEVBOX_IDLE_CPUS DEVBOX_CPU_LIMIT DEVBOX_MEMORY_HEADROOM DEVBOX_WORKSPACE_MEMORY_HIGH DEVBOX_HEALTH_SWAP_MAX_PCT DEVBOX_HEALTH_DISK_MAX_PCT DEVBOX_SWAP_SIZE DEVBOX_ADMISSION DEVBOX_ADMIT_SETTLE DEVBOX_ADMIT_BUSY_DELAY DEVBOX_ADMIT_CPU_IDLE DEVBOX_ADMIT_MEMORY_PRESSURE DEVBOX_ADMIT_IO_PRESSURE "

# The DEVBOX_ build arguments a fragment declares, space padded. deploy.sh fills
# one from the target key of the same name, and ignores such a key when no
# selected fragment declares it, so a pin for a feature a target leaves out is
# not a typo.
infra_build_arg_keys() {
  local extra="$1" f out=" "
  local -a files=()
  for f in "$ROOT/server/workspace/Dockerfile.base" "$ROOT/server/workspace/features/"*.Dockerfile "$extra"; do
    [ -n "$f" ] && [ -f "$f" ] && files+=("$f")
  done
  if [ "${#files[@]}" -gt 0 ]; then
    # deploy.sh's own parse of an ARG line (collect_args).
    out=" $(awk 'toupper($1) == "ARG" { n = $2; sub(/=.*/, "", n); print n }' "${files[@]}" | tr '\n' ' ')"
  fi
  printf '%s' "$out"
}

# A dotted IPv4 address, each part 0 to 255.
infra_ipv4_ok() {
  local part
  local -a parts=()
  [[ "${1-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a parts <<<"$1"
  for part in "${parts[@]}"; do
    [ "$((10#$part))" -le 255 ] || return 1
  done
}

# The SHA256 fingerprint of one public key line, or a non-zero exit.
infra_key_fingerprint() {
  local fp
  command -v ssh-keygen >/dev/null 2>&1 || die 2 "ssh-keygen is not installed, and it checks DEVBOX_HOST_KEY against DEVBOX_HOST_KEY_PIN"
  # ssh-keygen's own message names "(stdin)", not the file; the caller's names it.
  fp="$(ssh-keygen -lf - <<<"$1" 2>/dev/null)" || return 1
  read -r _ fp _ <<<"$fp"
  printf '%s' "$fp"
}

# Read targets/$1.env and check every key infra/ reads. Sets TARGET_FILE,
# TARGET_DEPLOY_HOST, TARGET_FIREWALL, TARGET_GATE_ADDRESS, TARGET_CI_ADDRESS,
# TARGET_HOST_KEY and TARGET_HOST_KEY_PIN. A value may be empty here: each
# caller refuses the empty value it cannot work without, by name.
#
# Sourced in a subshell with every DEVBOX_ name unset first, as deploy.sh reads
# the same file, so a key the operator's shell exported never stands in for a
# missing line.
# shellcheck disable=SC2034  # the TARGET_ values are read by the callers
infra_target_read() {
  local name="$1" file out key known fp
  local -a kv=()
  file="$INFRA_TARGETS_DIR/$name.env"
  TARGET_FILE="$file"
  # The trailing dot keeps an empty last value: a command substitution strips
  # every trailing newline.
  out="$(
    set -euo pipefail
    while IFS= read -r _n; do unset -v "$_n" || true; done < <(compgen -v DEVBOX_ || true)
    # shellcheck source=/dev/null
    . "$file" >/dev/null
    printf '%s\n' "${DEVBOX_DEPLOY_HOST:-}" "${DEVBOX_FIREWALL:-}" "${DEVBOX_GATE_ADDRESS:-}" \
      "${DEVBOX_CI_ADDRESS:-}" "${DEVBOX_HOST_KEY:-}" "${DEVBOX_HOST_KEY_PIN:-}" "${DEVBOX_EXTRA_DOCKERFILE:-}"
    { compgen -v DEVBOX_ || true; } | tr '\n' ' '
    printf '\n.'
  )" || die 2 "reading $file failed; it is plain KEY=value shell and must not exit non-zero"
  mapfile -t kv <<<"${out%$'\n.'}"
  [ "${#kv[@]}" -eq 8 ] || die 2 "$file sets a value that holds a newline"

  # A key nothing reads is a typo, or a value that silently does nothing. deploy.sh
  # cannot tell one from a pin no selected fragment asks for, so it drops both,
  # and infra/ refuses here what no reader at all would take.
  known="$INFRA_TARGET_KEYS$INFRA_DEPLOY_SH_KEYS$(infra_build_arg_keys "${kv[6]}")"
  for key in ${kv[7]}; do
    case "$known" in *" $key "*) ;; *)
      die 2 "$file sets $key, which neither infra/, deploy.sh nor a fragment under server/workspace/ reads. Fix the name, or remove the line." ;;
    esac
  done

  TARGET_DEPLOY_HOST="${kv[0]}"
  TARGET_FIREWALL="${kv[1]}"
  TARGET_GATE_ADDRESS="${kv[2]}"
  TARGET_CI_ADDRESS="${kv[3]}"
  TARGET_HOST_KEY="${kv[4]}"
  TARGET_HOST_KEY_PIN="${kv[5]}"

  # A subset of the address rule of client/libexec/devbox-transport, so a value
  # accepted here is one a client accepts in DEVBOX_TARGET_<NAME>. A user is never
  # part of it: the client refuses one, because its user is always devbox-gate.
  if [ -n "$TARGET_GATE_ADDRESS" ] && [[ ! "$TARGET_GATE_ADDRESS" =~ ^[A-Za-z0-9.-]+(:[1-9][0-9]{0,4})?$ ]]; then
    die 2 "refusing DEVBOX_GATE_ADDRESS '$TARGET_GATE_ADDRESS' from $file: write the address a client dials, or address:port"
  fi
  if [ -n "$TARGET_CI_ADDRESS" ] && ! infra_ipv4_ok "$TARGET_CI_ADDRESS"; then
    die 2 "refusing DEVBOX_CI_ADDRESS '$TARGET_CI_ADDRESS' from $file: it is the IPv4 address the deploy workflow reaches the host at"
  fi
  if [ -n "$TARGET_HOST_KEY" ] && [[ ! "$TARGET_HOST_KEY" =~ ^ssh-ed25519\ AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+/]+={0,2}$ ]]; then
    die 2 "refusing DEVBOX_HOST_KEY from $file: it is the line 'ssh-ed25519 <base64>' of the host's ed25519 public key, with no comment"
  fi
  if [ -n "$TARGET_HOST_KEY_PIN" ] && ! devbox_hostkey_pin_ok "$TARGET_HOST_KEY_PIN"; then
    die 2 "refusing DEVBOX_HOST_KEY_PIN '$TARGET_HOST_KEY_PIN' from $file: a pin is SHA256:<43 characters>, as ssh-keygen -lf prints it"
  fi
  if [ -n "$TARGET_HOST_KEY" ] && [ -z "$TARGET_HOST_KEY_PIN" ]; then
    die 2 "$file sets DEVBOX_HOST_KEY and no DEVBOX_HOST_KEY_PIN. Record both lines ./deploy $name prints."
  fi
  if [ -z "$TARGET_HOST_KEY" ] && [ -n "$TARGET_HOST_KEY_PIN" ]; then
    die 2 "$file sets DEVBOX_HOST_KEY_PIN and no DEVBOX_HOST_KEY. Record both lines ./deploy $name prints."
  fi
  if [ -n "$TARGET_HOST_KEY" ]; then
    fp="$(infra_key_fingerprint "$TARGET_HOST_KEY")" \
      || die 2 "ssh-keygen cannot read DEVBOX_HOST_KEY in $file as a public key"
    [ "$fp" = "$TARGET_HOST_KEY_PIN" ] \
      || die 2 "DEVBOX_HOST_KEY in $file has the fingerprint $fp, and DEVBOX_HOST_KEY_PIN says $TARGET_HOST_KEY_PIN. The two lines come from two keys. Record both lines ./deploy $name prints."
  fi
}

# The target's DEVBOX_DEPLOY_HOST, as infra/deploy hands it to ssh and the deploy
# workflow writes it into a Host line of its ssh config. deploy.sh's host class:
# both use the value before deploy.sh checks it, and a leading dash is an ssh
# option, so -oProxyCommand= would run a command on this machine.
infra_deploy_host_check() {
  [ -n "$TARGET_DEPLOY_HOST" ] || die 2 "$TARGET_FILE sets no DEVBOX_DEPLOY_HOST. Set it to the operator's root ssh destination, such as root@<address>, once the host exists."
  case "$TARGET_DEPLOY_HOST" in
    -*|*[!A-Za-z0-9._@-]*) die 2 "refusing DEVBOX_DEPLOY_HOST '$TARGET_DEPLOY_HOST' from $TARGET_FILE: allowed characters are A-Za-z0-9._@-, and it may not start with a dash" ;;
  esac
}

# ── .env.production ──────────────────────────────────────────────────────────
#
# Read as DATA by the parser the client reads .devbox.env with, never sourced.
# The client strips one pair of outer quotes from DEVBOX_GATE_PASSWORD, so the
# host must get the value that parser makes of the same line, or a quoted
# password in both files would set one value and send another.
#
# The keys the file may hold are the tool's own, and every key of the deployment
# directory's .env.example, the master, where an operator may add a block of
# their own. Any other key is a typo and is refused by name.
#
# Sets GATE_PASSWORD and ALERT_URL, INFRA_ENV (every key the file
# sets, to its value) and INFRA_ENV_ORDER (those keys in file order).
declare -A INFRA_ENV=()
INFRA_ENV_ORDER=()
# shellcheck disable=SC2034  # the values are read by the callers
infra_env_read() {
  local env_mode keys out line
  [ -f "$INFRA_ENV_FILE" ] \
    || die 2 "no $INFRA_ENV_FILE. infra/deploy init writes one in a new deployment directory. In a fresh clone of one, copy it from where the operator keeps it, at mode 0600."
  keys="$INFRA_ENV_TOOL_KEYS"
  if [ -f "$INFRA_ENV_MASTER" ]; then
    keys="$keys$(sed -nE 's/^([A-Z_][A-Z0-9_]*)=.*/\1/p' "$INFRA_ENV_MASTER" | tr '\n' ' ')"
  fi
  # A value exported by the operator's shell never stands in for a missing line,
  # and the tool's own keys never reach the environment of deploy.sh or ssh: each
  # is unset here, and no value is exported. The file is parsed in a subshell,
  # with every key unset, so a key such as PATH in an operator's block sets
  # nothing in this shell, and a value lives only in INFRA_ENV. The parser reads
  # one line per key, so a value holds no newline, and a key holds no `=`.
  for line in $INFRA_ENV_TOOL_KEYS; do unset -v "$line"; done
  out="$(
    for _k in $keys; do unset -v "$_k"; done
    devbox_kv_parse "$INFRA_ENV_FILE" "$keys" || exit 2
    for _k in $DEVBOX_KV_SEEN; do printf '%s=%s\n' "$_k" "${!_k}"; done
  )" || die 2 "$INFRA_ENV_FILE was refused (the line is named above)"
  INFRA_ENV=()
  INFRA_ENV_ORDER=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    INFRA_ENV["${line%%=*}"]="${line#*=}"
    INFRA_ENV_ORDER+=("${line%%=*}")
  done <<<"$out"
  GATE_PASSWORD="${INFRA_ENV[DEVBOX_GATE_PASSWORD]-}"
  ALERT_URL="${INFRA_ENV[DEVBOX_ALERT_URL]-}"
  env_mode="$(stat -c %a "$INFRA_ENV_FILE" 2>/dev/null || stat -f %Lp "$INFRA_ENV_FILE")"
  [[ "$env_mode" =~ 00$ ]] || die 2 "$INFRA_ENV_FILE is mode $env_mode, so other users on this laptop can read the gate password. Run chmod 600 on it."
  # The watchdog's own rule for the file (devbox-runner, watchdog_alert_send). A
  # URL it would refuse is refused here, at deploy time, rather than in the
  # journal at the first alert that does not go out.
  if [ -n "$ALERT_URL" ]; then
    case "$ALERT_URL" in
      https://*) ;;
      *) die 2 "DEVBOX_ALERT_URL in $INFRA_ENV_FILE is not an https URL, and the watchdog posts only to one" ;;
    esac
    case "$ALERT_URL" in
      *'"'*|*\\*|*[[:space:]]*) die 2 "DEVBOX_ALERT_URL in $INFRA_ENV_FILE holds a quote, a backslash or a space, which the watchdog refuses" ;;
    esac
  fi
}

infra_env_require_gate_password() {
  [ -n "$GATE_PASSWORD" ] || die 2 "$INFRA_ENV_FILE sets no DEVBOX_GATE_PASSWORD"
  [ "${#GATE_PASSWORD}" -ge 32 ] \
    || die 2 "DEVBOX_GATE_PASSWORD in $INFRA_ENV_FILE has ${#GATE_PASSWORD} characters, and it needs 32 or more"
}
