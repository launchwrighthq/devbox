# Operating devbox hosts

The host operator's manual: the deploy, a new host, the reconcile and the watchdog, the
shared broker and the disk rescue. `docs/reference.md` is the project user's manual.

## Deploying a devbox

devbox holds code, docs and the operator tools. It holds no secret and no target. One
operator's state lives in a deployment directory: the secrets file, one config per target,
and the CI workflow. The operator may push that directory as a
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
  .github/workflows/deploy.yml    the CI deploy
```

Then fill it in:

1. Fill the empty keys of `.env.production`. `.env.example` names each key and says which
   command needs it. Only `DEVBOX_GATE_PASSWORD` is required for a deploy, and `init` wrote
   it. `./deploy secrets` also requires `DEVBOX_DEPLOY_SSH_KEY`, and refuses without it.
2. Copy `targets/example.env.example` to `targets/<name>.env` for each host, and set at least
   `DEVBOX_DEPLOY_HOST`. **The deployment config** below explains every key. A name is
   lowercase letters and digits, such as `lan1` or `vps1`. Nine names are reserved: a client
   refuses `runpod`, `hetzner`, `digitalocean` and `local` as deployed targets, and `./deploy` refuses `init`,
   `secrets`, `drain`, `undrain` and `restart` as target names.
3. Put the operator's root ssh key on each host. A client never uses it. Only a deploy does.

`.env.example` is the master of `.env.production`. Its blocks are:

| Block | Keys | Needed for |
|---|---|---|
| Gate | `DEVBOX_GATE_PASSWORD` | every deploy, and every developer's `.devbox.env` |
| Alerts | `DEVBOX_ALERT_URL` | the watchdog's alerts, optional |
| Hetzner | `HCLOUD_TOKEN` | no `./deploy` command, optional. A file from an older release may still set it, and `./deploy secrets` pushes it like any other key |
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

Adding a feature is two files and two names.

1. Write `server/workspace/features/<name>.Dockerfile`, the fragment.
2. Write `server/workspace/features/<name>.probe`, one probe per line, in the
   `DEVBOX_REQUIRES` token format above.
3. Add `<name>` to `server/workspace/release.features`, so the release image carries it, and
   give each `ARG` it declares without a default a pin in `server/workspace/release.args`.
4. Add `<name>` to `DEVBOX_FEATURES` in the deployment config, and deploy again.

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

### The release image

Every rental, a RunPod pod, a Hetzner server or a DigitalOcean droplet, runs one prebuilt
workspace image: `ghcr.io/launchwrighthq/devbox-workspace:<version>`, pulled by digest.
`docs/rented-targets.md` section 3 holds the design. A deployed host still builds its own image
with `./deploy`, from its own `DEVBOX_FEATURES`.

| File | Holds |
|---|---|
| `server/workspace/release.features` | every feature of `features/`, in build order, separated by spaces |
| `server/workspace/release.args` | one `NAME=value` line per build argument a fragment declares without a default, such as `DEVBOX_FFMPEG_VERSION`. Public pins only |
| `server/workspace/image-key.sh` | the one computation of the image key, the `devbox.dockerfile` label: `deploy.sh`, the workflow below and `tools/export-client.sh` all call it |
| `server/workspace/release.image` | one line, `ghcr.io/launchwrighthq/devbox-workspace@sha256:<64 hex> <image key> <GB>`, committed by the release; `<GB>` is the image's size on disk in whole GB, rounded up |
| `.github/workflows/workspace-image.yml` | the build: render, build with the pins, label with the key, push with the job's own `GITHUB_TOKEN` |

**The build is a manual workflow.** It runs on `workflow_dispatch` with the version as its
input, on a ref that exists on `origin`:

```
gh workflow run workspace-image.yml --repo launchwrighthq/devbox --ref <branch> -f version=X.Y.Z
```

It needs no secret: `permissions: packages: write` lets `GITHUB_TOKEN` push to GHCR, and every
action is pinned to a SHA. A cold build of every feature took 1725 s on a 24-core laptop, most
of it downloads, so the job limit is 120 minutes. The image is 2.20 GB on the registry. The
last line of the "Build and push" step is
`release.image: <image>@sha256:<digest> <image key> <GB>`, and the three words after the colon
are the line of `server/workspace/release.image`. `<GB>` is the built image's size on disk from
`docker image inspect`, rounded up to whole GB of 10^9 bytes. A client sizes a rented VM's disk
and a pod's container disk from it.
`.claude/skills/release/SKILL.md` step 3 holds the release procedure.

**The export refuses a stale image.** `tools/export-client.sh` exits 2 when
`server/workspace/release.image` is missing, when its line is not those three words with a
size of 1 to 9999 GB, and when its image key differs from the key that `release.features` and
`release.args` give now. A fragment, the feature list or a pin that
changed after the build therefore cannot ship beside an old digest. Run the workflow again
and commit the new line. The export writes `release.image` and `DEVBOX_COMMIT`, the devbox
commit, into the client tree beside `VERSION`. A rented VM clones that commit and pulls that
digest, so its server half and its image are the client's own release.

**Make the package public once, by hand.** A rental pulls the image with no login, so a private
package refuses every rental. After the first build, open the package `devbox-workspace` in the
packages of the `launchwrighthq` organization on GitHub, and set its visibility to public in
its settings. GitHub cannot make a public package private again. Check it from a machine with
no `ghcr.io` login:

```
docker pull ghcr.io/launchwrighthq/devbox-workspace@sha256:<digest>
```

The `.env.production` of a deployment directory holds no provider token for a rental, and no
`./deploy` command builds or refreshes anything for one. The snapshot that rented Hetzner
servers started from before is gone, with `./deploy hetzner-snapshot` and
`hetzner/snapshot.env`. A client older than this release still asks for that snapshot, and
refuses with exit 2 once the operator deletes it. Moving its pin to this release is the
repair.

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

**A rented VM installs itself with `--local`.** `server/install.sh --local` runs every step on
the machine it runs on, as root, through a local shell in place of ssh, and refuses a host
argument beside it with exit 2. It skips two steps: the merge of root's authorized keys,
because a rental has no root key, and the sshd rollback with its root login proof, because no
root ssh reaches a rental. With `--workspace-image <image>@sha256:<digest>` it pulls that image
when it is missing, and a failed pull fails the install. `devbox-image-check --local` then
runs each probe with a local `docker run`. A deployed host never uses either form, and
`deploy.sh` is not on the rental path. `docs/rented-targets.md` section 5 holds the boot.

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
