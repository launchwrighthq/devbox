# ffmpeg is pinned, not merely installed, for reproducibility: an unpinned image
# drifts to whatever the distribution ships next without anyone noticing. The pin
# makes two machines run one version on purpose rather than by accident, and
# devbox-image-check enforces the match.
#
# The guard below exists because an unset ARG expands to an empty string,
# turning the install into "ffmpeg=*" (latest, whatever that is on the day of
# the build) with no error at all. A pin that can silently stop pinning is worse
# than no pin.
#
# The argument is named for the deployment key that fills it: DEVBOX_FEATURES
# picks ffmpeg, DEVBOX_FFMPEG_VERSION pins it, and ffmpeg.probe reads the same
# name back. One name in three places means no table maps a feature to its
# argument, and a table is the third copy this manifest exists to remove.
ARG DEVBOX_FFMPEG_VERSION
RUN test -n "$DEVBOX_FFMPEG_VERSION" || { echo "DEVBOX_FFMPEG_VERSION build-arg is required; an empty value installs whatever the distribution ships next, silently" >&2; exit 1; } \
    && apt-get update \
    && apt-get install -y --no-install-recommends "ffmpeg=${DEVBOX_FFMPEG_VERSION}*" \
    && rm -rf /var/lib/apt/lists/*
