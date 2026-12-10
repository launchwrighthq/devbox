# minio, an S3 server that runs INSIDE each workspace, for a project that
# declares `minio` in DEVBOX_SERVICES (docs/specs/2026-11-14-learned-selection-design.md,
# section 8). The hooks script starts it before the first step with fresh keys
# and an empty data directory, makes one bucket named after the run id, and
# stops it when the run ends, so nothing it holds outlives a gate.
#
# Inside the workspace and not shared, for redis's reason: a server with no
# data worth keeping costs one process of the workspace's own memory cap, and
# needs no collector and no per-run boundary handed out by the host. A
# project's own setup installing one, with its own readiness poll, is what
# this replaces.
#
# The binary is the pgsty/minio fork's. MinIO stopped publishing its own:
# dl.min.io answers 410 Gone for the release binaries and the checksums, and
# the minio/minio registry images refuse the pull, MEASURED 2026-11-14. The
# release is the fork's last one that still ships the binary as `minio`; every
# later release renames it. The sha256 is the release asset's, MEASURED
# against a download of the tarball, which holds `minio` and three text files.
# The pins have defaults, so no deployment key fills them (deploy.sh fills only
# DEVBOX_ names), and client/libexec/devbox-services runs the same release as
# the docker image of --local.
#
# A workspace has no S3 client of its own: the hooks script signs its two
# bucket requests with curl's --aws-sigv4, which the base's curl carries, so no
# mc is installed.
#
# The asset names amd64. On another architecture the checksum fails and the
# build stops here.
ARG MINIO_RELEASE=RELEASE.2026-08-04T00-00-00Z
ARG MINIO_ASSET=minio_20260804000000.0.0_linux_amd64.tar.gz
ARG MINIO_SHA256=3c1d229209db049618cb9c6d4132fa2882b15cdded337511486e811c187eec08
RUN curl -fsSL -o /tmp/minio.tar.gz \
      "https://github.com/pgsty/minio/releases/download/${MINIO_RELEASE}/${MINIO_ASSET}" \
    && echo "${MINIO_SHA256}  /tmp/minio.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/minio.tar.gz -C /tmp minio \
    && install -m 0755 /tmp/minio /usr/local/bin/minio \
    && rm -f /tmp/minio.tar.gz /tmp/minio
