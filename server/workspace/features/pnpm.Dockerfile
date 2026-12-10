# pnpm, through corepack, pinned. A TypeScript monorepo installs with
# `pnpm install --frozen-lockfile`, and an image without pnpm fails that first
# line of DEVBOX_SETUP before any gate output exists to read.
#
# corepack ships inside Node 22, so this fragment REQUIRES the node feature
# earlier in DEVBOX_FEATURES. The guard names that fix rather than failing at
# `corepack: not found`, as claude-code.Dockerfile does for npm.
#
# COREPACK_HOME is a shared directory that the dev user owns. corepack keeps
# each pnpm it downloads under the invoking user's home by default, so a pnpm
# prepared here as root sat in /root and the gate, which runs as dev, downloaded
# it again on its first call. MEASURED in node:22-trixie-slim with
# corepack 0.36.0: `corepack install -g pnpm@<pin>` alone left the binary
# undownloaded, and the dev user's first `pnpm --version` printed "Downloading
# the pnpm <pin> binary". The warm-up call below fetches it at build time, and
# the chown lets a project whose package.json names another pnpm in
# `packageManager` download that one into the same directory.
#
# COREPACK_ENABLE_DOWNLOAD_PROMPT=0, because a gate has no tty and corepack asks
# before it downloads a pnpm that a project's packageManager field names.
#
# The guard on the pin is ffmpeg.Dockerfile's: an empty build argument turns
# `pnpm@` into whatever pnpm is latest on the day of the build, silently. The
# build also compares what the warm-up call printed with the pin, so a corepack
# that resolved another version stops the build here.
ARG DEVBOX_PNPM_VERSION
ENV COREPACK_HOME=/usr/local/share/corepack COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN test -n "$DEVBOX_PNPM_VERSION" || { echo "DEVBOX_PNPM_VERSION build-arg is required; an empty value installs whatever pnpm is latest on the day of the build, silently" >&2; exit 1; } \
    && command -v corepack >/dev/null || { echo "the pnpm feature needs the node feature before it in DEVBOX_FEATURES" >&2; exit 1; } \
    && corepack enable pnpm \
    && corepack install -g "pnpm@${DEVBOX_PNPM_VERSION}" \
    && test "$(cd / && pnpm --version)" = "$DEVBOX_PNPM_VERSION" \
    && chown -R dev:dev "$COREPACK_HOME"
