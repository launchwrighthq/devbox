# The PostgreSQL 18 server binaries, for a project whose own tests start a
# cluster of their own with initdb and pg_ctl. The shared Postgres service is
# pgvector's PostgreSQL 16 and takes no version pin, so a test of a setting
# that arrived after 16, such as transaction_timeout, cannot run against it.
# A server installed by hand inside one running workspace reaches no other
# workspace and no rebuilt image, so the image carries it.
#
# This adds no service. The runner starts nothing from it, the DSN still
# points at the shared server, and a cluster a test starts lives in the
# workspace and dies with it, under the workspace's own memory cap.
#
# Debian trixie ships PostgreSQL 17 only, and trixie-backports carries no 18,
# MEASURED 2026-12-01. The package comes from the PostgreSQL project's own apt
# repository, PGDG. Its key is checked by fingerprint, not by the sha256 of
# the file: the fingerprint names the key, and stays the same when the
# published file gains a signature or a new expiry.
#
# PGDG also serves postgresql-client 19 and a newer postgresql-common. With
# the source alone, installing postgresql-18 upgraded the installed
# postgresql-client of postgres-client, and psql in every workspace became
# 19.0, MEASURED. The preferences file holds PGDG at priority 100, below
# trixie's 500, so trixie keeps every package it ships, and lets through only
# the 18 packages and libpq5, which postgresql-client-18 needs at 18.7 or
# later and which keeps its ABI across majors. psql then runs 18.7, because
# Debian's wrapper picks the newest client installed and postgresql-18
# depends on its own; an 18 psql reads the shared 16 server. The source and
# the preferences are removed after the install, so no later fragment sees
# PGDG.
#
# postgresql-common creates and starts a `main` cluster when the server
# package installs. In an image that is a data directory in a layer and a
# server that nothing would ever stop, so createcluster.conf turns it off
# first, the way the official postgres image does.
#
# Debian keeps the server binaries in /usr/lib/postgresql/18/bin and puts only
# the client wrappers on PATH, so `command -v initdb` fails on a correct
# install. The two links put initdb and pg_ctl where DEVBOX_REQUIRES looks.
ARG PGDG_KEY_FINGERPRINT=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8
RUN apt-get update && apt-get install -y --no-install-recommends gpg \
    && curl -fsSL -o /tmp/pgdg.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    && test "$(gpg --show-keys --with-colons /tmp/pgdg.asc | awk -F: '$1 == "fpr" { print $10; exit }')" = "$PGDG_KEY_FINGERPRINT" \
    && gpg --dearmor -o /usr/share/keyrings/pgdg.gpg /tmp/pgdg.asc \
    && echo 'deb [signed-by=/usr/share/keyrings/pgdg.gpg] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main' \
      > /etc/apt/sources.list.d/pgdg.list \
    && printf '%s\n' 'Package: *' 'Pin: origin apt.postgresql.org' 'Pin-Priority: 100' '' \
      'Package: postgresql-18 postgresql-18-jit postgresql-client-18 libpq5' \
      'Pin: origin apt.postgresql.org' 'Pin-Priority: 500' > /etc/apt/preferences.d/pgdg \
    && mkdir -p /etc/postgresql-common \
    && echo 'create_main_cluster = false' > /etc/postgresql-common/createcluster.conf \
    && apt-get update && apt-get install -y postgresql-18 \
    && rm -f /etc/apt/sources.list.d/pgdg.list /etc/apt/preferences.d/pgdg /usr/share/keyrings/pgdg.gpg /tmp/pgdg.asc \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/lib/postgresql/18/bin/initdb /usr/local/bin/initdb \
    && ln -s /usr/lib/postgresql/18/bin/pg_ctl /usr/local/bin/pg_ctl
