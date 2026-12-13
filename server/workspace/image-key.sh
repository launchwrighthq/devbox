#!/bin/bash
# The image key: the sha256 a workspace image carries as its devbox.dockerfile
# label, over the rendered Dockerfile and its build arguments.
#
#   image-key.sh build-args          NAME=VALUE lines on stdin; prints the
#                                    --build-arg string of a docker build
#   image-key.sh key <dockerfile>    NAME=VALUE lines on stdin; prints the key
#   image-key.sh release <out-dir>   renders the release image from
#                                    release.features and release.args, writes
#                                    <out-dir>/Dockerfile and <out-dir>/build-args
#                                    (NAME=VALUE lines), and prints its key
#
# deploy.sh, the workspace-image workflow and tools/export-client.sh all ask
# this file. A deployed host compares the label of its image with the key its
# deploy computes, and rebuilds on any difference, so a second copy of this
# formula that drifted by one byte rebuilds every host's image on its next
# deploy, the build that took most of a deploy's wall clock. The release export
# compares the key of release.image with the key of the files as they are now,
# and a drifted copy there ships a digest built from other fragments.
#
# Exit: 0 printed, 2 a refused input, 1 a broken step.
set -euo pipefail

WS="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

die() { echo "image-key.sh: $*" >&2; exit 2; }

# NAME=VALUE lines from stdin into PAIR_NAME and PAIR_VALUE, in order. The value
# class is deploy.sh's build-arg class: each value is single-quoted into a
# remote `docker build` string, so a quote, a space or a dollar in it would be
# shell text on the host.
PAIR_NAME=()
PAIR_VALUE=()
read_pairs() {
  local line name value
  while IFS= read -r line || [ -n "$line" ]; do
    name="${line%%=*}"
    value="${line#*=}"
    [ "$name" != "$line" ] || die "a build argument line '$line' is not NAME=VALUE"
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "build argument name '$name' is not a shell name"
    case "$value" in
      "") ;;
      -*|*[!A-Za-z0-9._:+~/=-]*)
        die "build argument $name: allowed characters are A-Za-z0-9._:+~/=-, and it may not start with a dash" ;;
    esac
    PAIR_NAME+=("$name")
    PAIR_VALUE+=("$value")
  done
}

# The string deploy.sh pastes into its remote build line and hashes into the
# key. An empty value is left out: a deploy leaves an optional argument to its
# fragment's default, and the key of that build has always been computed
# without it.
build_arg_str() {
  local i out=""
  for i in "${!PAIR_NAME[@]}"; do
    [ -n "${PAIR_VALUE[$i]}" ] || continue
    out="$out --build-arg '${PAIR_NAME[$i]}=${PAIR_VALUE[$i]}'"
  done
  printf '%s' "$out"
}

image_key() {
  local dockerfile="$1"
  [ -r "$dockerfile" ] || die "cannot read the Dockerfile $dockerfile"
  { cat "$dockerfile"; printf '%s\n' "$(build_arg_str)"; } | sha256sum | cut -d' ' -f1
}

# The release image: every feature release.features names, with the pins of
# release.args. Each pin follows the rule of a deployment config, so the key
# equals the one deploy.sh computes for the same feature list and the same
# pins: an argument is filled only when its name starts with DEVBOX_, a
# defaultless one must be filled, and a pin no fragment declares is refused. A
# pin that nothing reads is a pin nobody updates, and it would read as part of
# the image while it changed nothing.
release() {
  local out="$1" features_file="$WS/release.features" args_file="$WS/release.args"
  local FEAT="server/workspace/release.features" ARGS="server/workspace/release.args"
  local line names="" decl name i j found
  local -a features=() arg_name=() arg_required=() set_name=() set_value=() seen=()
  [ -n "$out" ] || die "usage: image-key.sh release <out-dir>"
  [ -r "$features_file" ] || die "no $FEAT, the feature list of the release image"
  [ -r "$args_file" ] || die "no $ARGS, the build arguments of the release image"

  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || die "$FEAT holds an empty line; it is one line of feature names"
    [ -z "$names" ] || die "$FEAT holds more than one line; it is one line of feature names"
    names="$line"
  done <"$features_file"
  read -r -a features <<<"$names"
  [ "${#features[@]}" -gt 0 ] || die "$FEAT names no feature"

  mkdir -p "$out"
  bash "$WS/render.sh" "$WS/features" "$WS/Dockerfile.base" "${features[@]}" >"$out/Dockerfile" \
    || die "render.sh refused the features of $FEAT (its message is above)"

  # The ARG lines of the rendered file are the ARG lines of the base and then
  # of each fragment in order, which is the order deploy.sh collects them in.
  while read -r decl; do
    name="${decl%%=*}"
    case " ${arg_name[*]-} " in *" $name "*) continue ;; esac
    arg_name+=("$name")
    if [ "$name" = "$decl" ]; then arg_required+=(1); else arg_required+=(0); fi
  done < <(awk 'toupper($1) == "ARG" { print $2 }' "$out/Dockerfile")

  read_pairs <"$args_file"
  for i in "${!PAIR_NAME[@]}"; do
    name="${PAIR_NAME[$i]}"
    case " ${seen[*]-} " in *" $name "*) die "$ARGS sets $name twice" ;; esac
    seen+=("$name")
    [ "${name#DEVBOX_}" != "$name" ] \
      || die "$ARGS sets $name; only a DEVBOX_-named argument is filled, as in a deployment config"
    case " ${arg_name[*]-} " in
      *" $name "*) ;;
      *) die "$ARGS sets $name, which no fragment of $FEAT declares" ;;
    esac
    [ -n "${PAIR_VALUE[$i]}" ] || die "$ARGS sets $name to an empty value"
  done
  set_name=(${PAIR_NAME[@]+"${PAIR_NAME[@]}"})
  set_value=(${PAIR_VALUE[@]+"${PAIR_VALUE[@]}"})

  # The pairs again, in the order of the ARG lines rather than of the file, so
  # the key is the one a deploy of these pins computes.
  PAIR_NAME=()
  PAIR_VALUE=()
  for i in "${!arg_name[@]}"; do
    found=""
    for j in "${!set_name[@]}"; do
      [ "${set_name[$j]}" = "${arg_name[$i]}" ] && { found="${set_value[$j]}"; break; }
    done
    if [ -z "$found" ]; then
      [ "${arg_required[$i]}" = 0 ] \
        || die "$ARGS sets no ${arg_name[$i]}, which a fragment of $FEAT declares with no default, and that fragment refuses to build without it"
      continue
    fi
    PAIR_NAME+=("${arg_name[$i]}")
    PAIR_VALUE+=("$found")
  done
  : >"$out/build-args"
  for i in "${!PAIR_NAME[@]}"; do
    printf '%s=%s\n' "${PAIR_NAME[$i]}" "${PAIR_VALUE[$i]}" >>"$out/build-args"
  done
  image_key "$out/Dockerfile"
}

case "${1-}" in
  build-args) [ "$#" -eq 1 ] || die "usage: image-key.sh build-args"
              read_pairs; build_arg_str; printf '\n' ;;
  key)        [ "$#" -eq 2 ] || die "usage: image-key.sh key <dockerfile>"
              read_pairs; image_key "$2" ;;
  release)    [ "$#" -eq 2 ] || die "usage: image-key.sh release <out-dir>"
              release "$2" ;;
  *)          die "usage: image-key.sh build-args | key <dockerfile> | release <out-dir>" ;;
esac
