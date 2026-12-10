# The Debian trixie system libraries Playwright's chromium-headless-shell needs,
# and nothing else. The project installs the browser itself, in DEVBOX_SETUP,
# with `playwright install chromium-headless-shell`. That step downloads a
# browser and no library, and `playwright install --with-deps` needs root and
# apt on every run, so without this layer the first launch fails with
# "error while loading shared libraries", minutes into a gate.
#
# The package list is Playwright's own table for debian13-x64, the `chromium`
# entry of nativeDeps in playwright-core 1.65.0 (lib/coreBundle.js). The `tools`
# entry beside it (xvfb and fonts) is left out: a headless shell needs no X
# server, and fonts are not libraries. MEASURED in
# debian:trixie-slim: `ldd chrome-headless-shell` of build 158.0.8127.18 named
# 21 libraries "not found" before these packages and none after them.
#
# The browser build is pinned here, with its sha256, rather than in the
# deployment. It is not something the image carries: the RUN below downloads it,
# proves with ldd that every library it links resolves in this image, records
# their names, and deletes it. A Playwright release whose table adds a package
# is a change to this list, so the pin lives beside the list it was checked
# against. Each ARG has a default, so no deployment key fills it (deploy.sh fills
# only DEVBOX_ names).
ARG PLAYWRIGHT_VERSION=1.65.0
ARG PLAYWRIGHT_SHELL_VERSION=158.0.8127.18
ARG PLAYWRIGHT_SHELL_SHA256=18352d22cb0cdf520cbff2ad8c41391f0e02a72886cb53b0fde4bdfc4bd075d6
RUN apt-get update && apt-get install -y --no-install-recommends \
      libasound2t64 \
      libatk-bridge2.0-0t64 \
      libatk1.0-0t64 \
      libatspi2.0-0t64 \
      libcairo2 \
      libcups2t64 \
      libdbus-1-3 \
      libdrm2 \
      libgbm1 \
      libglib2.0-0t64 \
      libnspr4 \
      libnss3 \
      libpango-1.0-0 \
      libx11-6 \
      libxcb1 \
      libxcomposite1 \
      libxdamage1 \
      libxext6 \
      libxfixes3 \
      libxkbcommon0 \
      libxrandr2 \
    && rm -rf /var/lib/apt/lists/*

# The proof, at build time. A list copied from a table is a claim about a
# browser build; ldd on that build is the measurement. A package Playwright's
# table misses stops the build here and names the library, rather than reaching
# a gate as a browser that will not start.
#
# unzip is installed for this step and removed after it, unless an earlier
# feature (aws-cli) already put it in the image. This feature carries libraries
# and nothing else.
RUN set -eu; \
    had_unzip=1; command -v unzip >/dev/null || had_unzip=0; \
    if [ "$had_unzip" = 0 ]; then apt-get update; apt-get install -y --no-install-recommends unzip; fi; \
    tmp="$(mktemp -d)"; \
    curl -fsSL -o "$tmp/shell.zip" \
      "https://cdn.playwright.dev/builds/cft/${PLAYWRIGHT_SHELL_VERSION}/linux64/chrome-headless-shell-linux64.zip"; \
    echo "${PLAYWRIGHT_SHELL_SHA256}  $tmp/shell.zip" | sha256sum -c -; \
    unzip -q "$tmp/shell.zip" -d "$tmp"; \
    ldd "$tmp/chrome-headless-shell-linux64/chrome-headless-shell" >"$tmp/ldd"; \
    if grep "not found" "$tmp/ldd"; then echo "playwright-deps: chromium-headless-shell ${PLAYWRIGHT_SHELL_VERSION} links the libraries above, and no package in this fragment provides them" >&2; exit 1; fi; \
    mkdir -p /usr/local/share/devbox/playwright-deps; \
    awk '/=>/ { print $1 }' "$tmp/ldd" | sort -u >/usr/local/share/devbox/playwright-deps/sonames; \
    test -s /usr/local/share/devbox/playwright-deps/sonames; \
    printf '%s\n' "$PLAYWRIGHT_SHELL_VERSION" >/usr/local/share/devbox/playwright-deps/shell-version; \
    rm -rf "$tmp"; \
    if [ "$had_unzip" = 0 ]; then apt-get purge -y --auto-remove unzip; rm -rf /var/lib/apt/lists/*; fi

# The check a probe and a project run, with no network: every library name the
# build-time ldd recorded must still be in the linker cache. It is called
# playwright-deps, so a project's DEVBOX_REQUIRES token `playwright-deps` finds
# it with `command -v`, and `playwright-deps=<build>` runs it. It prints the
# browser build only when every library resolves, so a version probe fails on an
# image that lost one, for example an image built elsewhere and tagged as this
# one. /sbin/ldconfig by its path, because a login shell's PATH for the dev user
# has no sbin directory in it.
RUN printf '%s\n' \
    '#!/bin/sh' \
    '# Written by the devbox playwright-deps feature. Says whether every shared' \
    '# library chromium-headless-shell links resolves in this image.' \
    'set -u' \
    'd=/usr/local/share/devbox/playwright-deps' \
    'shell="$(cat "$d/shell-version")" || exit 1' \
    'cache="$(/sbin/ldconfig -p | sed -n "s/^[[:space:]]*\([^ ]*\) (.*/\1/p")" || exit 1' \
    'n=0' \
    'missing=""' \
    'while read -r so; do' \
    '  [ -n "$so" ] || continue' \
    '  n=$((n + 1))' \
    '  printf "%s\n" "$cache" | grep -qxF "$so" || missing="$missing $so"' \
    'done <"$d/sonames"' \
    'if [ -n "$missing" ]; then' \
    '  echo "playwright-deps: these libraries chromium-headless-shell needs do not resolve:$missing"' \
    '  exit 1' \
    'fi' \
    'echo "playwright-deps: all $n shared libraries of chromium-headless-shell $shell resolve"' \
    >/usr/local/bin/playwright-deps \
    && chmod 0755 /usr/local/bin/playwright-deps
