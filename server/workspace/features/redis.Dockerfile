# redis-server, which runs INSIDE each workspace rather than beside it.
#
# postgres-client carries only a client, because the Postgres server is one
# shared container on the devbox network. Redis is deliberately the other way
# round, and the reason is not that sharing one could not be made to work. It is
# what sharing one would COST.
#
# A shared server is a service: another container, another key in
# /etc/devbox/config, a ceiling to arbitrate the way DEVBOX_PG_MAX_CONNECTIONS
# arbitrates the database's, reconcile and gc coverage for whatever it leaves
# behind, and one tuning every project on the host then has to agree on.
# A job queue that must not lose jobs needs `maxmemory-policy noeviction`, and a
# project may refuse to start on any other value. Through a shared server, one
# project's policy would apply to every other project's gate.
#
# A server per workspace costs this package and two lines in ensure-workspace. It
# holds nothing worth keeping, it dies with the container, it needs no password,
# no DSN file and no collector, and no other gate can reach it.
#
# Redis also has no per-workspace boundary to hand out. Postgres has a role and a
# database, and the runner gives each workspace its own. Redis offers 16 numbered
# databases and a key prefix, so a shared server would rest on every project
# namespacing its own keys and continuing to. A project may do that today, with a
# per-run key prefix. Nothing makes it a rule the next project keeps.
#
# devbox-runner starts it, on the same `docker exec -d` its socat forwarder
# uses. This fragment only has to put the binary in the image.
#
# redis-tools arrives as a dependency and carries redis-cli, which is why the
# probe beside this file names both: they are two packages, so one can be
# missing while the other is not.
RUN apt-get update && apt-get install -y redis-server \
    && rm -rf /var/lib/apt/lists/*
