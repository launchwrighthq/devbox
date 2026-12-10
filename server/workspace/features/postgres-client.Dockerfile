# psql, and only the client. The runner creates one Postgres role and one
# database per workspace and hands the gate a DSN for them; an image with no
# client turns that DSN into a project's own tests erroring on a connection,
# minutes in, rather than into a missing tool.
#
# The server is a separate container on the devbox network, shared by every
# workspace on the host, so this must never pull the postgresql server package.
RUN apt-get update && apt-get install -y postgresql-client \
    && rm -rf /var/lib/apt/lists/*
