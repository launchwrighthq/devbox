# Node 22 from NodeSource. Two things need it: a project's `npm ci` and its npm
# scripts, and the claude-code feature, which is an npm package
# and fails outright without this fragment ahead of it.
#
# The major sits in the setup script's URL rather than in a build argument.
# DEVBOX_FEATURES already chooses node or no node, and a second knob for the
# major is a second value a deployment can leave empty; the pin guard in
# ffmpeg.Dockerfile exists because of exactly that class of empty value.
#
# npm is upgraded past the one NodeSource ships. Node 22 carries npm 10, and a
# lockfile written by npm 11 fails `npm ci` on npm 10 with several red tests that
# all blame package-lock.json rather than the npm that cannot read it. MEASURED:
# an image built from this fragment carried npm 10, and a project's gate whose
# lockfile npm 11 wrote could not install at all.
#
# The major and nothing narrower, for the same reason the paragraph above gives
# about a second knob. `npm@11` floats inside the major, and node.probe pins that
# same major, so a build that quietly lands npm 10 again is a FAIL rather than a
# green image nobody can install on.
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y nodejs \
    && npm install -g npm@11 \
    && rm -rf /var/lib/apt/lists/*
