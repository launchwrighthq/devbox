#!/bin/bash
# The shared broker: that install.sh creates one, and that a workspace reaches
# it on the two ports a project's suite uses.
#
# Redis is per workspace and RabbitMQ is not, and the difference is the server
# rather than the principle. A redis-server with no persistence is a process and
# a few MB, so each workspace runs its own and no boundary has to be handed out.
# RabbitMQ is an Erlang VM, and one per concurrent workspace would buy nothing
# over one on the network those workspaces already share with Postgres. Debian
# trixie also ships 4.0.5, so a feature fragment CANNOT reach the 4.3 floor that
# strict quorum-queue priorities need, and a container is the only route.
#
# Read from the shipped source rather than driven, the limit
# tests/test-workspace-redis.sh states at length: ensure-workspace takes a lock
# under /run/devbox-locks and talks to docker and to the shared Postgres. What
# these cases hold is every decision whose loss is silent.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
RUNNER="$REPO/server/bin/devbox-runner"
INSTALL="$REPO/server/install.sh"

contains() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# ── the workspace side ───────────────────────────────────────────────────────
fwd="$(grep -n 'socat TCP-LISTEN:5672\|socat TCP-LISTEN:15672' "$RUNNER")"
assert_ok "ensure-workspace forwards both broker ports" test -n "$fwd"
assert_ok "AMQP on 5672 reaches the shared broker" \
  contains 'TCP-LISTEN:5672,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-rabbitmq:5672' "$(cat "$RUNNER")"
# The management API, and it is not optional: a project can read the broker's
# own version off it to enforce a floor the image probe cannot express, because
# `name=version` in DEVBOX_REQUIRES is a SUBSTRING match and accepts 3.4.3 for a
# wanted 4.3.
assert_ok "the management API on 15672 reaches it too" \
  contains 'TCP-LISTEN:15672,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-rabbitmq:15672' "$(cat "$RUNNER")"

# Both bound to the workspace's own loopback. A forwarder on 0.0.0.0 publishes
# the broker to every other workspace on the devbox network, which is the
# isolation the per-workspace address exists to keep.
assert_fail "neither forwarder binds the wildcard" \
  contains 'TCP-LISTEN:5672,fork,reuseaddr,bind=0.0.0.0' "$(cat "$RUNNER")"
assert_fail "and nor does the management one" \
  contains 'TCP-LISTEN:15672,fork,reuseaddr,bind=0.0.0.0' "$(cat "$RUNNER")"

# Guarded and detached, the shape the 5435 forwarder beside them uses.
assert_ok "the AMQP forwarder is guarded before it is started" \
  contains "pgrep -f 'socat TCP-LISTEN:5672'" "$(cat "$RUNNER")"
assert_ok "and the management one as well" \
  contains "pgrep -f 'socat TCP-LISTEN:15672'" "$(cat "$RUNNER")"

# ── the server side ──────────────────────────────────────────────────────────
inst="$(cat "$INSTALL")"
assert_ok "install.sh creates the broker" contains 'docker run -d --name devbox-rabbitmq' "$inst"
# The tag is the floor, not a convenience. Strict 32-level priorities on quorum
# queues arrived in 4.3, and Debian trixie's rabbitmq-server is 4.0.5.
assert_ok "from an image that meets the 4.3 floor" contains 'rabbitmq:4.3-management' "$inst"
assert_ok "on the network the workspaces share" \
  contains 'docker run -d --name devbox-rabbitmq --network devbox' "$inst"
assert_ok "surviving a reboot, as the shared Postgres does" \
  contains '--restart unless-stopped' "$inst"
assert_ok "with its state on a named volume" contains 'devbox-rabbitmq-data:/var/lib/rabbitmq' "$inst"

# THE setting that had to be reasoned about. RabbitMQ refuses `guest` from
# anything but the loopback. A workspace arrives through socat, so the broker
# sees the workspace container's address on the devbox network and not a
# loopback: without this, guest is refused on every gate.
assert_ok "loopback_users is cleared, so guest works through the forwarder" \
  contains 'loopback_users []' "$inst"

# Created and never reconfigured, for the reason devbox-postgres is: a restart
# drops every connection a running gate holds.
assert_ok "creation sits behind an existence check" \
  contains "if ! \"\${SSH[@]}\" 'docker inspect devbox-rabbitmq >/dev/null 2>&1'; then" "$inst"

# And no feature fragment, which is the route that cannot work: Debian's
# rabbitmq-server is 4.0.5, below the floor, and a project's suite has no need
# for rabbitmqctl, so an Erlang runtime in every workspace image would be
# carried for a probe and nothing else.
assert_fail "no rabbitmq feature fragment ships, because apt cannot reach 4.3" \
  test -e "$REPO/server/workspace/features/rabbitmq.Dockerfile"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
