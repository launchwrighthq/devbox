# A Docker daemon of the workspace's OWN, with the compose and buildx plugins, so
# a gate's `docker run` and `docker compose up` work for the dev user. A project
# whose tests start their services with docker compose cannot run them on a
# devbox without it.
#
# The daemon needs the HOST to start this image under sysbox-runc. The two other
# designs are rejected. Mounting the host's /var/run/docker.sock gives every
# workspace root on the host: one `docker run -v /:/host` reads every other workspace and
# /etc/devbox/pgpassword. --privileged gives the workspace every capability and
# every device of the host. sysbox-runc runs the workspace in a user namespace
# whose root is an unprivileged uid on the host, and virtualises /proc and /sys
# for it, so this dockerd is root inside the workspace and nobody outside it.
# server/install.sh installs the pinned sysbox-ce when DEVBOX_FEATURES names
# docker, and devbox-runner passes --runtime=sysbox-runc only then.
# docs/workspace-image.md section 9 holds the decision.
#
# Debian's own packages, pinned, and no third-party apt source. MEASURED in
# debian:trixie-slim: docker.io 26.1.5+dfsg1-9+deb13u1 and
# docker-compose 2.26.1-4, which puts the compose plugin in
# /usr/libexec/docker/cli-plugins, so `docker compose` and `docker-compose` both
# answer. The pins are upstream versions and apt matches them with a trailing
# `*`, as ffmpeg.Dockerfile does, so the probe can compare the same text with
# what `docker --version` prints. The guards are ffmpeg.Dockerfile's: an empty
# pin installs whatever the distribution ships that day, silently. containerd,
# runc and docker-buildx have one version each in trixie and follow docker.io.
#
# The dev user joins the docker group. That makes dev root inside the
# workspace, which it already is through passwordless sudo (Dockerfile.base),
# so the boundary does not move.
ARG DEVBOX_DOCKER_VERSION
ARG DEVBOX_DOCKER_COMPOSE_VERSION
RUN test -n "$DEVBOX_DOCKER_VERSION" || { echo "DEVBOX_DOCKER_VERSION build-arg is required; an empty value installs whatever the distribution ships next, silently" >&2; exit 1; } \
    && test -n "$DEVBOX_DOCKER_COMPOSE_VERSION" || { echo "DEVBOX_DOCKER_COMPOSE_VERSION build-arg is required; an empty value installs whatever the distribution ships next, silently" >&2; exit 1; } \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
      "docker.io=${DEVBOX_DOCKER_VERSION}*" \
      "docker-cli=${DEVBOX_DOCKER_VERSION}*" \
      "docker-compose=${DEVBOX_DOCKER_COMPOSE_VERSION}*" \
      docker-buildx \
    && rm -rf /var/lib/apt/lists/* \
    && usermod -aG docker dev

# The daemon's start, written as a script because two callers run it: the entry
# point below when the workspace starts, and devbox-runner's ensure-workspace
# when the daemon has died since.
#
# It starts nothing outside a user namespace. A uid_map of "0 0 4294967295" is
# the host's own namespace, which is a container under plain runc: a
# devbox-image-check probe, a check-requires run, or a workspace created before
# this host carried the feature. A dockerd there fails on its first mount, and
# it would hold a probe's container open while it did.
#
# The two pid files are removed first. A workspace that restarts with the host
# keeps its root filesystem, and dockerd refuses to start over a docker.pid
# whose number now belongs to another process. The docker:dind image deletes
# them on start for the same reason.
#
# The exec keeps one process and one argv, and reconcile matches that argv
# exactly as furniture (devbox-runner reconcile_orphans). An argv that changes
# here and not there turns every docker workspace into an orphan finding, and
# tests/test-workspace-docker.sh holds the two equal.
RUN printf '%s\n' \
    '#!/bin/sh' \
    '# Written by the devbox docker feature. Starts the workspace dockerd.' \
    'read -r inside outside count </proc/self/uid_map' \
    'if [ "$inside $outside $count" = "0 0 4294967295" ]; then' \
    '  echo "devbox-dockerd: not under sysbox-runc (no user namespace), so no dockerd is started" >>/var/log/devbox-dockerd.log' \
    '  exit 0' \
    'fi' \
    'rm -f /var/run/docker.pid /var/run/docker/containerd/containerd.pid' \
    'exec dockerd --host=unix:///var/run/docker.sock --group=docker --log-level=warn >>/var/log/devbox-dockerd.log 2>&1' \
    >/usr/local/sbin/devbox-dockerd \
    && chmod 0755 /usr/local/sbin/devbox-dockerd

# The entry point, and the one fragment that declares one. Dockerfile.base's CMD
# stays the workspace's PID 1: this script starts the daemon in the background
# and then execs that CMD, so the trap, the reaping and docker stop's prompt
# exit all still belong to the base's bash. A second fragment that declared an
# ENTRYPOINT would replace this one, which is why server/workspace/README.md
# keeps the rule that no other fragment may.
RUN printf '%s\n' \
    '#!/bin/sh' \
    '# Written by the devbox docker feature. Starts dockerd, then runs the CMD.' \
    '/usr/local/sbin/devbox-dockerd &' \
    'exec "$@"' \
    >/usr/local/sbin/devbox-entrypoint \
    && chmod 0755 /usr/local/sbin/devbox-entrypoint
ENTRYPOINT ["/usr/local/sbin/devbox-entrypoint"]
