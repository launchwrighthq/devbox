# promtool, the Prometheus rule and config checker. A project that ships
# alerting rules tests them with `promtool test rules` and `promtool check
# config`, and Debian packages promtool only inside the whole prometheus server,
# so this fragment takes the binary out of the upstream release instead.
#
# Two pins, both required. DEVBOX_PROMTOOL_VERSION names the release, and
# DEVBOX_PROMTOOL_SHA256 is the sha256 of its linux-amd64 tarball, as the
# release's own sha256sums.txt lists it. The checksum is a deployment value and
# not a file fetched beside the tarball, because a checksum read from the same
# place as the download proves only that the transfer finished. The guards are
# ffmpeg.Dockerfile's: an empty pin is refused rather than read as "latest".
#
# The asset names amd64. On another architecture the checksum fails and the
# build stops here, rather than producing an image whose promtool cannot run.
ARG DEVBOX_PROMTOOL_VERSION
ARG DEVBOX_PROMTOOL_SHA256
RUN test -n "$DEVBOX_PROMTOOL_VERSION" || { echo "DEVBOX_PROMTOOL_VERSION build-arg is required; an empty value names no release at all" >&2; exit 1; } \
    && test -n "$DEVBOX_PROMTOOL_SHA256" || { echo "DEVBOX_PROMTOOL_SHA256 build-arg is required; a download nobody checked is a binary nobody can vouch for" >&2; exit 1; } \
    && curl -fsSL -o /tmp/prometheus.tar.gz \
      "https://github.com/prometheus/prometheus/releases/download/v${DEVBOX_PROMTOOL_VERSION}/prometheus-${DEVBOX_PROMTOOL_VERSION}.linux-amd64.tar.gz" \
    && echo "${DEVBOX_PROMTOOL_SHA256}  /tmp/prometheus.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/prometheus.tar.gz -C /tmp "prometheus-${DEVBOX_PROMTOOL_VERSION}.linux-amd64/promtool" \
    && install -m 0755 "/tmp/prometheus-${DEVBOX_PROMTOOL_VERSION}.linux-amd64/promtool" /usr/local/bin/promtool \
    && rm -rf /tmp/prometheus.tar.gz "/tmp/prometheus-${DEVBOX_PROMTOOL_VERSION}.linux-amd64"
