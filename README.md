# devbox

devbox is a remote gate. It syncs this checkout to a remote machine, runs the project's own
gate there, and returns that gate's exit code. It exists because a laptop cannot run a real
gate without becoming unusable while the gate runs.

devbox runs the gate on one of several targets. A deployed target is a host that runs
the devbox server half all the time. A rented target is a host that `devbox rent up` rents per
hour and that deletes itself when it is idle: a RunPod pod, a Hetzner Cloud server or a
DigitalOcean droplet. A rented server or droplet becomes a target of the project, beside the
deployed ones, and a gate never rents. Before each run, the client probes every target in
parallel and takes the target that ran this
worktree last when it can take the gate now. It prints one line for each target it skips.
"Choosing a target" in `docs/reference.md` gives the rules, and `docs/targets.md` the
reasoning.

A client reaches a deployed target as the account `devbox-gate`, with one gate password, and
sends one checked verb per call. It never logs in as root, and it never sends a command
string. A watchdog on each deployed target writes a health line every 30 seconds, ends a
transaction that blocks a gate, and stops a gate that runs too long or does no work.

The design reasoning lives in `docs/`: `docs/architecture.md` for the two halves, the gate
account and the version handshake, `docs/targets.md` for target choice and the watchdog,
`docs/pool.md` for tokens and the queue, `docs/workspace-image.md` for the image, and
`docs/rented-targets.md` for RunPod, Hetzner and DigitalOcean rentals. The manual is in two files, which
**Documentation** below lists.

## Install

Projects install the client, `launchwrighthq/devbox-client`, over https at a tag, so no
developer and no CI runner needs a key. That package holds the client half, the shared
library, and the runtimes the client starts on a rented pod or server. The full source,
with the server half and the deploy tools, is `launchwrighthq/devbox`.

Each release is one tag, `v<VERSION>`. A ruleset refuses any update or deletion of a `v*`
tag, so a published tag cannot move under a project that pins it. A bad release gets the
next version.

**CI installs the client from the same pin.** The shared workflow ("CI with the shared
workflow" in `docs/reference.md`) reads the pin in `package.json` or `pyproject.toml` and installs that client.
The vendored clone below has no pin a workflow reads, so a project that calls the shared
workflow pins the client in its package file.

A project in the npm or make ecosystem clones the tag into `vendor/devbox`:

```json
{
  "scripts": {
    "devbox:setup": "rm -rf vendor/devbox && git clone -q --depth 1 --branch v1.0.0 https://github.com/launchwrighthq/devbox-client.git vendor/devbox && vendor/devbox/client/bin/devbox version"
  }
}
```

A Python project uses an extra that CI's install command does not name:

```toml
[project.optional-dependencies]
devbox = ["devbox-client @ git+https://github.com/launchwrighthq/devbox-client@v1.0.0"]
```

```
uv pip install -e ".[dev,devbox]"    a developer, and the client arrives
uv pip install -e ".[dev]"           CI, and nothing is fetched
```

An npm project may pin the package `@launchwrighthq/devbox-client` as a dev dependency
instead. CI then fetches it with the other dev dependencies and never runs it, because a CI
runner has no `.devbox.env`.

```json
{
  "devDependencies": {
    "@launchwrighthq/devbox-client": "github:launchwrighthq/devbox-client#v1.0.0"
  }
}
```

Every form pins an exact tag, and the Python form also records the commit in the lockfile.
`VERSION` at the repository root names the release a checkout is. Pin a tag of the major your
servers run. The handshake refuses a client of another major, and accepts any minor and patch
of its own, so a server update within one major needs no pin bump.

**An old client says so.** A worktree keeps the client it installed until its dependencies
are installed again. MEASURED: many worktrees ran a client several releases older than the one
their project pinned. So `devbox verify` and `devbox run` read the pin of the checkout: the
`@launchwrighthq/devbox-client` entry of the root `package.json` (a `#vX.Y.Z` tag, a
`refs/tags/vX.Y.Z` URL or a plain `X.Y.Z`), or else the `devbox-client` requirement of
`pyproject.toml` (`@vX.Y.Z` or `==X.Y.Z`). When the running client's `VERSION` is lower, they
print one line before the target choice, and go on:

```
==> devbox: this worktree runs devbox-client 3.0.0, and the checkout pins 3.3.1; install the dependencies again
```

A pin they cannot read, such as a branch, prints nothing. The line is a warning, never a
refusal. The vendored clone has no such pin, and prints nothing.

The vendored clone lands at `vendor/devbox/client/bin/devbox`. The Python package lands at
`.venv/bin/devbox`. The npm package lands at `node_modules/.bin/devbox`.

**This delivery fails open.** A developer whose fetch fails gets no client, and a guard that
keys on the tool then runs the local gate and passes green. The gate guard in
`docs/reference.md` names that absence instead of falling through quietly.

## A first gate

1. Install the client, as **Install** above shows.
2. Write the project's `.devbox/config.env` and `.devbox/steps`, and commit them. "The project
   contract" in `docs/reference.md` names every key.
3. Write the developer's `.devbox.env`, which names the targets and their gate password. It is
   never committed. A deployment directory writes it with `./deploy client-env <checkout>`.
4. Run `devbox doctor`. It proves every prerequisite and names each one that fails.
5. Run `devbox verify`. It prints one line per step and exits with the gate's code.

A project's CI calls the shared workflow, and installs the client its package file pins:

```yaml
# .github/workflows/verify.yml
name: verify
on:
  push:
  pull_request:
permissions:
  contents: read
jobs:
  gate:
    uses: launchwrighthq/devbox-client/.github/workflows/gate.yml@v4
    secrets: inherit
```

## Documentation

| File | What it holds |
|---|---|
| `docs/reference.md` | The project contract (`.devbox/config.env`, `.devbox/steps`, `.devbox.env`, choosing a target), `devbox rent` and the rented RunPod, Hetzner and DigitalOcean targets, CI with the shared workflow, the gate guard, every subcommand, the version handshake, the exit codes, troubleshooting and the known limitations |
| `docs/operating.md` | Deploying a devbox, standing up a host, reconciling a devbox and the watchdog, the shared broker, rescuing a full disk |
| `docs/architecture.md` | Why the two halves, the gate account and the handshake are built the way they are |
| `docs/targets.md` | Target choice and the watchdog, with the reasoning |
| `docs/pool.md` | The token pool, pressure admission and the queue |
| `docs/workspace-image.md` | The workspace image, its features and its probes |
| `docs/rented-targets.md` | `devbox rent`, and RunPod, Hetzner and DigitalOcean rentals |
| `docs/specs/` | One design per change, each with the requirements it was built against |
