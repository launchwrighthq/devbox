#!/bin/bash
# The four features a project that tests with pnpm, Prometheus rules,
# Playwright and docker compose needs: pnpm, promtool, playwright-deps and
# docker. A project whose DEVBOX_REQUIRES names one of these tokens is refused
# with exit 6 by a host whose image lacks it.
#
# What this file holds, with no docker, no host and no network:
#   - each fragment renders, in the order its dependencies need, and refuses an
#     empty pin before it installs anything;
#   - each probe passes devbox-image-check's validators and reads its pin back,
#     driven through a fake ssh that answers as the image would;
#   - the two scripts the fragments write with `RUN printf` behave as their
#     callers rely on: playwright-deps against a stub linker cache, and the
#     docker feature's start script and entry point against a stub dockerd.
#
# What it cannot hold is a real build. Each fragment's downloads and apt pins
# were MEASURED in debian:trixie-slim and node:22-trixie-slim, and
# the fragments' comments carry those numbers.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
WS="$REPO/server/workspace"
FEATURES="$WS/features"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# A fragment with its comment lines dropped. Prose naming a package must never
# satisfy a case below.
code_of() { grep -v '^[[:space:]]*#' "$FEATURES/$1.Dockerfile"; }
# The ARG lines of a fragment, as `NAME` or `NAME=default`, one per line.
args_of() { awk 'toupper($1) == "ARG" { print $2 }' "$FEATURES/$1.Dockerfile"; }

# The script a fragment writes with `RUN printf '%s\n' '<line>' ... >$2`,
# rebuilt by running that same printf in bash. Read out of the fragment rather
# than copied here, so the script under test is the one the image gets.
fragment_script() {
  awk -v target=">$2" '
    /^RUN printf / { inside = 1; buf = substr($0, 5) "\n"; next }
    inside && index($0, target) { printf "%s", buf; found = 1; exit }
    inside { buf = buf $0 "\n" }
    END { if (!found) exit 1 }
  ' "$FEATURES/$1.Dockerfile" | bash
}

out=""; rc=0
render() {
  out="$(bash "$WS/render.sh" "$FEATURES" "$WS/Dockerfile.base" "$@" 2>"$TMP/render.err")"
  rc=$?
  return 0
}

# ── every feature is whole and renders ───────────────────────────────────────
for f in pnpm promtool playwright-deps docker; do
  assert_ok "$f has a fragment" test -r "$FEATURES/$f.Dockerfile"
  assert_ok "$f has a probe beside it" test -r "$FEATURES/$f.probe"
done
render node pnpm promtool playwright-deps docker
assert_eq "0" "$rc" "render.sh renders node, pnpm, promtool, playwright-deps and docker together"
assert_ok "the rendered file carries the pnpm layer" contains "corepack install -g" "$out"
assert_ok "and the promtool layer" contains "prometheus/prometheus/releases/download" "$out"
assert_ok "and the playwright-deps layer" contains "libnss3" "$out"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "and the docker layer" contains '"docker.io=${DEVBOX_DOCKER_VERSION}*"' "$out"

# A fragment may not declare FROM or CMD, because the last one in the rendered
# file wins and a workspace has to come up on the base's blocking CMD. docker is
# the one fragment with an ENTRYPOINT, and it execs that CMD. A second
# ENTRYPOINT would replace it and the workspace would lose its dockerd.
for f in "$FEATURES"/*.Dockerfile; do
  n="${f##*/}"
  assert_fail "$n declares no FROM and no CMD" grep -qiE '^[[:space:]]*(FROM|CMD)[[:space:]]' "$f"
done
assert_eq "docker.Dockerfile" "$(grep -liE '^[[:space:]]*ENTRYPOINT[[:space:]]' "$FEATURES"/*.Dockerfile | sed 's#.*/##')" \
  "docker is the only fragment that declares an ENTRYPOINT"
assert_ok "and its entry point is the script that execs the CMD" \
  grep -qxF 'ENTRYPOINT ["/usr/local/sbin/devbox-entrypoint"]' "$FEATURES/docker.Dockerfile"

# ── the pins: required, named for the deployment key, refused when empty ─────
#
# deploy.sh reads the ARG lines out of the fragments it selected, and a pin with
# no default is one the deployment must supply. An unset build argument expands
# to an empty string, which turns `pnpm@${V}` into the latest pnpm of the day.
assert_eq "DEVBOX_PNPM_VERSION" "$(args_of pnpm)" "pnpm takes one pin, DEVBOX_PNPM_VERSION, with no default"
assert_eq "DEVBOX_PROMTOOL_VERSION DEVBOX_PROMTOOL_SHA256" "$(args_of promtool | tr '\n' ' ' | sed 's/ $//')" \
  "promtool takes its version and the tarball's sha256, both with no default"
assert_eq "DEVBOX_DOCKER_VERSION DEVBOX_DOCKER_COMPOSE_VERSION" "$(args_of docker | tr '\n' ' ' | sed 's/ $//')" \
  "docker takes the engine and the compose plugin versions, both with no default"
for a in DEVBOX_PNPM_VERSION:pnpm DEVBOX_PROMTOOL_VERSION:promtool DEVBOX_PROMTOOL_SHA256:promtool \
         DEVBOX_DOCKER_VERSION:docker DEVBOX_DOCKER_COMPOSE_VERSION:docker; do
  assert_ok "${a#*:} refuses an empty ${a%%:*} before it installs anything" \
    grep -qF "test -n \"\$${a%%:*}\" || {" "$FEATURES/${a#*:}.Dockerfile"
done
# playwright-deps pins the browser build it proves the libraries against, inside
# the fragment, because the package list is only true for that build. Each ARG
# carries a default, so no deployment key is required, and none is DEVBOX_-named,
# so no deployment key can silently move it away from the list.
assert_fail "playwright-deps declares no ARG a deployment must fill" \
  grep -qE '^ARG DEVBOX_|^ARG [A-Z_]+$' "$FEATURES/playwright-deps.Dockerfile"
shell_build="$(args_of playwright-deps | sed -n 's/^PLAYWRIGHT_SHELL_VERSION=//p')"
assert_ok "playwright-deps pins a headless shell build" test -n "$shell_build"
assert_eq "playwright-deps=$shell_build" "$(grep -v '^#' "$FEATURES/playwright-deps.probe")" \
  "the probe reads back exactly the build the fragment pins"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "and the download is checked against the pinned sha256 before it is used" \
  contains 'echo "${PLAYWRIGHT_SHELL_SHA256}  $tmp/shell.zip" | sha256sum -c -' "$(code_of playwright-deps)"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "promtool's tarball is checked against the deployment's sha256" \
  contains 'echo "${DEVBOX_PROMTOOL_SHA256}  /tmp/prometheus.tar.gz" | sha256sum -c -' "$(code_of promtool)"

# ── pnpm ─────────────────────────────────────────────────────────────────────
#
# corepack ships inside Node 22, so pnpm needs node before it, and the guard
# names that fix rather than failing at `corepack: not found`.
assert_ok "pnpm names the node feature when corepack is missing" \
  contains "the pnpm feature needs the node feature before it in DEVBOX_FEATURES" "$(code_of pnpm)"
# The dev user runs the gate. corepack kept a pnpm prepared as root under /root,
# and the dev user's first call downloaded it again, MEASURED.
assert_ok "pnpm keeps corepack's downloads in one shared directory" \
  contains "ENV COREPACK_HOME=/usr/local/share/corepack" "$(code_of pnpm)"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "which the dev user owns" contains 'chown -R dev:dev "$COREPACK_HOME"' "$(code_of pnpm)"
assert_ok "and corepack never stops a gate to ask before a download" \
  contains "COREPACK_ENABLE_DOWNLOAD_PROMPT=0" "$(code_of pnpm)"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "the build fails when the pnpm it warmed up is not the pin" \
  contains 'test "$(cd / && pnpm --version)" = "$DEVBOX_PNPM_VERSION"' "$(code_of pnpm)"

# ── playwright-deps: the package list ────────────────────────────────────────
#
# Playwright 1.65.0's nativeDeps table, the chromium entry for debian13-x64.
# MEASURED: with these 21 packages, `ldd` on headless shell
# 158.0.8127.18 names no library "not found".
for p in libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64 \
         libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 \
         libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2; do
  assert_ok "playwright-deps installs $p" grep -qxF "      $p \\" "$FEATURES/playwright-deps.Dockerfile"
done
# Libraries only. The tools entry of the same table is an X server and fonts,
# and a headless shell needs neither.
assert_fail "and no X server" contains "xvfb" "$(code_of playwright-deps)"
# The dollar expressions are fragment source text under test, never expanded here.
# shellcheck disable=SC2016
assert_ok "the build stops when ldd names a library no package provides" \
  contains 'if grep "not found" "$tmp/ldd"; then' "$(code_of playwright-deps)"

# ── playwright-deps: the check, against a stub linker cache ──────────────────
#
# The check a probe and a project run reads the library names the build-time ldd
# recorded and asks the linker cache for each. It is driven here with its two
# absolute paths moved into the fixture, and a stub ldconfig that prints the
# cache in ldconfig's own format.
PWD_DIR="$TMP/pwdeps"
mkdir -p "$PWD_DIR/share" "$PWD_DIR/sbin"
fragment_script playwright-deps /usr/local/bin/playwright-deps >"$TMP/pwdeps.raw"
assert_ok "the fragment writes the playwright-deps script" grep -q 'ldconfig -p' "$TMP/pwdeps.raw"
assert_ok "and reads ldconfig by its path, which a login shell's PATH for dev lacks" \
  grep -qF '/sbin/ldconfig -p' "$TMP/pwdeps.raw"
sed -e "s#/usr/local/share/devbox/playwright-deps#$PWD_DIR/share#" -e "s#/sbin/ldconfig#$PWD_DIR/sbin/ldconfig#" \
  "$TMP/pwdeps.raw" >"$TMP/playwright-deps"
chmod +x "$TMP/playwright-deps"
assert_fail "the copy under test reads no real path" grep -qE ' /usr/local/share|"/sbin/' "$TMP/playwright-deps"
printf '%s\n' "$shell_build" >"$PWD_DIR/share/shell-version"
printf '%s\n' libnss3.so libgbm.so.1 libasound.so.2 >"$PWD_DIR/share/sonames"
cat >"$PWD_DIR/sbin/ldconfig" <<'STUB'
#!/bin/sh
echo "4 libs found in cache \`/etc/ld.so.cache'"
for so in $FAKE_CACHE; do
  printf '\t%s (libc6,x86-64) => /lib/x86_64-linux-gnu/%s\n' "$so" "$so"
done
STUB
chmod +x "$PWD_DIR/sbin/ldconfig"

pw_out="$(FAKE_CACHE="libc.so.6 libnss3.so libgbm.so.1 libasound.so.2" "$TMP/playwright-deps" --version 2>&1)"; pw_rc=$?
assert_eq "0" "$pw_rc" "playwright-deps exits 0 when every recorded library is in the cache"
assert_ok "and prints the browser build, which is what the probe compares" contains "$shell_build" "$pw_out"
assert_ok "and how many libraries it checked" contains "all 3 shared libraries" "$pw_out"
pw_out="$(FAKE_CACHE="libc.so.6 libnss3.so libasound.so.2" "$TMP/playwright-deps" --version 2>&1)"; pw_rc=$?
assert_eq "1" "$pw_rc" "playwright-deps exits 1 when one recorded library is gone"
assert_ok "and names it" contains "libgbm.so.1" "$pw_out"
assert_fail "and never prints the build, so the version probe fails" contains "$shell_build" "$pw_out"
# A name that is a prefix of another must not pass for it: the cache has
# libnss3.so.1 and the browser needs libnss3.so.
pw_out="$(FAKE_CACHE="libnss3.so.1 libgbm.so.1 libasound.so.2" "$TMP/playwright-deps" 2>&1)"; pw_rc=$?
assert_eq "1" "$pw_rc" "a cache entry that only starts with the needed name does not satisfy it"

# ── the docker feature's two scripts ─────────────────────────────────────────
#
# devbox-dockerd starts nothing outside a user namespace, so a probe or a
# check-requires run under plain runc does not try to start a daemon it cannot
# run. Under sysbox-runc it execs dockerd with the argv reconcile treats as
# furniture.
DK="$TMP/docker"
mkdir -p "$DK/bin" "$DK/run"
fragment_script docker /usr/local/sbin/devbox-dockerd >"$TMP/dockerd.raw"
fragment_script docker /usr/local/sbin/devbox-entrypoint >"$TMP/entry.raw"
assert_ok "the fragment writes the dockerd start script" grep -q '^exec dockerd ' "$TMP/dockerd.raw"
assert_ok "and the entry point" grep -qxF 'exec "$@"' "$TMP/entry.raw"
sed -e "s#/proc/self/uid_map#$DK/uid_map#" -e "s#/var/log/devbox-dockerd.log#$DK/dockerd.log#g" \
  -e "s#/var/run/docker.pid#$DK/run/docker.pid#" -e "s#/var/run/docker/containerd/containerd.pid#$DK/run/containerd.pid#" \
  "$TMP/dockerd.raw" >"$DK/devbox-dockerd"
chmod +x "$DK/devbox-dockerd"
assert_fail "the start script under test touches no real path" grep -qE '/proc/self|/var/log|/var/run/docker\.pid' "$DK/devbox-dockerd"
cat >"$DK/bin/dockerd" <<'STUB'
#!/bin/sh
printf 'dockerd %s\n' "$*" >"$DOCKERD_LOG"
STUB
chmod +x "$DK/bin/dockerd"
export DOCKERD_LOG="$DK/argv"

# Plain runc: the host's own user namespace.
printf '         0          0 4294967295\n' >"$DK/uid_map"
: >"$DOCKERD_LOG"
PATH="$DK/bin:$PATH" "$DK/devbox-dockerd"; d_rc=$?
assert_eq "0" "$d_rc" "outside a user namespace the start script exits 0"
assert_eq "" "$(cat "$DOCKERD_LOG")" "and starts no dockerd"
assert_ok "and says why in its log" grep -q "not under sysbox-runc" "$DK/dockerd.log"

# sysbox-runc: root inside maps to an unprivileged host uid. A stale pid file
# from before a restart is removed first, or dockerd refuses to start over it.
printf '         0     165536      65536\n' >"$DK/uid_map"
: >"$DOCKERD_LOG"; : >"$DK/run/docker.pid"; : >"$DK/run/containerd.pid"
PATH="$DK/bin:$PATH" "$DK/devbox-dockerd"; d_rc=$?
assert_eq "0" "$d_rc" "inside a user namespace the start script runs dockerd"
assert_eq "dockerd --host=unix:///var/run/docker.sock --group=docker --log-level=warn" "$(cat "$DOCKERD_LOG")" \
  "with the argv reconcile matches as furniture"
assert_ok "after removing a stale docker.pid" test ! -e "$DK/run/docker.pid"
assert_ok "and a stale containerd.pid" test ! -e "$DK/run/containerd.pid"
# The argv is a contract with devbox-runner reconcile_orphans. A copy that drifts
# there makes every docker workspace an orphan finding, and --kill-orphans would
# stop its daemon.
assert_ok "devbox-runner matches that same argv as furniture" \
  grep -qF '"dockerd --host=unix:///var/run/docker.sock --group=docker --log-level=warn") continue ;;' \
  "$REPO/server/bin/devbox-runner"

# The entry point starts the daemon and becomes the CMD, so the base's bash is
# still PID 1 and still reaps and traps.
sed -e "s#/usr/local/sbin/devbox-dockerd#$DK/start-stub#" "$TMP/entry.raw" >"$DK/entry"
printf '#!/bin/sh\necho started >"%s/started"\n' "$DK" >"$DK/start-stub"
chmod +x "$DK/entry" "$DK/start-stub"
# The CMD under test expands $0 and $1 itself, in its own shell.
# shellcheck disable=SC2016
e_out="$("$DK/entry" sh -c 'echo "cmd ran as $0 $1"' arg0 arg1)"; e_rc=$?
assert_eq "0" "$e_rc" "the entry point exits with the CMD's status"
assert_eq "cmd ran as arg0 arg1" "$e_out" "and runs the CMD with its arguments intact"
for _ in $(seq 40); do [ -e "$DK/started" ] && break; sleep 0.5; done
assert_ok "after starting the daemon in the background" test -e "$DK/started"
"$DK/entry" sh -c 'exit 7'; e_rc=$?
assert_eq "7" "$e_rc" "a CMD that fails passes its own status through"

# ── the probes, through devbox-image-check ───────────────────────────────────
#
# A fake ssh answers each `docker run --rm <image> ...` as an image carrying the
# four features would. Every token of every probe passes the check's validators
# and is compared with the pin from the environment, which is how deploy.sh
# hands the pins over.
cat >"$TMP/bin/ssh" <<'STUB'
#!/bin/bash
for a in "$@"; do :; done
case "$a" in
  *"'pnpm --version"*) echo "$PIN_PNPM" ;;
  *"'promtool --version"*) echo "promtool, version $PIN_PROM (branch: HEAD, revision: 0)" ;;
  *"'playwright-deps --version"*) echo "playwright-deps: all 44 shared libraries of chromium-headless-shell $PIN_SHELL resolve" ;;
  *"'docker --version"*|*"'dockerd --version"*) echo "Docker version ${PIN_DOCKER}+dfsg1, build a72d7cd" ;;
  *"'docker-compose --version"*) echo "Docker Compose version ${PIN_COMPOSE}-4" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/ssh"
check_out=""; check_rc=0
image_check() {
  check_out="$(env PATH="$TMP/bin:$PATH" PIN_PNPM=11.22.33 PIN_PROM=4.55.66 PIN_SHELL="$shell_build" \
    PIN_DOCKER=26.1.5 PIN_COMPOSE=2.26.1 "$@" \
    bash "$REPO/server/bin/devbox-image-check" fake-host fake-image:latest pnpm promtool playwright-deps docker 2>&1)"
  check_rc=$?
  return 0
}
image_check DEVBOX_PNPM_VERSION=11.22.33 DEVBOX_PROMTOOL_VERSION=4.55.66 \
  DEVBOX_DOCKER_VERSION=26.1.5 DEVBOX_DOCKER_COMPOSE_VERSION=2.26.1
assert_eq "0" "$check_rc" "devbox-image-check accepts every probe of the four features"
for line in 'ok   pnpm reports "11.22.33", matching the pin 11.22.33' \
            'ok   promtool reports "promtool, version 4.55.66' \
            "ok   playwright-deps reports \"playwright-deps: all 44 shared libraries of chromium-headless-shell $shell_build resolve\"" \
            'ok   docker reports "Docker version 26.1.5+dfsg1' \
            'ok   dockerd reports "Docker version 26.1.5+dfsg1' \
            'ok   docker-compose reports "Docker Compose version 2.26.1-4"' \
            'ok   /usr/libexec/docker/cli-plugins/docker-compose is in the image' \
            'ok   /usr/local/sbin/devbox-dockerd is in the image' \
            'ok   /usr/local/sbin/devbox-entrypoint is in the image'; do
  assert_ok "the check reports: $line" contains "$line" "$check_out"
done

# A drifted image: pnpm answers another version. The probe is a version token,
# so it fails where a bare name would have passed.
image_check DEVBOX_PNPM_VERSION=11.22.33 DEVBOX_PROMTOOL_VERSION=4.55.66 \
  DEVBOX_DOCKER_VERSION=26.1.5 DEVBOX_DOCKER_COMPOSE_VERSION=2.26.1 PIN_PNPM=10.11.12
assert_eq "1" "$check_rc" "an image whose pnpm drifted from the pin fails the check"
assert_ok "and the failure names pnpm" contains 'FAIL pnpm reports "10.11.12"' "$check_out"

# Each unset pin is a refusal before any probe runs: an empty pin is contained
# in every version banner there is.
for k in DEVBOX_PNPM_VERSION DEVBOX_PROMTOOL_VERSION DEVBOX_DOCKER_VERSION DEVBOX_DOCKER_COMPOSE_VERSION; do
  set -- DEVBOX_PNPM_VERSION=11.22.33 DEVBOX_PROMTOOL_VERSION=4.55.66 \
    DEVBOX_DOCKER_VERSION=26.1.5 DEVBOX_DOCKER_COMPOSE_VERSION=2.26.1 "$k="
  image_check "$@"
  assert_eq "2" "$check_rc" "devbox-image-check refuses an unset $k"
  assert_ok "and names it" contains "needs $k, which is unset or empty" "$check_out"
  assert_fail "before it runs a single probe" contains "ok   " "$check_out"
done

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
