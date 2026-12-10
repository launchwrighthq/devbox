# The workspace image

This directory is the manifest for the image every gate runs inside. It is a base
plus feature fragments, and a deployment chooses which features its host carries.

| File | What it is |
|---|---|
| `Dockerfile.base` | what every devbox needs, always applied first |
| `base.probe` | how to prove the base landed |
| `features/<name>.Dockerfile` | one fragment, appended in `DEVBOX_FEATURES` order |
| `features/<name>.probe` | how to prove that feature landed |
| `render.sh` | writes base plus features to stdout as one Dockerfile |

```
render.sh <features-dir> <base-file> <name>...
```

`render.sh` writes the whole file to stdout and every message to stderr, so a
caller pipes it into `docker build -f -`. It exits non-zero and names the
feature when a name is unknown, when a name uses a character outside
`A-Za-z0-9._-`, or when a fragment has no probe beside it. Nothing reaches
stdout until every name has passed, because a caller that is piping into a build
would otherwise build half a manifest.

Output is byte identical for the same inputs. It carries no timestamp and no
host name, so a deployment that changed nothing rebuilds no layer.

## Adding a feature

A feature is three files and no registry. Nothing else in this repository has to
learn its name.

1. `features/<name>.Dockerfile`, the fragment. It starts from everything the base
   and the earlier features left, so it declares no `FROM`. It declares no `CMD`
   either: the last one in the rendered file wins, and a workspace has to come up
   on the base's blocking shell. `docker` is the one fragment with an
   `ENTRYPOINT`, a script that starts the workspace's dockerd and then execs the
   base's `CMD`. A second fragment with an `ENTRYPOINT` would replace it, so no
   other fragment declares one, and `tests/test-workspace-features.sh` holds
   that.
2. `features/<name>.probe`, one probe per line. `devbox-image-check` reads it and
   runs each probe inside the built image.
3. The name, in the deployment's `DEVBOX_FEATURES`.

Order matters, because a fragment may need an earlier one. `claude-code`
installs an npm package, so `node` comes before it, and the fragment says so with
a guard that names the fix rather than failing at `npm: not found`. `pnpm` needs
`node` the same way, for corepack.

The build context holds the rendered Dockerfile and nothing else, because
`deploy.sh` ships that one file. A fragment that needs a script therefore writes
it with `RUN printf '%s\n' '<line>' ... >/path`, one quoted line per line of the
script, as `docker` and `playwright-deps` do. A `COPY` would find nothing to
copy, and a heredoc in `RUN` needs BuildKit, which `docker build` uses only when
the host carries the buildx plugin.

## A probe is a DEVBOX_REQUIRES token

A probe file holds tokens in the format a project's committed
`.devbox/config.env` uses for `DEVBOX_REQUIRES`, so one resolver serves the image
check and a project's requirements. Three forms:

| Token | Satisfied when |
|---|---|
| `/absolute/path` | the path exists in the image (`test -e`) |
| `name=version` | `name --version` output contains the version string |
| `name` | `command -v name` succeeds |

A line whose first non-blank character is `#` is a comment, and a comment sits on
its own line. A token can never carry one, because `#` is outside the character
set a token may use.

Write the token that proves the thing a gate actually needs. `iso-codes`
installs data and no program, so its probe is the directory a test reads;
`command -v iso-codes` would fail on a perfectly correct image. `claude-code`
installs a package called `@anthropic-ai/claude-code` and a command called
`claude`, so its probe is the command.

`base.probe` exists because a feature list names features. `socat` and the `dev`
user are in the base rather than in a feature, so nothing derived from that list
would ever check them, and an image without `socat` fails at the runner's
`127.0.0.1:5435` forwarder minutes into a gate, reported as a database error.

## A feature that takes a version

The build argument is named `DEVBOX_<FEATURE>_VERSION`, with the feature name
uppercased and every `-` and `.` written as `_`. So the `ffmpeg` feature declares
`ARG DEVBOX_FFMPEG_VERSION`, the deployment config sets
`DEVBOX_FFMPEG_VERSION=7:7.1.0`, and `ffmpeg.probe` reads the same name back as
`ffmpeg=${DEVBOX_FFMPEG_VERSION}`. One name in three places is what removes the
table that would otherwise map a feature to its argument, and a table is the
third copy this manifest exists to delete.

A fragment that takes a version repeats the guard `ffmpeg.Dockerfile` carries:

```dockerfile
ARG DEVBOX_EXAMPLE_VERSION
RUN test -n "$DEVBOX_EXAMPLE_VERSION" || { echo "DEVBOX_EXAMPLE_VERSION build-arg is required; an empty value installs whatever the distribution ships next, silently" >&2; exit 1; } \
    && ...
```

An unset `ARG` expands to an empty string, which turns the install into
`example=*`, the latest on the day of the build, with no error at all. A pin that
can silently stop pinning is worse than no pin.

`devbox-image-check` applies the same rule on the other side. It fills a
`${DEVBOX_...}` in a probe from the environment, and an unset or empty value is a
refusal rather than a token with a hole in it: an empty pin turns `ffmpeg=7.1.0`
into `ffmpeg=`, which every version string in the world contains.

A deployment finds which arguments a feature needs by reading the `ARG` lines out
of the fragments it selected. That is the whole convention, and it is why adding
a pinned feature changes no deployment code.

A feature may need more than one value. `promtool` takes
`DEVBOX_PROMTOOL_VERSION` and `DEVBOX_PROMTOOL_SHA256`, because a download is
pinned by its checksum too, and `docker` takes `DEVBOX_DOCKER_VERSION` and
`DEVBOX_DOCKER_COMPOSE_VERSION` for its two packages. Each is a `DEVBOX_` name
with no default, so the deployment must set each one.

A pin that belongs to the fragment and not to the deployment is an `ARG` with a
default and without the `DEVBOX_` prefix, as `android-sdk` and `playwright-deps`
do. `deploy.sh` fills only `DEVBOX_` names from the config, so no deployment can
move it. `playwright-deps` pins the browser build its package list was proved
against that way, because the list is only true for that build.

## What is checked, and by what

`devbox-image-check <ssh-host> [image] [feature...]` runs one `docker run --rm`
per probe against the image on that host and prints `ok` or `FAIL` per probe. It
derives its list from this manifest rather than from a list of its own, so a
feature added here is checked the day it lands.

The feature list has the same precedence the image name has: an argument first,
then the environment, then `/etc/devbox/config`, then a refusal. Only
the image name and a tool name or path ever reach the remote root shell, and each
is checked against the characters it may contain first. A version string is never
sent at all: the binary reports its version, and the comparison happens on the
machine that started the check.

## What this directory does not hold

A deployment that needs something no feature covers points
`DEVBOX_EXTRA_DOCKERFILE` at a fragment in its own repository, and `deploy.sh`
appends it after this manifest. That is the escape hatch which keeps a
deployment from forking this repository, and it is why the feature list here does
not have to anticipate every stack.
