# devbox

devbox is a remote gate. It syncs this checkout to a remote machine, runs the project's own
gate there, and returns that gate's exit code. It exists because a laptop cannot run a real
gate without becoming unusable while the gate runs.

devbox runs the gate on one of several targets. A deployed target is a host that runs
the devbox server half all the time. A rented target is a host that the client rents per hour
and that deletes itself when it is idle: a RunPod pod or a Hetzner Cloud server. Before each
run, the client probes every deployed target in parallel and takes the target that ran this
worktree last when it can take the gate now. It prints one line for each target it skips.
**Choosing a target** gives the rules, and `docs/targets.md` the reasoning.

A client reaches a deployed target as the account `devbox-gate`, with one gate password, and
sends one checked verb per call. It never logs in as root, and it never sends a command
string. A watchdog on each deployed target writes a health line every 30 seconds, ends a
transaction that blocks a gate, and stops a gate that runs too long or does no work.

The design reasoning lives in `docs/`: `docs/architecture.md` for the two halves, the gate
account and the version handshake, `docs/targets.md` for target choice and the watchdog,
`docs/pool.md` for tokens and the queue, `docs/workspace-image.md` for the image, and
`docs/rented-targets.md` for RunPod and Hetzner rentals. This README is the manual.

## Install

Projects install the client, `launchwrighthq/devbox-client`, over https at a tag, so no
developer and no CI runner needs a key. That package holds the client half, the shared
library, and the runtimes the client starts on a rented pod or server. The full source,
with the server half and the deploy tools, is `launchwrighthq/devbox`.

Each release is one tag, `v<VERSION>`. A ruleset refuses any update or deletion of a `v*`
tag, so a published tag cannot move under a project that pins it. A bad release gets the
next version.

**CI installs the client from the same pin.** The shared workflow (**CI with the shared
workflow** below) reads the pin in `package.json` or `pyproject.toml` and installs that client.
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
keys on the tool then runs the local gate and passes green. The gate guard below names that
absence instead of falling through quietly.

## The project contract

Four files, and the split between them decides who owns what.

| File | Committed | Owner | Holds |
|---|---|---|---|
| `.devbox/config.env` | yes | the project | how to install, how to verify, how much machine to ask for |
| `.devbox/steps` | yes | the project | the steps of the gate, their order and the files each step reads; see "The steps of a gate" |
| `.devbox/exclude` | yes | the project | what must not reach the workspace, as rsync patterns |
| `.devbox.env` | no, gitignored | the developer | which targets, the gate password, what to rent, and how long to queue |

### The developer's .devbox.env

```sh
# Targets
DEVBOX_TARGETS=lan1,cloud1
DEVBOX_TARGET_LAN1=203.0.113.10
DEVBOX_TARGET_LAN1_HOSTKEY=SHA256:<printed by ./deploy>
DEVBOX_TARGET_CLOUD1=203.0.113.20:2222
DEVBOX_TARGET_CLOUD1_HOSTKEY=SHA256:<printed by ./deploy>
DEVBOX_GATE_PASSWORD=

# Rented
DEVBOX_RENT=runpod
RUNPOD_KEY=

# Queue
DEVBOX_MAX_QUEUE_WAIT=600
DEVBOX_QUEUE_FULL_ACTION=fail
DEVBOX_AFFINITY_GRACE=60
DEVBOX_REJOIN_SECONDS=30
```

The file is DATA, read by the same parser as `.devbox/config.env`, and never sourced. A
sourced file made a gate password that held `$`, a quote or a backtick break the run, or run
as code on the laptop. The client unsets every key of this file before it reads it, so a value
exported by an earlier shell never stands in for a missing line. It exports none of them: the
gate password reaches ssh through `SSH_ASKPASS` alone.

The operator of the hosts gives each developer the addresses, the pins and the gate password.
`./deploy client-env <checkout>` in the operator's deployment directory writes the target
lines and the gate password into a checkout's `.devbox.env` (**Deploying a devbox**). The
file is data, so a value is not shell: write no `export`, and no `$(...)`.

| Key | Holds |
|---|---|
| `DEVBOX_TARGETS` | the deployed targets, in order, separated by commas: lowercase letters and digits, no spaces |
| `DEVBOX_TARGET_<NAME>` | one per listed target: its address, or `address:port`. The user is always `devbox-gate` |
| `DEVBOX_TARGET_<NAME>_HOSTKEY` | one per listed target: the pin, the SHA256 fingerprint of the host's ed25519 key as `ssh-keygen -lf` prints it, such as `SHA256:` and 43 characters. Copy the line `./deploy` prints |
| `DEVBOX_GATE_PASSWORD` | the one password of every deployed target; required when `DEVBOX_TARGETS` is set |
| `DEVBOX_RENT` | the rented targets, in order: `runpod`, `hetzner`, or both. Empty by default. Each one's key is then required |
| `RUNPOD_KEY`, `DEVBOX_RUNPOD_*` | the RunPod account key and the pod settings, under **Rented RunPod target** |
| `HCLOUD_TOKEN`, `DEVBOX_HETZNER_*` | the Hetzner project token and the server settings, under **Rented Hetzner target** |
| `DEVBOX_MAX_QUEUE_WAIT` | the longest queue, in seconds, this developer accepts; 0 or unset is no ceiling |
| `DEVBOX_QUEUE_FULL_ACTION` | `fail`, the default, or `local` |
| `DEVBOX_AFFINITY_GRACE` | how long, in seconds, a run waits on the target that ran this worktree last before it joins the others; default 60, 0 turns it off |
| `DEVBOX_REJOIN_SECONDS` | how often, in seconds, a run with no grant probes again each target it skipped as unreachable or unhealthy; default 30, 0 turns it off. A value that is not a whole number exits 2 |

A target listed without its `DEVBOX_TARGET_<NAME>` or its `DEVBOX_TARGET_<NAME>_HOSTKEY`, a pin
that is not `SHA256:` and 43 characters, and either key for a target the list does not name,
are refused with exit 2. So are `runpod`, `hetzner` and `local` as deployed names,
because `--target` uses those words for the rented targets and the laptop. A value that names
a user, such as `root@host`, is refused too. A file with neither
`DEVBOX_TARGETS` nor `DEVBOX_RENT` runs the gate locally. A missing file runs it locally only as
`DEVBOX_LOCAL_GATE` allows, by default in CI or under `--local`.
`203.0.113.10` and `203.0.113.20` above are documentation addresses: this file ships inside both packages, and
nothing published names anybody's machine.

The client refuses four keys of older releases by name, each with its replacement:
`DEVBOX_HOST` (use `DEVBOX_TARGETS` and the target lines), `DEVBOX_ENABLED` (a file that names
a target is on), `DEVBOX_BACKEND` (use `DEVBOX_RENT`) and `DEVBOX_RUNPOD_SECONDS` (use
`DEVBOX_RUNPOD_IDLE_SECONDS`). It exits 2.

### Choosing a target

Before it syncs anything, `devbox verify` sends every deployed target one `probe`, in parallel,
with a 3-second connect timeout. The answer is one line: the protocol and library fingerprint
for the handshake, the watchdog's health record and its age, and the pool's queue estimate.

A target is **eligible** when it is reachable, healthy, passes the handshake and
`DEVBOX_REQUIRES`, and its queue estimate is not `never`. It need not fit now, and an estimate
over `DEVBOX_MAX_QUEUE_WAIT` is joined too: the estimate is an upper bound, so that queue may
still grant first, and the ceiling ends the wait. **A run waits in the queue of every eligible
target and runs on the first whose pool grants.** MEASURED when the client chose one target and
the choice was final: tickets waited up to tens of minutes in the queue of a full target, while
a second target ran at about a third of its CPU and a third was nearly empty.

The client takes the first rule that matches:

1. The affinity target, when it is eligible and fits now, or estimates at most
   `DEVBOX_AFFINITY_GRACE` seconds of queuing. The run joins it alone first, and every other
   eligible target after the grace.
2. The first target in `DEVBOX_TARGETS` order that fits now. The run joins every eligible
   target at once.
3. Any other eligible target. The run joins every eligible target at once.
4. The first rented target in `DEVBOX_RENT`.
5. This machine, when `DEVBOX_QUEUE_FULL_ACTION=local`, under the checks below.
6. Otherwise, when a target was skipped as unhealthy, wait for one to clear (below). Else,
   or when none clears within the wait, exit 8, "no target can take this gate", with one line
   per target saying why.

**A join** is two calls on one target. `lock` takes a free lane of this worktree there (see
`DEVBOX_LANES` below), and `run` takes a place in that target's queue in hold mode: at its grant
the pool answers `held` and waits. The first `held` the client reads wins. Every other join ends
at once, and its ticket, held grant and lane lock go with it. Then the client creates the
workspace on the granted target, syncs, runs `DEVBOX_SETUP`, and sends `go`, all under the
grant, and the gate runs. `docs/pool.md` section 5 holds the steps and their reasons. Each pool
stays FIFO, and nothing central exists: no broker, no master host and no shared queue.

**The ceiling.** `DEVBOX_MAX_QUEUE_WAIT` counts from the first join, the grace included. When it
runs out with no grant, every join ends and rules 4 to 6 apply. A run that gets no free lane on
any eligible target within `DEVBOX_LOCK_WAIT` (3600 s, from the environment) exits 4.

**The probe while waiting.** A target skipped as unreachable or unhealthy can be back in
seconds: a probe that missed its time limit on a loaded host, a health record a few seconds
past its age limit, or the 60-second unreachable cache. So while no join holds a grant, the run
probes each such target again every `DEVBOX_REJOIN_SECONDS` (30 s by default, 0 turns it off),
without the cache, and joins one that is now eligible. The first grant still wins, and the
ceiling still counts from the first join. The probe runs in the background, so a grant is read
at once. Nothing is probed during the affinity grace, and `--target` probes no other target. A
target skipped for its gate password, its host key, its protocol, its image or a `never`
verdict is never probed again, because none of those changes while a run waits. MEASURED: a
run queued for minutes on one host whose cores were mostly busy, while other hosts of its list
stood nearly idle with no queue.

```
==> devbox: cloud1 answered again, so this run joins it too
==> devbox: queuing on cloud1: 4/16 tokens, 1/3 jobs, 0 waiting: this ask fits now
```

**No eligible target, and one is unhealthy.** A watchdog writes `degraded` or `down` for faults
that clear by themselves: a disk at its collector's trigger, swap past its limit, low memory, a
broker restart. MEASURED: two hosts crossed their disk collector's trigger in the same minute,
both were healthy again within 4 minutes, and every gate started in that window exited 8 at
once. So at rule 6, when at least one target was skipped as unhealthy, the run waits instead.
It probes the targets skipped as unhealthy or unreachable every `DEVBOX_REJOIN_SECONDS`, and
joins the first that turns eligible. A target skipped for its password, host key, protocol,
image or a `never` verdict is named and never probed again, so one target that lacks a
`DEVBOX_REQUIRES` token and one that is degraded waits for the second. A run whose only skips
that can pass are unreachable exits as before. Rules 4 and 5 come first: a run that can rent or
fall back to this machine does that at once. The wait lasts at most `DEVBOX_MAX_QUEUE_WAIT`
from its start, or 3600 s with no ceiling, the hour a queued run waits on a host before
`DEVBOX_POOL_DEADLINE`. Then the run exits 8 and names each target with its last reason.
`devbox status` shows the run in phase `wait`, and `DEVBOX_REJOIN_SECONDS=0` turns the wait off.

```
==> devbox: no target can take this gate now, so this run waits up to 600s for one to clear, and probes lan1 vps1 again every 30s: lan1 skipped: degraded (disk 97%); vps1 skipped: degraded (disk 96%)
==> devbox: vps1 answered again, so this run joins it too
```

**Affinity.** Each target keeps its own copy of each worktree's workspace: the synced source,
`node_modules`, the virtualenv, the build cache and the database. A worktree that moved to
another target uploads the whole checkout and runs the full `DEVBOX_SETUP`, which takes
minutes. So the client records the target in `$(git rev-parse --git-dir)/devbox/last-target`
once a run has its workspace there, and rule 1 gives it a head start of
`DEVBOX_AFFINITY_GRACE` seconds, 60 by default. The run joins every other eligible target when
the grace has passed with no grant. Each linked worktree keeps its own record.

**Skips and joins are named.** Every target a run passes over is printed with its reason, one
line each. Each target it joins gets a line with the pool state the join rested on, and the
grant gets a line that names the target, the lane and the other targets the run asked:

```
==> devbox: lan1 unreachable (no answer in 3s)
==> devbox: cloud1 skipped: degraded (disk 96%)
==> devbox: waiting for a host: no grant after 10s
==> devbox: queuing on cloud2: 30/32 tokens, 3/3 jobs, 1 waiting: about 240s of queuing
==> devbox: queuing on cloud3: 16/16 tokens, 3/3 jobs, 0 waiting: about 30s of queuing
==> devbox: granted 12 tokens on cloud3 lane 1 after 31s (also asked cloud2)
```

The join lines and the affinity grace line wait for a grant. A grant within 10 s of the first
join shows the grant line alone. With no grant by then, the run prints one `waiting for a host`
line with its wait so far, then every held line, as above. A run that ends before any grant,
on a refusal, a ceiling or a TERM, prints them too. `DEVBOX_JOIN_QUIET_SECONDS` (10 s, from the
environment) sets the time, and 0 shows each line as its target is joined. MEASURED: agents read
`queuing on <target>: no usable queue estimate, so this run waits in its queue` and told their
operator the devbox was busy, while every host stood mostly idle and the grant came about 3
seconds later.

```
==> devbox: lan1 unreachable (no answer in 3s)
==> devbox: cloud1 skipped: degraded (disk 96%)
==> devbox: granted 12 tokens on cloud3 lane 1 after 2s (also asked cloud2)
```

Those lines are from hosts with `DEVBOX_ADMISSION=tokens`. On a host that admits on pressure
the token figures decide nothing, so its line names the rule, the running jobs and the idle CPU
share against its limit, then each other reading that holds the next run: a pressure figure at
or over its limit, a settle time not yet over, or a memory headroom that is short. `fits now`
is the host's own verdict on those readings, and the client does no token arithmetic. A host
older than this release sends no admission record, and its line keeps the token figures.

```
==> devbox: queuing on cloud2: admits on pressure, 3 jobs running, cpu idle 18.40% (at least 25%), 0 waiting: about 2s of queuing
==> devbox: queuing on cloud3: admits on pressure, 1 job running, cpu idle 61.20% (at least 25%), 0 waiting: the host admits this ask now
```

A target is healthy when its watchdog record says `ok` and is at most 90 seconds old. A target
with no record, which is every target before its watchdog runs, is skipped. An unreachable
target is remembered for 60 seconds in the private runtime dir, `$XDG_RUNTIME_DIR/devbox`, so
back-to-back runs off the LAN do not each wait 3 seconds for a LAN-only target.

The 3 seconds bound only the connect. Each ssh of the probe also runs under `timeout`: 10
seconds for the connection and the gate password, 25 seconds for the `probe` verb and for
`check-requires`. A target that accepts the connection and then stalls, or a path that drops
mid-call, is unreachable for this run, with a line such as
`==> devbox: lan1 unreachable (no answer to probe in 25s)` or
`==> devbox: lan1 unreachable (the connection failed during probe)`, and the cache keeps it.
A laptop with no `timeout` command is refused with exit 2 before the first ssh. On macOS,
`brew install coreutils` and put its `gnubin` directory on `PATH`.

**A failure on every target keeps its code.** A handshake mismatch or an image that lacks a
`DEVBOX_REQUIRES` token skips that target. When it holds for every deployed target, the run
exits 5 or 6, as it did with one host, before any rental, so the operator learns that a deploy
is due. A refused gate password on every target exits 3, and so does a run where no target
answered and nothing else could take the gate. A pool too small for `DEVBOX_MIN_TOKENS` on
every target exits 8 whatever `DEVBOX_QUEUE_FULL_ACTION` says.

**Forcing one target.** `devbox verify --target <name>` and `devbox run --target <name> --
<command>` use that one target: a name from `DEVBOX_TARGETS`, `runpod` or `hetzner`. On a
deployed target the probe still runs, so the handshake, the health and the queue still apply,
and the unreachable cache is not read. No affinity, no grace and no rented target applies, and
the run joins that one target. `runpod`
rents or reuses this checkout's pod. `hetzner` creates or reuses this worktree's server, and
then probes it like a deployed target. `devbox compare --target <name>` runs its remote gate
there.

**gc and doctor.** `devbox gc` acts on every target in `DEVBOX_TARGETS`. A target that does not
answer is printed as "not collected", and the run exits non-zero, because the next gc depends
on knowing which hosts were cleaned. `devbox doctor` prints one block per target: reachable,
password accepted, the host key pin, the recorded host key and whether the two match,
protocol, health and pool, then the host's CPU limit, soft memory limit and swap. Each of
those three is `ok`, or `skip` with the host's reason, and never `ok` for a limit the host
cannot set. Then the admission rule: `ok` with the host's idle CPU share and its memory and I/O
pressure beside their limits when the host admits on pressure, and `skip` with the reason when
it admits on tokens, by its operator's choice or because it has no pressure readings, or when
it cannot read its idle CPU share.

### The gate password

A client reaches a deployed host as the account `devbox-gate`, with `DEVBOX_GATE_PASSWORD`, and
with no ssh key and no `~/.ssh/config` entry. The operator sets the same password on every
deployed host and hands it to each developer, who writes it into `.devbox.env`. That file is
gitignored, so the password stays out of every repository.

The account runs gate commands and nothing else. sshd forces every login through
`/usr/local/bin/devbox-gate`, which accepts one verb from a fixed list, checks every word, and
runs `/usr/local/libexec/devbox/gate-root` through sudo. `gate-root` checks every word again as
root. The account cannot open a shell, cannot run `docker`, and cannot read
`/etc/devbox/pgpassword`. Whoever holds the password can run code inside a workspace container
as `dev`, which is the job of a gate, so the container is the boundary.

The password reaches ssh through `SSH_ASKPASS`, set in the ssh process environment alone, and
never through an argument: `ps aux` is readable by every user on a laptop. This needs OpenSSH
8.4 or later, and `devbox doctor` checks the version. Each run opens its own ssh connection,
a `ControlMaster` socket in `$XDG_RUNTIME_DIR/devbox` at mode 0700 named by the run's pid, and
closes it when the run ends. That connection carries every call except the gate itself, so a
run authenticates once for the master of each target it probes, and once for the `run` verb on
each target it joins. The gate takes its own connection so that the host stops it when that one
ssh goes away, and a join that loses the race ends by dropping it.

The gate password goes only to a host whose key is its pin. ssh runs with
`StrictHostKeyChecking=yes` against devbox's own `~/.config/devbox/known_hosts`. Before the first
contact with a host, the client runs `ssh-keyscan -t ed25519` and writes the entry only when the
key it returned has the fingerprint in `DEVBOX_TARGET_<NAME>_HOSTKEY`. Every run also checks the
recorded entry against the pin, so an entry from before a pin changed does not win. A key that is
not the pin stops the run before any password is sent: the message names the target and both
fingerprints, and the target counts like a refused password (exit 3, 75 in strict mode). The
cause is a reinstalled host, or a man in the middle on the network the laptop is on. The client
probes every target on its own, often from an agent nobody watches, so a key recorded on first
contact was never compared by a person.

A refused password exits 3 with "the gate password was refused". After a rotation, that is
the line that tells a developer to update `.devbox.env`. The host's fail2ban jail does not
count a refused gate password, so retries with the old value do not get the laptop banned.
The `run` verb logs in again on a connection of its own. A password refused there ends that
join, and the run waits on in its other joins. On the granted target, or when every join ended
and this one ended first, the run exits 3 ("refused ... at the run step; the gate did not
run"), and a connect error there exits 3 as a target that did not answer.

`DEVBOX_MAX_QUEUE_WAIT` is the developer's ceiling on queuing, in seconds. Unset or 0 is no
ceiling, and each join waits out `DEVBOX_POOL_DEADLINE`. Set to a positive integer, it bounds
the wait from the first join, and each pool gets the same number as
`devbox-pool run --max-wait`. It never decides which targets are joined.

`DEVBOX_QUEUE_FULL_ACTION` decides what happens when no target is eligible (rule 5), or when
the ceiling runs out with no grant. `fail`, the default, exits 8 and
runs the gate nowhere. `local` runs the project's gate on this machine instead, but only when
every `DEVBOX_REQUIRES` token this project declares is satisfied here first, and only when
`DEVBOX_SERVICES` names no `postgres`. **A fallback that cannot satisfy
`DEVBOX_REQUIRES` on this machine does not run here, and does not stop.** It stays remote and
keeps waiting in the queues it waited in, now with no ceiling, because a gate that is quietly weaker
than the local one is the exact failure this project exists to prevent, and the developer's
own ceiling on their time never gets to override that check. When no target has a queue to
wait in, because none answered or none is healthy, and this machine cannot run the gate, the
run exits 8 with one line per target.

`postgres` in `DEVBOX_SERVICES` is refused on the same rule and for the same reason. Only
a target provisions the role, the database and the URL behind that service, and
`DEVBOX_REQUIRES` cannot express any of the three: its token forms are a path, a name on PATH
and a version pin. A gate run here would find its database URL (`DATABASE_URL`, or the
`postgres=` name of `DEVBOX_SERVICE_ENV`) unset, skip every database-backed test, and exit 0. So that run stays remote too, and the refusal
names the key. `devbox verify --local` is still the escape hatch for a developer who knows
their own machine has a database configured by hand.

### The project's config.env

An example, for a project called `my-app`:

```sh
DEVBOX_PROJECT=my-app
DEVBOX_REQUIRES="node=v22. shellcheck"
DEVBOX_FORWARD_ENV="TEST_SEED"
DEVBOX_SETUP="npm ci"
```

The gate itself is `.devbox/steps` beside this file (see "The steps of a gate"). A
`.devbox/config.env` with no `.devbox/steps` beside it exits 2.

The file is DATA. devbox reads it line by line and never sources it: one `KEY=value` per
line, `#` comment lines, blank lines, and one pair of matching outer quotes stripped. Quote
every value that holds a space, so the file reads the same way to a person as to the parser.
Nothing in a value is expanded. A line that is not `KEY=value`, a key that is not in the table below,
a key set twice, and a quote that is opened and not closed each stop the run with the file
and line number. A sourced profile made every value code, which is why the client carries a
guard per value and why doctor once read values that disagreed with `source`.

| Key | Required | Holds |
|---|---|---|
| `DEVBOX_PROJECT` | yes | the directory this checkout gets on the host |
| `DEVBOX_WANT_TOKENS`, `DEVBOX_MIN_TOKENS` | no | the vCPU count the gate asks for, and the floor it waits for; unset, the host sizes the gate (see below) |
| `DEVBOX_SETUP` | no | the command that installs dependencies in the workspace; unset, `devbox_install_locks`, the install of the project's lock files (see "The default setup" below). `devbox verify --local` runs it on this machine under `CI` or with `--setup`, and `devbox setup` runs it alone (**The setup of a local gate**) |
| `DEVBOX_RERUN` | no | `changed`, the default, carries, narrows and selects steps; `full` runs every step in full; see "The steps of a gate" |
| `DEVBOX_SETUP_INPUTS` | no | files whose content decides whether `DEVBOX_SETUP` must run again; unset, the setup runs on every run, and with `DEVBOX_SETUP` unset too, the lock files the default setup installs |
| `DEVBOX_SETUP_OUTPUTS` | no | what a setup writes beside no lock file, such as a generated asset folder or `~/.cache/ms-playwright`; the setup skip asks for each one, and `devbox ci cache` caches them. A setup other than the default install that sets none gets no CI cache |
| `DEVBOX_SHARED_INPUTS` | no | files every step reads, such as a lock file or a base tsconfig; a change to one runs every step |
| `DEVBOX_LOCAL_GATE` | no | with no `.devbox.env`: `ci`, the default since 4.0, runs the gate on this machine only with `CI` set or `--local`, `always` runs it here, the default before 4.0, `never` exits 2 |
| `DEVBOX_ENVIRONMENT` | no | a command run in the same shell before every other one, to export test-service settings |
| `DEVBOX_PROVISION` | no | a command RunPod runs as root before setup, to install system packages |
| `DEVBOX_REQUIRES` | no | what the image must carry; see below |
| `DEVBOX_FORWARD_ENV` | no | names of switches carried from the laptop to the gate |
| `DEVBOX_SERVICES` | no | the services the gate needs, separated by spaces: some of `postgres redis rabbitmq minio`; see "Services" below |
| `DEVBOX_SERVICE_ENV` | no | `<name>=<VARIABLE>` pairs, separated by spaces: the variable a service's value is exported under, when the default name does not suit |
| `DEVBOX_WORKER_MEMORY` | no | the memory one test worker needs, `1536M` by default, a whole number with `K`, `M` or `G`; it caps the worker count of a `runner=` step |
| `DEVBOX_STEP_MEMORY` | no | the memory a step without a runner reserves while it runs, `2G` by default, in the same form; only the committed file sets it (see "Memory" under Workers) |
| `DEVBOX_RUNPOD_IMAGE` | no | the RunPod image; a developer's `.devbox.env` value wins |
| `DEVBOX_GATE_MAX_SECONDS` | no | the gate's wall-clock limit on a deployed target, 7200 by default and 14400 at most; see below |
| `DEVBOX_LANES` | no | how many workspaces this worktree may hold on each target, 2 by default, 1 to 4; see below |
| `DEVBOX_MAX_RESUMES` | no | how many times a stopped gate may resume from its ledger, 1 by default, 0 to 9, 0 turns resuming off; see "Resumable gates" below |

**Refused in 4.0.** Each of these stops every command that reads its file with exit 2 and one
line that names the file, the line and what to write instead. `.devbox.env` refuses
`DEVBOX_VERIFY` with the same line.

| Refused | Write instead |
|---|---|
| `DEVBOX_VERIFY=<command>` | the line `verify -- <command>` in `.devbox/steps`, the one step the key ran |
| `DEVBOX_NEEDS_POSTGRES=1` | `DEVBOX_SERVICES=postgres` |
| `DEVBOX_DB_URL_VAR=<VARIABLE>` | `DEVBOX_SERVICE_ENV=postgres=<VARIABLE>`, or nothing for `DATABASE_URL` |
| `select=related` on a line of `.devbox/steps` | nothing: remove it, because every runner step selects its test files by what they read |

The three command keys are shell. Each becomes the body of a function, `devbox_setup`,
`devbox_environment` or `devbox_provision`, and that text crosses to the
workspace on stdin, so no command becomes part of an ssh argv. A command longer than one line
belongs in a script the project commits, named by the key: `DEVBOX_SETUP="bash
.devbox/setup.sh"`. Such a script sets its own `set -euo pipefail`; a hook does not.

`DEVBOX_PROJECT` may hold only `A-Za-z0-9._+-`, and may not be all dots or start with a dash.
`devbox verify` exits 2 on anything else, before it opens an ssh connection.

`DEVBOX_WANT_TOKENS` is the vCPU count the gate asks the pool for. `DEVBOX_MIN_TOKENS` is the
count below which it waits rather than starts. Both are optional, and most projects set
neither. Unset, the floor is 2, the least worker hint a pressure host grants. Unset, the want
is chosen per target from its probe: the host's whole core count on a host that admits on
pressure, which then sizes the hint itself, and half its token total on a host that admits on
tokens, so two gates fit at once. A RunPod pod, which is the checkout's alone, then gives the
gate every vCPU but one. Set `DEVBOX_WANT_TOKENS` only to cap the workers below what the host
gives, for example when each worker needs more memory than the workspace cap allows for that
many. `docs/pool.md` says how the pool grants them.

**What tokens still do on a host that admits on pressure.** A host with
`DEVBOX_ADMISSION=pressure`, the default from 3.4.0, admits the next run on its own idle
cores and its memory and I/O pressure, and no longer waits for a count of free tokens. Its grant is a
worker hint: the host's cores divided by the running gates plus this one, at least 2.
`DEVBOX_WANT_TOKENS` caps that hint, and the gate gets it as `DEVBOX_TOKENS`, as before.
`DEVBOX_MIN_TOKENS` is still checked, and a min above the host's core count makes the host
answer `never`. Such a host also keeps `DEVBOX_MAX_JOBS`: it admits no run while that many
run. A host with `DEVBOX_ADMISSION=tokens`, or without pressure readings, grants both keys and
keeps the job limit exactly as before. `docs/pool.md` section 3.2 holds the rule.

A project that needs a database names `postgres` in `DEVBOX_SERVICES`, and the server gives
this worktree its own Postgres role and database and exports the URL, by default as
`DATABASE_URL` (see "Services" below). On RunPod, `client/libexec/devbox-runpod-postgres` gives
the pod the same database, so a project's own provisioning never installs Postgres. Without
it, a suite skips its database tests and still exits 0.

The workspace role holds `CREATEDB` and `CREATEROLE`, so a suite can make a database per test
worker and run `CREATE ROLE` in its own fixtures. A project's integration tests failed on a
devbox with `permission denied to create role` before the second one. Postgres 16 lets that role
alter, drop or grant only the roles it made, because it holds ADMIN OPTION on those and on no
other. It cannot touch another workspace's role or the `devbox` admin role. It cannot make a
`SUPERUSER`, `REPLICATION` or `BYPASSRLS` role. It cannot grant a predefined role such as
`pg_read_server_files`, `pg_execute_server_program` or `pg_read_all_data`. `devbox gc` drops
the roles a workspace made, and every database they own, before it drops the workspace role.
The server adopts an existing `ws_` role only when its registry, the table `public.devbox_roles`
in the `devbox` database, lists it: the runner records each role it creates there, and gc
removes the entry with the role.

Role names are cluster-wide, so they are one namespace across every workspace on a host. Two
gates that create the same fixed role name collide, the second with `role "app_user" already
exists`. A suite that runs beside other workspaces gives its roles a per-run name, or drops them
at teardown. A workspace can drop a leftover role from its own earlier run, and no other.

`DEVBOX_GATE_MAX_SECONDS` is how long one gate may run on a deployed target. The default is
7200, two hours, and the ceiling is 14400, four hours. Anything else, 0 included, stops the run with exit 2
before anything reaches a host. The watchdog on the target stops a gate past it, and `devbox
verify` then exits 10. MEASURED: test processes spun at 100% of one core in an endless loop
for days, and nothing bounded how long a gate ran. A rented target does not read
the key. The limit counts from `go`, the moment the gate starts, and never includes the sync
and the setup, which the host bounds with its own `DEVBOX_HOLD_PREP_SECONDS`.

`DEVBOX_LANES` is how many runs of one worktree may run at once on one target. Each lane is a
full workspace with its own container, volumes, Postgres role and lock. MEASURED with one
workspace per worktree: several runs started from one worktree at once, and all but one waited
on one host's lock for tens of minutes while that host ran at about a third of its CPU. A run
takes lane 1 when it is free, because lane 1 is the warm one, and lane 2 only while lane 1 is
busy. Lane 1 keeps the slug of the releases before 3.0.0, so a warm workspace stays warm. The
project sets the count, because every lane costs the project's own disk and memory on every
target, and `devbox gc` keeps every lane up to it, so a lane above a lowered count is collected.
A value outside 1 to 4 stops the run with exit 2. The environment never sets it: verify and gc both
read the committed file, so they never disagree on which lanes are live.

**A step's command must call the project's LOCAL gate target, never the dispatcher.** The
dispatcher is the target that chooses between remote and local. Calling it from inside a
step recurses.

**The default setup.** A config with no `DEVBOX_SETUP` runs `devbox_install_locks`, a function the
hooks define in the workspace: `uv sync --locked --all-packages` in the folder of each `uv.lock`,
`npm ci --no-audit --no-fund` in the folder of each `package-lock.json`, `pnpm install
--frozen-lockfile` in the folder of each `pnpm-lock.yaml`, and `yarn install` in the folder of each
`yarn.lock`, with `--immutable` when a `.yarnrc.yml` beside it marks yarn berry and
`--frozen-lockfile` for yarn classic. It installs every one of those files that git tracks outside
`node_modules/` and `.venv/`. When `DEVBOX_SETUP_INPUTS` names a lock
file, only the lock files it names are installed: a project may track a lock file its setup never
installs, such as one of a second app in the same repository. A lock file an exclude rule holds back is
named and not installed. With no `DEVBOX_SETUP_INPUTS` either, the setup skip keys on the lock
files it installs. `--locked` fails the setup on a `uv.lock` that its `pyproject.toml` has outgrown,
where `--frozen` would install it without a word. Before `pnpm install` the setup removes
`node_modules/.pnpm-workspace-state-v1.json`, so pnpm compares the lock file with what is installed.
MEASURED: a seed copied a sibling worktree's `node_modules/` with that file, pnpm answered
"Already up to date" because no lock file was newer than the file's timestamp, and the setup wrote
the key of an install that never happened over another commit of a git dependency. A project that needs one more command composes the function:

```sh
DEVBOX_SETUP="devbox_install_locks && uv run --directory app --frozen python -m app.prepare_assets"
```

A machine without the tool a lock file needs fails the setup with `devbox: <lock> needs <tool>,
which this machine does not have`, and no step runs. The image carries pnpm only as the `pnpm`
feature, and a setup that went on without the install would run the gate with no dependencies.
MEASURED before this: every project wrote `uv sync` and `npm ci` beside each lock file in a setup
script of its own, and a `pnpm-lock.yaml` or `yarn.lock` with no `DEVBOX_SETUP` was refused, so
each such project wrote its own install too.

**A `.venv` or `node_modules` symlink is removed.** Before any setup, and before the setup skip
reads its outputs, the workspace removes a `.venv` or `node_modules` symlink in each folder
below the root that holds a lock file; the host removes one at the root after the sync. MEASURED:
a worktree whose `.venv` was a symlink to another checkout sent a pointer to a laptop path, and
`uv venv --allow-existing` adopted the dangling link and left a venv with no `pyvenv.cfg`. The
sync stops a new symlink at any depth, and an older one survived in the workspace. A setup on
this machine, `devbox setup` or `devbox verify --local`, removes none: there the link is the
developer's own.

`DEVBOX_SETUP_INPUTS`, `DEVBOX_SETUP_OUTPUTS` and `DEVBOX_SHARED_INPUTS` are paths relative to
the checkout root, separated by spaces, with no `..`, no leading `/` or `-`, and only letters,
digits and `. _ + @ / -`. A `DEVBOX_SETUP_OUTPUTS` path may also start with `~/`. All three, and
`DEVBOX_LOCAL_GATE`, come from the committed file alone: an exported `DEVBOX_SETUP_INPUTS` would
skip a setup the lock files say must run, an exported `DEVBOX_SETUP_OUTPUTS` would let a CI cache
restore a setup key without the outputs, and an exported
`DEVBOX_LOCAL_GATE` would run a gate on a laptop the project refused. `DEVBOX_RERUN` may also
come from the environment, which wins over the file.

### Services

A project names the services its gate needs, and the client starts or reaches each one before
the first step of every gate. MEASURED before this key: projects each carried a script
that installed a broker or an object store, polled it until it answered and made the run's own
vhost or bucket, and one ran it as a `services` step that a carried plan skipped, so the next
step met a stopped server. A service is never a step.

```sh
DEVBOX_SERVICES="postgres redis rabbitmq minio"
DEVBOX_SERVICE_ENV="postgres=TEST_DATABASE_URL"
```

| Service | Where it runs | Per run | Exported as, by default |
|---|---|---|---|
| `postgres` | the host's shared server | this worktree's own role and database | `DATABASE_URL` |
| `redis` | inside the workspace, the `redis` feature | the workspace's own server | `REDIS_URL` |
| `rabbitmq` | the host's shared broker | a vhost `devbox-run-<run id>`, made through the management API | `AMQP_URL` |
| `minio` | inside the workspace, the `minio` feature | a fresh server with random keys and a bucket `devbox-run-<run id>` | `S3_ENDPOINT_URL`, `S3_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` |

In the vhost and bucket names, the dot of the run id becomes a dash. A bucket name with a dot
breaks virtual-host addressing in an S3 client. `DEVBOX_SERVICE_ENV` renames a value by its
name: `postgres`, `redis`, `rabbitmq`, `minio` (the endpoint), `minio-bucket`,
`minio-access-key` and `minio-secret-key`. A name for a service the project does not declare,
a service named twice, an unknown service and two values on one variable each exit 2 with the
file named. All three keys come from the committed file alone: an exported `DEVBOX_SERVICES`
would start a server the project never declared.

The hooks script starts each service that is not running and waits at most 60 s for its
answer. A service that does not answer ends the gate with exit 3 and `devbox verify: service
<name> did not answer in 60 s`, before any step. A workspace whose image lacks the feature ends
the same way, with the feature named. The vhost goes, and the MinIO of the run stops with its
data, once the gate process has ended. `gc-vhosts` removes a vhost a killed run left. `devbox
run` starts the declared services before its command too.

`devbox verify --local` and CI start the services as docker containers on fixed images:
`pgvector/pgvector:pg16`, `redis:8.0`, `rabbitmq:4.3-management` and the `pgsty/minio` fork at
one release, because MinIO no longer publishes its own images. They match a host's workspace:
postgres runs with `max_connections=300` and its URL has the `postgresql+psycopg://` scheme of a
host's DSN, and rabbitmq publishes 5672 and its management API 15672 on those fixed 127.0.0.1
ports when both are free, as on a CI runner, else on ports docker picks. Every other port is
published on 127.0.0.1 alone, to a port docker picks. The postgres and rabbitmq containers stay up for the
next gate and give each run its own database and vhost. The redis and minio containers belong
to one run. With no docker, a gate on this machine that declares a service exits 2 and names
the services. A service that does not answer in 60 s exits 3, and another docker failure 1.

Release 4.0 refuses `DEVBOX_NEEDS_POSTGRES` and `DEVBOX_DB_URL_VAR`, the older form of
`postgres` in `DEVBOX_SERVICES` and its `DEVBOX_SERVICE_ENV` name, with exit 2 ("Refused in
4.0" above).

### The steps of a gate

`devbox verify` runs the steps of `.devbox/steps`, and a project without that file exits 2.
Releases before 4.0 ran a `DEVBOX_VERIFY` as one step named `verify`. Release 4.0 refuses the
key, and the line `verify -- <command>` is that step. MEASURED before this: every project put a wrapper of its own
in front of the client, with its own plan, record, retry and cancel, and the copies of one
design disagreed. One wrapper cancelled nothing on every run, because it read a key this client
refuses. Another printed a cancel for every SIGTERM, so a time limit read as a cancel by another
session. `docs/specs/2026-11-14-client-owns-the-gate-design.md` holds the design.

One step per line. `#` starts a comment line. The words before ` -- ` are the step's name and
its attributes. The words after it are the command, which the workspace bash runs as written:

```
<name> [each=<dir>/] [after=<step>,<step>] [runner=vitest|pytest] [narrow=failed]
       [dir=<dir>/] [shards=<n>] [requires=<token>,<token>] [inputs=<path>,<path>]
       [memory=<size>] [cgroup=nested] [rerun=always] -- <command>
```

| Attribute | Default | Meaning |
|---|---|---|
| `each` | none | a directory pattern that ends in `/`, such as `apps/*/`. The line becomes one step per matching directory that holds a file, in sorted order. `{dir}` (the directory, with its `/`) and `{name}` (its last part) are replaced in the name, `inputs`, `after`, `dir` and the command. The name must hold `{name}` |
| `after` | none | the step starts when each named step has ended, passed or not. A name that holds `{name}` means the same module's step on an `each` line, and every module's step elsewhere. Steps that run at once share the grant, so `after=` orders steps and is never needed for CPU |
| `runner` | none | the command is a vitest or a pytest run. The client appends the ledger plug-in, the worker option and the test files to run, in batches when the files make the command longer than 96 KiB |
| `narrow` | none | `failed`: after a failure of named test files with code 1, run only those and the changed test files, when the step cannot select. Needs `runner` |
| `dir` | the checkout root | a folder of the checkout that ends in `/`, written relative to the root, with no `.` or `..`. The command runs there, and the client passes each test file relative to it and records it from the root |
| `shards` | 1 | how many CI jobs `devbox ci matrix` gives this step, 1 to 9999. Needs `runner`. It is not part of the step's key |
| `requires` | none | `DEVBOX_REQUIRES` tokens that only this step needs, in the same token rule. A run asks the targets for the tokens of the steps it runs, and a carried step asks for nothing |
| `inputs` | learned | an override of what the step reads. A path that ends in `/` is that directory and everything under it. Any other path is a bash pattern in which `*` also matches `/`. A step without a runner that sets it is never traced. A runner step is traced either way, and `inputs=` sets only its key |
| `memory` | `DEVBOX_WORKER_MEMORY` or `DEVBOX_STEP_MEMORY` | a whole number with `K`, `M` or `G`. On a runner step, the memory of one of its workers. On a step without a runner, what it reserves while it runs. It is not part of the step's key |
| `cgroup` | none | `nested`: the step's processes run in a cgroup at depth 2 or more. See "cgroup=nested" below. It is part of the step's key |
| `rerun` | none | `always`: the step runs in full whatever `DEVBOX_RERUN` says |

`select=related` exits 2 since release 4.0, by its line, and the line says to remove it: every
runner step selects its test files by what they read. Release 3.4 read it and ignored it with a
warning. `shards=` is not part of the key.

**cgroup=nested.** A test that reads its own cgroup from `/proc/self/cgroup` and needs a path
of depth 2 or more fails in a workspace, which runs every
gate process in `/init.scope`, depth 1, and the `dev` user cannot create a cgroup there. Before
the command starts, the runner reads the step shell's cgroup from `/proc/self/cgroup`. At depth
2 or more, as on a laptop under systemd or a CI runner, it changes nothing. Otherwise it runs
`sudo -n mkdir -p /sys/fs/cgroup/devbox/<name>` and writes the step shell's pid to that
cgroup's `cgroup.procs` with `sudo -n`, so every process the command starts runs in
`/devbox/<name>`. A step that cannot be moved does not run: it fails with code 2, and its log
names the cause. After the step, the runner removes the cgroup with `sudo -n rmdir`. A process
the step left behind keeps the cgroup, and the runner prints
`devbox-steps: <name> left its cgroup <dir>` without failing the step. The cgroup sits below
the workspace's own, so the workspace's memory limit still holds that process. The line a
project writes:

```
cgtest cgroup=nested -- npm run test:cgroup
```

A name is `[a-z0-9][a-z0-9:_-]*` after expansion, unique in the file. A step with `runner` ends
where that runner's options may follow: `npx vitest run --project api`, not `npm test`. An `each`
pattern that matches no directory is an error, and so is a `dir=` folder the checkout does not
hold. `devbox verify` refuses a file that breaks a rule with exit 2 and the line number, before
any target is asked.

A monorepo whose modules each get their own type check and test step, each test step in its
module's folder:

```
# .devbox/steps
typecheck:{name}  each=mods/*/                                     -- npx tsc -p {dir}tsconfig.json --noEmit
test:{name}       each=mods/*/  runner=vitest narrow=failed dir={dir} -- npx vitest run
smoke             rerun=always  runner=vitest                      -- npx vitest run --project smoke
```

A Node project:

```
# .devbox/steps
format      -- npm run format:check
typecheck   -- npm run typecheck
lint        -- npm run lint
test        runner=vitest narrow=failed shards=4 -- npx vitest run
build       -- npm run build
```

A Python project:

```
# .devbox/steps
fmt         -- uv run ruff format --check
lint        -- uv run ruff check
typecheck   -- uv run mypy src
test        runner=pytest narrow=failed -- uv run pytest
```

No `inputs=`, no worker count, no `cd` and no CPU pin. Two suites that share the workspace
Postgres still run one after the other, because they share data, not CPU:
`service runner=pytest after=test dir=service/ -- uv run pytest`.

**The plan.** Each step has a key: the sha256 of the client version, `.devbox/config.env`, the
step's own line, the hash of each forwarded variable, the content of `DEVBOX_SHARED_INPUTS`, and
the content of its inputs. Its inputs are its `inputs=` when the line sets them, else what its
last trace read (below), else every synced file. Under `DEVBOX_RERUN=changed`, the default:

- a step whose key passed in a complete record of any worktree of this repository carries and
  does not run. When every step carries, `devbox verify` prints green and asks no host;
- a runner step whose key changed runs only the test files that can see the change
  ("Learned selection" below). When no test file can, it carries with the reason
  `no test read a changed file`;
- a `narrow=failed` step that cannot select, whose newest result failed with code 1, with named
  failed test files and none still running, runs those files and every changed test file of its
  runner, unless its runner's configuration changed since that result;
- every other step runs in full.

`DEVBOX_RERUN=full`, `--full` and `--fresh` run every step in full. A flag wins over the
environment, the environment over `.devbox/config.env`, and the file over `changed`. A step
with `rerun=always` runs in full under both values. `devbox verify --plan` prints each step's
plan and its reason, and under a step that selects or narrows one line per test file with its
reason, and runs nothing. `devbox verify --step <name>` runs only the named steps, as a CI
shard does: its record is partial and never prints green, and a step it passed carries later.
The client starts no run by itself. No timer, no age rule and no forced full run exist: a full
run is `--full`, or a CI job that runs every step.

**What a step reads.** A step without `inputs=` learns its inputs. The runner traces it with
`strace -f` when its map holds no valid trace of it, when its line, `.devbox/config.env` or the
trace format of the client (`DEVBOX_TRACE_FORMAT`) changed since that trace, and on `--full`. A
new client version alone keeps the trace. Between traces it runs untraced.
MEASURED in a workspace: `strace` made a type check and a lint run from half again to several times as long,
more than most changes save. The step's key then covers the content of each file the trace
read, the names of the synced files and folders directly in each directory it listed, and the
setup key when a read fell under `node_modules/` or `.venv/`. A listing reads names alone, so a
file added to or removed from a listed folder changes the key, and an edit to a file the step
only listed does not. MEASURED: when the key held every synced file under a listed folder, a
lint and a format check that listed `docs/` ran again on a one-line Markdown edit, and a type
check that listed the checkout root never carried. A tool that walks a tree lists each folder
it enters, and each of those counts as listed. The setup key is the hash of
the `DEVBOX_SETUP_INPUTS` files, else of every `package-lock.json`, `uv.lock`, `pnpm-lock.yaml` and
`yarn.lock`. A path the
sync does not send, and anything under `.git` or `.git-common/`, never enters a key. A step
trace that was cut short is partial, and the step keys every synced file until a whole trace
replaces it. A host without `strace`, or one where it cannot attach,
runs the step untraced: the step keeps its earlier inputs or every synced file, and `--plan`
says `no trace: <reason>`. A traced step that fails and ran a setuid program, such as `sudo`,
runs again untraced, because a tracer that is not root drops that bit.

The maps live at `<git common dir>/devbox/maps/<step>.<context>.map`, one per step and context,
plain text written by rename. The context of a runner step is its config, step line, forwarded
values and setup key, with the devbox client's own entries left out of each lock file. The
context of a step with no runner is its config and step line. Both also hold the client's trace
format, and neither holds the client version. Worktrees of one checkout on other client versions
or other lock files therefore keep their own maps, and never reset each other's passes. A lock
file edit starts a new map for a runner step, and keeps the map of a lint that read nothing
under `node_modules/` or `.venv/`. A lock file edit that only bumps the devbox client keeps the
map of a runner step too, while the setup still runs again. A bump also rewrites the pin in
`package.json` or `pyproject.toml`, which test files read, so selection compares each file of
those two names, at any depth, with every line that names the client left out: the
`"@launchwrighthq/devbox-client"` dependency line of `package.json`, and each key line or quoted
item naming `devbox-client` in `pyproject.toml`. MEASURED: after a client bump every vitest test
file read `package.json`, and selection picked every test file with the reason
`read package.json`. A complete gate keeps those hashes as `<run-id>.unpinned` beside its record.
A pass that an older client recorded has none, so the first bump after the upgrade selects its
readers once. Another line of either file still selects the test files that read it, and the
record key, the setup key and the sync keep the real hash. The client's entries in a lock file
are found by its name, `@launchwrighthq/devbox-client` or `devbox-client`: in
`package-lock.json` its spec line and its `node_modules/` entry, in `pnpm-lock.yaml` and
`yarn.lock` each key that names it with the lines under it, and in `uv.lock` its `[[package]]`
block and each `{ name = "devbox-client", ... }` entry. MEASURED: a project pins the client in
`package.json` or `pyproject.toml`, so each client release it adopts rewrites its lock file, and
every worktree that merged a bump ran every test file of every runner step in full, 60 to 90
minutes each on a busy fleet. A map that client 4.3.0 or older wrote under a lock file that
names the client sits under another context, so the first gate of a newer client starts one new
map for each runner step. Each step keeps its 8 newest
maps. A map named `<step>.map`, which an older client writes, is never read or changed.
Only a complete gate updates the maps. A map that cannot be read runs its step in full, with one
warning line.

**Learned selection.** A runner step that runs is traced every time, inside the runner. The
vitest reporter, and a hook the runner loads into every vitest worker through
`NODE_OPTIONS=--import`, record each repository file a test file opens, stats, lists or
imports, and each file a module it imports reads, also when that module came from the module
cache. MEASURED on a suite of a few hundred test files: the cost was below what the host's noise
lets a run measure. Under `changed`, a runner step whose key changed runs a test file for one of
these reasons, which `--plan` prints:

| Reason | When |
|---|---|
| `changed` | the test file differs from its last pass |
| `failed` | it failed in the step's newest result |
| `new` | it matches the runner's name rule under the step's `dir=` and no map holds it: `test_*.py` and `*_test.py` for pytest, `*.test.*` and `*.spec.*` with a script extension for vitest |
| `no trace` | it has never passed, or the record of its last pass was pruned |
| `partial` | its trace may miss reads, for a reason under "What makes a test file partial", so any change of its step's inputs runs it |
| `read <path>` | a file it read differs, or a directory it listed holds other entries |

The client passes exactly those files to the runner, in path order. A file every test reads,
such as `package.json` or a root `conftest.py`, is in every file's reads, so a change to it
selects every file. A change to the runner's own configuration runs the step in full, so the
runner decides what it collects: `pytest.ini`, `.pytest.ini`, `pyproject.toml`, `tox.ini` or
`setup.cfg` for pytest, `vitest.config.*`, `vite.config.*` or `vitest.workspace.*` for vitest,
in the step's `dir=` or a folder above it. The client compares them with the step's last full
run, and for a narrow with the record it narrows by. A move of the devbox client pin alone is
no change. MEASURED: a project took a folder out of its pytest `testpaths`, the selection still
passed that folder's test files by path, pytest loaded their `conftest.py` anyway, and the step
died at load. A full run that passes with a complete trace removes from the map every test
file it did not run, because its runner no longer collects it. A map an older client wrote kept
such a file, and the plan reads the same rule off it: a test file of the map that existed at the
step's last full run, which passed, and that the run neither recorded nor gave a newer result,
reaches no selection, narrow or test line of the step, so a resume never passes it by path. The client never runs
`vitest related`, whose "No test files found" exits 0.
A runner step runs every test file instead when its map is missing, when its map was traced
under another config, client, step line, forwarded value or setup key, or when its newest
result failed with another code than 1 or left a file running.

**What makes a test file partial.** A `worker_threads` Worker that a vitest test starts records
its reads for that test file. So does a `node` child that the test starts directly with `spawn`,
`execFile` or `fork`. The hook loads in each one through `NODE_OPTIONS` and confirms at once that
it loaded, so the test file stays complete. A test file is still partial when:

- it starts a Worker with `eval: true` or `env: SHARE_ENV`, or a Worker or child whose
  environment drops `NODE_OPTIONS`, because no hook confirms there;
- it starts node under a shell, or through `npx` or `npm exec`;
- it starts another program, such as `bash` or `git`, that may read repository files;
- under vitest's `isolate: false`, it may reach a live Worker or child that an earlier test file
  started, with the reason `shared worker`;
- its trace was cut short, or a path in it holds a tab or a newline.

A program reads no repository file when three facts hold. It sits outside the repository. No
argument names a repository path. No word of its command is an interpreter or a build tool, such
as `python`, `node`, `sh`, `make` or `npm`. So `git rev-parse HEAD` marks nothing partial, because
`.git/` is outside every key. MEASURED: a session fixture that ran it once marked every test
file of a suite partial, and selection gave that suite nothing.

`sh -c` or `bash -c` of one plain command marks nothing partial either, because that command
is judged alone. `execSync("git rev-parse --short HEAD")` starts one. A command string with any
other character, such as `;`, `&&`, `|`, `$`, a quote, a glob or a redirection, stays partial. A
program under `node_modules/` or `.venv/`, such as esbuild's service binary, stays partial,
because it can read repository files where no trace sees them.

A partial file runs whenever an input of its step changed, whatever its own reads hold. Its own
reads still count among the step's inputs, so an edit that no test of the step read carries the
step.

**Workers.** A container shows every core of its host, so a runner that sizes its pool from the
cores it sees starts one worker per host core on a grant of a few tokens. MEASURED: projects
pinned vitest to the granted cores, because tests that passed on a laptop timed out at 5 s on a
devbox. Every step gets `DEVBOX_WORKERS=<n>`. A vitest step gets `--maxWorkers=<n>`, plus `--minWorkers=1` on vitest 2 and 3, and a
pytest step `-n <n>` when pytest-xdist loads in the step's own pytest, which the runner asks
with `-VV`. `<n>` is the grant, `DEVBOX_TOKENS` or the cores of `nproc` on a laptop and in CI,
divided by the runner steps that run at that moment. It is capped by the workspace's memory
limit less 4 GiB, divided by the same runner steps and by `DEVBOX_WORKER_MEMORY`, and by the
number of files the step runs, and it is at least 1. That count is the step's fair share. The memory limit is the workspace's `memory.max`, else `memory.high`,
else the machine's `MemTotal`. A command that holds `--maxWorkers`, `--pool-options`, `-n` or
`--numprocesses` keeps its own value, and its step log says so.

At most as many runner steps as the grant has tokens run at once, because each gets at least one
worker. A ready runner step past that waits until one ends, in plan order and still after its
`after=` steps, and one line says that runner steps wait. A step without a runner never waits
for the grant. MEASURED: every runner step of a monorepo started together and ran several times
as many test processes as the grant had tokens, and the host's load failed most of them on
timeouts.

**Memory.** The steps that run at once share one memory budget: the workspace's memory limit
less 4 GiB. A runner step reserves its workers times its worker memory, `memory=` else
`DEVBOX_WORKER_MEMORY`. A step without a runner reserves its `memory=`, else
`DEVBOX_STEP_MEMORY` from `.devbox/config.env`, else 2G. A step starts only while its reservation
fits what the running steps leave. Each time a step can start, the ready runner steps start
first, with their fair share, and the steps without a runner take what is left, each kind in
plan order. MEASURED: a gate that started its short steps first, in plan order, left its vitest
step 2 workers, and that step kept them for over an hour after the short steps ended, because
vitest and pytest-xdist never add a worker to a run. A runner step that does not fit first
shrinks its workers to the count that fits. A step that cannot fit waits for a running step to end, and the first time
one waits a line says `<n> steps wait for memory: <free> of <budget> free, <name> needs <size>`.
When no step runs, the next ready step starts whatever its size, so a large reservation never
stalls a gate. Each start line names the reservation, as `lint started, reserving 2.0G`. A
machine whose memory cannot be read holds no step by memory. A reservation is an estimate the
project states, never a limit: the kernel enforces only the workspace limit. MEASURED: a gate
whose grant matched the host's cores started one runner step per token beside the steps without
a runner, in one workspace, and about a quarter of its steps timed out on memory reclaim while
most of the host's cores stood idle (`docs/specs/2026-11-16-step-memory-budget-design.md`).

**Files, never excludes.** The client never passes `--exclude`. A selected or narrowed step runs
its list of files. A resumed step runs its test files less those whose last ledger record is
`pass`, as file arguments. It runs every test file that failed or was still running in its own
ledger, and every file of a step it never started, and it never reads another branch's record to
decide what it owes. A step that failed in the stopped run is never counted as passed on the
resume. A fresh gate narrows a `narrow=failed` step only by the newest complete record of the
same branch. With none, or on a detached HEAD, the step runs in full, and `devbox verify --plan`
says why. `devbox result` still falls back to the newest record of any branch. MEASURED: a vitest 2 release ignored an `--exclude` from the command line in
a project that set its own `exclude`, and ran every passed file again. Every file of such a
list lies under the step's `dir=`, and is a test file of its runner by the name rule or by the
step's map, so a failed file that an older record gave to another step's folder never reaches
this step, and a step whose recorded failed files all lie elsewhere runs in full. A `dir=`
step gets each file relative to its folder, and the runner copies the vitest reporter into
`<dir>node_modules/.devbox-ledger/`, because vitest 3 refuses a reporter outside the project
folder.

**Long file lists run in batches.** A wrapper such as `npx`, `npm exec`, `npm run` or a
project's own `sh -c "$*"` joins the command and every file into one string, and Linux refuses
one argument over 131072 bytes. MEASURED: a vitest step of a few thousand files composed a command
over that cap, and its `npx vitest run` exited 249 after 4 seconds and printed nothing. When the
step's command with every file appended passes 98304 bytes (96 KiB), the runner splits the
files into batches, each of whose command fits, and runs the step command once per batch, in
order, in the same step. Each batch gets the same plug-in, worker option, `DEVBOX_WORKERS` and
trace hook. Every batch runs, also after one fails. The step passes only when every batch
passes, and its code is the first failed batch's code. The memory reservation stays one per
step. The step log names the reason and the batch count, then one line per batch, here for
the 3000 files of `tests/test-steps-batches.sh`:

```
devbox-steps: test lists 3000 files, a command of 141107 bytes, over the 98304 this runner allows below the 131072 one argument may hold when a wrapper such as npx joins the command into one, so it runs in 2 batches
devbox-steps: test batch 1 of 2, 2089 files
devbox-steps: test batch 2 of 2, 911 files
```

A failed batch adds `devbox-steps: test batch 1 of 2 failed with code 1`.

A step that streams prints these lines too. A list under the budget runs as one command,
byte for byte as before. A file whose name alone passes the budget runs in a batch of its own.
The ledger plug-ins and the vitest trace writers append, and the pytest plug-in writes its trace
under a new name rather than replace a file an earlier run wrote under the same pid, so every
batch's lines reach the ledger and the trace.

**A runner step below its fair share runs in waves.** vitest and pytest-xdist fix their worker
count when they start, so a step that starts with fewer workers than its fair share, because
the running steps hold the memory, keeps them to its end. MEASURED: a vitest step that started
with 2 workers kept them for over an hour after the steps that held the memory ended. Such a
step, when it has a file list (its selected, narrowed or resumed list, else its test files),
runs its files in waves: one run of its command over a slice of the files, then the next
slice with the workers that fit when that wave starts, until every file ran. A wave below the
fair share F with W workers runs `ceil(N × W / (4 × F))` of the step's N files, at least W, so
it lasts about a quarter of the step's length at its fair share. A wave that starts at the
fair share, and the eighth wave, run every file left. A step that starts at its fair share, a
step with no file list and a command that sets its own worker count run in one go, as before.
Each wave is batched like a whole step, keeps the step's log, ledger and trace, and every wave
runs after one fails; the step's code is the first failed wave's. Each wave prints one line,
also into the step log:

```
[12 s] test wave 1: 5 of 40 files left, 2 of its 4 workers
[13 s] test wave 2: 5 of 35 files left, 2 of its 4 workers, reserving 3.0G
[14 s] test wave 3: 30 of 30 files left, 4 of its 4 workers, reserving 6.0G
```

A failed wave adds `devbox-steps: test wave 1 failed with code 1` to the step log.

**The runner.** `client/share/steps/devbox-steps` crosses to the workspace in the hooks, with
the plan. It runs the steps in parallel by `after=`, each in a bash of its own after
`DEVBOX_ENVIRONMENT`, so a step sees what that command exports, and not a shell variable or a
function it only sets. The declared `DEVBOX_SERVICES` start before `DEVBOX_ENVIRONMENT` on
every path (a remote gate, `devbox run` and `--local`), so that command can build a value from
a service's exports, such as a URL derived from the database URL a service sets. Each step has one log, under `/home/dev/.devbox/logs/<run-id>/` in the
workspace and under the private dir with `--local`. The runner writes a ledger `step` line for
each step itself, and for a `runner=` step it adds the ledger plug-in on the command line, so a
project changes no test configuration. A plan in which one step runs streams that step's
output. With several, the log of each failed step follows the summary. The runner sends each
step's trace back on the same output, gzipped in base64 lines that the client keeps off the
terminal, so the host stores nothing. The last line is the verdict:

```
devbox: green (5 steps: 3 ran, 2 carried)
devbox: red (test failed: 3 files; typecheck failed)
```

A gate whose record does not carry ends in `devbox: incomplete (run <run-id> does not carry:
<reason>)`. The reason is `files changed while it ran`, `a step did not end`, or the stop:
`stopped by SIGTERM`, `stopped by SIGINT`, `cancelled by a newer gate of this checkout`,
`stopped by the watchdog on <target>: <reason>` or `OOM-killed on <target>`.

A gate whose every step passed, and whose synced files changed while it ran, ends in this last
line and exits 0:

```
devbox: incomplete (run <run-id> does not carry: files changed while it ran)
```

That result does not describe the files on disk, so a caller that reads the output takes only
`devbox: green (` as a pass. A caller that reads the exit code sets `DEVBOX_STRICT_TREE=1`, and
the same gate exits 13 (**Exit codes**).

A step that reads
pass while a test file of it failed makes the verdict red, as
`devbox: red (test passed with 2 failed files)`. `--failed-steps` names that step, and
`devbox verify` exits 1.

After a red verdict, `devbox verify` prints one more line on stdout, for a landing script:

```
verify: failures {"test": {"code": 1, "attributable": true, "failedFiles": ["src/a.test.ts"]}, "typecheck": {"code": 2, "attributable": false, "failedFiles": []}}
```

The line is `verify: failures ` and one JSON object, with one entry per failed step in plan
order. `code` is the step's exit code, and 1 for a step that reads pass beside a failed test
file. `failedFiles` holds the failed test files of the step, relative to the repository root.
A step is `"attributable": true` when its failed files name every failure of it: the step
ended with code 1, at least one test file of it failed, and none was still running when it
ended. That is the rule of `narrow=failed`. Every other failed step is `"attributable": false`
with an empty `failedFiles`, such as a step with no `runner=`, or a runner that crashed. A
gate on a target, a rented pod, `--local` and `--step` all print the line. A green gate
prints none, and neither does a gate that ends in `devbox: incomplete`, because a record that
does not carry proves nothing about its tree. A reader that finds no line counts the whole
gate as one failure it cannot explain.

A script reads the exit code, never the text: the code of the first failed step in plan order,
0 when none failed. With one step, such as `verify -- <command>`, that is the code the command
returned, as the gate of one command returned it before `.devbox/steps`.

**The record.** Every gate writes `<git common dir>/devbox/records/<run-id>.record`, plain
text with one field per tab, beside `<run-id>.files`, the list of hashed files, and
`<run-id>.log`, the gate's output. The 200 newest records stay. A cancelled, stopped or killed
gate, and one during which a synced file changed, writes `complete 0` and the verdict's reason
in a `reason` line, and nothing carries from it. A step's mode is `full`, `narrowed`,
`selected` or `shard`. `selected` is also the mode of a step that carried because no test read
a changed file. A shard ran a part of its step by design, so nothing ever carries, narrows or selects from it.

The ledger names a test file's runner, not its step. When several steps of that runner ran, the
record gives the file to the steps whose plan names it, else to the steps whose `dir=` is the
longest prefix of its path, a step without `dir=` counting as the shortest, and among those to
the ones whose `inputs=` holds it when any does. A file under no such folder goes to no step.
MEASURED: a fallback that gave such a file to every step of its runner recorded one test file
under every step of a monorepo with one vitest step per module, and `--failed-files <step>`
listed the failed files of every module.

`devbox result` prints the newest record of this branch, else the newest of any branch: one
line per step with its outcome, seconds and code, then the verdict. `--failed-steps` prints its
failed steps, one per line. `--failed-files [<step>]` prints its failed test files, one per
line. `--log <step>` prints the saved log of one step, from the runner's header
`== <step>: <log path>` of that run to the next one. The runner's `devbox-steps: trace`,
`result` and `untraced` lines are left out. `--json` prints the whole record as one
JSON object on one line: `run`, `at`, `client`, `branch`, `commit`, `target`, `scope`,
`complete`, and `steps`, each with `name`, `key`, `outcome`, `seconds`, `code`, `mode` and
`failed_files`. A landing script reads these and parses no text.

**Probing another revision.** `devbox probe <rev>` checks `<rev>` out in a worktree at
`<git common dir>/devbox/probe`, runs each failed test file of the newest record with that
step's command from `<rev>`'s `.devbox/steps`, one file at a time in one `devbox run`, and
removes the worktree. `--local` runs them on this machine, after the project's setup. Each file
prints one line on stdout, and the test output goes to stderr:

```
probe test src/a.test.ts fail
probe test src/b.test.ts pass
probe lint - unattributed
```

A failed step that named no test file prints `unattributed`. The probe exits 0 when every file
ran, whatever its outcome, and when the record has no failed step. It exits 1 when there is no
record, or when a file could not run: the file or its step is gone at `<rev>`, or the run ended
before it. It exits 2 for a usage error or a revision that names no commit.

**Probing this checkout.**
`devbox probe --record [--local] [--from <worktree>] [--wait <s>] <files...>` runs the named
test files in the current checkout. It makes no worktree and takes no revision. A landing
script calls it in a detached worktree that holds the merged base, with the failed files of
the branch's gate as arguments.

Each file must be a failed test file of the newest record, and the step that the record names
runs it. A path is relative to the repository root, as `devbox result --failed-files` prints
it. `--from <worktree>` names the checkout whose newest record and `.devbox/steps` give each
file its step. Use it in a detached worktree, which has no branch and so no record of its
own. Without `--from`, the current checkout gives both.

The files run in one `devbox run`, or on this machine after the project's setup with
`--local`. Each file prints its `probe <step> <path> pass|fail` line on stdout. When a file
fails, the last stdout line is the failures line of a gate, with the files that failed here:

```
probe test src/a.test.ts pass
probe test src/b.test.ts fail
verify: failures {"test": {"code": 1, "attributable": true, "failedFiles": ["src/b.test.ts"]}}
```

The probe exits 0 when every file passes, and then prints no failures line. It exits 1 when a
file fails. It exits 2 when it could not run: no file, a file that the record does not name
as failed, a file or a step that the checkout does not hold, no record, or a run that ended
before a file. An exit 2 prints no failures line.

Both forms take one lock per repository. By default a second probe is refused at once.
`--wait <s>` waits up to that many seconds for the lock, and exits 2 when the other probe
still holds it.

**CI runs the same steps file.** `devbox ci matrix` prints the GitHub Actions matrix of
`.devbox/steps`, one entry per step and one per shard of a step with `shards=`:

```
{"include":[{"step":"lint","shard":"1/1"},{"step":"test","shard":"1/4"},{"step":"test","shard":"2/4"},...]}
```

A CI job runs `devbox verify --local --step <step> --shard <i>/<n>` per entry. `--shard` takes
one `--step` of a runner step and runs shard `<i>` of `<n>` of its test files. `--shard 1/1`, the one entry of a step with no runner, runs that whole step. A shard carries
or selects inside its part as the whole step would. The shards are disjoint and together hold
every test file. The client splits them by the seconds the records
give each file, longest first, each to the shard with the least time so far, and by path when
no record timed a file. `--local` starts the declared services in docker, as on a laptop. CI
keeps no record between runs unless the workflow caches `<git common dir>/devbox/`, and then
selection works there too. `devbox ci matrix` exits 2 for a steps file that is missing, broken
or names no step. The shared workflow runs this matrix (**CI with the shared workflow**).

**The setup of a local gate.** `devbox verify --local` runs `DEVBOX_SETUP` on this machine
before the steps when `CI` is set, or with `--setup`, as a target runs it before `go`:
`devbox_environment`, then `devbox_setup`, then the declared services and the steps.
`devbox setup` runs the same setup alone, with the same skip and the same key, and no step and no
service. A CI job then needs only the toolchain (node, uv) and `devbox verify --local --step
<step> --shard <i>/<n>`, with no install command of its own beside the config. MEASURED before
it: every consumer workflow repeated its install commands, a second copy of the setup that
drifts from the config.

- **On under `CI`, off on a laptop.** With `CI` set non-empty, `--local` runs the setup unless
  `--no-setup` is given. On a laptop it runs only with `--setup`: the checkout is installed
  already, and a setup may call sudo. A fallback to this machine (`DEVBOX_QUEUE_FULL_ACTION=local`,
  or no `.devbox.env`) runs no setup, because both flags need `--local`.
- **The same skip.** With `DEVBOX_SETUP_INPUTS`, the setup is skipped when its key equals the
  key of the last passed setup, the output beside each lock file exists, and each
  `DEVBOX_SETUP_OUTPUTS` path exists. The key file is `<git dir>/devbox/setup/<project>.key`, in
  this worktree's own git dir, so each worktree keeps its own key and `git worktree remove`
  removes it.
- **The CI cache.** `devbox ci cache` prints one JSON object, the cache key and the paths a
  workflow caches:

  ```
  {"key":"devbox-setup-<sha256>","paths":["app/.venv","web/node_modules",".git/devbox/setup"]}
  ```

  The key is the sha256 of the setup key, the value the key file holds, and of `uname -s -m`.
  The paths, relative to the checkout root, are the output beside each lock file the setup
  installs (`.venv` for a `uv.lock`, `node_modules` for the others), the `node_modules` of each
  workspace member the lock file names (an npm member's own copy of a package, a pnpm importer with
  dependencies), each `DEVBOX_SETUP_OUTPUTS`
  path as written, and the key directory. A workflow that restores them all restores the key with
  the outputs it describes, so the setup skips. MEASURED in consumer CI: a job restores a cached
  `node_modules/` in about a third of the time `npm ci` takes. A setup other than exactly
  `devbox_install_locks` that sets no `DEVBOX_SETUP_OUTPUTS` gets `"paths":[]`, and so does a
  checkout with no setup: a key restored without every output would skip a setup whose outputs are
  missing. A composed setup, `devbox_install_locks && <more>`, needs `DEVBOX_SETUP_OUTPUTS` for its
  second part.
- **No symlink repair.** A `.venv` or `node_modules` symlink below the root is the developer's
  own on this machine, and stays.
- **A failed setup** ends the run with the setup's own status after its output, as a failed
  remote setup does, and no step runs. `DEVBOX_STRICT=1` maps it to 65 in `devbox verify`.
- `--setup` or `--no-setup` without `--local` exits 2: a gate on a target runs the setup on every
  run.

**One gate per checkout.** A new `devbox verify` cancels the older `devbox verify` of the same
worktree: it signals the older client on this machine and sends the `cancel` verb to the older
gate's target. The cancelled gate exits 14 and prints `devbox verify: cancelled by a newer gate
of this checkout (pid <n>)`. A gate that a SIGTERM from anything else stops exits 143 and prints
`devbox verify: stopped by SIGTERM`. It never claims a newer gate. `devbox cancel` cancels this
checkout's running gate the same way. A `devbox run` is never cancelled so, because lanes exist
so that runs of one worktree run at once. A host older than the `cancel` verb gets one line, and
the older gate there runs to its end.

**The setup skip.** With `DEVBOX_SETUP_INPUTS` set, or both setup keys unset (**The default
setup**), the workspace skips `DEVBOX_SETUP` when the
hash of the setup text and of those files equals the hash of the last setup that passed there,
and `node_modules/` exists for a `package-lock.json`, `pnpm-lock.yaml` or `yarn.lock`, `.venv/`
for a `uv.lock`, and each `DEVBOX_SETUP_OUTPUTS` path. MEASURED: a
one-file test run lost its grant twice, because the sync and a full `npm ci` of an unchanged
lock file outlasted `DEVBOX_HOLD_PREP_SECONDS` each time.

When the setup runs, its first line names why: `==> setup: runs, <reason>`. The reason is no key
of a passed setup, a missing `node_modules/` or `.venv/`, or each input that changed since the
setup that wrote this workspace's key (`DEVBOX_SETUP`, the client's install, or a path of
`DEVBOX_SETUP_INPUTS`). The key file keeps the key on its first line and the lines it hashes
after it. The key hashes the text of `DEVBOX_SETUP`, not the script it calls. So naming only
lock files in `DEVBOX_SETUP_INPUTS` lets a change to a setup script skip the setup, and naming
the script makes every change to it run the setup once. A setup with no inputs removes the
workspace's key. A seed copies `/home/dev` alone, so a system package that a setup installs, for
example with `apt-get`, is missing in a seeded container whose setup is skipped. Put system
packages in the image (`DEVBOX_REQUIRES` and the image features), not in the setup.

**A new workspace is seeded.** After `ensure-workspace` and before the sync, `devbox verify` sends
the `seed` verb. When the workspace holds neither a `.git-common` nor a real `.git` directory of
the project, the host copies the home volume of an idle workspace on the same host that has the
same owner (`devbox.machine` label) and the same project, and whose last setup passed. The source
holds the project's git data in one of two places. A linked worktree's workspace holds it in
`<project>/.git-common`. A main checkout's workspace holds it in a real `<project>/.git`
directory, and the copy places that directory at `<project>/.git-common`, where a worktree's sync
expects it. A main checkout's workspace is therefore warm on every gate after its first sync, and
the first worktree of a project starts from it. The sync then sends only the
difference, and the setup skip finds the source's key. The run prints one line:
`==> seed: warm`, `==> seed: copied <source-slug> <MiB> <seconds>`, or `==> seed: cold <reason>`,
the reason one of `no-source`, `sources-busy`, `disk`, `disk-busy`, `slow` and `copy-failed`. A
seed does not start while the host's io `full` avg10 is at or above `DEVBOX_ADMIT_IO_PRESSURE`
(`disk-busy`). A copy that runs past `DEVBOX_SEED_MAX_SECONDS`, 600 by default and 0 for no
limit, is stopped and undone (`slow`). The hold window `DEVBOX_HOLD_PREP_SECONDS` does not count
the seed. A host older than the
verb gives `==> seed: skipped, <target> predates seed`. A host fault, such as a workspace docker
cannot place, gives `==> seed: cold, <target> gave no seed answer (exit 1)` and the host's own
stderr. No outcome fails the gate: the run then prepares as before. A seed never copies `/home/dev/.devbox-pgpassword`, the contents of
`/home/dev/.ssh` or the ledger in `/home/dev/.devbox/ledger/`. It reads a source only while it
holds that source's lane lock shared, so it skips a source whose gate runs, and it refuses below
twice the source's size in free disk. The copy runs in a throwaway container of the workspace
image (`docker run --rm --network none`), with the source volume read-only and the target
read-write and no host path, so a symlink that workspace code planted never resolves on the
host. Every file, the git packs included, is copied with `cp -a --reflink=auto`: a filesystem
that clones (btrfs, xfs) shares the blocks, and any other gets a full copy. The rented RunPod
and Hetzner targets hold one workspace each and do not seed. MEASURED: an agent worktree gets a new, empty workspace on every
target, and its first run sent the whole git common dir and ran the whole setup.
`docs/specs/2026-11-15-prep-throughput-design.md` section 3 holds the design.

**No gate on a laptop by accident.** With no `.devbox.env`, `DEVBOX_LOCAL_GATE` decides. `ci`, the
default since 4.0, runs it here only when `CI` is set or `--local` is given. `always` runs the
gate here, as releases before 4.0 did by default. `never` refuses both. A refusal exits 2.

### Resumable gates

A gate that the watchdog stops at `DEVBOX_GATE_MAX_SECONDS` used to keep nothing: every step
and every test file that had passed ran again, so a suite that ran out of time ran out of time
again. MEASURED: one project's full gate was stopped at its limit several times in one day,
each time after its type check, lint and builds had passed. A gate now keeps a ledger of the
units that finished, and `devbox verify` resumes a stopped gate with only the rest.
`docs/specs/2026-11-13-resumable-gates-design.md` holds the design.

**A unit is a step or a test file.** A step (a type check, a lint, a build) is one record. A test
suite records one line per test file. A resume never starts inside a file. A unit counts as
passed only when its last record is `pass`, so a file the stop cut short, or one that failed,
runs again.

**The contract.** A verify gate runs with three more variables:

| Variable | Value |
|---|---|
| `DEVBOX_LEDGER` | the ledger file, `/home/dev/.devbox/ledger/<project>.ledger` in the workspace |
| `DEVBOX_RESUME` | `1` when this run resumes a ledger, `0` otherwise |
| `DEVBOX_LEDGER_TOOLS` | the directory of the three tools below, which the client writes into the workspace before each gate |

- `"$DEVBOX_LEDGER_TOOLS/devbox-ledger" step <name> -- <command...>` runs one step and records
  it, and on a resume skips it when it passed. It exits with the command's own code.
- `vitest-ledger.mjs` is a vitest reporter, with `passedFiles()` for `test.exclude`. Wire both in
  the vitest config, because vitest 3 refuses a `--reporter` file outside the project folder:

```js
const ledger = process.env.DEVBOX_LEDGER_TOOLS ? await import(`${process.env.DEVBOX_LEDGER_TOOLS}/vitest-ledger.mjs`) : null;
test: { exclude: [...configDefaults.exclude, ...(ledger ? ledger.passedFiles() : [])], reporters: ['default', ...(ledger ? [new ledger.default()] : [])] }
```

- `devbox_ledger.py` is a pytest plugin: `PYTHONPATH="$DEVBOX_LEDGER_TOOLS" pytest -p devbox_ledger`.
  It holds under pytest-xdist.

With `DEVBOX_LEDGER` unset, each tool only runs the tests, so one verify script serves devbox
and a plain local run. A browser suite runs as one step and resumes as a whole. A project with
`.devbox/steps` calls none of the three itself: the runner records each step, wires the
plug-in of a `runner=` step on its command line, and gives a resumed step the files still to
run, so its vitest config needs no `passedFiles()`. The same directory holds
`devbox-trace-hook.mjs`, the vitest worker hook of "Learned selection", which the runner loads
itself and a project never names.

**When a gate resumes.** Only a gate that did not return its own exit code: the watchdog
stopped it (exit 10), the memory cap killed it (exit 7), or the client died before it returned.
A gate that returned a failure is a result, and the next run is a full one. After a stop,
`devbox verify` fetches the ledger with the `ledger` verb and resumes at once, on any target and
any lane, up to `DEVBOX_MAX_RESUMES` times; each resume has its own `DEVBOX_GATE_MAX_SECONDS`. A
client that died leaves a marker in its private directory, and the next `devbox verify` of that
worktree resumes. A file that was running at two stops in a row is named as a possible hang.
`devbox verify --fresh` ignores every ledger.

**A ledger belongs to one set of inputs.** Its key is a sha256 of the client version, every
file the sync sends, `.devbox/config.env` and the forwarded variables, each value only as its
hash. Any change discards the ledger, and the gate runs in full.

A verify gate that recorded no step and no test file gets one line after its result: `devbox
verify: this gate wrote no ledger, so a stop cannot resume it`. Its exit code is unchanged. A
later major release will refuse such a gate once every project writes a ledger. `devbox run --
<command>` is not a gate and gets no ledger.

### Older project files

Older releases read `.devbox/profile.sh`, a sourced shell file, and `.devbox/rsync-filter`.
devbox reads only `.devbox/config.env` and `.devbox/exclude`, and refuses a checkout that
still carries only the old pair with exit 2. Convert in one commit: copy each `DEVBOX_*=` line into `config.env` as it
stands, move each function body into its command key, and rename `rsync-filter` to `exclude`.

### What the image must carry

`DEVBOX_REQUIRES` is an optional key in `.devbox/config.env`. It says what this project's gate
needs from the workspace image, and it is committed, because the project is what knows.

```sh
# What this project's gate needs from the workspace image. devbox refuses to run
# the gate on an image without these, rather than reporting a pass over less code
# than the local gate covers.
DEVBOX_REQUIRES="jq=1.7 shellcheck /usr/share/zoneinfo"
```

Space separated, in three token forms:

| Token | Satisfied when |
|---|---|
| `/absolute/path` | the path exists in the image, `test -e` |
| `name=version` | the output of `name --version` CONTAINS the version string |
| `name` | `command -v name` succeeds |

`name=version` matches a substring because a version banner is prose. `jq --version` prints
`jq-1.7.1`, so the pin `1.7` is inside that line and equal to none of it.

A token may hold `A-Za-z0-9._:/+~=-` and may not start with a dash or be all dots. `verify`
exits 2 on anything else, before it opens an ssh connection, because the token becomes an
argument to a command on a shared host. `:`, `+` and `~` are in the class because a Debian
version such as `1:2.3.4-1+deb12u1` needs all three.

`devbox verify` checks it once per run, before the sync, in the same place the protocol
handshake runs. The server resolves each token INSIDE the workspace image, with
`devbox-runner check-requires`, because only the server knows which image it runs. `verify`
exits 6 and names the project, the requirement, the image and the fix. The fix is in a
different repository from the failure: the deployment adds the feature and redeploys. `devbox
doctor` reports the same thing without running a gate.

This is the check that catches a remote gate that is quietly weaker than the local one. A
project's first remote run reported green after a set of its tests errored on an image that
lacked a required system tool, and its shell tests left the remote gate's skip count without
anyone noticing. `docs/workspace-image.md` says how the image and its probes are built.

## Rented RunPod target

RunPod is a rented target: the client rents a CPU pod per checkout, and the pod deletes itself
when it is idle. `docs/rented-targets.md` holds the design of both rented targets. The
deployed targets in `DEVBOX_TARGETS` come first. Name RunPod in the developer's ignored
`.devbox.env` (mode 0600):

```bash
DEVBOX_RENT=runpod
RUNPOD_KEY='your-account-api-key'
DEVBOX_RUNPOD_IDLE_SECONDS=7200
```

With `DEVBOX_RENT=runpod`, a run rents a pod only when no deployed target can take the gate
(rule 4 of **Choosing a target**). `devbox verify --target runpod` and
`devbox run --target runpod -- <command>` rent one at once. The first such run rents a CPU pod;
later runs reuse it. Missing credentials and invalid settings fail without running a local
gate. The key is read only from this file, never from a project's credential loader or an
exported fallback. Worktrees use their own file when present and otherwise inherit the main
checkout's file. The client refuses the older `DEVBOX_BACKEND` and `devbox verify --runpod`
by name.

The client needs `bash`, `jq`, `curl`, `ssh`, `ssh-keygen`, `rsync`, `flock` and `timeout`. The account
key never enters command arguments, logs or the remote pod. RunPod injects a separate
pod-scoped key for self-management; the runtime saves it in a root-only header file and
removes it from the environment before starting SSH and test processes.

The project declares `DEVBOX_RUNPOD_IMAGE` in `.devbox/config.env`, or the developer sets it
in their `.devbox.env`, which wins. Use a Debian-family image with Bash, curl and apt: the
provider installs SSH, rsync and jq and creates the unprivileged `dev`
user. With `postgres` in `DEVBOX_SERVICES`, devbox then gives the pod what a deployed target gives a
workspace: pgvector Postgres 16 on 127.0.0.1:5435, a role with CREATEDB and CREATEROLE that owns
its database, and the URL exported under `DATABASE_URL`, or the `postgres=` name of
`DEVBOX_SERVICE_ENV`. Optional `DEVBOX_PROVISION` then installs the project's other
system packages and services as root; optional
`DEVBOX_ENVIRONMENT` configures them as `dev`. After the provision, `devbox-requires-local`
checks `DEVBOX_REQUIRES` on the pod as `dev`, and an unmet token exits 6 before setup, as on a
deployed target. `DEVBOX_SETUP` and the steps then run as `dev`. RunPod does not require a Docker
daemon, a shared pool, or a devbox server installation inside the pod.

The shared sync helper copies edits, deletions and linked-worktree Git metadata, preserving
the actual branch. It excludes real env files, private keys, rental state, the vendored
client clone in `vendor/devbox/`, the Claude Code logs, worktrees and session state under
`.claude/`, and local build output, and protects dependency caches. Every
other file under `vendor/`, such as a vendored wheel or npm tarball, is sent. The CPU budget is the smaller
of `DEVBOX_WANT_TOKENS` and vCPUs minus one, or vCPUs minus one when the config sets no
`DEVBOX_WANT_TOKENS`; a shape below the project's minimum is refused.

Successful and failed gates leave the rental available for reuse until its idle timeout.
`devbox runpod up` prepares it without running a gate; `devbox runpod down` deletes it now.
`devbox runpod status` reconciles its record against the provider. The next verify automatically
replaces a pod that has self-terminated. One run holds a per-checkout lock; a second is
refused. Different checkouts use distinct rentals and SSH keys. Global SSH config is untouched.

Pod names are `devbox-cpu-<hostname>-<machine-hash>-<random>`: eight characters of the
sanitized laptop hostname, ten hex characters of SHA-256 of its system machine ID, and a
fresh 32-character random hex suffix. Two developers with the same hostname get different
machine identifiers; separate rentals remain distinct even on cloned laptops. Cleanup also
accepts the older random-only names, and always checks the exact saved name against the API.

Configuration defaults are `DEVBOX_RUNPOD_CPUS=16`, `DEVBOX_RUNPOD_IDLE_SECONDS=7200` (at most
28800), and `DEVBOX_RUNPOD_MAX_HOURLY=1` in USD. Optional `DEVBOX_RUNPOD_REGIONS` is a
comma-separated data-center list. The price check occurs after allocation; an unacceptable
price triggers deletion but the first seconds can bill. These settings apply to new rentals;
use `down` before a run to replace an existing rental with changed settings. The former
`DEVBOX_RUNPOD_SECONDS` lifetime setting is rejected so it cannot silently change meaning.

`server/bin/devbox-runpod-runtime` is included in the deployment's entrypoint. It supervises
the watcher on the pod itself, independently of the laptop. Source sync, provisioning, tests
and report downloads hold shared activity locks; the watcher can terminate only when none
is held. The idle interval starts after the last activity ends, including failed commands.
A running test is protected even after the client disconnects. Hung tests are still active;
the idle timeout is not a maximum test duration.

The watcher checks every 30 seconds (more frequently for shorter configured intervals),
verifies its own pod identity, and deletes its own pod through RunPod's v2 API with the
injected pod-scoped key. A failed API request is retried. The entrypoint restarts a failed watcher;
the pod must be running and able to reach RunPod for self-termination to complete.
Client-requested deletion checks the recorded owner and CPU flavor and requires a subsequent
read that finds no pod, or the pod with the status `TERMINATED`. A later status or verify reconciles a pod that terminated itself.
An interrupted create is recovered by its unique owner name; ambiguous matches are refused.

Rental state and keys live in the checkout's private Git directory. Output, rental metadata,
the source diff and exit code are saved under `.build/devbox/runpod/`. The gate on a pod sees
`DEVBOX_TARGET=runpod`. Commands may write
reports into `$DEVBOX_RESULTS`; those are downloaded even after command failure. No local
test fallback is taken. A failed report download or unconfirmed deletion fails an otherwise
successful run without hiding an existing command failure.

RunPod's [v2 API](https://docs.runpod.io/api-reference/overview), `https://api.runpod.io/v2`,
supplies CPU allocation. It places one CPU flavor per create, so the client tries `cpu5g`,
`cpu3g`, `cpu5c`, `cpu3c`, `cpu5m` and `cpu3m` in that order, and the next one after HTTP 400
or 403. It has no name filter, so the client reads every page of the pod list and matches the
name itself.
[public SSH](https://docs.runpod.io/pods/configuration/use-ssh) supplies file transfer and execution.
The [injected environment](https://docs.runpod.io/pods/templates/environment-variables)
supplies the pod ID and scoped API key. The v2 API accepts that key for the pod's own read and
delete, and refuses it for the account's pod list. RunPod removed REST v1, and with it
`rest.runpod.io`, and deprecated the GraphQL API the runtime used before.

## Rented Hetzner target

A Hetzner Cloud server is the second rented target. The client creates it from a snapshot of
a deployed devbox, so the server runs the same gate account, pool, watchdog and workspace
image as a deployed target. The client reaches it as `devbox-gate`, through the gate
transport, and the gate runs there exactly as on a deployed target. Only the lifecycle
differs: the client creates the server, and the server deletes itself when it is idle.

```bash
DEVBOX_RENT=hetzner
HCLOUD_TOKEN='an API token of the Hetzner project for devbox'
DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx33,ccx43
DEVBOX_HETZNER_LOCATION=nbg1
DEVBOX_HETZNER_IDLE_SECONDS=7200
```

**Use a Hetzner project for devbox alone.** Hetzner has no token scoped to one server, so
each rented server holds a project token to delete itself. Code that a gate runs can read
everything a workspace can reach, and a project token can delete every server of its
project. In a project that holds only devbox servers and snapshots, the worst that token can
do is delete devbox. Give the token Read & Write access, because the client creates and
deletes servers with it.

With `DEVBOX_RENT=hetzner`, a run rents a server only when no deployed target can take the
gate (rule 4 of **Choosing a target**). `DEVBOX_RENT=runpod,hetzner` names an order, and the
first one is used. `devbox verify --target hetzner` and `devbox run --target hetzner --
<command>` use the server at once and ask no deployed target. The first such run creates a
server; later runs of the same worktree reuse it.

```bash
devbox hetzner up       create or reuse the server, wait until it takes a gate, run no gate
devbox hetzner status   compare the saved record with the API
devbox hetzner down     delete the server now, and confirm it is gone
```

What the client does, in order:

1. It reads the newest snapshot labelled `devbox=workspace` in the token's project. A project
   with none is refused with exit 2: the operator builds one with
   `./deploy hetzner-snapshot` in the deployment directory (**Deploying a devbox**).
2. It makes an ed25519 host key and a gate password of 32 or more characters for this server
   alone. The deployed targets' `DEVBOX_GATE_PASSWORD` never goes to Hetzner.
3. It creates the server with cloud-init user data that holds the host key, the token, the
   password, the idle time, `server/bin/devbox-hetzner-runtime` and
   `server/bin/devbox-rented-idle`. The user data is JSON, which cloud-init reads as YAML.
   `DEVBOX_HETZNER_SERVER_TYPE` is a comma-separated list, tried in order. A type whose disk
   is smaller than the snapshot's is skipped before any create, because a server cannot boot
   a snapshot larger than its disk. A type that Hetzner refuses with HTTP 412
   `resource_unavailable`, no capacity in the location, passes to the next type, with one
   line that says so. Any other refusal stops the run. When every type is refused, the run
   fails and names each type and its reason.
4. It waits, at most 10 minutes, until the server takes its password and its watchdog reports
   `ok`. ssh accepts only the host key the client made, from the first contact on. Hetzner
   gives a new server an address that another server held, and a key recorded on the first
   contact would refuse the next rental at that address.
5. It probes the server like a deployed target and runs the gate there. A rented target is
   never recorded for affinity.

On the server, the runtime starts the idle watcher first, then blocks the workspace
containers from the metadata service, then removes the copies of the user data that
cloud-init keeps, and sets the gate password last. The client reads an accepted password as
"ready", so no gate reaches a workspace before the block is in place. The block is one rule,
`iptables -I DOCKER-USER -d 169.254.169.254/32 -j DROP`, and each watch pass puts it back if
a firewall reload removed it. A reboot removes it too, and dockerd restarts the workspaces
while it starts. So `devbox-hetzner-block.service` inserts the rule on every boot before
`docker.service`, and `docker.service` does not start without it. The token stays in `/etc/devbox/hetzner/token`, mode 0600, which
only the runtime reads.

The idle rule is RunPod's, in `server/bin/devbox-rented-idle`. gate-root holds a shared lock
on the activity file for each gate verb, and the run's `lock` verb holds it from the start of
the run to its end. The watcher deletes the server only when it can take that lock
exclusively and no verb has run for `DEVBOX_HETZNER_IDLE_SECONDS`, after the API confirms the
server's name and its `devbox=rented` label. A verb that arrives during the deletion exits 75,
and the client then waits for the server to be gone and creates another.

`devbox hetzner down` and the cleanup of a server that never became ready check the name and
the label, send the delete, and then require a not-found read before the record says
"deleted". A server that the API does not confirm as gone fails the command, and a later
`down` tries again. The record lives in the worktree's private Git directory,
`devbox-hetzner/`, which the sync never sends. HCLOUD_TOKEN reaches curl as a header file,
never as an argument.

The defaults, the types `cx43,ccx33,ccx43` in `nbg1` and 7200 seconds idle (at most 28800),
are not measured against a real gate yet. The list runs from the cheapest type to `ccx43`, 16
dedicated vCPU and 64 GB. The snapshot sets no `DEVBOX_TOTAL_TOKENS`, so the pool of each
server counts its own cores. Settings apply to new servers: run `devbox hetzner down` to
replace a server with changed settings, or to move a worktree to a new snapshot at once.

Exit codes follow **Exit codes**: 1 an API call failed, 2 a setting or the project is wrong
(no snapshot, no token), 3 the server did not become ready, 4 another run of this worktree
held the creation for 15 minutes. Under `DEVBOX_STRICT=1` these are 65, 66, 67 and 68.

## CI with the shared workflow

A project's CI holds no install and no cache logic. It calls the workflow that the client
repository serves, in ten lines:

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

`v4` is a branch of `launchwrighthq/devbox-client`, never a tag. Each 4.x release moves it,
because a release tag never moves. `tools/export-client.sh` writes the workflow there from
`client/ci/gate.yml` in this repository, and writes the major from `VERSION` into it.

**One pin.** The client version has one home, the project's own package file. The workflow
names no client version and installs the one the project pins:

- `package.json`: the `@launchwrighthq/devbox-client` entry of `dependencies` or
  `devDependencies`, installed with `npm install --no-save --prefix "$RUNNER_TEMP/devbox"`.
  A `workspace:`, `file:`, `link:` or `catalog:` pin fails the run, because the client
  installs outside the project.
- `pyproject.toml`: the `devbox-client @ <url>` requirement, wherever it is, installed with
  `uv tool install`. Two different such requirements fail the run.

The pinned client's major must equal the major of the branch the project calls. A 3.x pin
under `@v4` fails the first job with an `::error` that names the branch to call. A pin of
another minor or patch of the same major passes. The workflow needs a client with
`devbox setup` and `devbox ci cache`, which arrived in 4.1.0.

Every input is optional:

| Input | Default | Meaning |
|---|---|---|
| `client-from` | the root `package.json`, else the root `pyproject.toml` | the package file that holds the pin |
| `prepare` | none | a shell command run in the setup job and in each step job before devbox, for system packages such as jq or a JDK, or a `git config` |
| `runs-on` | `ubuntu-latest` | the runner label of every job |
| `runners` | `{}` | a JSON object of step name to runner label, such as `{"test": "ubuntu-latest-8-cores"}`; a step it does not name runs on `runs-on` |
| `skip-steps` | none | step names, separated by spaces, that the matrix leaves out. A name that no step holds fails the run |
| `timeout-minutes` | 30 | the time limit of the setup job and of each step job |

```yaml
jobs:
  gate:
    uses: launchwrighthq/devbox-client/.github/workflows/gate.yml@v4
    secrets: inherit
    with:
      prepare: sudo apt-get update && sudo apt-get install -y --no-install-recommends jq
      runners: '{"test": "ubuntu-latest-8-cores"}'
      skip-steps: e2e
```

The workflow runs three jobs:

1. `plan` reads the toolchain from the checkout, finds the pin, installs the client and checks
   its major. Its outputs are the matrix, `devbox ci matrix` less `skip-steps`, and the cache
   key and paths from `devbox ci cache`. A matrix of no entry fails the run: GitHub skips a
   matrix job of no entry, and the run would report green over no step.
2. `setup` runs once when the paths are not empty. It looks up the cache on its exact key. On
   a miss it installs the toolchain and the client, runs `prepare` and `devbox setup`, and
   saves the cache.
3. `step` runs once per matrix entry, on its `runners` label or `runs-on`. It checks out the
   full history as a partial clone (`filter: blob:none`), pulls Git LFS files when a tracked
   `.gitattributes` names LFS, installs the toolchain and the client, runs `prepare`, restores
   the cache on its exact key and runs `devbox verify --local --step <step> --shard <i>/<n>`.
   One failed step cancels no other.

**The toolchain comes from the checkout.** Node, through `actions/setup-node`, when the root
has a `package.json` or any npm, pnpm or yarn lock is tracked. Its version comes from
`.nvmrc`, else `.node-version`, else `engines.node` of `package.json`, else the LTS. A
`packageManager` of npm installs that npm. One of pnpm or yarn installs a pinned corepack
and runs `corepack enable`. uv, through `astral-sh/setup-uv`, when any `uv.lock` is tracked or
the pin is in a `pyproject.toml`. Python comes from uv and `.python-version`.

**The cache rule.** `devbox ci cache` names the paths: the folder beside each lock the default
install installs, the `node_modules` of each workspace member the lock names, every path of `DEVBOX_SETUP_OUTPUTS`, and the setup's skip record. The key
is the client's setup key, with the Node major, the runner OS and the architecture added by
the workflow. With uv, the workflow keeps uv's Python in `.git/devbox/uv-python` and caches it
with the paths, because a `.venv` links to the Python that made it. Each step job restores the
cache, and `devbox verify --local` then skips the setup, because the restored record equals
the setup key and every output exists. **Empty paths mean no cache.** The setup job is then
skipped, and the setup runs in each step job. A custom `DEVBOX_SETUP` that declares no
`DEVBOX_SETUP_OUTPUTS` gets empty paths: a restore without one of its outputs would skip a
setup whose output is missing.

## The gate guard

The guard looks for the vendored client first and PATH second.

```make
DEVBOX := $(firstword $(wildcard .venv/bin/devbox) $(wildcard vendor/devbox/client/bin/devbox) \
                      $(shell command -v devbox))
verify:
	@if [ -n "$(DEVBOX)" ]; then $(DEVBOX) verify; else \
	  echo "verify: no devbox client found, running the local gate. 'make dev-setup' installs one." >&2; \
	  $(MAKE) verify-local; fi
```

**The else branch says what it did not find.** The client sits in a dependency group, and a
fetch that fails leaves the guard with nothing to run. Without that line the local gate runs,
passes green, and nothing reports that the remote gate was not the thing that ran. The line
also appears on a CI runner that installs no client, and one line of output is the price of
making the other case visible.

The npm equivalent tests the one vendored path. The clone is not under `node_modules/.bin`, so
`command -v` does not find it.

```json
{
  "scripts": {
    "verify": "sh -c 'if [ -x vendor/devbox/client/bin/devbox ]; then vendor/devbox/client/bin/devbox verify; else echo \"verify: no devbox client found, running the local gate. Run npm run devbox:setup.\" >&2; npm run verify:local; fi'",
    "verify:local": "npm run lint && npm run typecheck && npm run test"
  }
}
```

A machine with no devbox, including every CI runner, keeps running the gate locally. CI never
creates a `.devbox.env`, so the client takes the local path before it reaches ssh. A
`.devbox.env` that names no target takes the same path.

## Subcommands

| Command | What it does | When you reach for it |
|---|---|---|
| `devbox verify` | Plans the steps of `.devbox/steps` (**The steps of a gate**), and cancels this checkout's older gate. Then it waits in the queue of every eligible target (**Choosing a target**), holding a free lane of this worktree on each, and on the first that grants syncs the tree, runs `DEVBOX_SETUP` and every step that does not carry there, writes the record, and exits with the code of the first failed step. A gate whose every step carries asks no host. | Every gate run. This is the default path. |
| `devbox verify --target <name>` | The same, on one target: a name from `DEVBOX_TARGETS`, `runpod` or `hetzner`. | You want one target, to compare two or to warm a workspace. |
| `devbox verify --full`, `--changed`, `--fresh` | Sets `DEVBOX_RERUN` for this run: `--full` carries, narrows and selects nothing and traces every step again, `--changed` does whatever the config says. `--fresh` is `--full`, and discards the ledger of a stopped gate instead of resuming it. | A landing that wants every test file from one run, or a check after a host redeploy. |
| `devbox verify --step <name>` | Runs only the named steps; repeat it for more. The record is partial and never makes the gate green. | A CI shard. |
| `devbox verify --step <name> --shard <i>/<n>` | Runs shard `<i>` of `<n>` of one runner step's test files, split by the seconds the records give each file. The record is partial. | A CI job of `devbox ci matrix`. |
| `devbox verify --plan` | Prints what each step would do, `carry`, `narrow <n> files`, `select <n> files` or `run`, and why, with one line per test file and its reason under a step that narrows or selects. Nothing runs and no host is asked. | Before a run, to see why a step runs or carries. |
| `devbox result [--failed-steps \| --failed-files [<step>] \| --log <step> \| --json]` | Prints this checkout's newest record, one line per step with its outcome, seconds and code, then the verdict; or its failed steps or failed test files, one per line; or the saved log of one step; or the whole record as one JSON object. Exit 1 when there is no record. | A landing script that needs the failed steps and files, or the log of a step that failed. |
| `devbox probe [--local] <rev>` | Runs each failed test file of the newest record at `<rev>`, in a temporary worktree, through `devbox run` or here with `--local`, and prints `probe <step> <path> pass\|fail` per file. | A landing script that must tell a failure the branch made from one `<rev>` already had. |
| `devbox probe --record [--local] [--from <worktree>] [--wait <s>] <files...>` | Runs the named failed test files in the current checkout, with no worktree, through `devbox run` or here with `--local`. Prints `probe <step> <path> pass\|fail` per file, then the `verify: failures {json}` line when a file fails. `--from` names the checkout whose newest record and steps file give each file its step. `--wait` waits that many seconds for the lock of another probe. | A landing script that runs the failed files of a gate again in a detached worktree of the merged base. |
| `devbox ci matrix` | Prints the GitHub Actions matrix of `.devbox/steps`: one entry per step, and one per shard of a step with `shards=`. | The CI workflow's first job. |
| `devbox ci cache` | Prints the CI cache key and paths of the setup as one JSON object (**The setup of a local gate**). | The CI workflow's first job, for its setup job and its step jobs. |
| `devbox setup` | Runs `DEVBOX_SETUP` on this machine, with the setup skip and the key of `devbox verify --local`, and no step. Exits with the setup's status. | The CI workflow's setup job, before it saves the cache. |
| `devbox cancel` | Cancels this checkout's running gate, on this machine and on its target. The cancelled gate exits 14. Exit 1 when no gate of this checkout runs. | A gate you started by mistake. |
| `devbox run [--target <name>] -- <command> [args]` | Same joins, lane, token grant, sync and setup as `verify`, then runs `<command>` in the workspace instead of the steps, after `DEVBOX_ENVIRONMENT`, and returns its exit code. It asks the pool for `DEVBOX_MIN_TOKENS`, and it never runs on this machine: with no target configured it exits 2. | Re-running one test file or one scenario while you debug. Never a gate. |
| `devbox verify --local [--setup \| --no-setup]` | Runs the same steps on this machine, with the same runner and the same record, and never touches the network. It runs `DEVBOX_SETUP` first under `CI` or with `--setup`, and never with `--no-setup` (**The setup of a local gate**). | The host is down, you are offline, or you want to bisect a difference. Each CI step job. |
| `devbox compare [--target <name>]` | Runs both gates and diffs the outcome, not the clock. The remote gate runs as `verify` runs it, on the first target that grants, or on `--target`. | After you change the profile, the filter, or the workspace image. |
| `devbox runpod up\|status\|down` | Rents or reuses this checkout's pod and runs no gate, compares the saved record with RunPod, or deletes the pod now and confirms it is gone. | Before a batch of runs on a pod, or to replace a pod whose settings changed. |
| `devbox hetzner up\|status\|down` | Creates or reuses this worktree's Hetzner server and waits until it takes a gate, compares the saved record with the API, or deletes the server now and confirms it is gone. | Before a batch of runs on a rented server, or to move a worktree to a new snapshot. |
| `devbox gc [--dry-run] [--yes] <root>...` | Removes workspaces whose local worktree is gone, on every target in `DEVBOX_TARGETS`. Takes the live worktree roots as a keep-list. It asks each target what that keep-list would remove and prints the answer. `--dry-run` stops there. `--yes` is required before it removes anything. A target that does not answer is "not collected", and the run exits non-zero. | After you delete worktrees, or on a schedule. Run `--dry-run` first. |
| `devbox doctor` | Proves each prerequisite and names the one that fails, with one block per target. | First, whenever anything is wrong. |
| `devbox status [--watch [--interval <s>]] [--target <name>]` | Prints the runs this laptop started and the phase each is in, then one block per target in `DEVBOX_TARGETS`: its health and pool, every gate it runs and every gate that waits, which of them are this laptop's, and how long each has run and has left, then one block per rental provider: each pod and server of this laptop, its idle countdown and about what it has cost. `--watch` redraws it every 3 seconds until you press `q`. Read-only. | A gate waits or runs long, and you want to know where it is and what stands ahead of it. |
| `devbox ssh-install` | Writes this host's `Host` block into `~/.ssh/config`, between marked delimiters. `--print` writes it to stdout instead, and `--remove` deletes exactly that block. | The operator wants root access to a host with a key, for `devbox server install` and `deploy.sh`. A client does not need it. |
| `devbox server install <host>` | Installs the server half on `<host>` over ssh. `--dry-run` reports the host, the resolved workspace image and every step, and changes nothing. | Standing up a new host, or upgrading one. Run `--dry-run` first on a host in service. |
| `devbox requires-local <token>...` | Checks THIS machine against the token list you give it, in the same three forms as `DEVBOX_REQUIRES`, and prints one `ok` or `FAIL` line per token. | Checking by hand what `DEVBOX_QUEUE_FULL_ACTION=local` checks on its own before it runs a gate here. |
| `devbox version` | Prints the client's release version and its protocol version. | Reading a protocol mismatch, or filing a bug. |

`devbox gc` computes the keep-list on the laptop, because the host cannot compute it. A slug
is a one-way hash of a laptop path. Each root gives one slug per lane, from 1 to the
`DEVBOX_LANES` its committed config sets. It refuses an empty keep-list, which would otherwise
delete every workspace. It refuses the whole run when a root is not a directory, or carries
no `.devbox/config.env`. A root it skipped instead would leave its slug off the keep-list,
and the server deletes every workspace whose slug is not on that list.

### Removing workspaces safely

Run the reading form first. Read the `would remove` lines. Only then pass `--yes`.

```
devbox gc --dry-run <root>...
devbox gc --yes <root>...
```

Both forms print the targets from `DEVBOX_TARGETS` with their addresses, this machine's id,
and each root beside the slug it produced, before anything is contacted. Then, for each
target in list order, both run the same protocol handshake as `devbox verify`. A target that
fails it is not collected, and the run exits 5. The command that destroys must not have the
weaker precondition.

A target that does not answer, or refuses the gate password, is printed as
`devbox-gc: <name>: not collected: <reason>`, and the run goes on to the next target. The
closing line names every target that was not collected, and the run exits 3. It is never
skipped in silence, because the next gc depends on knowing which hosts were cleaned.
`DEVBOX_GC_HOST`, which named one host in older releases, is refused with exit 2.

Both forms then ask each target what the keep-list would do, with `devbox-runner gc --dry-run`.
The host enumerates its workspaces exactly as a real gc does, and answers one
`would keep <container>` or `would remove <container>` line for each of them, having deleted
nothing. Read those lines rather than the keep-list. A keep-list names what survives, so it
never names the workspace that is about to be destroyed.

`--dry-run` stops there and deletes nothing. Without it, a plan that removes nothing exits 0
and sends no delete at all, and a plan that removes one workspace or more stops with exit 3
until you re-run the same command with `--yes`. Removing a workspace removes its container, its volume, its
Postgres role, the roles that role made, and every database those roles own, and none of that
comes back.

The host refuses a keep-list that names none of its own workspaces. It deletes nothing and
names the usual cause, which is the rename that **Known limitations** below describes.

### devbox status

```
devbox status [--watch [--interval <seconds>]] [--target <name>]
```

`devbox status` asks every target in `DEVBOX_TARGETS` one `status` verb, in parallel. It
prints one line per target in list order, then one table of every gate on every target and
every run that this laptop started, then one block per rental provider. It reads
`.devbox.env` with the loader `devbox verify` uses, so a linked worktree borrows the main
checkout's file, and `DEVBOX_STRICT=1` lets the environment win. `--target <name>` reads one
deployed target, and `--target runpod` or `--target hetzner` reads one provider.

```
lan1      ok        hints ████████ 30/32    cpu ███░░░░░ 12.0/32  mem █████░░░ 40G/64G    jobs 2/3    queued 1
cloud1    ok        hints ░░░░░░░░ 0/16     cpu █░░░░░░░ 0.3/16   mem █░░░░░░░ 4.0G/32G   jobs 0/3    queued 0

  STATE      TASK             TARGET  TOKENS   TIME  LEFT        CORES  MEM
▶ running    app/feat-login   lan1        20  6m12s  ~3m          18.3  7.1G/16G
  running    other laptop     lan1        10  1m03s  ~11m          9.6  4.0G/16G
▶ queued #1  app/fix-cache    lan1     10-20    50s  starts ~3m
  setup      tools/bump-deps  cloud1          1m10s
```

How to read it:

- A target line starts with the health of the target: `ok`, `degraded`, `down`, or `stale`
  when the watchdog has not written its health line for 90 seconds. A reason, when there is
  one, ends the line. `queued` is the runs that wait in the host's queue for a grant, and it
  turns yellow while one waits. It is the figure that says whether a new gate would wait
  there: a full bar does not. `hints` is the sum of the running grants over the total: under
  `DEVBOX_ADMISSION=pressure`, the default, the worker hints over the core count, which may
  pass the core count and hold nothing back, and under `tokens` the tokens the pool has
  reserved. The status reply does not name the rule, so the bar keeps one label and is never
  yellow. A host of 4.1.3 or earlier that admits on pressure shows no `hints` bar, because
  there it decides nothing. `cpu` is the cores the host kept busy over a 1-second sample of
  `/proc/stat`, of its core count. `hints` and `cpu` differ, and both bars show. `cpu` turns yellow from 70% of the cores and red from 90%. It
  showed the 1-minute load average as `load` through 3.0.0. The load average counts every
  task that a gate's CPU limit throttles, so a host whose gates used nearly all of its
  cores showed several times its core count in red, and a host with much of its CPU
  idle showed red too. A host not yet redeployed still sends its load average, and the
  bar shows it under `cpu` until that host runs the new server half. `mem` is the memory
  in use of the total. `jobs` is the gates that run of the most the pool allows, yellow at
  the limit. A full `mem` bar turns yellow or red. A host of 4.1.3 or earlier that admits on
  pressure allows no fixed count, so its `jobs` shows the running gates alone, as `jobs 3`.
  `swap 1.2G/16G` ends the line while the host uses swap, and `no swap`
  marks a host that has none. A host that keeps paging turns `degraded` past its
  `DEVBOX_HEALTH_SWAP_MAX_PCT`.
- The table lists running gates first, then the queue in line order, then the runs of this
  laptop that no target holds yet, then the lost ones. Within each group, the targets keep
  their order.
- One run waits in the queue of every eligible target, so its tickets carry one run id. The
  tickets of one run are ONE row, the ticket with the soonest start, and its `TARGET` cell names
  every target the run waits on, joined by `+`, such as `lan1+cloud1`.
- A gate of this laptop shows as `<repository>/<worktree>`, or the repository alone for its
  main checkout. `▶` and a bold name mark the gates of the repository you run the command
  in. `other laptop` is a gate of another laptop, shown dim, and its name is never shown.
- `TOKENS` is the grant of a running gate, and `min-want` for a queued one.
- `LEFT`: `~3m` is the median of this worktree's recorded runs, minus the time it has run.
  A run past that median says `2m over`. A worktree with no recorded run says `-`. A queued
  gate says `starts ~3m` from the pool's own simulation of the queue, or `start unknown`
  when the pool will not put a number on it.
- `CORES` is the cores in use over a 1-second sample of the workspace container. `MEM` is
  the container's memory now and its cap. Both cover every service in the container, not the
  gate process alone.
- The last column is a note. `the watchdog stops it in 4m` shows in the last 10 minutes of
  your own run's wall-clock limit (`DEVBOX_GATE_MAX_SECONDS`). A stopping gate
  shows the watchdog's reason, and keeps its tokens until it gives them back. An OOM kill
  shows in red.

Every duration is computed on the host's clock, for both ends, so a laptop clock that is off
changes nothing.

A target that cannot be read keeps its place in the target lines, with one line that says why:
`unreachable (no answer in 3s)`, `no answer to status in 25s`,
`the gate password was refused`, `host key changed`,
`protocol 6, this client speaks 7: deploy is due`, or `incomplete answer`. The exit code then
says which kind of failure came first (**Exit codes** below). Every character that is not
printable is removed from a text the host wrote before the view prints it, so a host cannot send
terminal escape sequences to the laptop.

Status changes nothing on a target. It takes no lock, creates no workspace, writes no
affinity record and rents nothing. The one file it writes is the unreachable cache that
`devbox verify` reads, and it never reads that cache itself, so a target that is back shows as
back. The one file it removes is the run file of a run that is gone (below).

#### Runs on this laptop

A host sees a gate only from the moment it asks for tokens. Before that, a run probes the
targets and waits for a free lane, and a RunPod pod has no pool at all. So `devbox verify` and `devbox run` each keep one file while they run,
`<private dir>/runs/<pid>`, and status shows those runs in the table:

```
  setup      tools/bump-deps  cloud1          1m10s
  lost       app/old-fix      lan1            1h05m  lan1 has no such gate
```

- The state is the phase, and the time is the time in that phase. The phases are `probe`,
  `rent`, `wait`, `lock`, `queued`, `sync`, `setup` and `gate`. The target is `-` while the
  probe asks several targets. In `wait`, `lock` and `queued` the target names every target the
  run waits on, joined by `+`, and from the grant on it names the granted target alone.
- `wait` is the wait for an unhealthy target to clear, when no target was eligible (**Choosing
  a target**). No target holds a ticket of the run then, so that row is this laptop's alone.
- `lock` is the wait for a free lane of the worktree. It was part of `sync`, and runs that
  waited on one host's lock for tens of minutes showed as syncing. No host reports a lane wait,
  so that row is this laptop's alone.
- A run in `queued` or `gate` that a target it names shows has no row of its own: the target's
  row is that gate, on the host's clock, so one gate never shows two clocks. A ticket joins its
  run file by slug, or by the run id both carry, because a ticket on a target where the worktree
  has no workspace yet carries no slug the host could prove.
- A run in `queued` or `gate` for over a minute that every target it names answered without is
  `lost`. Its process still waits on a connection whose far end is gone. A target that did not
  answer makes no run lost, and the run then says `no answer from <target>`.
  `docs/pool.md` section 3.5 says how the pool keeps a waiter's ticket.
- The run rewrites its file at each phase change and removes it when it exits. A run killed
  with SIGKILL leaves its file, and status removes a file whose process is gone, or whose pid
  now belongs to another process (the pid's start time differs).
- The private dir is `$XDG_RUNTIME_DIR/devbox`, or `${TMPDIR:-/tmp}/devbox-<uid>` in a shell
  with no `XDG_RUNTIME_DIR`, mode 0700 and owned by you, because the file holds a worktree
  path. A run whose file cannot be written says so once on stderr and goes on: the file never
  fails a gate.
- A run that falls back to a gate on this laptop removes its file. That gate prints its own
  output in your terminal. `devbox runpod up|status|down` and `devbox hetzner up|status|down`
  run no gate and keep no file.
- With `--target <name>`, the table shows only the runs on that target.

Colour shows only on a terminal, and never with `NO_COLOR` set or `TERM=dumb`. Every state is
also a word, so the view reads the same in a log.

`--watch` keeps the view on screen and redraws it in place every `--interval` seconds
(default 3, at least 2) until you press `q` or Ctrl-C, which both exit 0. It needs a terminal
that can move its cursor, and refuses one that cannot (`TERM=dumb`) with exit 2. It draws on
the alternate screen with the cursor hidden, and gives both back on every exit.

```
devbox status  14:02:11  every 3s  q quits                                              ⠹

lan1      ok        hints ████████ 30/32    cpu ███░░░░░ 12.0/32  mem █████░░░ 40G/64G    jobs 2/3    queued 1
```

- The spinner in the header turns while a refresh is out. On a terminal whose charmap is not
  UTF-8 the spinner is `|/-\`, the bars are `#` and `.`, and the mark is `>`.
- Each target has one ssh master for the whole watch, so the gate password is sent once per
  target, not once per refresh. A target that has not answered its last refresh gets no
  second call, so a slow host never piles calls on itself.
- An unreachable target is asked again every 30 seconds, not at every refresh. A target that
  refused the gate password or showed a changed host key is not asked again in this watch:
  the password cannot change until the watch restarts, and the host's fail2ban bans an
  address after 5 refused passwords. Restart the watch after you fix it.
- A target line older than two intervals, because its refresh has not come back, ends with
  `(as of 14:01:56)`. Old numbers are never shown as current.
- A line wider than the terminal is cut at its width, never wrapped. The printed view is
  never cut.

A provider has a block when `DEVBOX_RENT` names it or when `.devbox.env` sets its key
(`RUNPOD_KEY`, `HCLOUD_TOKEN`). A provider that `DEVBOX_RENT` names with no key prints
`no key in .devbox.env, not checked`. A rental costs money, so a provider the file knows is
never left out of the view.

```
runpod    feat-login     pod a1b2c3  16 vCPU  $0.50/h  up 1h12m  about $0.60 so far
                         idle 4m, deletes itself in 1h56m
          fix-cache      record says pod d4e5f6, RunPod has no such pod: devbox runpod down in that worktree clears the record
          not recorded   pod x9y8z7  devbox-cpu-...  16 vCPU  $0.50/h  up 3d2h  about $37.00 so far
          2 pods  $1.00/h  about $37.60 so far

hetzner   feat-login     server 701  ccx43  EUR 0.0988/h  up 10m00s  about EUR 0.02 so far
          1 server  EUR 0.0988/h  about EUR 0.02 so far
```

- The RunPod block joins two sources on the pod name: the record of every worktree of this
  repository (`<git-dir>/devbox-runpod/pod.json`), and one `GET /pods` with `RUNPOD_KEY`,
  filtered to the names devbox gives its pods. A pod devbox did not create never shows.
- A row with a worktree name is a pod the record and RunPod agree on. `not recorded` is a
  devbox pod no record of this repository knows: another laptop, another repository, or a
  lost record. `record says pod <id>, RunPod has no such pod` is a record whose pod is gone.
  Status never deletes anything and never changes a record: `devbox runpod down` in that
  worktree clears it.
- `about $0.60 so far` is the hourly price times the time up. It is an estimate, and the
  word `about` stays: the provider's invoice is the record of what was billed. The last row
  sums the live rentals.
- The idle line comes from the pod itself, over the record's own ssh config, within 10
  seconds. A pod whose idle clock moved in the last minute says
  `busy, or idle under 1m`: the pod's watcher moves that clock every 30 seconds while a gate
  runs, so a minute is the shortest idle time the view can tell from work. A pod that does
  not answer says `idle state unknown (no answer in 10s)`. A pod of another laptop has no
  key here, so it has no idle line.
- The rented Hetzner server of this worktree runs the full server half, so while the API
  says it runs, it has a target line after the deployed targets, and its gates are in the
  table. The rows of its block come from `<git-dir>/devbox-hetzner/server.json` of every worktree and one
  `GET /servers` filtered to the `devbox=rented` label. `devbox hetzner up` records the
  server type's gross hourly price for the server's location from the create answer, as
  `hourly` with `currency` EUR, so the Hetzner block prices in EUR and the RunPod block in
  USD. A record without a price (one made before the client recorded it, or a server no
  record knows) says `price not recorded`, never a price looked up later at a rate that may
  have changed.
- In watch mode the provider APIs and the pods are asked at most every 30 seconds, whatever
  the interval: a price does not change during a rental, and both APIs have a rate limit.
  The rented server's gate is asked at every refresh, like any target.

`status` is a gate verb of protocol 7. A host on an older protocol answers it with nothing,
and the view says `deploy is due` for it. Deploy every target first (`./deploy --all --yes`
in the deployment directory), and only then move a consumer's pin to a release that raises
the protocol: a client also refuses to run a gate on a host on an older protocol.

## Deploying a devbox

devbox holds code, docs and the operator tools. It holds no secret and no target. One
operator's state lives in a deployment directory: the secrets file, one config per target,
the Hetzner snapshot settings and the CI workflow. The operator may push that directory as a
private repository, and its CI then deploys from it.

### Create a deployment directory

From a checkout of `launchwrighthq/devbox`:

```
infra/deploy init <dir>
```

`init` refuses a directory that exists and is not empty, with exit 2, and never overwrites a
`.env.production`. It writes, from `infra/template/`:

```
<dir>/
  README.md                       what this directory is, and the commands below
  DEVBOX_VERSION                  '<tag> <sha>': the devbox commit every deploy runs, the one init came from
  deploy                          a wrapper: fetch devbox at DEVBOX_VERSION into .devbox/, check the sha, run its infra/deploy here
  .gitignore                      .env.production and .devbox/
  .env.example                    the master: every key name, no value
  .env.production                 a fresh gate password, every other key empty, mode 0600
  targets/
    example.env.example           every key of a target file, commented
  hetzner/
    snapshot.env                  the build server type, location and image features of the Hetzner snapshot
  .github/workflows/deploy.yml    the CI deploy
```

Then fill it in:

1. Fill the empty keys of `.env.production`. `.env.example` names each key and says which
   command needs it. Only `DEVBOX_GATE_PASSWORD` is required for a deploy, and `init` wrote
   it. `./deploy secrets` also requires `DEVBOX_DEPLOY_SSH_KEY`, and refuses without it.
2. Copy `targets/example.env.example` to `targets/<name>.env` for each host, and set at least
   `DEVBOX_DEPLOY_HOST`. **The deployment config** below explains every key. A name is
   lowercase letters and digits, such as `lan1` or `vps1`. Eight names are reserved: a client
   refuses `runpod`, `hetzner` and `local` as deployed targets, and `./deploy` refuses `init`,
   `secrets`, `drain`, `undrain` and `restart` as target names.
3. Put the operator's root ssh key on each host. A client never uses it. Only a deploy does.

`.env.example` is the master of `.env.production`. Its blocks are:

| Block | Keys | Needed for |
|---|---|---|
| Gate | `DEVBOX_GATE_PASSWORD` | every deploy, and every developer's `.devbox.env` |
| Alerts | `DEVBOX_ALERT_URL` | the watchdog's alerts, optional |
| Hetzner | `HCLOUD_TOKEN` | rented Hetzner servers and `hetzner-snapshot`, optional |
| CI | `DEVBOX_DEPLOY_SSH_KEY`, and a network join key | the CI deploy only: the root key, and a key to join a private network when a runner reaches a target only through one, optional |

After `init`, the directory's `.env.example` is its own master, and an operator may add a block
to it. **Nothing secret ever goes to devbox.** The values live in `.env.production` in the
operator's checkout of the deployment directory, and in the CI secrets that `./deploy secrets`
writes.

### Deploy from the laptop

Run every command in the deployment directory.

| Command | What it does |
|---|---|
| `./deploy <target>... --dry-run` | print every step for those targets, and change nothing |
| `./deploy <target>... --yes`, `./deploy --all --yes` | deploy one target, several, or every `targets/*.env` |
| `./deploy secrets` | push every key of `.env.production` to the `production` environment secrets of this directory's GitHub repository, the one its `origin` names |
| `./deploy client-env <checkout>` | write a developer's `.devbox.env` in that checkout: the target lines, their pins and the gate password |
| `./deploy hetzner-snapshot` | build the snapshot rented Hetzner servers start from, with `hetzner/snapshot.env` (**Rented Hetzner target**) |
| `./deploy drain <target> [--reason <text>]`, `./deploy undrain <target>`, `./deploy drain-status <target>` | take one host out of service and put it back (**Draining a host**) |
| `./deploy restart <target> [--timeout <s>] [--yes]` | drain, wait until no gate runs, reboot, wait for the host and its watchdog, undrain (**Draining a host**) |

Run `--dry-run` first, then `--yes`. `./deploy` sets `DEVBOX_DEPLOY_DIR` to its own directory
and runs `.devbox/infra/deploy` with every argument. It fetches devbox again when
`DEVBOX_VERSION` names a tag that `.devbox/` does not hold. It fetches from
`https://github.com/launchwrighthq/devbox`, or from `DEVBOX_SOURCE` when it is set, a path or a
URL. **An upgrade is a reviewed one-line change of `DEVBOX_VERSION`.**

`DEVBOX_VERSION` pins a commit, not only a tag. Its one line is `<tag> <40-hex sha>`, and
`init` writes the tag of `VERSION` and the sha of the devbox checkout it runs from. `init`
refuses a checkout with uncommitted changes to tracked files, because its sha would not describe
the code. After a fresh clone, and before each run from the cached `.devbox/`, `./deploy`
compares `git rev-parse HEAD` with the pinned sha and refuses a mismatch with exit 2. A tag
stays where it is only while a repository ruleset holds, and the fetched code runs as root on
every host. `./deploy` also refuses `DEVBOX_SOURCE` with exit 2 when `GITHUB_ACTIONS` is set,
so a CI run always fetches the public repository.

`infra/deploy` run with no `DEVBOX_DEPLOY_DIR`, for any command but `init`, is refused with
exit 2.

For each target, in this order, and every step is idempotent, `./deploy <target>`:

1. reads `targets/<name>.env` and `.env.production`;
2. proves `ssh -o BatchMode=yes <host> true` with the operator's root key;
3. runs `infra/bootstrap.sh` on the host: the fail2ban `sshd` jail, and with
   `DEVBOX_FIREWALL=1` an nftables input policy;
4. runs `deploy.sh --config targets/<name>.env` (below), with `--dry-run` and `--yes` passed
   through;
5. sets the gate password of `devbox-gate`, and writes `DEVBOX_ALERT_URL` to
   `/etc/devbox/alert-url`, each on the stdin of a remote command, never in an argv;
6. prints the two `.devbox.env` lines of the target: its address, and the pin of its ed25519
   host key, read over the operator's root ssh.

Rotate the gate password by writing a new value into `.env.production`, then
`./deploy --all --yes`, `./deploy secrets` and `./deploy client-env` for each developer. Every
old copy gets exit 3.

### Draining a host

An operator once had to restart shared hosts. Nothing stopped new gates, so the operator waited
for an idle moment and raced the next grant. A drained host takes no new gate and lets the running ones finish.

On the host, as root:

```
devbox-runner drain on disk settings     # take the host out, with a reason
devbox-runner drain status               # drained since when and why, health, grants, tickets
devbox-runner drain wait 8100            # block until no gate runs, at most 8100 s
devbox-runner drain off                  # put the host back
```

`drain on` writes `/etc/devbox/drain`, one line `<epoch> [<reason>]`, by rename. While it
exists, the pool grants nothing under either admission rule, also on an empty host. Every
running gate goes on, and every queued run keeps its place in line until `drain off`. The
watchdog's health line reads `degraded drained by the operator since <UTC time>: <reason>`,
and every client skips a degraded host, so the drain needs no protocol change. A host that is
also down for another reason stays `down`, and the reason names both. `drain on` and
`drain off` rewrite the health line at once, with the watchdog's epoch kept, so no client waits
up to 30 seconds for the next pass. The reason is words of letters, digits and `. _ : / + -`,
at most 100 characters, with no comma, because the health line separates its reasons with
commas.

The file is in `/etc`, so a reboot keeps the drain, and so does `./deploy`. Only `drain off`
lifts it. Reconcile, the collectors and the watchdog's other rules keep running on a drained
host. `drain` is no gate verb: the gate password cannot take a host out of service.

`drain wait` ends when two reads of the pool, 5 seconds apart (`DEVBOX_DRAIN_POLL_SECONDS`),
both show no grant. One read could fall between the pool's decision to grant and its write of
the grant. With no seconds it waits until no gate runs.

From the deployment directory, `./deploy drain`, `./deploy undrain` and
`./deploy drain-status` run these over the operator's root ssh, and `./deploy restart <target>
--yes` runs the whole sequence: drain, wait (8100 seconds by default), reboot, wait for ssh
with a new boot id and a fresh health line, undrain, and confirm `ok`. `infra/README.md`
("Take a host out of service") holds every step, its timeout, and the path for a stop and
start through the hypervisor.

### Deploy from CI

The deployment directory's `.github/workflows/deploy.yml` runs the same command on a GitHub
runner. Push the directory as a private repository, run `./deploy secrets` once, and let the
`production` environment allow only `main`. The workflow:

1. checks out the deployment repository;
2. writes `.env.production` and the ssh state from the environment secrets, with
   `.devbox/infra/ci-ssh`;
3. joins the private network when the CI block holds its key;
4. runs `./deploy <targets> [--dry-run]`, which fetches devbox at `DEVBOX_VERSION` with no
   token, because the repository is public.

A dispatch is a dry run unless `dry_run` is false. One deploy runs at a time, and a running
one is never cancelled. Every secret reaches a step as an environment variable, never in a run
line. A push to `main` that changes `DEVBOX_VERSION` or `targets/` deploys, so the deploy that
follows a merge is the change the merge reviewed. Keep the deployment repository private: its
run logs print host names, sizes and pins.

### deploy.sh

`devbox server install` provisions Docker, Postgres, the token pool and the three server
executables. It does not build the WORKSPACE IMAGE, and a host with no image cannot run one
gate. `deploy.sh` is the command that does both. `./deploy <target>` runs it with the target's
file, and an operator can also run it by hand from a checkout:

```
./deploy.sh --config <file> [--dry-run] [--yes]
```

Run `--dry-run` first. It prints every step and the image it resolved, and changes nothing.
`--yes` is required for the one destructive step, which is replacing an image that a running
workspace was created from.

Every step is idempotent, because this is the ordinary way to update a devbox rather than a
one-shot installer.

1. Read the config. It refuses an unreadable file, a missing `DEVBOX_DEPLOY_HOST`, an unknown
   feature name, and a feature whose required pin is empty.
2. Prove `ssh -o BatchMode=yes $DEVBOX_DEPLOY_HOST true` works. On failure it prints the `Host`
   block to add, for the operator's root key, and it never writes `~/.ssh/config`.
3. Resolve the image name by adoption, exactly as `devbox server install` does: an explicit
   setting, then the host's `/etc/devbox/config`, then what the host actually runs, then a
   neutral default. It refuses to guess between two distinct images.
4. Render the Dockerfile from the base plus the chosen features, ship it, build it on the
   host, and tag it with the resolved name.
5. Run the server install: Docker, the `devbox` network, Postgres, the pool,
   `/etc/devbox/config`, the server executables, the gate account and the watchdog.
6. Run `devbox-image-check` against the built image with the resolved feature list. An image
   that builds is not an image that works.
7. Print the target lines a project adds to `.devbox.env`, and what the image carries.

Its exit codes, because a deployer scripts it: 0 done, 1 a step failed on the host, 2 a
refusal, 3 the host is unreachable, 4 the run needs `--yes`. `./deploy` uses the same codes,
and names every target that failed.

### The deployment config

One file per target, `targets/<name>.env` in the deployment directory, in plain `KEY=value`
shell. `./deploy <name>` passes it to `deploy.sh --config`. It holds no secret. Deploying a
second devbox is a second config file, not a second copy of any logic.
`targets/example.env.example` in a new deployment directory documents every key.

```sh
# Which machine, and how devbox reaches it. An ssh destination and nothing more.
DEVBOX_DEPLOY_HOST=devbox-host

# What the image is called on that host. Adopted from the host when it already
# runs one, so a re-provision never renames it.
DEVBOX_WORKSPACE_IMAGE=devbox-workspace-base:latest

# Which feature layers the image carries, appended in this order.
DEVBOX_FEATURES="postgres-client node python docker"

# The pins the chosen features require. DEVBOX_FEATURES picks docker and these
# pin it, and features/docker.probe reads the same names back, so no table maps a
# feature to its build argument. A feature that takes a version refuses an empty
# value, because an unset build argument installs whatever the distribution ships
# that day, and a pin that can silently stop pinning is worse than no pin. A
# feature may take more than one pin: docker by its engine and compose versions.
DEVBOX_DOCKER_VERSION=<the Debian docker.io version to pin>
DEVBOX_DOCKER_COMPOSE_VERSION=<the Debian docker-compose version to pin>

# The pins of other features, read only when DEVBOX_FEATURES names the feature.
# promtool is pinned by its release and by the sha256 of its tarball.
DEVBOX_FFMPEG_VERSION=<the Debian version to pin>
DEVBOX_PNPM_VERSION=<the pnpm release to pin>
DEVBOX_PROMTOOL_VERSION=<the Prometheus release to pin>
DEVBOX_PROMTOOL_SHA256=<the sha256 of that release's linux-amd64 tarball>

# The pool's capacity on this machine: how many tokens exist at once, and how
# many jobs may hold them. Both reach the host, and choosing them is arithmetic:
# read the two constraints below the block. Both apply under
# DEVBOX_ADMISSION=tokens. A host that admits on pressure reads DEVBOX_MAX_JOBS
# alone.
DEVBOX_TOTAL_TOKENS=32
DEVBOX_MAX_JOBS=3

# How much memory ONE workspace container may use: its kill limit. Default 16g,
# which is what the runner passed before this key existed. Read the arithmetic
# below the block before raising it.
DEVBOX_WORKSPACE_MEMORY=16g

# Memory admission and its safety net. A job starts only while MemAvailable less
# the reserve is at least the headroom. Gates that then grow past the RAM are
# throttled at memory.high, 90 % of the cap unless the second key says
# otherwise, and page to swap, and the health line reads degraded past the
# percent of swap in use below. 0 as the swap size adds no swap.
DEVBOX_MEMORY_HEADROOM=12g
DEVBOX_WORKSPACE_MEMORY_HIGH=14g
DEVBOX_SWAP_SIZE=16g
DEVBOX_HEALTH_SWAP_MAX_PCT=50

# The root filesystem use at which the health line reads degraded. It must be
# above DEVBOX_RESCUE_TRIGGER_PCT, so the host keeps taking gates while the
# rescue collector frees the disk. 100 degrades a full disk only. Default 95.
DEVBOX_HEALTH_DISK_MAX_PCT=95

# A grant is a CPU limit of its tokens in cores on the workspace, and an idle
# workspace keeps DEVBOX_IDLE_CPUS cores. 0 as the switch writes no limit.
DEVBOX_CPU_LIMIT=1
DEVBOX_IDLE_CPUS=1

# How long a held grant waits for its client to start the gate, through the
# sync and the setup, before the host releases it. Default 900.
DEVBOX_HOLD_PREP_SECONDS=900

# How the pool admits the next queued run: on pressure, the default, or on
# tokens, the rule before 3.4.0 and the rollback switch. Under pressure the
# pool grants while at least DEVBOX_ADMIT_CPU_IDLE percent of all cores are
# idle over about 10 s, and memory some and I/O full pressure (avg10, in whole
# percent) are below their limits, and admits nothing else for the settle time
# after a grant. A host with no run running admits at once. With a run
# running, the head also waits DEVBOX_ADMIT_BUSY_DELAY seconds times the share
# of its want the free cores cannot cover, so the freer host grants first; 0
# turns that wait off.
DEVBOX_ADMISSION=pressure
DEVBOX_ADMIT_SETTLE=30
DEVBOX_ADMIT_BUSY_DELAY=60
DEVBOX_ADMIT_CPU_IDLE=25
DEVBOX_ADMIT_MEMORY_PRESSURE=5
DEVBOX_ADMIT_IO_PRESSURE=10

# How long one pool grant may be held before `devbox-runner reconcile` calls it
# stale rather than slow. Default 3600, which is an order of magnitude above any
# real gate: a large remote gate takes a few minutes. The scheduled reconcile
# never reclaims on age alone: past the cap it returns a grant
# only when that workspace burns no CPU, so a cap set too low costs a line in a
# report and never a running gate.
DEVBOX_MAX_GRANT_SECONDS=3600

# The rescue collector's window, and the rail that bounds it.
# devbox-rescue-gc.timer reads the root filesystem every 5 minutes and removes
# nothing below the trigger. Past the trigger it evicts least-recently-used
# workspaces until usage is back at the target, and each eviction costs that
# workspace's owner one re-sync. Read **Rescuing a full disk** below before you
# move either number. Write both percentages or neither, because half a window
# is refused. The third key is how many most recently used workspaces the
# collector may never evict, whatever the pressure.
DEVBOX_RESCUE_TRIGGER_PCT=92
DEVBOX_RESCUE_TARGET_PCT=80
DEVBOX_RESCUE_KEEP_RECENT=10

# Read by infra/deploy, not by deploy.sh: 1 makes infra/bootstrap.sh install an
# nftables input policy. deploy.sh checks it is 0 or 1 and names it in its plan.
DEVBOX_FIREWALL=1

# Optional. A Dockerfile fragment in the deployment's own repository, appended
# last. This is the escape hatch that keeps a deployment from forking this
# repository for one tool nothing else wants.
DEVBOX_EXTRA_DOCKERFILE=/path/to/extra.Dockerfile
```

**`DEVBOX_TOTAL_TOKENS` and `DEVBOX_MAX_JOBS` are applied.** `deploy.sh` passes both to
`server/install.sh`, install records them in `/etc/devbox/config`, and `server/bin/devbox-pool`
reads that file, so the pair a deployment writes is the capacity the pool grants. An earlier
pool read both names from its own environment alone. Nothing on the host put them there, so the total fell through to `nproc` and
the job limit to 3 whatever this file said. Both keys were checked and printed back, which
reads as a key that took effect.

MEASURED: that cost a job. A box reserved all of its tokens for two gates, a
third job waited, the load average was about a quarter of the core count, and three quarters of
the memory was free. The key that would have raised the total had no reader.

Four places can name the total, and the first one that sets it wins. The job limit follows the
same order without the third:

1. `DEVBOX_TOTAL_TOKENS` or `DEVBOX_MAX_JOBS` in the environment that runs the pool. An operator
   running `devbox-pool` by hand beats a line a provision wrote months ago.
2. the same two names in `/etc/devbox/config` on the host, which is what this deployment config
   writes.
3. `DEVBOX_TOKENS` in the environment, the older name for the total. It ranks BELOW the file on
   purpose. `devbox-pool run` exports `DEVBOX_TOKENS=<that job's grant>` to the command it
   wraps, so a pool command started inside an 8-token job on a host that records 32 reads the
   machine's 32 rather than that job's 8. On a host that records nothing, the older name still
   names the total, which keeps today's callers working.
4. `nproc` for the total and 3 for the jobs, which is what the pool did before.

A name that is set but EMPTY counts as set. `DEVBOX_TOTAL_TOKENS=` in the config is an operator
who wrote a line and meant something by it, so the pool refuses that line and names the file
rather than falling back to `nproc`.

The pool takes each name it reads out of the file one at a time, in a subshell: those two,
`DEVBOX_MEMORY_RESERVE`, `DEVBOX_MEMORY_HEADROOM`, `DEVBOX_CPU_LIMIT`, `DEVBOX_IDLE_CPUS`,
`DEVBOX_HOLD_PREP_SECONDS` and the five admission keys, and nothing else. Sourcing the
config into the pool's own shell would import `DEVBOX_TOKENS` from it too, and a pool command
started inside a granted job would then read one job's grant as the whole pool's total, and
over-grant from there. `DEVBOX_POOL_DIR` and `DEVBOX_MAX_GRANT_SECONDS` are read from the
environment alone for the same reason: a line in a config file must not move the pool's state
directory or turn its age check off.

A config file that does not source cleanly is reported, and never fatal. `DEVBOX_TOTAL_TOKENS=32
tokens` is valid shell that runs a command called `tokens` and assigns nothing, so the pool says
so and names what it is really running on:

```
devbox-pool: /etc/devbox/config did not source cleanly, so a capacity recorded in it may never have been assigned. This pool is running on nproc, which this file falls back to for its total and this file's own default of 3 for its job limit
```

It warns rather than stops, because the pool is what stands between two large gates and a
thrashing box.

A capacity that is not a positive integer is refused, and the refusal names where the value
came from:

```
devbox-pool: refusing '32cores' as this pool's total tokens, from DEVBOX_TOTAL_TOKENS in this environment: write a positive integer with no leading zero, as in 40
```

`deploy.sh` and `server/install.sh` check the same two keys with the same rule, a whole number
of at least 1, so a typo is refused before it reaches a host. Zero is refused with the rest,
because a total of 0 grants nothing to anybody. The pool adds one refusal those two do not, a
leading zero, because bash arithmetic reads `010` as octal 8. A config that writes `032` is
therefore recorded on the host and refused there instead, on every pool command.

The refusal is loud on purpose. `[ x -ge y ]` on a word prints an error and answers false,
false reads as "does not fit yet", and an unchecked typo would leave every job waiting out the
deadline against a limit that is really off.

**Choosing the two numbers.** They bound different things, and only one of them measures the
machine. `docs/pool.md` holds the full reasoning.

```
memory:  a job starts only while MemAvailable less DEVBOX_MEMORY_RESERVE is at least
         DEVBOX_MEMORY_HEADROOM; under tokens DEVBOX_MAX_JOBS is the ceiling of that
cpu:     DEVBOX_TOTAL_TOKENS is a RESERVATION, and each grant is also a CPU limit,
         under DEVBOX_ADMISSION=tokens. Under pressure the host's own pressure admits
```

The memory line is asked of the machine at every grant. Gates that then grow past the RAM are
throttled at their `memory.high` and page to swap, so they slow down. Only a gate that reaches
its own cap, `DEVBOX_WORKSPACE_MEMORY`, loses a process to the kernel, and then dies without a
summary. A host with `DEVBOX_SWAP_SIZE=0` has no swap, and there the kernel's only move under
pressure is a kill, so on such a host `DEVBOX_MAX_JOBS` x `DEVBOX_WORKSPACE_MEMORY` must fit the
RAM: three jobs at 16g need 48G, plus room for the host.

The cpu line is not a budget. A token is a worker slot a project asked for in
`DEVBOX_WANT_TOKENS`, not a core that job consumes. This work is I/O bound. A gate waits on
subprocesses, on Postgres and on the disk, and its critical path is often single
threaded, so reserved tokens sit idle while the gate runs. MEASURED:
`devbox-pool status` reported every token reserved and 2 of 3 jobs, while the load average was
about a quarter of the core count and a quarter of the memory was in use. Two gates had
reserved the whole pool, other workspaces idled, and the token count alone blocked a third job.
Reservations ran several times actual usage.

So a total above `nproc` is a normal setting on a box whose gates wait on I/O. Read the load
line that `devbox-pool status` prints under its first line, on your own box and while gates
run, and set the total from the ratio it shows rather than from the core count. Raising the
total never raises the memory ceiling: `DEVBOX_MAX_JOBS` is what bounds how many workspaces run
at once, and each one is capped at `DEVBOX_WORKSPACE_MEMORY`.

Each grant is also a CPU limit since 3.0.0: the workspace's `cpu.max` allows the granted
tokens in cores until the release. MEASURED before it: every workspace container on one host
read `max`, a gate used more cores than its granted tokens, and a host with a full pool ran at a
load average of about twice its core count. With a total above `nproc` the limits can add up
past the core count, and `cpu.weight` then shares the CPU in proportion to the grants. A gate
that the limit makes slow asks for more tokens in its project's `DEVBOX_WANT_TOKENS`, and
`DEVBOX_CPU_LIMIT=0` turns the limit off on a host without a release: the grant and reconcile
write `max` back into each workspace's `cpu.max`.

**Under `DEVBOX_ADMISSION=pressure` the total is the core count.** MEASURED with
`DEVBOX_CPU_LIMIT=0`: the share of tokens granted ran far above the share of cores in use,
hosts held every token with a run queued while they used a fraction of their cores, and one
small grant used several times its token count in cores. So the pool admits the head
of its queue when no job runs, or when fewer than `DEVBOX_MAX_JOBS` jobs run, the host is
healthy and the newest grant is `DEVBOX_ADMIT_SETTLE` seconds old. Healthy is at least `DEVBOX_ADMIT_CPU_IDLE` percent of all
cores idle over about 10 s, memory `some` and I/O `full` pressure below their limits, and the
memory rule above. **The job limit holds.** In a live test on 2026-11-15 `DEVBOX_MAX_JOBS` and
the idle share refused the same tickets, so every release before 4.1.4 left the limit out under
pressure, and every line that carries the job limit read `-` there. Then a host ran more gates
than its limit: a gate in `npm ci` or rsync leaves its cores idle, so each new gate found the
host healthy, and minutes later all of them ran their tests at once. From 4.1.4
`devbox-pool status` prints the limit, `25/16 3/6` in the fixture of `tests/test-pool-pressure.sh`, and the probe line carries the number. CPU is judged by idle cores, never by CPU pressure. MEASURED:
about one in seven samples at or above 20 % CPU `some` pressure had fewer than half the cores
busy, each one a host running a single gate. The kernel weighs each CPU's stall time by that
CPU's non-idle time, so a CPU pressure limit would have refused a second run there while most of
its cores stood idle. `DEVBOX_TOTAL_TOKENS` is not
read then: the grant is a worker hint, the cores over the running jobs plus one, and the held
and total of `devbox-pool status` and of the probe line are the sum of the running hints and
the core count. `cpu.weight` follows the grant order, 1000 for the oldest running gate and half
for each newer one down to 100, so under contention the oldest run finishes first.
`DEVBOX_CPU_LIMIT=1` still writes the hint into `cpu.max`. A host without `/proc/pressure`
admits on tokens, says `devbox-pool: no pressure readings, admitting on tokens` once per run,
and `devbox doctor` reports its admission as `skip`. `docs/pool.md` section 3.2 holds the rule.

**`DEVBOX_WORKSPACE_MEMORY` is applied, by the same route as the pair above.** `deploy.sh`
supplies it, `server/install.sh` records it in `/etc/devbox/config`, and `devbox-runner` gives
it to `docker run --memory` when it creates a workspace. It defaults to 16g, the value the
runner hardcoded before this key existed, so a deployment that sets nothing keeps the behaviour
it has. A value outside `^[0-9]+[kKmMgG]?$` is refused, because this value
arrives from a file an operator edits and becomes an argument to docker on a shared host.

**`DEVBOX_MAX_GRANT_SECONDS` is applied, to one of the two programs that read the name.**
`deploy.sh` passes it, `server/install.sh` records it in `/etc/devbox/config`, and
`devbox-runner` sources that file, so `devbox-runner reconcile` judges a grant against the
recorded value. `devbox-pool` reads the same name from its OWN environment, and nothing on the
host exports it. It imports the names listed above from `/etc/devbox/config` and not this
one, so `devbox-pool status` marks a grant stale at the 3600
it carries whatever this file says. Both defaults are 3600, so the two agree until a deployment
changes the value. Recording nothing is a third case and not an error: install writes the key
only when a deployment sets it or the host already carries it, and `devbox-runner` uses the
default it ships with. install refuses a
value that is not a whole number of seconds, and refuses 0, because a cap of 0 makes every live
grant older than the cap and a `reconcile --reclaim` run against that report would take the
tokens of gates that are running normally.

**The three `DEVBOX_RESCUE_*` keys are applied by the route the keys above take.**
`deploy.sh` passes them, `server/install.sh` records them in `/etc/devbox/config`, and
`devbox-runner` sources that file before `gc-rescue` reads its own defaults, which are 92, 80
and 10. A deployment that records nothing keeps those defaults. Both scripts refuse a trigger
outside 50 to 99, a target that is not below the trigger, and a keep-recent that is not a whole
number of at least 1. They also refuse HALF a window, because half a window is not a safe
value: a trigger of 60 recorded beside the runner's own target of 80 is a collector that has
already reached its target when it starts, so one pass would evict every live workspace whose
lock is free, down to the keep-recent floor. Each of those evictions costs a developer a
gate of about twice the usual time, as **Rescuing a full disk** below explains.

**`DEVBOX_MAX_IDLE_TX_SECONDS` is the fifth check's threshold, and no deployment key writes
it.** `devbox-runner` defaults it to 300, and it sources `/etc/devbox/config`, so an operator
who wants a different threshold writes the line on the host by hand. Neither `deploy.sh` nor
`server/install.sh` records it. Five minutes is not a slow query: a backend idle inside a
transaction runs nothing at all while it holds every lock the transaction has taken.

**The seven keys of the late-binding queue are applied by the same route.** `deploy.sh`
passes `DEVBOX_HOLD_PREP_SECONDS`, `DEVBOX_IDLE_CPUS`, `DEVBOX_CPU_LIMIT`,
`DEVBOX_MEMORY_HEADROOM`, `DEVBOX_WORKSPACE_MEMORY_HIGH`, `DEVBOX_HEALTH_SWAP_MAX_PCT` and
`DEVBOX_SWAP_SIZE`, and `server/install.sh` checks and records each one in
`/etc/devbox/config`. A key the deployment does not set keeps the value the host already
carries, or else the default its reader ships with, and the plan says which. `DEVBOX_SWAP_SIZE`
alone is recorded at its default, `16g`, because install acts on it. install refuses a hold
limit that is not a whole number of at least 1, idle cores outside 1 to 9999, a switch other
than 0 or 1, a size it cannot read, a `DEVBOX_WORKSPACE_MEMORY_HIGH` above the cap, and a swap
percentage outside 10 to 99. `docs/pool.md` sections 1.1, 2 and 5.1 say what each one does.

**The disk limit of the health line travels the same route.** `deploy.sh` passes
`DEVBOX_HEALTH_DISK_MAX_PCT`, and `server/install.sh` checks and records it. Unset, the host
keeps its own line, or the watchdog's 95 holds. install refuses a value outside 1 to 100, and a
value at or below the rescue trigger the host records, or 92 when it records none, with both
numbers named, because a host degraded at the trigger refuses every gate while `gc-rescue`
frees its disk.

**The six admission keys travel the same route.** `deploy.sh` passes `DEVBOX_ADMISSION`,
`DEVBOX_ADMIT_SETTLE`, `DEVBOX_ADMIT_BUSY_DELAY`, `DEVBOX_ADMIT_CPU_IDLE`,
`DEVBOX_ADMIT_MEMORY_PRESSURE` and `DEVBOX_ADMIT_IO_PRESSURE`, and `server/install.sh` checks
and records each one. Unset, the host keeps its own line, or the pool's defaults hold:
`pressure`, 30 seconds, 60 seconds, 25, 5 and 10. install refuses a rule other than `pressure`
or `tokens`, a settle time that is not a whole number of at least 1, a busy delay that is not a
whole number of seconds from 0, and a limit outside 1 to 100, because `devbox-pool` refuses each
on every command. The three limits are placeholders until proof P3 of
`docs/specs/2026-11-15-prep-throughput-design.md` sets them from sampled figures.

**The seed's time limit is a host key alone.** `server/install.sh --seed-max-seconds <seconds>`
records `DEVBOX_SEED_MAX_SECONDS`, 600 when unset, and 0 for no limit. It is not a key of the
deployment target file, so `deploy.sh` does not pass it.

`DEVBOX_MEMORY_RAMP_SECONDS` and `DEVBOX_MEMORY_RAMP_ESTIMATE` are gone since 3.0.0. The pool
reads neither, and install records neither.

**On a host with no swap, the cap times `DEVBOX_MAX_JOBS` is a budget, and the box's RAM is the
ceiling.** For example, 3 jobs at 16g on a 64G host use 48G, and the remainder carries Postgres,
the image-check probes and the host itself. With swap, a gate past the RAM pages and slows
instead, and the health line turns `degraded` past `DEVBOX_HEALTH_SWAP_MAX_PCT`, so read the
swap in use before you raise the cap or the job count. A workspace that already exists keeps
the cap it was created with, because the runner sets `--memory` only on the `docker run` that
creates the container. Its `memory.high` follows the host's value on the next reconcile.

`.devbox.env` says which devbox a DEVELOPER uses. This file says what a devbox IS. A
deployment directory keeps one per target in `targets/`, with no secret in them.

### The image, and its features

The image is a base plus feature fragments, and all of it lives in `server/workspace/`.
`docs/workspace-image.md` holds the design.

```
server/workspace/Dockerfile.base             always applied, first
server/workspace/base.probe                  how to prove the base landed
server/workspace/features/<name>.Dockerfile  a fragment, appended in DEVBOX_FEATURES order
server/workspace/features/<name>.probe       how to prove the feature landed
server/workspace/render.sh                   renders the base plus features to stdout
```

The base has a probe of its own because nothing else could check it. A feature list names
features, so `socat` and the `dev` user would be verified by nobody, and an image without
`socat` fails at the runner's port forwarder minutes into a gate, with an error about a
database connection.

The base carries what every devbox needs and nothing that one project needs. This list is read
out of `server/workspace/Dockerfile.base`: a `debian:trixie-slim` root, `git`, `curl`,
`ca-certificates`, `build-essential`, `rsync`, `socat`, `sudo`, `procps`, `jq`, `strace`,
`nftables`, `iproute2`, and the `dev` user.
`strace` traces a step's file reads for "What a step reads"; a host without it runs every step
untraced. `nftables` and `iproute2` give a step `nft` and `ip`, which a test may call as it
does on a laptop. `socat`
and `dev` are not optional. The runner's port forwarder and every `docker exec -u dev` depend
on them.

The base installs with recommends left on, because images built before this file existed were built that way and
`--no-install-recommends` would quietly drop packages a consumer's gate has been finding all
along. `git` recommends `less` and `ssh-client`, so a human debugging inside a workspace has a
pager and a project that clones over ssh has the client.

**A workspace comes up on a blocking shell.** The base's `CMD` is
`bash -c "trap 'exit 0' TERM INT; sleep infinity & wait"`, and a fragment declares no `CMD` of
its own, because the last one in the rendered file wins. The runner reaches a workspace only
through `docker exec`, so the image publishes no port and runs no daemon. `bash` holds that
`CMD` for two reasons that both come from being PID 1. The kernel discards a default-action
signal sent to PID 1, so a bare `sleep infinity` never sees SIGTERM and every `docker stop`
waits its full ten seconds for the SIGKILL. PID 1 also inherits the processes a gate orphans,
so it has to reap them or the container collects zombies for as long as it lives.

| Feature | Carries |
|---|---|
| `postgres-client` | `psql`, without which the runner's DSN is worthless inside the workspace |
| `redis` | `redis-server` and `redis-cli`, one server per workspace, started by the runner |
| `postgres-server-18` | the PostgreSQL 18 server from the PostgreSQL project's apt repository, with `initdb` and `pg_ctl` on `PATH`, for a test that starts its own cluster; the runner starts nothing from it |
| `node` | Node 22 and npm |
| `python` | python3, venv and `uv` |
| `ffmpeg` | ffmpeg and ffprobe, pinned by `DEVBOX_FFMPEG_VERSION` |
| `shellcheck` | shellcheck |
| `iso-codes` | `/usr/share/iso-codes` |
| `aws-cli` | AWS CLI v2 |
| `claude-code` | the Claude Code CLI |
| `pnpm` | pnpm through corepack, pinned by `DEVBOX_PNPM_VERSION`, after `node` |
| `promtool` | the Prometheus `promtool` binary, pinned by `DEVBOX_PROMTOOL_VERSION` and `DEVBOX_PROMTOOL_SHA256` |
| `playwright-deps` | the trixie libraries Playwright's chromium-headless-shell links, and a `playwright-deps` check |
| `minio` | the `minio` server of the `pgsty/minio` fork at one release, checked against its sha256, for `minio` in `DEVBOX_SERVICES`; the hooks script starts it per run |
| `docker` | a Docker daemon per workspace, with compose and buildx, pinned by `DEVBOX_DOCKER_VERSION` and `DEVBOX_DOCKER_COMPOSE_VERSION`; needs Sysbox on the host |

**A workspace runs its own Docker daemon, under Sysbox.** A project whose tests start services
with `docker compose` needs `docker run` inside its gate. The host's docker socket would give
every workspace root on the host, and `--privileged` every host device, so the design rejects
both. With `docker` in `DEVBOX_FEATURES`, `server/install.sh` installs the pinned `sysbox-ce`
0.7.1 on the host, checked against its published sha256. `devbox-runner` then starts each new
workspace with `--runtime=sysbox-runc`. The workspace's root is an unprivileged uid on the host,
and its `dockerd` is root inside the workspace only. The image's entry point starts that
`dockerd`, `ensure-workspace` restarts it when it has died and waits for it to answer, and the
`dev` user is in the `docker` group. Inner images and containers live in a second volume per
workspace, `ws-<slug>-docker` at `/var/lib/docker`, which `gc`, `gc-volumes` and `gc-rescue`
remove with `ws-<slug>-home`. Everything inside counts against the workspace's memory cap.
`reconcile` treats `dockerd` and its `containerd` as furniture, and a container a gate leaves
running as orphaned work.

`install.sh` refuses a host Sysbox cannot run on with exit 2, before it changes anything: no
systemd, no dpkg, not amd64, a kernel older than 5.19, a snap docker, or a `daemon.json` that
turns time namespaces on. On docker 29.5 or later it turns them off in `daemon.json` itself and
restarts docker, which restarts every container on the host. A host whose list names no `docker` gets no `sysbox-ce` and no runtime
flag. A workspace created before its host carried the feature keeps its runtime: `ensure-workspace`
prints a warning that names the container to remove, and the next run re-creates it over the
same volume. After a host reboot, docker restarts each workspace, and Sysbox can bring one back
with the image's system files owned by uid 65534 inside, so `sudo` refuses to run and every
`cgroup=nested` step fails. `ensure-workspace` therefore asks every existing workspace who owns
`/etc/passwd`. A workspace that is not running, or whose answer is not `0`, is removed with one
`devbox-runner: warning:` line and created again over the same volumes, so the checkout, the
setup and the inner images stay. `docs/workspace-image.md` section 9 holds the decision, the security boundary,
the host checks and the risks.

A deployment may leave `docker` out on one target while another carries it. Sysbox issue 1018
(`sysbox-fs` hangs in `fuse_flush` on Debian 13 with kernel 6.12) can wedge a host, and every
gate on that host with it. An operator with several targets therefore gives `docker` to one of
them first, and to the others after that one has run it without a hang. Until then
`check-requires` fails on a target without the feature for a project whose `DEVBOX_REQUIRES`
names `docker`, and target selection sends that gate to a target that carries it.

**`playwright-deps` carries libraries, not a browser.** The project installs
chromium-headless-shell itself in `DEVBOX_SETUP`. The package list is Playwright 1.65.0's own
table for Debian 13. The build downloads headless shell 158.0.8127.18, checks its sha256, runs
`ldd` on it, and fails on any library "not found". It records the library names and deletes the
browser. `playwright-deps` in the image checks those names against the linker cache with no
network, so `playwright-deps` and `playwright-deps=158.0.8127.18` both work as
`DEVBOX_REQUIRES` tokens, and only the second runs the check.

**Postgres is shared and Redis is not, and that is a decision.** The Postgres server is one
container on the devbox network, so `postgres-client` carries only a client and the runner
hands each workspace a role, a database and a DSN out of it. A shared Redis would be a second
service to own: another container, another key in `/etc/devbox/config`, a ceiling to arbitrate
the way `DEVBOX_PG_MAX_CONNECTIONS` arbitrates the database's, collector coverage for what it
leaves behind, and one tuning every project on the host then agrees on. A project that needs
`maxmemory-policy noeviction` would put its policy on every other project's gate. Redis has no per-workspace boundary to hand out either: its
equivalents are 16 numbered databases and a key prefix, so sharing one rests on every project
namespacing its own keys and continuing to.

`ensure-workspace` therefore starts a `redis-server` inside each workspace, on
`127.0.0.1:6379`, with `--save ''`, `--appendonly no`, `--maxmemory-policy noeviction`, a
`--maxmemory` ceiling and `--latency-monitor-threshold 100`, so `redis-cli latency latest` in
the workspace names any stall of 100 ms or more. It costs one process and a few MB of a
workspace's own memory cap, it dies with the container, it needs no config key, no password,
no DSN file and no collector, and a project asks for it with `redis-server` in
`DEVBOX_REQUIRES`.

The server is kept out of swap. A single-threaded server that reads a page back from swap
stalls every client it has, and one GET once took 600 ms inside the server and failed a test
on its client's 500 ms timeout. On every `ensure-workspace` the runner moves the server, from
the host, into the cgroup `devbox-redis` under the workspace container's cgroup, with
`memory.swap.max` 0. The container's memory cap and CPU limit still bound it. This needs the
cgroup layout of `sysbox-runc`, the runtime of a host with the `docker` feature. Under plain
`runc` the server stays where it is, and `ensure-workspace` prints one warning line and goes on.

**RabbitMQ is shared, and Redis is not, for the opposite reason to Postgres.** The rule is not
"share servers" or "isolate them", it is what the server costs. A `redis-server` with no
persistence is one process and a few MB, so each workspace runs its own and no boundary has to
be handed out. RabbitMQ is an Erlang VM, and three of them inside three concurrent workspaces
buy nothing over one on the network those workspaces already share with Postgres. Debian trixie
ships a `rabbitmq-server` older than 4.3, so a feature fragment cannot reach the 4.3 floor that
broker features newer than trixie's need, and only a container can.

`install.sh` creates `devbox-rabbitmq` from `rabbitmq:4.3-management` on the `devbox` network,
and `ensure-workspace` forwards it into each workspace with `socat` on `127.0.0.1:5672` for AMQP
and `127.0.0.1:15672` for the management API, the same way it forwards Postgres to
`127.0.0.1:5435`. It is created and never reconfigured, because a restart drops every connection
a running gate holds. `loopback_users` is cleared deliberately: RabbitMQ refuses `guest` from
anything but the loopback, and a workspace arrives through the forwarder from its own address on
the devbox network, so without that every gate would meet a refused login.

**The workspace's own kernel forwards those ports, and socat is the fallback.** MEASURED with
1000 `select 1` round trips on one connection: through socat a round trip cost about 1.6 times
the direct path on a host with dedicated cores, and about 2 times on hosts with shared virtual
CPUs, where every process wakeup is slow. So after the socat forwarders start,
`ensure-workspace` enters the workspace's network namespace from the host with
`nsenter -t <pid> -n`, under sysbox-runc as under runc, and loads one nftables table of its own,
`ip devbox_forward`, in one `nft -f` transaction. A nat output chain rewrites a connect to
`127.0.0.1:5435`, `5672` or `15672` to the service container's address on the devbox network,
which docker resolves at every call. A nat postrouting chain masquerades the reply's way back. It
sets `route_localnet` on `all` and `lo` inside that namespace alone, and a prerouting chain at
priority `raw` drops a packet for the loopback range `127/8` that arrives on any interface but `lo`. Without
that chain, `route_localnet` let a peer container on the devbox network read a listener a
workspace had bound to `127.0.0.1` (MEASURED). The table is never a `flush ruleset`, because
docker keeps the workspace's DNS rules in `table ip nat` of the same namespace.

The forward is proven before it is kept: one connect from inside the workspace to
`127.0.0.1:5435`, and the rule's counter must have risen, because socat would answer the connect
too. A host without `nft` or `nsenter`, a table nft refuses, a failed connect or a counter that
did not rise each reset `route_localnet`, delete the table and print one
`devbox-runner: warning:` line. The workspace then runs on socat, as before, and
`ensure-workspace` still succeeds. A service that does not exist gets no rule and keeps its socat.
MEASURED on one host, 1000 fresh connections that each sent a Postgres SSLRequest and read its
answer: about 2.5 s through the forward, 2.4 s direct to the container's address and 4.8 s
through socat.

**One broker means one namespace, and a consumer has to carry that.** Postgres is shared too, but
`ensure-workspace` hands each workspace its own role and database, so two gates cannot see each
other's rows. Nothing equivalent is handed out here: every workspace reaches the SAME default
vhost, so two gates that publish to the same queue names consume each other's messages. MEASURED
on a laptop rather than a devbox host: two runs of a suite whose fixture purges fixed queue names
failed each other's tests on a shared broker, and each passed alone. `DEVBOX_MAX_JOBS` allows
three gates at once, so a devbox host can reproduce it.

The fix is a vhost per run, which a suite can create for itself through the management API as
`guest`, and it is deliberately left to the consumer rather than provisioned here. A per-workspace
vhost would still be one namespace shared by every run and every xdist worker inside that
workspace, so it would not close the hole; and the project has to choose which vhost it connects
to either way, so a deployment that created one could not make anybody use it.

**Under `DEVBOX_ADMISSION=tokens`, `DEVBOX_MAX_JOBS` is a ceiling, and the machine decides the
rest.** A host that admits on pressure applies the job limit beside its readings. That number is a worst case: the box's RAM divided by the per-workspace cap, which assumes every running gate has
grown to its cap. They do not. MEASURED: three gates held about half their cap each, the pool
read `3/3` and refused a fourth while a third of the tokens sat unused, jobs queued behind it,
and the CPU was mostly idle.

So `devbox-pool` asks the machine as well as the count, every time it grants: is
`DEVBOX_MEMORY_HEADROOM` (12g by default) free, beyond `DEVBOX_MEMORY_RESERVE` (6g by default)
for the OS, docker, the shared Postgres and the broker? It reads `MemAvailable` rather than
`MemFree`, because the kernel's own estimate of what a new workload can have counts the page
cache it would evict, and the two can differ by a factor of five. 12g is a round default, and a
deployment sets it to the peak of its own gates.

Before 3.0.0 the question was "is there room for one more job at its full cap", and a job
younger than `DEVBOX_MEMORY_RAMP_SECONDS` was also charged `DEVBOX_MEMORY_RAMP_ESTIMATE`.
MEASURED with that rule: one host refused a job with three quarters of a cap free beyond the
reserve and the ramp, while its CPU ran at under a third, and two thirds of its tokens could not be
granted. The median lifetime peak of a workspace was between a sixth and three quarters of the
cap. Both ramp keys are gone.

The ramp guarded a real burst. A job admitted a minute ago still holds almost nothing, so
`MemAvailable` cannot see what it is about to take. MEASURED: a host with no swap ran out of
RAM, and the kernel killed test workers in several workspaces and the shared RabbitMQ. That
guard is now swap and a soft limit. `server/install.sh` gives every host `DEVBOX_SWAP_SIZE`
(16g) of swap, and every workspace has `memory.high` below its cap, 90 % of
`DEVBOX_WORKSPACE_MEMORY` unless `DEVBOX_WORKSPACE_MEMORY_HIGH` says otherwise. Past
`memory.high` the kernel throttles that one workspace and pages it out, and kills nothing. The
same burst now slows the gates that grew. `memory.max`, the cap, stays the last resort against
one runaway gate. `docs/pool.md` section 2 holds the details.

It only ever NARROWS. A job must pass both rules, so a host that cannot answer the memory
question behaves exactly as it did before. The first job is always admitted, whatever else
holds memory: refusing it turns a busy devbox into an idle one nobody can use, and that job is
still bounded by its own cgroup. `devbox-pool status` prints the reading beside the counts, so
a reader who meets `2/3` and a queue can see which of the two rules refused:

```
       memory: 41.2G available, 6.0G reserved, a job needs 12.0G headroom, swap 0.8G in use of 16.0G, so the next job fits
```

**A project can forward its own switches to its own gate.** The gate used to run with
`-e DEVBOX_TOKENS -e PYTEST_WORKERS` and nothing else, so `EXTRA_TESTS=1 make verify` set a
variable on the laptop that never arrived: the run looked ordinary and the tier it asked for
stayed off. The only way to use such a switch was to run the gate locally, which is the
fallback this tool exists to remove.

`DEVBOX_FORWARD_ENV` in `.devbox/config.env` is a committed list of NAMES, never values:

```
DEVBOX_FORWARD_ENV="EXTRA_TESTS TEST_SEED"
```

The project says which of its switches make sense on a devbox; the developer's environment says
what they are on this run. A name the developer's environment exports is carried, any other
name is skipped in silence, and a project that forwards nothing pays no round trip. `devbox
verify` prints the names that crossed and never their values.

A `.devbox.env` key is refused by name: `DEVBOX_GATE_PASSWORD`, `RUNPOD_KEY`, `HCLOUD_TOKEN`,
every `DEVBOX_TARGET_<NAME>` and the rest of that file's list. The client reads `.devbox.env`
into shell variables that it never exports. A name was once carried whenever a shell variable
held it, so a committed `DEVBOX_FORWARD_ENV=DEVBOX_GATE_PASSWORD` put the gate password into
the env file of every target's gate.

Names are checked and values are not, and the asymmetry is the point. A name reaches a remote
shell inside an `--env-file` path, so `require_env_name` refuses anything that is not an
environment variable name. A value never becomes an argument on either host: it travels the way
the Postgres DSN does, as piped stdin into a `0600` file the gate reads with `--env-file`. A
value holding a newline is refused rather than escaped, because an env file is one `NAME=value`
per line and a newline forges a second assignment. `devbox-runner reconcile` tracks that file
beside the DSN one, on the same rules.

**A third collector, for the databases a project makes beneath its own.**
`ensure-workspace` creates one database per workspace and grants it `CREATEDB`, because a
suite makes more underneath it, one per test worker. Nothing removed those: `gc` takes a
workspace's own database beside its container, and the per-run ones are neither that database
nor a docker object. MEASURED: thousands of per-run databases accumulated in the shared
cluster, a few each minute while gates ran. The cost is the catalog rather than the disk, and
every gate pays it on each database it creates at startup.

`devbox-runner gc-databases`, on `devbox-database-gc.timer` every six hours, removes them. It
**names no project**: the runner knows that the database it made is the ident, so a database
whose name IS a known ident is kept and one that is strictly longer and begins with it was made
by the project beneath it. No worker suffix is matched.

What makes it safe to run unattended is a live **grant**, not a live container. Workspaces run
with `--restart unless-stopped`, so their containers are up whether or not a gate is inside
them, and a container test would protect everything and collect nothing. A gate holds a pool
grant, so the verb reads those labels and skips those workspaces whole. A live grant it cannot
name stops the entire pass rather than risking the scratch of a gate it could not identify. And
`DROP DATABASE` never uses `WITH FORCE`, so a database still holding a connection refuses to
drop: that refusal is the guard on the window between reading the grants and issuing the drop.

Adding a feature is two files and one name.

1. Write `server/workspace/features/<name>.Dockerfile`, the fragment.
2. Write `server/workspace/features/<name>.probe`, one probe per line, in the
   `DEVBOX_REQUIRES` token format above.
3. Add `<name>` to `DEVBOX_FEATURES` in the deployment config, and deploy again.

`devbox-image-check` reads those probes, so a new feature is checked from the day it lands
rather than the day somebody remembers to add it to a list. That list used to be hardcoded in
three places.

Render the file without building it. This needs no host and no Docker:

```
server/workspace/render.sh server/workspace/features server/workspace/Dockerfile.base \
  postgres-client node python
```

It writes one complete Dockerfile to stdout and exits non-zero naming any feature it has no
fragment for.

## Standing up a host

`./deploy.sh` runs this step for you, and it is also a command of its own for a host whose
image already exists.

```
devbox server install <host>
```

`<host>` is any ssh destination. The command is idempotent and creates:

- the `devbox` docker network
- one shared Postgres container on `pgvector/pgvector:pg16`, which gets a role and a database
  per worktree, which runs with `fsync`, `synchronous_commit` and `full_page_writes` off, and
  which ships the `vector` extension
- `/etc/devbox/pgpassword` at mode 0600, minted on the host and never in the source
- `nft` and `nsenter`, from the `nftables` and `util-linux` packages, which the kernel forward
  of `ensure-workspace` needs. `nftables.service` is never enabled, because its config opens
  with `flush ruleset`
- the token pool state under `/run/devbox-pool`, with `grants/`, `queue/`, `meta/`,
  `history/` and `stopped/`
- the four server executables in `/usr/local/bin`: `devbox-runner`, `devbox-pool`,
  `devbox-image-check` and `devbox-gate`
- `gate-root` at `/usr/local/libexec/devbox/gate-root`, the only program the gate account may
  run through sudo
- the system user `devbox-gate`, whose login shell is `/usr/local/bin/devbox-gate`. Its
  password stays locked until the operator sets one with `chpasswd`. A reinstall keeps the
  password it has
- `/etc/sudoers.d/devbox-gate`, which allows that user exactly `gate-root`. `visudo -cf`
  checks it before it moves into place
- `/etc/ssh/authorized_keys.d/root`, root:root 0644: root's keys outside root's home, the keys
  of `/root/.ssh/authorized_keys` merged into the keys the file already holds. A host with no
  key for root in either file is refused, with nothing changed. **Add a root key here**, not
  only in `/root/.ssh/authorized_keys`, and remove a revoked key from both: a reinstall merges
  and never removes
- `/etc/ssh/sshd_config.d/10-devbox.conf`: password logins off, root by key only, keys read
  from `/etc/ssh/authorized_keys.d/<user>` first, then `.ssh/authorized_keys`, and a
  password login for `devbox-gate` forced through `devbox-gate`, with three tries, no tty, no
  tunnel and every forwarding off (`DisableForwarding yes`). Root keeps the default of six
  tries, because sshd counts each key an agent offers as one. `sshd -t` checks
  it before `ssh` reloads, and a config that fails is put back as it was and the install exits
  1. Before the reload, a transient timer `devbox-sshd-rollback` is armed to put the previous
  file back in 120 seconds. A fresh root login from the laptop after the reload stops it, once
  it proves that its key is in `/etc/ssh/authorized_keys.d/root`. When that login fails, the
  install exits 1 and the host puts the old file back by itself. `devbox-gate` reads no key
  file (`AuthorizedKeysFile none`). A host whose `sshd_config` has no `Include /etc/ssh/sshd_config.d/*.conf` is refused,
  because the file would never be read. The name sorts before cloud-init's
  `50-cloud-init.conf`, because sshd keeps the first value it reads
- `rsync` and `sudo` when absent. The gate's sync needs no host tool: `gate-root` runs the
  rsync receiver inside the workspace container, whose image installs rsync
- the shared library at `/usr/local/lib/devbox/devbox-lib.sh`
- the probe manifest at `/usr/local/lib/devbox/workspace`: `base.probe` and every
  `features/<name>.probe`, which is what `devbox-image-check` reads when it runs on the host.
  The Dockerfile fragments stay behind, because a host does not build the image
- `/etc/devbox/config`, which names the workspace image this host runs, the feature list when
  the deployment records one, the workspace memory cap when it sets one, the pool's
  `DEVBOX_TOTAL_TOKENS` and `DEVBOX_MAX_JOBS` when it sets them, `DEVBOX_MAX_GRANT_SECONDS`
  when it sets one, `DEVBOX_RESCUE_TRIGGER_PCT`, `DEVBOX_RESCUE_TARGET_PCT` and
  `DEVBOX_RESCUE_KEEP_RECENT` when it sets them, and the seven keys of the late-binding queue
  (**The deployment config** above)
- swap of `DEVBOX_SWAP_SIZE`, 16g by default: the host's own swap when it is at least that
  size, else `/swapfile-devbox` at mode 0600, active and in `/etc/fstab`, and
  `vm.swappiness=10` in `/etc/sysctl.d/90-devbox-swap.conf`. A swap file that would take the
  root filesystem to `DEVBOX_RESCUE_TRIGGER_PCT`, or a `swapon` that fails, ends the install
  with `provision: FAILED` and exit 1. `DEVBOX_SWAP_SIZE=0` adds none
- `devbox-watchdog.service` in `/etc/systemd/system`, enabled and restarted, so a new
  `devbox-runner` takes over at once. It runs `devbox-runner watchdog`: a pass every 30 seconds
  writes `/run/devbox/health`, ends a transaction that blocks a gate, stops a gate past
  `DEVBOX_GATE_MAX_SECONDS` or one that does no work, and alerts through `/etc/devbox/alert-url`.
  Every second pass runs `devbox-runner reconcile --reclaim-files --reclaim-idle --kill-orphans
  --restore-limits`, which removes stale run files, returns the grant of a stuck gate that burns
  no CPU, stops orphaned work older than 12 hours, or an orphaned gate older than 30 minutes,
  and writes back each workspace's `memory.high` and, with no grant, its idle CPU limit. **The watchdog**
  below says what it checks. A host that still carries `devbox-reconcile.timer` and
  `devbox-reconcile.service` from an older install gets both disabled, stopped and removed first,
  so two reconciles never run side by side. A watchdog that does not run fails the install:
  every client skips a host with no fresh health line. With no systemd, a restart that systemd
  refuses, or no `/run/devbox/health` line from the last 90 seconds within 45 seconds of the
  restart, the install still deploys the timers and prints its report, then ends with
  `provision: FAILED: <reason>` and exit 1, so `./deploy` sets no gate password there
- `devbox-volume-gc.service` and `devbox-volume-gc.timer`, enabled and started. The timer runs
  `devbox-runner gc-volumes` twice a day, which removes workspace volumes whose container is
  gone and which are past the age floor
- `devbox-rescue-gc.service` and `devbox-rescue-gc.timer`, enabled and started. The timer runs
  `devbox-runner gc-rescue` every 5 minutes, and that pass removes nothing at all until the
  root filesystem is past `DEVBOX_RESCUE_TRIGGER_PCT`. **Rescuing a full disk** below says what
  it evicts then, and what an eviction costs the developer who owns that workspace
- `devbox-vhost-gc.service` and `devbox-vhost-gc.timer`, enabled and started. The timer runs
  `devbox-runner gc-vhosts` every hour. **The shared broker** below says what it removes
- `devbox-broker-check.service` and `devbox-broker-check.timer`, enabled and started. The timer
  runs `devbox-runner broker-check` every 2 minutes, which can restart `devbox-rabbitmq`.
  **The shared broker** below says when

**Installing the server is an explicit operator action and never a side effect of
`devbox verify`.** Clients are pinned per project. A `verify` that silently upgraded a shared
host would let one project's pin decide every other project's server version.

**The shared Postgres runs with its durability off, and that is the single largest thing this
server does for a gate's wall clock.** The WAL is the one resource every worker of every gate
shares. With `fsync` on, each commit waits on a disk flush, so workers queue behind each
other's flush rather than behind each other's CPU, and a bigger box buys nothing. MEASURED: a
database-heavy suite ran about four times slower with the three settings on than with them
off, at the same distribution mode and worker count. A batch of DDL transactions from one
session took about twice as long. The same measurement explains a result that looked absurd
first: a box with three times the cores ran that suite no faster, and its load average stayed
low, because the workers were blocked on the WAL rather than on a core.

They are not an instance value and take no config key, because they follow from what this
server IS rather than from which machine it runs on. It holds only the databases gates create
and gc drops, and never a row anybody would miss. **The trade is that a host which loses power
can leave this cluster corrupt, and Postgres may then refuse to start, which fails every
workspace's gate.** The repair is `docker rm -f devbox-postgres && docker volume rm
devbox-pgdata` and another `devbox server install`, which costs a re-provision and no data.

install never re-creates an existing `devbox-postgres`, so it never changes that container's
image either. When the image differs, install prints a WARNING with the repair:
`docker rm -f devbox-postgres` at a moment no gate uses it, then install again. The
`devbox-pgdata` volume is kept. A host moved from `postgres:16-alpine` then needs
`REINDEX DATABASE` in every non-template database, because alpine sorts text with musl and the
Debian image with glibc, and an index built under one collation is wrong under the other.

`max_connections` is a `postmaster` setting, so install records it and says it is pending
until the container restarts. These three are not: `fsync` and `full_page_writes` are `sighup`
and `synchronous_commit` is `user`, so install reloads them into a running container and no
gate loses a connection.

`/etc/devbox/config` sets `DEVBOX_WORKSPACE_IMAGE`. The server half defaults to
`devbox-workspace-base:latest` and sources that file first, so a host that runs a
differently-named image keeps working without a code change. That same file sets
`DEVBOX_WORKSPACE_MEMORY`, which the server half defaults to 16g, so a host provisioned before
the key existed keeps the cap it always had.

`ensure-workspace` writes two limits into a container it creates, before the first command
runs in it: the idle CPU limit, or the grant's when a live grant names that container, and
`memory.high`. Docker has no flag for `memory.high`, so both go straight into the container's
cgroup v2 files. A limit that cannot be written prints `devbox-runner: no CPU limit for <slug>:
<reason>` or `devbox-runner: no soft memory limit for <slug>: <reason>`, and the workspace runs
without it. `devbox doctor` then reports that limit of the target as `skip`.

### Upgrading a host that is already in service

Run the reading form first. It changes nothing on the host.

```
devbox server install --dry-run <host>
```

The dry run prints the host, the workspace image it resolved, and where that image came
from. Read the image line before you go further. `already set in /etc/devbox/config` means
the host keeps the name it already has. `adopted from ws-container on <host>` means the host
has no `/etc/devbox/config`, so install read the image off a container the host runs.
`fresh host, nothing to adopt` on a host you believe is in service means you are pointed at
the wrong machine.

Only then run the writing form.

```
devbox server install <host>
```

Three of its steps are not reversible.

- The shared library at `/usr/local/lib/devbox/devbox-lib.sh` is overwritten. That file
  carries `DEVBOX_PROTOCOL_VERSION`, so it decides which clients the host still answers. A
  project pinned to the old protocol gets exit 5 until it upgrades its client.
- The four server executables in `/usr/local/bin` are overwritten: `devbox-runner`,
  `devbox-pool`, `devbox-image-check` and `devbox-gate`, and so is
  `/usr/local/libexec/devbox/gate-root`. Nothing keeps the previous copies.
- A host with no `devbox-postgres` container gets one, and `/etc/devbox/pgpassword` is minted
  on the host. The postgres image runs initdb only against an empty volume, so that password
  is set once, and a later re-provision cannot change it. `DEVBOX_ROTATE_PG_PASSWORD=1` is
  the one path that does.

The image is adopted from what the host already runs, so a routine re-provision does not
rename it. install takes the image of an existing `ws-*` container, or a local image whose
repository ends in `workspace-base`. Candidates are compared by image ID, so one image under
two tags stays one candidate. install refuses to run when a host carries two distinct
workspace images, and asks for `--workspace-image <name>` to settle it. Choosing one of the
two would hand one project's image to every other project on that host.

The writing form checks that the image is on the host before it writes anything. A host whose
image is absent gets `provision: FAILED` while its library and its executables are still the
ones it had.

## Reconciling a devbox

**Why this exists.** MEASURED three times in one day: twice on a shared host and once on a
laptop. A test fixture in one project's branch left a transaction open. The backend
sat `idle in transaction` holding a lock, a later `TRUNCATE` in the same suite waited on that
lock, and Postgres broke nothing, because its deadlock detector looks for a CYCLE and a holder
that waits on nothing is in no cycle. The gate blocked with no output.

On a laptop that stops one developer. On a shared devbox it stopped every project. A blocked
gate keeps its pool grant for as long as it blocks, and the pool's reaper tests `kill -0`,
which asks whether a PID is alive and nothing more. A process blocked on a socket read is
alive, so the tokens were never reclaimed, every token went, and every other gate on the box
starved. The pool was written for a job that CRASHES, and a hung holder is not a crash.

`devbox-runner reconcile` runs ON the host, and reports what a client cannot see.

```
devbox-runner reconcile
devbox-runner reconcile --reclaim-files
devbox-runner reconcile --reclaim-idle
devbox-runner reconcile --kill-orphans
devbox-runner reconcile --reclaim
devbox-runner reconcile --reclaim-db
devbox-runner reconcile --restore-limits
```

**The default reports and changes nothing.** Read that as the rule rather than as caution.
Taking a grant back from a gate that is merely SLOW hands its cores to a second job while the
first still runs, which is the over-subscription the pool exists to prevent. Naming a leak
costs an operator a minute. Reclaiming a live grant costs every job on the box.

A pass that found nothing exits 0 and a pass with findings exits non-zero. Under the timer that
ran it until the watchdog, that failure was the signal rather than a log nobody reads.

**The watchdog runs four narrow flags, and never `--reclaim`.** `devbox-watchdog.service` runs
`devbox-runner reconcile --reclaim-files --reclaim-idle --kill-orphans --restore-limits` on every second pass,
about once a minute (see **The watchdog** below). Until then `devbox-reconcile.timer` ran the
first three flags every 15 minutes, and `server/install.sh` now disables, stops and removes that timer and
its service on every host it installs.

The scheduled form first ran with no flag, and that was MEASURED to fail. The unit went red
on most passes, with many findings per pass: lock files for
workspaces long gone, and orphans that were the Redis and RabbitMQ helpers. The one real
finding, a grant held for hours by a hung gate at almost no CPU, was buried in that noise. So:

- `--reclaim-files` removes a stale lock, DSN or env file by check 4's rules. A file it removed
  is not a finding, so a pass whose only problems were stale files exits 0.
- `--reclaim-idle` returns a grant past the cap only when its workspace container used less than
  `DEVBOX_IDLE_CPU_PCT` (5) percent of one core over `DEVBOX_IDLE_SAMPLE_SECONDS` (10). A gate
  that burns no CPU cannot oversubscribe anything. It also returns a grant past the cap whose
  holder's parent is pid 1, whatever its CPU: the ssh session that started that gate is gone, so
  no client will read its result. MEASURED: test processes spun for days at 100% of one core
  in an endless loop, and the CPU test kept every one of their grants as "still working".
  The gate keeps running, the `stuck` finding still turns the unit red, and check 3 then names
  the hung work.
- The cap is `DEVBOX_MAX_GRANT_SECONDS`, or a gate's own `DEVBOX_GATE_MAX_SECONDS` when its
  project set a longer one. That limit counts from `go`, so the time from the grant to `go`,
  the sync and the setup, is added to it. Such a gate is not `stuck` inside its limit, so `--reclaim-idle` and
  `--kill-orphans` leave it to the watchdog's wall-clock and stall rules. A shorter limit never
  makes reconcile act before the host cap.
- `--restore-limits` writes back check 6's limits: `memory.high` on every running workspace
  whose value differs from the host's, which covers a container docker re-created after a
  reboot, and the idle CPU limit on a workspace whose `cpu.max` is above it and that no grant
  names. A pass that could not read every grant, or found a live grant that names no
  workspace, lowers no CPU limit, because that grant may be the one that raised it. A limit it
  wrote back is not a finding. `--reclaim` implies it.
- `--kill-orphans` STOPS work that no grant covers once its oldest process is older than
  `DEVBOX_ORPHAN_KILL_SECONDS` (43200, twelve hours). MEASURED: an orphaned test process ran for
  most of a day at 0% CPU holding gigabytes, after its `devbox-pool run` and its `docker exec` were gone. A
  dying `docker exec` client does not stop what it started inside the container, so nothing
  owned that work. It gets TERM, then KILL after `DEVBOX_KILL_GRACE_SECONDS` (30). Only pids the
  container's own cgroup confirms are signalled, the workspace helpers never are, and a pass
  where a live grant names no workspace stops nothing. The workspace container keeps running.
- An orphaned GATE gets a shorter limit, `DEVBOX_GATE_ORPHAN_KILL_SECONDS` (1800). A gate is
  the process whose argv is exactly the `bash -lc` entry `devbox-verify` starts it with. Once
  that process is older than the limit, it and every process that descends from it are stopped,
  the same way. Nothing else in the workspace is stopped by this rule: the grants are read
  before `docker top`, so a new gate granted in that window may be running beside the stale
  one. The next pass judges the rest. MEASURED: an orphaned parallel test gate ran for hours
  with no grant, at a fraction of one core, holding most of the free memory. `devbox-pool` admits a job by real
  `MemAvailable`, so it admitted no job for hours while most of its tokens were free. The report
  says which limit applied. With `--reclaim-idle`, a hung gate loses its grant at the cap and
  is stopped on the same pass.

This check is the backstop. `devbox-pool run` now stops its own gate first. When the wrapped
command is `docker exec`, the pool adds `-e DEVBOX_POOL_RUN_ID=<pid>.<starttime>` after `exec`, so
every process the gate starts carries that marker. When the run is cut short, the pool sends TERM
to every marked process in that container's cgroup, then KILL after
`DEVBOX_POOL_KILL_GRACE_SECONDS` (10). Four events cut a run short. The pool gets INT, TERM, HUP
or PIPE, and exits 130, 143, 129 or 141. The `docker exec` client ends with status 128 or above.
The pool's parent, the ssh session, goes away, and the pool notices within one poll. A normal
finish stops nothing. Work the marker cannot reach is left to the 30-minute rule above: a process
that clears its environment (`sudo`, `env -i`), a pool killed by SIGKILL or the OOM killer, and
the setup `docker exec`, which does not run through the pool.

The 15-minute timer acted up to 15 minutes after each limit. The watchdog runs reconcile about
once a minute, so the 12-hour orphan rule and the 30-minute orphaned-gate rule now act within a
minute of their limit. A pass that finds something prints its report and its exit status into the
watchdog's journal.

```
journalctl -u devbox-watchdog -n 100
```

Six checks, and every finding names what it belongs to. A grant is named by its PID, the
tokens it holds and the `ws-*` container in that PID's argv. A container is named by its
workspace, a run file by its path, and a backend by its role and the workspace that role
belongs to.

| The check | What removes what it finds |
|---|---|
| 1. a grant held past `DEVBOX_MAX_GRANT_SECONDS`, or past its own longer `DEVBOX_GATE_MAX_SECONDS` | `--reclaim`, or `--reclaim-idle` when its workspace is idle |
| 2. a grant whose PID no longer carries the start time recorded with it, or whose process is gone | `--reclaim` |
| 3. a process inside a `ws-*` container that no grant covers | `--kill-orphans`, once it is older than `DEVBOX_ORPHAN_KILL_SECONDS`, or its gate older than `DEVBOX_GATE_ORPHAN_KILL_SECONDS` |
| 4. a `/run/devbox-dsn-*` or `/run/devbox-locks/*` file (a lane's `.lock`, or the `.create` that `ensure-workspace` creates under) that is stale by every test | `--reclaim` or `--reclaim-files` |
| 5. a backend `idle in transaction` past `DEVBOX_MAX_IDLE_TX_SECONDS` | `--reclaim-db` |
| 6. a running workspace whose `memory.high` differs from the host's, or whose `cpu.max` is above `DEVBOX_IDLE_CPUS` with no grant that names it | `--restore-limits` or `--reclaim` |

The report says which mode it ran in on its first line, prefixes each finding with its kind,
and ends with the count. The kinds are `stuck`, `recycled`, `dead`, `unknown`, `orphan`, `dsn`,
`lock`, `idle-tx` and `limits` for the six checks, plus `docker`, `pool` and `grant` for a check that
could not run or for pool state that is corrupt. A check that could not look never prints what
a check that found nothing prints. The count decides the exit status: 0 findings exits 0, and
anything else exits 1.

**`--reclaim` touches only what is dead or past a cap far above any real gate.** Checks 1 and 2
describe a holder that cannot come back or one that has held its tokens for longer than any
real gate takes. A grant whose age is UNKNOWN is reported and never reclaimed, because it
cannot be told from a gate that started this second.

Check 4 removes a file only when every test agrees it is dead. A DSN file has to be named in
no live process's argv on this host AND older than `DEVBOX_MAX_GRANT_SECONDS`, because a
client writes it seconds before the `docker exec --env-file` that reads it, and a reconcile
firing inside that window would fail a live gate. A lock file has to have no `ws-<slug>`
container, no holder under `flock -n`, and the same age. That is the test `devbox gc` already
applies, rather than a second rule.

A DSN file holds a workspace Postgres password, so reconcile says a password was in the file it
removed, rather than tidying a dead run away in silence. MEASURED on a live host: stale lock
and DSN files had accumulated there, each DSN file a workspace password left by a run that
died before its client could clean up.

**`--reclaim-db` is a separate flag, because it ends somebody's running gate.** Terminating a
backend ends the transaction it held and the session that opened it, and the gate that opened
it fails. One flag that did both would make the destructive case an accident of the safe one.
`--reclaim` alone terminates no backend, `--reclaim-db` alone touches no grant, and the two may
be given together when an operator has read the report and wants both.

**Check 3 is reported under every flag and stopped under one.** Work running with no grant is
over-allocation the pool cannot see, and killing a developer's running process because this
host's bookkeeping disagrees with it is not a call to make lightly: the bookkeeping is the half
already proven wrong when the two disagreed. So only `--kill-orphans` stops it, and only past
twelve hours, which no gate reaches. A gate with no grant is the exception, stopped past 30
minutes, because a gate is the one orphan check 3 can name for certain. The report names the
container, counts the processes and prints up to three of them with their run times. The
container's own furniture is not work and is not counted: the base image's `CMD`, the `sleep`
it waits on, the socat forwarders, the Redis server the runner starts, and a feature tool's
daemon that a gate's command forks and leaves running, matched in `devbox-runner` on the exact
argv it runs under.

**A grant now carries an identity and an age.** `/run/devbox-pool/meta/<pid>` holds one line,
the process start time from field 22 of `/proc/<pid>/stat`, the epoch the grant was taken, and
the slug it was granted under. It is a SIBLING of `grants/` and never a file inside it, because
`pool_held` sums every file under `grants/`, so bookkeeping parked there would be counted as
somebody's tokens and the pool would under-allocate for the rest of its life. The grant file
itself is unchanged, so nothing about the client-server protocol moves.

Lines after the first are read by their first word, never by their position, because which
lines exist depends on the run. `max-seconds <N>` is the wall-clock limit the client sent, which
only `devbox-runner` reads: the watchdog stops a gate past it, and reconcile calls no gate stuck
inside it. `container <ws-name>` names the lane's workspace, `container-id <64 hex>` the
container the CPU limit went to, and `go <epoch>` the moment the client started the gate, which
the watchdog's two gate rules count from. Each is a line of its own and never a fourth field: the
slug may be empty, and `read` folds the two spaces around an empty field into one, so a fourth
field would reach every first-line reader as the slug.

The third field is what `release` reads to know which `history/<slug>` ring to append this
grant's duration to. It is the history slug, lane 1's, whichever lane ran. A grant taken with no `--label` writes it empty, and release silently
records no duration for it: every grant taken before `--label` existed reads this way too, and
printing a word about the common case would be noise.

The start time is what defeats PID reuse. `kill -0 <pid>` answers for whatever process holds
that number now, and a recycled PID would pin its predecessor's tokens forever. A recycled PID
cannot carry the same start time.

**A grant with no metadata file has an age of UNKNOWN, and is never reclaimed on age.** That is
how a grant taken before this shipped reads, and how one whose start time could not be read
reads. Unknown is never 0, because an age of 0 would show a day-old grant as taken this second.

**`devbox-pool status` shows the leak now.** Its first line keeps the exact shape its readers
parse, `held/total jobs/max`. One line about the machine and one line per grant follow it:

```
32/32 3/3
       the line above is RESERVED tokens, from DEVBOX_TOTAL_TOKENS in /etc/devbox/config. Measured now: load average 8.10 7.90 7.20 (1m 5m 15m) on 32 cores
       pid 4211 tokens 20 age 91s
       pid 4380 tokens 6 age 14204s  STALE held past DEVBOX_MAX_GRANT_SECONDS=3600
       pid 3907 tokens 6 age unknown  (no usable /run/devbox-pool/meta/3907, so this grant's age cannot be judged)
```

The detail lines are indented to `devbox doctor`'s continuation column, because doctor prints
this whole output inside one of its own status lines.

**The second line says that the first one is a reservation.** `held/total` counts what jobs
asked for, and nothing in it measures the machine. The line reads `/proc/loadavg`, names the
source the total came from, and prints the core count beside the three averages, so a reader
sees both numbers at once. MEASURED: every token reserved at a load average of
a quarter of the core count, which is a full pool on a quarter-busy box. A `/proc/loadavg` that cannot
be read prints one line saying so, because status is a diagnostic and the grant list is what a
person came for.

`32/32 3/3` alone reads identically for three healthy gates and for one stuck since yesterday.
Seeing the difference used to mean listing `/run/devbox-pool/grants` by hand.

### The watchdog

`devbox-watchdog.service` runs `devbox-runner watchdog` on every deployed host.
`docs/targets.md` says how a client reads its health line. It replaced
`devbox-reconcile.timer`, which left five gaps. A finding only turned a unit red, on most
passes, and nobody was told. A leaked transaction was never ended. A
gate in a busy loop had no wall-clock limit: test processes spun for days. A Docker, Postgres or
disk fault failed every gate one at a time while clients kept sending gates. Every rule acted up
to 15 minutes late.

The service is `Type=notify` with `WatchdogSec=180`, `Restart=always` and `RestartSec=10`. A pass
runs every 30 seconds, and every external call inside it has a 20-second limit. The watchdog
sends `WATCHDOG=1` through `systemd-notify` after each pass, and `READY=1` after its first pass. `systemd-notify` is a child process, so the unit sets
`NotifyAccess=all`. A pass that hangs misses its ping, and systemd restarts the service after 180
seconds.

Each pass does four things, and every second pass also starts reconcile. Reconcile runs as a
background child, at most one at a time, because its waits (`DEVBOX_IDLE_SAMPLE_SECONDS` for each
stuck grant, `DEVBOX_KILL_GRACE_SECONDS` for each orphan) would otherwise delay the health line
past the 90 seconds a client allows. One reconcile that never ends would start no other, so a
reconcile past `DEVBOX_WATCHDOG_RECONCILE_SECONDS` is logged and alerted, and its process tree
gets TERM, then KILL after `DEVBOX_KILL_GRACE_SECONDS`. The next second pass starts a new one.

- **Health.** It checks `docker info`, `pg_isready` in `devbox-postgres`, the last
  `broker-check` result, root filesystem use against `DEVBOX_HEALTH_DISK_MAX_PCT`, `MemAvailable`
  against `DEVBOX_HEALTH_MEM_MIN`, swap in use against `DEVBOX_HEALTH_SWAP_MAX_PCT` of the swap,
  and that `/run/devbox-pool` can be listed, each within 10 seconds. It writes `/run/devbox/health` by rename as one line: `<epoch> ok`, `<epoch> degraded
  <reason>` or `<epoch> down <reason>`, such as `1762941600 degraded disk 96%`. `down` means a
  gate will fail: Docker or Postgres does not answer, or the pool state cannot be read.
  `degraded` means a gate may fail or run slow, such as `degraded swap 63%` on a host that keeps
  paging, whose headroom is too low for its gates, or that the operator drained the host:
  `degraded drained by the operator since <UTC time>: <reason>` (**Draining a host**). The probe reports the line and its age, and a
  client skips a host whose line is `degraded`, `down`, or older than 90 seconds. Disk use
  between `DEVBOX_RESCUE_TRIGGER_PCT` and `DEVBOX_HEALTH_DISK_MAX_PCT` is `ok`: the rescue
  collector frees that disk, and the host still takes gates. The health line once degraded at
  the trigger, and every gate started while a rescue pass ran, up to about 9 minutes per
  crossing, found no healthy host and exited 8.
- **Lock waits.** A backend that waits on a lock for more than `DEVBOX_LOCK_WAIT_KILL_SECONDS`,
  blocked by a backend idle in a transaction for more than the same time in the same database
  (`pg_blocking_pids`), gets that blocker ended with `pg_terminate_backend`. One SQL statement,
  piped to `psql` on stdin, finds and ends it, so a blocker that took its next statement is never
  ended. Both backends must log in as the same workspace role (`ws_<slug>`), so a transaction in
  the `devbox` admin database is never ended. An idle transaction that blocks nothing is still
  `reconcile --reclaim-db`'s, by hand.
- **Wall clock.** A gate past the `DEVBOX_GATE_MAX_SECONDS` its project set is stopped. The
  clock starts at `go`, the `go` line of the grant's meta file. A grant with no `go` line is
  still preparing, the pool's `DEVBOX_HOLD_PREP_SECONDS` bounds that time, and neither this rule
  nor the next judges it.
- **No progress.** A gate whose workspace used under `DEVBOX_IDLE_CPU_PCT` (5) percent of one
  core for `DEVBOX_GATE_STALL_SECONDS`, counted from `go`, is stopped. The CPU is read from the container's cgroup
  once a pass, the source `--reclaim-idle` reads. A reading that fails starts the window again,
  so a gate is never stopped on a reading the watchdog could not make. The journal says
  `cannot read the CPU of <workspace> (pid <pid>), so the stall rule does not judge this gate`
  once per run. On a host with no `cpu.stat` under `/sys/fs/cgroup/system.slice` (the cgroupfs
  driver, or cgroup v1), that line appears for every gate, and the stall rule is off there.

A stop is `devbox-pool stop <pid> <starttime> <reason>`. The pool checks that the pid still
carries that start time, writes the reason to `/run/devbox-pool/stopped/<pid>.<starttime>`, the
run's `DEVBOX_POOL_RUN_ID`, and sends the run TERM. The run then stops its work with the marker kill
above, releases its grant, prints `devbox-pool: the watchdog stopped this gate: <reason>` and
exits 79. `devbox verify` maps that to exit 10 and names the reason. A stopped gate is not a
test result, and an agent must not rerun it unchanged.

The `cancel` verb stops a run by the same path, with `devbox-pool stop --cancel` and the reason
`cancelled from this checkout`. The reason file then holds `cancel` on its second line. That
run prints `devbox-pool: the cancel verb stopped this gate: <reason>`, then the line older
clients read, `devbox-pool: the watchdog stopped this gate: cancelled by a newer gate of this
checkout`, and exits 79. `devbox verify` maps either line to exit 14 and keeps the second one
off the terminal. That line names the watchdog and a newer gate, and a gate's own client also
sends the verb when a SIGTERM stops it.

A run whose reason file is still there
`DEVBOX_POOL_KILL_GRACE_SECONDS` plus two passes later did not stop. The watchdog logs `the stop
of the gate in <workspace> (pid <pid>) did not take effect`, alerts, removes the file and judges
the run again.

**Alerts.** When `/etc/devbox/alert-url` exists, the watchdog POSTs one plain-text line on each
health change (`ok` to `degraded`, `degraded` to `down`, and back) and on each gate it stops.
`curl --config -` reads the URL from stdin, so the URL never reaches an argv. The URL must be
`https`. At most one alert of a kind goes out in 10 minutes. A health change inside the window
is sent once the window is over, as the state the host is in then. Stops inside the window are
counted, and the next alert names the count. An alert that does not send is not recorded, so the
next pass sends it again. The state lives in `/run/devbox/alert-health` and
`/run/devbox/alert-stop`.

| Key, in `/etc/devbox/config` | Default | What it bounds |
|---|---|---|
| `DEVBOX_LOCK_WAIT_KILL_SECONDS` | 300 | the lock wait, and the blocker's idle transaction, before the blocker is ended |
| `DEVBOX_GATE_STALL_SECONDS` | 1200 | how long a gate may use under `DEVBOX_IDLE_CPU_PCT` of one core |
| `DEVBOX_HEALTH_MEM_MIN` | `1g` | the `MemAvailable` under which the host is `degraded` |
| `DEVBOX_HEALTH_SWAP_MAX_PCT` | 50 | the percent of the swap in use over which the host is `degraded` |
| `DEVBOX_HEALTH_DISK_MAX_PCT` | 95 | the root filesystem use at which the host is `degraded`; it must be above `DEVBOX_RESCUE_TRIGGER_PCT`, and 100 degrades a full disk only |
| `DEVBOX_RESCUE_TRIGGER_PCT` | 92 | the root filesystem use at which `gc-rescue` starts; the disk limit above must be higher |
| `DEVBOX_WATCHDOG_INTERVAL_SECONDS` | 30 | the time between passes, at most 60: a client skips a host whose health line is older than 90 seconds, and the time of a pass adds to the interval |
| `DEVBOX_WATCHDOG_RECONCILE_SECONDS` | 300 | how long one background reconcile may run before it gets TERM, then KILL after `DEVBOX_KILL_GRACE_SECONDS` |

A value of the wrong shape stops the service before its first pass, with the key named in the
journal. A `DEVBOX_HEALTH_DISK_MAX_PCT` of the right shape at or below the rescue trigger does
not stop it: the watchdog names both values in the journal on each start and degrades at 100%,
a full disk, until the value is fixed. `server/install.sh` refuses that pair. `DEVBOX_GATE_MAX_SECONDS` is a project key, sent by the client with each gate.

```
systemctl status devbox-watchdog
journalctl -u devbox-watchdog -n 100
cat /run/devbox/health
```

## The shared broker

`devbox-rabbitmq` is the one RabbitMQ every workspace reaches on port 5672. Two timers look
after it.

**`gc-vhosts` removes the vhosts test runs leave behind.** MEASURED: the broker held dozens of
vhosts that test runs had made, and nothing removed one. A project's
own tests make them, so a name maps to no workspace. The collector judges only use. The first
pass that sees a vhost with no connection records the time in `/run/devbox-vhost-idle`, and a
connection on any later pass clears it. After `DEVBOX_VHOST_IDLE_HOURS` (6) with no connection,
the connections are read once more and the vhost is removed. `/` and every name in
`DEVBOX_VHOST_GC_KEEP` are never touched. `--dry-run` prints the plan and changes nothing.

**`broker-check` proves the broker can make a quorum queue.** MEASURED: after an OOM kill, the
restarted broker reported a running node while every quorum `queue.declare` failed with
`cluster_not_formed` for over an hour. Gates failed before a person noticed, and one restart
fixed it.

MEASURED: tests deleted dozens of vhosts in one minute, the dead-letter workers of their queues
crashed together, and their supervisor `rabbit_fifo_dlx_sup` stayed down. Every declare of a
quorum queue with a dead-letter strategy then failed with `cluster_not_formed`, while a plain
quorum queue still declared, so the first form of this check passed through the outage.

So the check asks for `rabbit_fifo_dlx_sup` by name, declares a quorum queue in `/` with the
dead-letter arguments a gate's queue carries (`x-dead-letter-strategy at-least-once`,
`x-overflow reject-publish`), reads it back as running and deletes it. A failed pass turns the
unit red. A dead `rabbit_fifo_dlx_sup` is restarted on the first pass that sees it, with
`supervisor:restart_child(rabbit_sup, rabbit_fifo_dlx_sup)`, which drops no connection. After
`DEVBOX_BROKER_CHECK_FAILURES` (5) failed passes in a row, ten minutes, it restarts
`devbox-rabbitmq`, and never twice within `DEVBOX_BROKER_RESTART_COOLDOWN_SECONDS` (3600). That
restart drops every open connection, so a gate running at that moment fails. The data volume
survives it.

```
journalctl -u devbox-vhost-gc -n 20
journalctl -u devbox-broker-check -n 20
```

## Rescuing a full disk

**Why this exists.** MEASURED: a devbox host's root filesystem reached 100% with 0 bytes
free. Postgres entered a restart loop and every gate on the box died. Nothing was left
to reclaim by the safe means. `docker builder prune -af` freed 0B, `docker image prune -f`
freed 0B, `journalctl --vacuum` freed 0B because the journal is on a tmpfs rather than on the
root disk, and there were 0 dangling workspace volumes. `devbox-volume-gc.timer` had already removed
every volume it was allowed to remove. The mass was LIVE
workspaces, more than half the disk, and no collector on this box may judge those: a slug is a one-way hash of
a laptop path, so the host cannot say whose checkout a volume holds, nor whether anybody still
wants it.

`devbox-runner gc-rescue` runs ON the host, and it is the only collector here that removes a
workspace somebody still wants. `devbox gc` removes a workspace whose worktree is gone, on a
keep-list only a laptop can compute, and `devbox-runner gc-volumes` removes a volume whose
container is already gone. Neither can reach those live workspaces.

```
devbox-runner gc-rescue --dry-run
devbox-runner gc-rescue
```

**It evicts LIVE workspaces, and the cost is one re-sync.** A workspace volume is a cache
rather than data. Re-creating one costs one sync, so an eviction loses nothing: the next
`devbox verify` in that checkout syncs it back. That is what makes least-recently-used
eviction defensible here, and it is exactly what is not true of `devbox-pgdata`. The verb
removes the container and the volume, and it leaves the workspace's Postgres role and the
databases that role owns alone.

**An eviction is not free, and this is the number to read before you lower the trigger.**
MEASURED: workspaces that had to re-sync after a collection took about twice as long for their
next gate as for an ordinary one. Every eviction buys disk by spending
one developer's next gate. So this is a last resort with a target it stops at, rather than a
routine cleaner. It removes nothing below `DEVBOX_RESCUE_TRIGGER_PCT`, and it stops on the
first removal that brings usage to `DEVBOX_RESCUE_TARGET_PCT`. A pass that freed one gigabyte
more than it needed spent somebody's afternoon buying it.

**The trigger is 92 and not 99.** On a 500 GB disk, for example, 99% leaves 5 GB. One
`npm install` in one workspace can consume that between two ticks of a 5 minute timer, which
makes a 99% trigger a check that arrives after the failure it watches for. Postgres dies first
in any case: at 100% with 0 bytes free it entered the restart loop above and took every gate
with it, and no gate reported a disk problem, because each one failed on whatever write it
happened to be making. On that disk 92% leaves about 40 GB of headroom, which is several ticks
of consumption, and it gives a pass room to free the roughly 60 GB that reaching an 80% target
costs.

Three tiers, applied in this order, and the pass stops as soon as usage reaches the target.

| Tier | What it removes | What that costs |
|---|---|---|
| T0 | the docker build cache, dangling images, and anonymous volumes with no container | nothing. Docker rebuilds all of it |
| T1 | orphaned `ws-*-home` and `ws-*-docker` volumes, ignoring the age floor `gc-volumes` keeps | nothing. That floor is a courtesy to somebody who might want an orphan back, and a dead box outranks the courtesy |
| T2 | least-recently-used eviction of LIVE `ws-*-home` volumes whose lock is free, each with its `ws-*-docker` volume | one re-sync each, which is the doubled gate above |

MEASURED: every T0 step freed 0B on the first box it ran on. They still run
first, and they still run on every pass, because a tier that is usually empty is the right
thing to try before a tier that is never free.

Five rails bound what a pass may do.

**The allowlist is a construction rather than an exclusion list.** A name reaches the plan only
by matching `ws-<slug>-home` or `ws-<slug>-docker` anchored, or the 64 hex digits docker gives a
volume nobody named. `devbox-pgdata`, which holds the live Postgres data in this same namespace,
and any volume a project created beside it match neither pattern, so none is reachable from
this verb at all. An exclusion list would leave each one forgotten edit away from removal, on the one verb that
runs unattended on a box that is already failing.

**A workspace whose lock is held is skipped, and named.** The pass takes `flock -w 0` on
`/run/devbox-locks/<slug>.lock`, which is the lane lock `devbox verify` holds for its whole run
and the same lock `devbox gc` takes, and on `<slug>.create`, which `ensure-workspace` holds
while it creates that workspace. It never waits, so a gate that is mid-run keeps its workspace,
and the summary counts it as skipped. Each lane is a workspace with its own slug, so the least
recently used lane of a worktree goes first.

**It fails closed.** A `df` or a `docker` that will not answer, or that answers something
unparseable, ends the pass with a message on stderr and nothing removed. That covers a `df`
that stops answering part way through: the pass stops there rather than removing against a
number it cannot read. A collector that guesses under disk pressure is worse than one that
stops.

**It stops at the target.** Usage is re-read before every removal, so a pass stops on the first
removal that reaches `DEVBOX_RESCUE_TARGET_PCT` and never makes the one after it.

**It stops on its time budget, and the next pass continues.** A pass starts no removal after
`DEVBOX_RESCUE_BUDGET_SECONDS` (600 by default). It then prints `stopped on the 600s budget`,
exits 0 and leaves `/run/devbox-rescue-continue`. The next pass sees that file and collects to
the target even under the trigger. MEASURED: one eviction took from seconds to minutes on a
loaded disk. Passes were killed by the old 10-minute unit timeout part way through, and each one
left usage between the target and the trigger, where the next pass did nothing. The unit timeout
is now 15 minutes, which leaves room for the slowest eviction after the 600-second budget.

**The `DEVBOX_RESCUE_KEEP_RECENT` most recently used workspaces are never evicted**, whatever
the pressure. They are the workspaces somebody is most likely to run next, so they are the
evictions that would cost the most today.

**How it decides what is least recently used, and where that is approximate.** The volume ROOT
mtime is useless for this. MEASURED: it read a date weeks old on workspaces that had run
gates that same morning, because that root is the home directory and a sync creates the project
directory inside it once. atime is no better, because the filesystem is mounted relatime. The
verb reads two signals instead and takes the newer of the two. The first is the newer mtime of
`/run/devbox-locks/<slug>.create`, which `ensure-workspace` truncates before every run, and
`<slug>.lock`, which the `lock` verb truncates each time it tries that lane, so it is exactly
when a run last started there or last waited for that lane. It is gone after a reboot, because `/run` is a tmpfs.
The second is the newest mtime in the top two directory levels of the volume. That one survives
a reboot and it is APPROXIMATE: `rsync -a` copies the laptop's own directory mtimes onto the
target, so at the checkout's level it reads when the developer last wrote those files rather
than when the sync ran. What it does catch is what a gate writes on the host, which is the
caches beside and inside the checkout. A workspace whose last use cannot be read at all is kept
and named, because a signal this host could not read is never a reason for somebody to lose a
workspace.

**Reading a pass.** The timer's journal is the whole record.

```
systemctl list-timers devbox-rescue-gc.timer
journalctl -u devbox-rescue-gc -n 50
```

Every pass prints a line, the pass below the trigger included, so "the pass ran and the disk
was fine" is tellable from "the pass never ran". A pass that acted ends with two lines in this
shape:

```
gc-rescue: freed 65G, usage 93% -> 80%, evicted 9, skipped 2 held by a gate, 0 failed
gc-rescue: reclaimed 5 volumes with no container, 0 re-created while the pass ran
```

`evicted` counts LIVE workspaces only, because that is the number that cost somebody a
doubled gate. The unit goes red for a failure and never for doing its job: `gc-rescue` exits
non-zero when it could not read the disk, when it could not reach docker, when a removal
failed, or when it ran every tier and is still over the target. A pass that evicted 9
workspaces and reached the target exits 0, because a red unit over a success teaches an
operator to read past the red.

Read the plan with `--dry-run` before you change either percentage. It prints every removal it
would make, and it says in its own summary that the real pass re-reads `df` before each of
those lines and acts on a PREFIX of the plan, because a dry run frees nothing and so never
stops early.

**It buys time, and it does not fix the inflow.** The inflow is worktree growth: a worktree
that runs a gate leaves a few GB. A box whose worktree count keeps rising reaches the trigger again, and each
pass after the first spends more developers' gates on the same disk. The durable answers are
outside this collector: fewer live worktrees, `devbox gc` run when worktrees are deleted, and a
disk sized for the worktrees a team really keeps.

## The version handshake

`docs/architecture.md` holds the design of the handshake and its fingerprint.

`lib/devbox-lib.sh` carries `DEVBOX_PROTOCOL_VERSION`. Client and server each read it from
their OWN copy of the library. `devbox-runner version` prints ONE line with two fields, the
protocol integer and a sha256 of the library the server loaded:

```
3 3f0c1d0a9b7e...
```

The `probe` verb answers with the same two fields as the first two words of its line, so
`devbox verify` asks every deployed target for them in the one call it already makes.

**Only the protocol integer refuses.** The protocol is the release major: release `4.x.y`
speaks protocol 4, and `tests/test-version-agreement.sh` holds the two equal. A client and a
host of one major work together whatever their minor and patch, so a server update within
one major needs no consumer to move its pin. A different integer exits 5, and the message
names both. The fingerprint is a report: `devbox doctor` prints whether the
two libraries are the same file, and names both digests cut to 12 characters when they are
not.

Three more cases exit 5: the server answered nothing, the server answered something that is
not a version at all, and this client's own library carries no `DEVBOX_PROTOCOL_VERSION`. The
first two ask for `devbox server install <host>`. The last asks for the client on this machine
to be reinstalled, because no server install repairs a stale laptop.

**One function decides every case.** `devbox_handshake_verdict` in the shared library takes
the server's answer and the path of the library to compare it against, and `devbox verify`,
`devbox doctor`, `devbox gc` and `devbox status` all call it. Each client used to carry its own
parse of that answer. The answer gained its second field in protocol 2, gc's copy was never
updated, and it read a correct `<integer> <sha256>` as a server that reported no protocol
version, so every `devbox gc` against a current server exited 5 with a wrong diagnosis.

**What moves the protocol.** A change that makes the two halves disagree: an output of the
library that the other half computes or reads, such as `devbox_slug`, `devbox_pg_ident` or a
line format; the words or the answer of a gate verb in `devbox-gate`, `gate-root`,
`devbox-runner` or `devbox-pool`; or a removed verb. A comment, a new function or a new verb
keeps it. A new verb reaches a client in a minor release, after its hosts are deployed,
because an older host of the same major refuses a verb it does not know.

The failure a missed bump causes is concrete. `devbox_slug` decides workspace identity, and
`devbox_pg_ident` truncates it to fit Postgres's 63-byte identifier limit, keeping the last
seven characters because that is the only part telling two worktrees apart. A client and a
server that disagree about that algorithm put two checkouts on one Postgres role while their
container names stay distinct. Nothing looks wrong until one worktree's tests drop the other
worktree's tables. `tests/test-devbox-lib.sh` pins both outputs for the current protocol, so a
change to either fails until the protocol and the major move with it.

It is `4` today: release 2.0.0 renumbered protocol 8 to 2 so that the protocol equals the
release major, and release 3.0.0 moved it to 3. Since 3, a run waits in the queue of every
eligible target, a worktree holds up to four lanes per target, and the slug of a lane above 1
hashes its lane. Release 4.0.0 moved it to 4 with no change to what either half computes:
the client refuses `DEVBOX_VERIFY`, `select=related`, `DEVBOX_NEEDS_POSTGRES` and
`DEVBOX_DB_URL_VAR`, so every consumer changes its files to move its pin. A client refuses a host on
another protocol, so a major release deploys every target (`./deploy --all --yes`) and moves
every consumer's pin together. It is not the release version. That is `VERSION` at the
repository root.

## Exit codes

`devbox verify` returns the project gate's own code: the code of the first failed step in plan
order, or 0 when every step passed or carried. The table also lists the codes devbox reports
itself. Nine of them name a failure it found before the gate ran. 7 names a gate that started
and was killed, 10 a gate that started and the watchdog stopped, and 14 a gate that a newer
gate of its checkout cancelled.

| Code | Meaning |
|---|---|
| 0 | The gate passed. Every step passed or carried. |
| non-zero | The gate failed. Passed through from the first failed step, in plan order. |
| 3 | No target answered and nothing else could take the gate, the gate password was refused by every target, or the host key of every target is not its pin (`DEVBOX_TARGET_<NAME>_HOSTKEY`). Also a service of `DEVBOX_SERVICES` that did not answer in 60 s before the first step, `devbox verify: service <name> did not answer in 60 s`. The message names which. |
| 4 | No lane of this worktree was free on any eligible target within `DEVBOX_LOCK_WAIT`. Other runs of this worktree hold all `DEVBOX_LANES` of them. |
| 5 | The handshake refused, on every deployed target. The protocol integers differ (another release major), or one of the three cases beside that table: no answer, an answer that is not a version, or a client library with no version. |
| 6 | The workspace image of every deployed target, or the RunPod pod, does not satisfy this project's `DEVBOX_REQUIRES`. |
| 7 | The workspace's memory limit killed the gate. The gate was stopped, not failed. |
| 8 | No target can take this gate, also after the wait for an unhealthy target to clear, or the ceiling ran out with no grant. The gate did not run, here or there. One line per target says why. |
| 9 | A file a `.gitattributes` routes through Git LFS is a pointer, not its content, so the sync would ship the pointer. Nothing reached the host. Run `git lfs pull`. |
| 10 | The watchdog on the target stopped this gate: it ran past `DEVBOX_GATE_MAX_SECONDS`, or its workspace used under 5% of one core for `DEVBOX_GATE_STALL_SECONDS`. The message names the reason. This is not a test result. Do not rerun the gate unchanged. `devbox-pool` exits 79 with the reason on stderr, and the client maps that pair to 10. |
| 11 | The pool on the target lost this gate's queue ticket and could not write it again, so the gate did not run. This is not a test result. The pool's state directory on the host is gone or not writable: run `devbox doctor`. `devbox-pool` exits 78 with a `lost its queue ticket` line on stderr, and the client maps that pair to 11. A ticket the pool CAN write again comes back with its place in line, and the gate waits on (`docs/pool.md` section 3.5). |
| 12 | The pool on the granted target released the grant because the gate did not start within `DEVBOX_HOLD_PREP_SECONDS`, on two tries. The sync and the setup run under the grant, and took longer. The first release does not exit: the run queues once more, and the sync and the setup it finished make that target warm for the second try. The gate did not run. This is not a test result. The lane is warm after the second try too. `devbox-pool` exits 80 with a `released the grant: no go within` line on stderr, and the client maps that pair to 12. |
| 13 | Only with `DEVBOX_STRICT_TREE=1`: every step passed, and the synced files changed while the gate ran. The last line is `devbox: incomplete (run <run-id> does not carry: files changed while it ran)`. This is not a test result. Run the gate again on the files as they are now. |
| 14 | A newer `devbox verify` of this checkout, or `devbox cancel`, cancelled this gate. This is not a test result. When the `cancel` verb stopped the gate on its target, `devbox-pool` exits 79 with `devbox-pool: the cancel verb stopped this gate: <reason>` on stderr, or, from a host that predates that line, `devbox-pool: the watchdog stopped this gate: cancelled by a newer gate of this checkout`, and the client maps either pair to 14. |
| 75 | The pool on the host gave up waiting for tokens and ran nothing. Passed through from `devbox-pool`. |

3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 and 75 are devbox's own: 75 from the pool on the host, the
rest from this client. A steps file that breaks a rule of `dir=`, `shards=`, `requires=`, `memory=` or `cgroup=`, a
`--shard` that is not `<i>/<n>` with one `--step` of a runner step (or `1/1` of any step), a refused `DEVBOX_SERVICES`,
`DEVBOX_SERVICE_ENV`, `DEVBOX_WORKER_MEMORY` or `DEVBOX_STEP_MEMORY`, a `--setup` or `--no-setup` without `--local`, and a `--local` gate that declares services on a
machine with no docker each exit 2 before any target is asked. Every other non-zero code belongs to the project's gate. A gate that exits 79
of its own prints no watchdog line, so its 79 passes through as the gate's code, and a gate's
own 78 with no ticket line and its own 80 with no prep line do the same.

A SIGTERM from anything but a newer gate of the same checkout stops `devbox verify` with 143,
as a shell gives, and the line `devbox verify: stopped by SIGTERM`. A SIGINT on a gate that runs
on this machine gives 130. Neither claims a newer gate, and strict mode passes both through.

13 is off by default. `DEVBOX_STRICT_TREE` is 0 when the environment does not set it, and
such a gate then exits 0. Only the environment of `devbox verify` sets it: `.devbox.env` and
`.devbox/config.env` do not. With `DEVBOX_STRICT_TREE=1`, a gate on
a target, a rented pod and `--local` each exit 13, after the stderr line
`devbox verify: DEVBOX_STRICT_TREE=1, so this gate exits 13: every step passed, and the files
are not the ones the gate ran on`. The record and the last line stay the same. A gate with a
failed step keeps that step's code, and a gate whose files did not change exits 0. A file list
that devbox cannot hash again after the gate counts as a change. `DEVBOX_STRICT=1` does not
move the 13, because the gate ran to its end.

6 is the one whose fix is in another repository. The gate never started, so the code cannot be
read as a gate result, and the message names the project, the requirement, the image and the
deployment step that adds the feature.

7 is the one that reports a run the gate never finished. A workspace container carries a memory
cap, and the kernel kills a process inside it rather than letting the container pass that cap.
The kill lands mid-run, so a test framework dies before it writes its summary and the gate's
own exit code carries no cause. The host counts those kills per container, and
`devbox-runner oom-count <slug>` prints that counter. `devbox verify` reads it before the gate
and again after a non-zero status, and it exits 7 only when the count grew. A counter it cannot
read leaves the gate's own status alone and says so, because an unreadable counter must never
turn a failing test into a reported kill. Troubleshooting below names the two levers.

8 covers two situations with different fixes, the way 5 already covers several. One is no
target that can take the gate: each one is unhealthy, unreachable or refused for good, and
nothing is rented. A run with an unhealthy target waits for one to clear first, up to
`DEVBOX_MAX_QUEUE_WAIT` or an hour with none, and exits 8 only when none did. The same happens
when the ceiling runs out, counted from the first join, with no grant on any target. Raise `DEVBOX_MAX_QUEUE_WAIT` in `.devbox.env`, set `DEVBOX_RENT=runpod` to rent a
target, or set `DEVBOX_QUEUE_FULL_ACTION=local` to run the gate here instead, when this
machine can. The other is the `never` verdict on every target: each pool holds fewer tokens in
total than this project's `DEVBOX_MIN_TOKENS` asks for, 2 when the config sets none, and no
wait closes that gap. The fix is to lower `DEVBOX_MIN_TOKENS` in `.devbox/config.env`, or raise `DEVBOX_TOTAL_TOKENS` in the
deployment config of each target and run `./deploy` again. `never` exits 8 whatever
`DEVBOX_QUEUE_FULL_ACTION` says, because routing a permanent misconfiguration to the fallback
would send every future run to a laptop and leave the devbox unused with nobody told why.

75 is the same wait seen from the other end, and the two are worth telling apart. 8 is this
client deciding not to wait: it asked for a ceiling with `DEVBOX_MAX_QUEUE_WAIT`, and that
ceiling ran out. 75 is `devbox-pool` on the host giving up, on that ceiling or on its own
`DEVBOX_POOL_DEADLINE`, and reaching the developer unchanged. With `DEVBOX_MAX_QUEUE_WAIT`
set, `devbox verify` turns the pool's 75 into an 8 or into the fallback, so a 75 arrives only
on the default path, where no ceiling was asked for and there is none to name. A run that ends
in 75 waited out `DEVBOX_POOL_DEADLINE` on the host, an hour by default, and ran nothing. Set
`DEVBOX_MAX_QUEUE_WAIT` in `.devbox.env` to be told sooner than that, and
`DEVBOX_QUEUE_FULL_ACTION=local` to run the gate here instead when this machine can.
`docs/TODO.md` records the residual 8 and 75 share, that a project's own gate can return
either number like any other.

### `devbox status`

`devbox status` runs no gate, so it has codes of its own, and strict mode does not apply to
it.

| Code | Meaning |
|---|---|
| 0 | Every target answered. In watch mode: you pressed `q` or Ctrl-C. |
| 1 | A provider API call failed: the RunPod or Hetzner API refused the key or gave no answer. |
| 2 | A usage or configuration error: an unknown option, `--interval` without `--watch`, an `--interval` below 2, `--watch` without a terminal or on a terminal that cannot move its cursor (`TERM=dumb`), a `--target` the file does not list, or no target to show. Nothing was contacted. |
| 3 | At least one target did not answer, refused the gate password, showed a host key off its pin, or sent an incomplete answer. |
| 5 | At least one target runs another protocol (another release major) than this client, or it refused the `status` verb. Deploy the target, or move the consumer's pin to its major. |

With several failures, the code is the first non-zero one in target order, then the
providers, as `devbox gc` does. Every failure is also a line in the view, so the code is
never the only record of it.

### `devbox-runner drain wait` and `./deploy restart`

The operator's commands on a host have codes of their own. No client runs them.

| Command | 0 | 1 | 2 | 3 | 4 | 5 | 75 |
|---|---|---|---|---|---|---|---|
| `devbox-runner drain wait [<seconds>]` | no gate runs on the host | the drain was lifted while it waited, or the pool gave no answer 12 times in a row | a usage error, or a host that is not drained | | | | a gate still runs after the seconds; the host stays drained |
| `./deploy restart <target> --yes` | restarted and back in service, or kept drained when it was drained before | a step failed on the host, or the health line does not read `ok` after the undrain | a refusal | the host did not answer ssh, before the restart or after the reboot | `--yes` is missing, and nothing changed | the host did not go idle within `--timeout`, and it stays drained | |

### `devbox result`, `devbox probe`, `devbox ci` and `devbox setup`

These read the records, the steps file or the config and run no gate of their own, so strict
mode does not apply to them.

| Command | 0 | 1 | 2 |
|---|---|---|---|
| `devbox result` | printed | no record, or no saved log of that step | a usage error, or a directory outside a git checkout |
| `devbox probe <rev>` | every file ran, whatever its outcome, or no step failed | no record, or a file could not run | a usage error, a revision that names no commit, or a directory outside a git checkout |
| `devbox probe --record <files...>` | every file passed | a file failed, and the last stdout line is `verify: failures {json}` | it could not run: a usage error, no file, a file the record does not name as failed, no record, a lock that another probe holds, or a run that ended before a file |
| `devbox ci matrix` | printed | | a usage error, a directory outside a git checkout, or a steps file that is missing, broken or names no step |
| `devbox ci cache` | printed | a file of the setup key could not be read | a usage error, a directory outside a git checkout, or a config that devbox refuses |
| `devbox setup` | the setup passed or was skipped | devbox could not build the setup | a usage error, a directory outside a git checkout, or a config that devbox refuses |

`devbox setup` exits with the setup's own status when the setup fails, so a setup's own 1 or 2
reads as one of these. The setup's output comes before it, and devbox adds no line of its own.

### Strict mode: `DEVBOX_STRICT=1`

A caller that reads the exit code as "the remote gate ran" sets `DEVBOX_STRICT=1` in the
environment of `devbox verify`. A test harness that must know the remote gate ran sets it on
every call. Only the
environment turns it on: `.devbox.env` cannot, because the caller that needs it is not the
developer who owns that file. Without it, every code above stays as it is.

With `DEVBOX_STRICT=1`, `devbox verify` changes three things:

1. **It never runs the gate on this machine as a fallback.** A missing `.devbox.env`, a
   `.devbox.env` that sets neither `DEVBOX_TARGETS` nor `DEVBOX_RENT`, and rule 5 of the target
   choice (`DEVBOX_QUEUE_FULL_ACTION=local` when no target can take the gate) each exit 64 and
   print the reason. Nothing runs. A fallback that the queue checks refuse (`DEVBOX_REQUIRES`
   unmet here, or `postgres` in `DEVBOX_SERVICES`) keeps waiting on the target, as it does without
   strict mode. `devbox verify --local` is a person's choice, not a fallback, and runs the local
   gate with its own exit code.
2. **The environment wins over `.devbox.env`.** Each `DEVBOX_*` key of `.devbox.env` that the
   environment sets, `DEVBOX_TARGET_<NAME>` and `DEVBOX_GATE_PASSWORD` included, replaces the
   file's line. The loader checks the result as it checks the file. A target list from the
   environment replaces the file's list, and the file's address for a target that list does
   not name is then unused. A key that only the file sets still comes from the file.
   `RUNPOD_KEY` and `HCLOUD_TOKEN` come only from the file, in both modes.
3. **devbox's own codes move to 64 to 79**, and the gate's code is never replaced while the gate
   runs to its end.

| Strict code | Code without strict | Name |
|---|---|---|
| 64 | (a local run) | `local-fallback` |
| 65 | 1 | `internal` |
| 66 | 2 | `config` |
| 67 | 3 | `unreachable`: no target answered |
| 68 | 4 | `locked` |
| 69 | 5 | `handshake` |
| 70 | 6 | `requires` |
| 71 | 7 | `oom` |
| 72 | 8 | `no-target`: no target can take this gate |
| 73 | 9 | `lfs` |
| 74 | 75 | `pool-deadline` |
| 75 | 3 | `auth`: every target refused the gate password, or showed a host key that is not its pin |
| 76 | 10 | `watchdog`: the watchdog on the target stopped the gate |
| 77 | 11 | `pool-ticket`: the pool lost the gate's queue ticket and could not restore it |
| 78 | 12 | `prep-limit`: the pool released the grant because the gate did not start within `DEVBOX_HOLD_PREP_SECONDS` |
| 79 | 14 | `cancelled`: a newer `devbox verify` of this checkout, or `devbox cancel`, cancelled the gate |

Without strict mode, 3 covers two causes with different repairs. A target that does not
answer is a wait, so a driver may try again. A refused gate password or a host key that is not
its pin is a repair for a person, and the same call fails until somebody makes it. Strict mode therefore
gives the second cause its own code, 75.

The table maps only a code that devbox chose itself. A step before the gate that stops under
`set -e`, such as the sync, an ssh call or the project's `DEVBOX_SETUP`, exits 65 with no
`::devbox-infra::` line, whatever its own code. rsync exits 1 to 6 for its own reasons, and a
setup command can exit 7, so reading those codes through the table would name the wrong
event. Without strict mode such a step still exits with its own code.

An oom, queue, watchdog, pool-ticket, prep-limit, cancelled or pool-deadline event also prints
one stderr line, `::devbox-infra::<name>`. The line comes with 71, 74, 76, 77, 78 and 79, with 72
when the queue is the cause, and alone when the gate ran to its end:

- `::devbox-infra::oom`: the workspace's OOM counter grew while the gate ran. Strict mode reads
  the counter after a green gate too. A gate status below 128 means the gate ran to its end, so
  the code stays the gate's. A status of 128 or more means the gate process was killed, and
  devbox exits 71.
- `::devbox-infra::queue`: the queue kept the gate from a target. Every target was over the
  ceiling of `DEVBOX_MAX_QUEUE_WAIT`, or every pool can never grant `DEVBOX_MIN_TOKENS`, or the
  ceiling ran out with no grant. With `DEVBOX_QUEUE_FULL_ACTION=fail` devbox exits 72. When
  the fallback was refused and the second wait ran the gate, the code stays the gate's. A 72
  with a target that is down, degraded or unreachable among the reasons carries no queue
  line, and the per-target lines on stderr name each reason.
- `::devbox-infra::watchdog`: the watchdog on the target stopped the gate, past
  `DEVBOX_GATE_MAX_SECONDS` or with no CPU used for `DEVBOX_GATE_STALL_SECONDS`. devbox exits
  76. The gate did not run to its end, so its result is not in the output either.
- `::devbox-infra::pool-ticket`: the pool on the target lost the gate's queue ticket and could
  not write it again. devbox exits 77. The gate never ran.
- `::devbox-infra::prep-limit`: the pool on the granted target released the grant because the
  gate did not start within `DEVBOX_HOLD_PREP_SECONDS`, on the run's second try. devbox exits
  78. The gate never ran. A first release queues the run once more and prints no such line.
- `::devbox-infra::cancelled`: a newer `devbox verify` of this checkout, or `devbox cancel`,
  cancelled the gate. devbox exits 79. A gate that a SIGTERM from anything else stopped exits
  143 with no such line.
- `::devbox-infra::pool-deadline`: `devbox-pool` gave up and ran nothing. devbox exits 74. In
  strict mode every 75 left after the ceiling handling is read as the pool's, so a gate that
  exits exactly 75 also gives 74. A strict caller takes the gate's result from the gate's own
  output, so that collision costs a warning and never a wrong result.

On the RunPod target, a reports download that fails after a green gate exits 1 without strict
mode. With strict mode the code stays the gate's 0, and the message stays on stderr.

`devbox verify` also refuses before it starts the gate, and it uses 1 and 2 for that. It
exits 2 on a `.devbox.env` that does not parse or holds a removed key, on a `--target` that
names no target of that file, on a `DEVBOX_GATE_MAX_SECONDS` outside 1 to 14400, and on a
`DEVBOX_PROJECT` that holds a character outside `A-Za-z0-9._+-`, that is all dots, or that
starts with a dash. `.devbox/config.env` is committed, so any contributor edits that
value, and the raw value becomes an `rsync --delete` destination and several `docker exec`
paths on the shared host. verify exits 1 when it finds no `devbox-lib.sh`, and when
`ensure-workspace` returns something that is not a DSN. The project's gate never starts on
either path, so neither code can be read as a gate result.

A rented Hetzner target uses 1 to 4 for its own failures before the gate: 1 an API call
failed, 2 a setting or the project is wrong (no snapshot, no token), 3 the server did not
become ready in 10 minutes, 4 another run of this worktree held the creation for 15 minutes.
Strict mode maps them as it maps every other code, to 65, 66, 67 and 68.

No other subcommand runs a project gate, so every code it returns is its own.

| Code | Meaning |
|---|---|
| 1 | The command ran and reports a fault. `doctor` failed a check, `compare` printed `DIVERGENT`, `ssh-install` found an opening marker with no closing one, or `server install` could not verify the workspace image. |
| 2 | The command refused. An unknown subcommand, a missing option value, an empty `gc` keep-list, a `gc` root that is not a checkout, a `.devbox.env` that does not parse or holds a removed key, `DEVBOX_GC_HOST` in the environment, a checkout that carries only the older `.devbox/profile.sh`, or a host that carries two workspace images. |
| 3 | `gc` stopped before it deleted anything on a target. The target answered that the keep-list would remove at least one workspace, and the command carried no `--yes`. Or a target was not collected: it did not answer, refused the gate password, or showed a host key that is not its pin. |
| 5 | `gc` found a protocol mismatch on a target, and did not collect it. It runs the same handshake `verify` runs. |

## Troubleshooting

Run `devbox doctor` first. It checks each prerequisite in order and names the one that fails,
including whether an ssh failure was DNS, the network, or a refused gate password. It also
checks that OpenSSH is 8.4 or later, and prints each target's host key pin, the fingerprint
recorded for it, and whether the two match. A client needs no `~/.ssh/config` entry, so doctor
prints none.

Read the skip lines next. `devbox verify` prints one for each target it passes over, and the
reason names the repair:

| The line says | What to do |
|---|---|
| `unreachable (...)` | The target did not answer in time. Off the LAN, a LAN-only target is always this. The client remembers it for 60 seconds. |
| `skipped: the gate password was refused` | The operator rotated the password, or `.devbox.env` holds a typo. Ask the operator for the current value. |
| `skipped: the host key of <name> is ..., and ... pins ...` | The host was reinstalled, or something answers in its place. Nothing was sent. Ask the operator. After a reinstall, `./deploy` prints the new `DEVBOX_TARGET_<NAME>_HOSTKEY` line: copy it. Do not change the pin on the strength of this message alone. |
| `skipped: the host key recorded for <name> in ... is ...` | The entry in `~/.config/devbox/known_hosts` is not the pin, usually because the pin changed after a reinstall. Remove it with the `ssh-keygen -R` command the message names; the next run records the pinned key. |
| `skipped: it has no health record, so its watchdog is not running` | The host runs no watchdog, or it is not installed yet. The operator reads `systemctl status devbox-watchdog` there. A health record older than 90 seconds gives the same repair. |
| `skipped: degraded (...)` or `skipped: down (...)` | The watchdog found a fault: disk, memory, the broker, Docker, Postgres or the pool. The reason in the brackets names it. When no target is eligible, the run waits for such a target to clear before it exits 8. |
| `skipped: busy, about <N>s of queuing, over the DEVBOX_MAX_QUEUE_WAIT of <M>s` | Other gates hold the pool for longer than your ceiling. A busy target under the ceiling is never skipped: the run joins its queue too, and takes the first grant. |
| `<name> left this run: no lane of <slug> was free` | Every lane of this worktree on that target is held by another run of it. The run waits on its other targets. Raise `DEVBOX_LANES` in `.devbox/config.env` to run more of them at once. |
| `skipped:` and a handshake message | The host runs another protocol, which is another release major. The operator deploys it with `./deploy <target> --yes` in the deployment directory, or the consumer moves its pin to that major. |

Exit 10 is not a test failure. The watchdog stopped the gate, and the message says why: past
`DEVBOX_GATE_MAX_SECONDS`, or no CPU used for `DEVBOX_GATE_STALL_SECONDS`. Find the test that
hangs, or raise the project's limit, before the next run. A rerun of the same gate meets the
same stop.

Exit 12 is not a test failure either. The sync and the setup ran under the grant, and took
longer than the host's `DEVBOX_HOLD_PREP_SECONDS`, so the host gave the tokens back before the
gate started. That happened twice: the first release does not exit, the run queues once more
by itself, and only a second release exits 12. The first run of a worktree on a target, or on a new lane there, uploads the
whole checkout and runs the full `DEVBOX_SETUP`, and the next run there is warm. A setup that
is slow on every run is the project's to shorten, or the operator raises the host's limit.

`devbox ssh-install` is for the operator's root access, and the only thing here that writes
`~/.ssh/config`. It puts the block between `# >>> devbox <host> >>>` and
`# <<< devbox <host> <<<`, backs the file up first and names the backup, replaces its own
block instead of appending a second one, and touches no line outside those delimiters.
`devbox ssh-install --host <host> --remove` takes the block back out. It refuses to write at
all when it finds an opening marker with no closing one, because guessing where that block
ends means guessing which of your own lines to delete.

If both gates run but disagree, run `devbox compare`. It runs the local gate and the remote
gate, then diffs the four counts: passed, failed, skipped and errors.

**A difference in SKIPPED is a failure, not a curiosity.** That is exactly how the first
version of this runner lied. With no Postgres, a project's suite skipped its database tests
and still exited 0, so the gate was green over far less code than the local one. `compare`
prints `DIVERGENT` and exits 1 on any difference. Every accepted difference needs a named
cause in `.devbox/known-divergence.txt`.

**A gate that dies at a fork-heavy stage, with a wall of errors and no test summary, was killed
rather than failed.** That is the signature of a workspace reaching its memory limit. The
kernel kills one process, the workers that were talking to it error out together, and the
process that would have printed the summary is one of the casualties. devbox names that now
and `devbox verify` exits 7. The evidence is a counter the host keeps per container, which
`devbox-runner oom-count <slug>` prints. `devbox doctor` reports the same budget before a gate
runs, as the cap divided by `DEVBOX_WANT_TOKENS`, in MB per worker.

Two levers change it, and they live in different repositories. The project's
`DEVBOX_WANT_TOKENS` decides how many workers fork, and the deployment's
`DEVBOX_WORKSPACE_MEMORY` decides how much memory they share. Lower the token count first,
because the cap times `DEVBOX_MAX_JOBS` is a fixed budget and raising it takes memory from
another job. MEASURED: one pytest worker per token, in a container too small for that many
workers, produced the kill.

**A gate that hangs with no output has not failed, and the lock it waits on has an owner.** A
run that prints nothing long after its setup is blocked inside the workspace, and the host is
the half that can tell where. A client has no shell on the
host, so the operator runs the report there, as root:

```
ssh root@<host> devbox-runner reconcile
```

The watchdog already ends an idle transaction that has blocked a gate in its own workspace
for more than `DEVBOX_LOCK_WAIT_KILL_SECONDS` (300). A hang that outlives that is a lock this
rule does not cover, and the report says which.

Check 5 is the one that answers. It reads `pg_stat_activity` for a backend `idle in
transaction` longer than `DEVBOX_MAX_IDLE_TX_SECONDS`, and reports the role, the workspace that
role belongs to, the backend PID, the database, the state, the age, the statement that left the
transaction open, and the PID and role of everything waiting on it. A workspace role is
`ws_<slug>`, so the role names the workspace and the workspace names the checkout: the answer
is which project on the box holds the lock, rather than that something on the box does.

Postgres will not resolve this by itself. Its deadlock detector looks for a cycle, and a backend
that is idle in transaction waits on nothing, so it is in no cycle and the waiter waits until a
person acts. MEASURED: a leaked fixture transaction did exactly this three times
in one day.

`ssh root@<host> devbox-pool status` is the read for the other symptom, "the devbox is slow" rather
than one gate that hangs. A grant listed as `STALE held past DEVBOX_MAX_GRANT_SECONDS` is a gate
that took tokens and never gave them back. A gate whose project set a longer
`DEVBOX_GATE_MAX_SECONDS` is judged by that limit, counted from its `go`, as reconcile judges
it, and its line reads `STALE held past its own DEVBOX_GATE_MAX_SECONDS of <N>s` once it passes
it. Read the load line under the first line before you
chase a gate at all: a full pool beside a load average a quarter of the core count is a
capacity setting to raise, and `DEVBOX_TOTAL_TOKENS` in `/etc/devbox/config` is what raises
it.

The repair belongs to the project whose fixture leaked.
`devbox-runner reconcile --reclaim-db` frees the box by ending that backend, and it ends the
gate that opened it with the same statement, so it is a way out rather than a fix.

## Known limitations

Five things this version does not do. Each one names the failure and the way out of it.

**A cloned `/etc/machine-id` puts two machines in one gc scope.** `devbox_slug` hashes the
machine id, and `devbox-runner gc` selects containers by the `devbox.machine` label, which
carries that same id. Two VMs imaged from one template report the same id. They compute one
slug for the same project at the same path, so they share a container, a volume, a Postgres
role and a database. They also share one gc scope, so a gc run on the first VM removes the
second VM's workspaces. `devbox doctor` cannot detect this, because a copied id and a minted
id look the same in the file. Give a cloned image its own id before it runs a gate: empty
`/etc/machine-id`, then run `systemd-machine-id-setup`. devbox does not mint one itself,
because a fresh id renames every workspace that machine already owns.

**Renaming a machine makes its existing workspaces unreachable.** The first field of a slug
is the sanitized hostname, and a hostname is mutable. A machine renamed from `alpha` to
`beta` computes `beta-` slugs from that point on. Its `alpha-` workspaces stay on the host,
and `devbox verify` builds a second set beside them. A later gc then sends a keep-list that
matches none of them, which used to remove every workspace that machine owns. The server now
refuses a keep-list that matches none of a machine's workspaces, so that case is a loud
failure rather than data loss. Recover by running gc once under the old hostname, or by
removing the stale `ws-alpha-*` containers and volumes on the host by hand.

**A leaked `.devbox.env` runs code in workspaces on every deployed target.** The gate
password is one value for every deployed host, and whoever holds it can run any command a gate
can run, as `dev` in a workspace container. Every agent that runs in a checkout can read that
file. The container is the boundary, and the password is no operator login: it opens no shell
on the host and cannot reach `docker`. The way out is a rotation (**Deploy from the laptop**,
and `infra/README.md`), after which every old copy gets exit 3.

**The pin is only as good as the line a developer pastes.** The client trusts no first
contact: it sends the gate password only to a host whose ed25519 key has the fingerprint in
`DEVBOX_TARGET_<NAME>_HOSTKEY`. That line comes from `./deploy`, which reads it over the
operator's root ssh. A pin that reaches a developer through a channel an attacker controls
defeats it, so the operator hands it over with the gate password. A rented Hetzner server needs
no line: the client makes its host key, and its pin is the fingerprint of that key.

**The stall rule can stop a gate that waits on the network for 20 minutes.** The watchdog
stops a gate whose workspace used under 5% of one core for `DEVBOX_GATE_STALL_SECONDS`. No
gate in the recorded history waits that long, and the value is a per-host key in
`/etc/devbox/config`, so it moves without a release.
